# Numerical boundary: tokenize complete inputs, run FastEmbed, and score vectors.
# Lean owns graph authority, persistence, ranking, and protocol supervision.
import hashlib
import json
from pathlib import Path


def positions(text, encodings):
    """Source character positions with an attended, non-special token offset.

    These are tokenizer offsets, not evidence that a model understood a fact.
    Whitespace and characters discarded by model normalization are separate.
    """
    result = set()
    for encoding in encodings:
        for span, special, attended in zip(encoding.offsets, encoding.special_tokens_mask,
                                           encoding.attention_mask):
            if not special and attended:
                start, stop = span
                if not 0 <= start <= stop <= len(text):
                    raise ValueError("Tokenizer offsets exceed the original source")
                result.update(range(start, stop))
    return result


class Planner:
    def __init__(self, tokenizer, overlap=16):
        from tokenizers import Tokenizer

        configured = tokenizer.truncation
        if configured is None:
            raise ValueError("The model must declare its context length")
        self.context = configured["max_length"]
        self.budget = self.context - tokenizer.num_special_tokens_to_add(False)
        if not 0 <= overlap < self.budget:
            raise ValueError("Overlap must leave room for new source tokens")
        self.overlap = overlap
        # Clone once per encoder, not once per window. No global assets change.
        self.complete = Tokenizer.from_str(tokenizer.to_str())
        self.complete.no_padding()
        self.complete.no_truncation()

    def plan(self, text):
        return _plan(self, text)


def _plan(planner, text):
    complete = planner.complete
    raw = complete.encode(text, add_special_tokens=False)
    reference = list(zip(raw.ids, raw.offsets, raw.special_tokens_mask))
    mapped = positions(text, [raw])
    source_tokens = len(raw.ids)
    # Split the complete encoding before adding model special tokens. The
    # installed tokenizer's encode(...).overflowing shortcut itself loses a
    # tail in some examples; token/offset equality below rejects that route.
    raw.truncate(planner.budget, stride=planner.overlap)
    raw_segments = [raw, *raw.overflowing]
    expected_segments = []
    offset = 0
    while True:
        expected_segments.append(reference[offset:offset+planner.budget])
        if offset+planner.budget >= len(reference):
            break
        offset += planner.budget-planner.overlap
    if [list(zip(part.ids, part.offsets, part.special_tokens_mask)) for part in raw_segments] != expected_segments:
        raise ValueError("Segment sequence differs from the complete source encoding")
    segments = [complete.post_process(part) for part in raw_segments]
    if any(len(part.ids) > planner.context for part in segments):
        raise ValueError("A segment exceeds the declared model context")
    # Token identity and offset are checked, not merely enclosing spans. No
    # substring decode/re-encode can silently drop boundary subword tokens.
    for segment, expected in zip(segments, expected_segments):
        present = [(i, o, s) for i, o, s in zip(segment.ids, segment.offsets,
                    segment.special_tokens_mask) if not s]
        if present != expected:
            raise ValueError("Postprocessing omits or invents original source tokens")
    embedded = positions(text, segments)
    visible = {i for i, char in enumerate(text) if not char.isspace()}
    return segments, dict(characters=len(text), visibleCharacters=len(visible),
        tokenizerMappedCharacters=len(mapped & visible),
        embeddedCharacters=len(embedded & visible), sourceTokens=source_tokens,
        segments=len(segments), contextTokens=planner.context,
        overlapTokens=planner.overlap, completeTokenOffsets=embedded == mapped)


def encode_groups(active, texts, planner=None):
    """Run the pinned FastEmbed ONNX/pooling kernel on overflow token IDs.

    Batches remain bounded to 32 segments. The model's own postprocessor is
    used; only token preparation expands from one segment to all segments.
    """
    import numpy as np
    from fastembed.common.onnx_model import OnnxOutputContext

    numerical = active.model
    if numerical.model is None or numerical.tokenizer is None:
        numerical.load_onnx_model()
    if planner is None:
        planner = Planner(numerical.tokenizer)
    planned = [planner.plan(text) for text in texts]
    segments = [(owner, part) for owner, (parts, _) in enumerate(planned) for part in parts]
    groups = [[] for _ in texts]
    names = {node.name for node in numerical.model.get_inputs()}
    padding = numerical.tokenizer.padding
    if padding is None:
        raise ValueError("The model must declare padding")
    for offset in range(0, len(segments), 32):
        batch = segments[offset:offset+32]
        width = max(len(part.ids) for _, part in batch)
        for _, part in batch:
            part.pad(width, direction=padding["direction"], pad_id=padding["pad_id"],
                     pad_type_id=padding["pad_type_id"], pad_token=padding["pad_token"])
        ids = np.asarray([part.ids for _, part in batch], dtype=np.int64)
        mask = np.asarray([part.attention_mask for _, part in batch], dtype=np.int64)
        feeds = {"input_ids": ids}
        if "attention_mask" in names:
            feeds["attention_mask"] = mask
        if "token_type_ids" in names:
            feeds["token_type_ids"] = np.zeros_like(ids)
        feeds = numerical._preprocess_onnx_input(feeds)
        output = numerical.model.run(numerical.ONNX_OUTPUT_NAMES, feeds)[0]
        context = OnnxOutputContext(model_output=output,
            attention_mask=feeds.get("attention_mask", mask), input_ids=feeds["input_ids"])
        vectors = list(numerical._post_process_onnx_output(context))
        if len(vectors) != len(batch):
            raise ValueError("Numerical segment count mismatch")
        for (owner, _), vector in zip(batch, vectors):
            vector = np.asarray(vector, dtype=np.float32)
            norm = np.linalg.norm(vector)
            normalized = vector if norm == 0 else vector / norm
            if not np.isfinite(normalized).all():
                raise ValueError("Nonfinite segment vector")
            groups[owner].append(normalized)
    return groups, [coverage for _, coverage in planned]


