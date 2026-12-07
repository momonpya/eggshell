# Lean contracts and runtime boundaries

Eggshell uses Lean for its memory engine, native harness adapters, retrieval
selection, setup decisions, package assembly, and process regression tests.
Adapter code stays in its separate Lake package. The engine does not import it.

## Executed functions with kernel-checked contracts

| Implementation | Proved property |
| --- | --- |
| `Adapter/Contracts.lean`: `projectReply` | Stop, Interrupt and SessionEnd cannot emit context, denial or retry instructions; unsupported Cursor prompt output is silent. |
| `ownerMatches` | Accepted correlation state belongs to the exact requested host and native chat, even if a file-location hash collides. |
| `chooseCall` | A selected occurrence belongs to the eligible original calls and all candidates agree on its originating turn; conflicting turns are rejected. |
| `maySaveAnswer` | Saving requires an enabled, writable, active, completed turn. An aborted turn cannot become a completed answer. |
| `commitPlan` | A terminal receipt is journaled before its correlation ID is marked consumed. The runtime interprets this plan before calling the manager. |
| `receiptToAck` | Silent/unsupported output cannot produce an acknowledgement. The runtime creates its publication token after writing and flushing the supported response. |
| `removeOwned` | An entry not in the recorded ownership set is preserved; an entry removed from the input belonged to that set. |
| `Eggshell/Codex/Setup.lean`: `action` | Existing configuration and check-only mode never select initialization. |
| `Eggshell/Retrieval/SearchRank.lean`: `select` | Every result was ranked, refers to an existing candidate, is unique, and fits the requested count limit. |
| `Eggshell/Retrieval/SearchProvider.lean`: `cacheMatches` | Reusing an embedding requires exact model and source text identity; changing either rejects the record. |
| `Eggshell/DB/GraphStore.lean`: indexed evidence directories | Ranked supporting windows retain their original owner and window coordinates; numerical presentation cannot manufacture an observation. |
| `Eggshell/Retrieval/Handoff.lean`: `indexed_saturation_memo_exact` | A saved saturation hint gives the same discovery execution as the reference view provider over the admitted domain. This does not prove that semantic retrieval admits every useful fact. |
| `Eggshell/DB/PageMap.lean`: append and recovery contracts | Appending or recovering beyond the committed extent preserves the bytes of existing immutable body references. |
| `Eggshell/Retrieval/Handoff.lean`: delivery contracts | Accepted original ranges cannot be resent as new evidence; fitted packets retain original positions and respect the configured byte bound. |
| `checkedContextExtension` | An accepted extension retains every original fragment and the same owner, source notice, and observation envelope; overlapping original coordinates agree. |
| `primaryInterpretation`, `preferContextGain` | Refinement uses an original meaning-nominated explanation. Without added cue coverage or a contiguous selected explanation span, the original packet is returned unchanged. Both choices carry the complete packet's character and byte bounds. |
| `selectPreparedKeys` | Preparing graph identifiers once gives exactly the same selection as preparing them during each filter operation. |
| `DemandMemo.readChecked`, `ObservedRecord` | A returned memo belongs to the complete current request and current nomination order. |
| `CapturedRecord`, `captured_decode_keeps_origin` | Canonical record decoding preserves the computed response together with request, nominations, source heads and captured read program. |
| `checkedMemoResponse?` | An accepted decoded memo re-encodes to its exact captured payload bytes. |

These are the functions invoked by production code, not a separate test-only
model. Builds reject `sorry`; the `ContractAudit.lean` modules enumerate
production contracts and reject any dependency outside `propext`, `Quot.sound`, and
`Classical.choice`, Lean's standard logical basis. They supplement the existing
graph, lifecycle and persistence proofs.

`ApplicabilityJudgment.reusableOutcome` records structural eligibility under
the matcher policy. It does not prove that an observation or answer is
semantically correct. It also does not certify source freshness; that is
checked against the recorded dependencies at the IO delivery boundary.

## Computational fixtures

The former 61 production `native_decide` sites are confined to tests. There
were 58 named computed theorems and three uses inside fixture constructors,
not 61 general theorems. The kernel and matcher examples now live in
`tests/proofs/KernelFixtures.lean` and `tests/proofs/MatcherFixtures.lean`; the two BLAKE3
known-answer vectors are ordinary IO checks in `tests/proofs/Blake3Fixtures.lean`.
The general hash-length and matcher soundness proofs remain in the library.