import time

process_started = time.perf_counter_ns()

import json
import sys
import fcntl
from importlib.metadata import version

import numpy as np

encoder = None
planner = None
lease = None
startup_us = (time.perf_counter_ns() - process_started) // 1000
first_reply = True
timing = {}


def elapsed_us(started):
    return (time.perf_counter_ns() - started) // 1000


def reply(result, requested):
    global first_reply
    result["timing"] = dict(timing, startupUs=startup_us if first_reply else 0,
                            requestUs=elapsed_us(requested), modelLoaded=encoder is not None)
    print(json.dumps(result, allow_nan=False, separators=(",", ":")), flush=True)
    first_reply = False

def model():
    global encoder, lease, planner
    if encoder is None:
        # Cache-only scoring needs no encoder. A real encoder owns this lease
        # throughout its lifetime; the caller's process-group deadline also
        # stops its own waiting child without cancelling the current holder.
        lease = open(sys.argv[4], "a")
        started = time.perf_counter_ns()
        fcntl.flock(lease.fileno(), fcntl.LOCK_EX)
        timing["leaseUs"] = elapsed_us(started)
        started = time.perf_counter_ns()
        try:
            verify_context_inputs()
            from fastembed import TextEmbedding
            encoder = TextEmbedding(model_name=MODEL_NAME, cache_dir=sys.argv[2],
                specific_model_path=sys.argv[2], threads=int(sys.argv[3]), local_files_only=True)
            planner = Planner(encoder.model.tokenizer)
        finally:
            timing["initializeUs"] = elapsed_us(started)
    return encoder


def packed_vector(encoded):
    if not isinstance(encoded, str) or not 0 < len(encoded) <= 4096 * 16 or len(encoded) % 16:
        raise ValueError("invalid packed vector dimension")
    raw = bytes.fromhex(encoded)
    if len(raw) * 2 != len(encoded):
        raise ValueError("noncanonical packed vector")
    vector = np.frombuffer(raw, dtype="<f8")
    if not np.isfinite(vector).all():
        raise ValueError("nonfinite packed vector")
    return np.asarray(vector, dtype=np.float32)


def verify_context_inputs():
    if sys.argv[1] != MODEL_NAME:
        raise ValueError("Model differs from the compiled encoder contract")
    for relative, expected in MODEL_FILES:
        with (Path(sys.argv[2]) / relative).open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        if digest != expected:
            raise ValueError("Installed model digest mismatch: " + relative)


def runtime_report():
    with Path(sys.executable).open("rb") as stream:
        executable = hashlib.file_digest(stream, "sha256").hexdigest()
    return dict(python=sys.version.split()[0], executableSha256=executable,
                modelRevision=MODEL_REVISION, requirementsSha256=REQUIREMENTS_SHA256,
                packages={name: version(name) for name in
                          ("fastembed", "onnxruntime", "numpy", "tokenizers")})


if sys.argv[6:] == ["--preload"]:
    active = model()
    groups, coverage = encode_groups(active, ["eggshell"], planner)
    if len(groups) != 1 or len(groups[0]) != 1 or groups[0][0].size != 384:
        raise ValueError("Unexpected MiniLM smoke-test embedding shape")
    if not coverage[0]["completeTokenOffsets"]:
        raise ValueError("MiniLM smoke-test embedding lost original token offsets")
    print(json.dumps(runtime_report(), sort_keys=True))
    raise SystemExit(0)
for line in sys.stdin:
    requested = time.perf_counter_ns()
    timing = dict(leaseUs=0, initializeUs=0, encodeUs=0, scoreUs=0)
    try:
        request = json.loads(line)
        if "texts" in request:
            vectors = []
            active = model()
            started = time.perf_counter_ns()
            try:
                groups, coverage = encode_groups(active, request["texts"], planner)
                vectors = [[v.tolist() for v in group] for group in groups]
            finally:
                timing["encodeUs"] = elapsed_us(started)
            result = {"vectors": vectors, "coverage": coverage}
        else:
            started = time.perf_counter_ns()
            queries = [packed_vector(v) for v in request["queries"]]
            result = {"scores": [max(float(np.dot(q, packed_vector(v)))
                for q in queries for v in windows) for windows in request["candidates"]]}
            timing["scoreUs"] = elapsed_us(started)
        reply(result, requested)
    except Exception as error:
        reply({"error": str(error)}, requested)