`tests/proofs/ProofBoundaryAudit.lean` imports the production umbrella and rejects
all 61 former fixture declarations. It also checks the axiom dependencies of
`extraction_sound`, `extraction_completed_has_match` and `build_sound`.
`ContractAudit` checks the first two explicitly, alongside its existing
production dependency and axiom audits. The standard test target imports the
fixture modules and this boundary audit; their computations remain test
coverage rather than exported general claims.

The final Discovery now carries generated authority from both production
producers. `completed_original_authority` combines the completed Match,
forward applicability, local identity, original-owner premise and current
Union/congruence chain. ContractAudit connects the actual delivery extraction
to this theorem. Source IO refinement, generator ancestry and final delivered
fragments still require further work. Captured memo publication and exact
replay are described in the [architecture reference](architecture.md); their IO/serialization boundary
remains explicit. Untracked local ancestry cannot yet support a delivery-wide
congruence fraction.

The isolated migration built the library, ContractAudit, test support and
native fixture runner. The runner passed both original hash vectors, all
fixture modules compiled, the production namespace/axiom audit passed, and
the complete `tests/Main.lean` elaborated. The full IO suite was not executed
for this change. Peak sampled aggregate RSS was 2,970,160 KiB, below the
3 GiB stop threshold; no resource guard fired. Setup and interpreter failures
are exercised by the proof fixture tests listed below.

## Numerical boundary

`runtime/embedding.py` calls the pinned FastEmbed model and NumPy's existing
float32 normalization and dot-product kernels. It accepts text/vector batches
and returns vectors/scores. It performs no retrieval selection, state management,
ranking, or graph work. Numerical inference is outside Lean's proof boundary.

The source installer checks the SHA-256 of each model asset and installs Python
wheels from [the hash lock](../runtime/requirements.lock). It records the local
interpreter and numerical package versions after successfully encoding a test
input. Normal inference loads the verified model directory offline. The cache
contract includes the model, dependency lock, and inference implementation.

Window splitting, Unicode case folding, lexical ranking, reciprocal-rank fusion,
cache identity checks and candidate selection run in Lean. Unicode 16.0 mappings
are frozen as Lean data. Embedding cache entries require matching model and
source text; a hash alone does not establish identity. Cached vectors can be
rebuilt without changing saved `.egg` observations.

The numerical regression fixture covers 24 selections across lexical, semantic and
hybrid modes, including long records, exact identifiers, Unicode and changed
text under reused caller IDs. This comparison passed with the local pinned
model. It is a regression test, not a universal equivalence theorem. Numerical
rounding can affect ranking ties; selection contracts do not prove that the
model finds every useful observation or that a task uses fewer tokens.

## Trusted external operations

The Lean compiler/runtime, OS file writes and locks, process and pipe operations,
cryptographic primitives, numerical libraries, and harness delivery APIs remain
trusted boundaries. The pure theorems do not prove disk survival through power
loss, eventual OS scheduling, correctness of arbitrary model answers, or that a
host actually consumed a successfully written response. Filesystem/transport
failures are reported; they are not represented as successful persistence or
model use. Publication and recovery tests exercise process interruption, not
power failure. The source-build LLVM comparison also checks actual hook
publication and persisted answers; its latency and answer review are empirical
results, not consequences of the pure theorems.

The remaining non-Lean product code is deliberately limited to the numerical
bridge, OpenCode's JavaScript host callbacks, and a shell bootstrap that must
obtain a pinned native executable before Lean code is available. The bootstrap
checks the archive checksum and member type before execution; project setup
decisions run in Lean. SVGs and the external raster/video encoders remain artwork
and rendering dependencies. The small Python project under `examples/two-chats`
is an investigation target, not Eggshell implementation or a runtime dependency.

## Verification

```sh
lake build eggshell eggshell_tests lifecycle_tests eggshell_package setup_package_tests search_tests
lake build proof_fixture_tests
.lake/build/bin/proof_fixture_tests
mkdir -p .lake/test-tmp
TMPDIR="$(pwd -P)/.lake/test-tmp" EGGSHELL_DATA_ROOT="$(pwd -P)/.lake/eggshell-tests-data" .lake/build/bin/eggshell_tests
.lake/build/bin/lifecycle_tests
.lake/build/bin/setup_package_tests
.lake/build/bin/search_tests
(cd adapters/native && lake build eggshell_bridge adapter_tests && .lake/build/bin/adapter_tests)
node --test tests/test_opencode_adapter.mjs
```

The numerical comparison requires the installed MiniLM runtime and cached model;
it runs with network access disabled for the model. Tests use isolated memory
roots and make no generative model calls. CI is configured to run the core and
adapter process tests on Linux and macOS; local success is not a claim that
remote CI ran.
