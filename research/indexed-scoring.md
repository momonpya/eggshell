# Indexed numerical scoring across original Work owners

The control is main at `51873167`. The isolated candidate groups up to 128
verified windows from consecutive owners into one score request. The
existing provider still checks missing cache windows against the pinned
originals in batches of at most 32. The NumPy dot product, cached vector
format, lexical inputs and admission rules are shared across arms.

A checked ordinal ties each score to its original document and window.
`record_window_scores_append` proves that changing the exchange boundaries
preserves the ordered score fold. `record_window_scores_for_document`
proves that looking up one document in the dense result is equivalent to
folding that document's original positions in isolation. The returned
window locations use the dense table, removing the repeated linear search
of the full evidence list. Both proofs use the ordinary Lean axioms.

The fixture uses a fixed question and three original evidence items in
one Work graph. One original has more than 32 windows. Two append steps
grow the corpus while preserving the required originals. Each step
checks that all original relations remain live and prepares the exact
source windows and query through the index provider. Each arm then
uses new read-only chats on the same immutable head. Two repetitions
reverse arm order. The 453-window step opens ten chats concurrently.

| Documents / windows | Concurrent chats | Corpus-score exchanges per hook | Maximum hook time, repetition 1 | Maximum hook time, repetition 2 |
| --- | ---: | ---: | ---: | ---: |
| 4 / 69 | 1 | 6 → 1 | 1.018 → 0.379 s | 0.465 → 0.387 s |
| 388 / 453 | 10 | 390 → 4 | 6.556 → 1.781 s | 1.867 → 1.695 s |
| 1,540 / 1,605 | 1 | 1,542 → 13 | 3.049 → 2.713 s | 3.130 → 2.750 s |

Control exchange counts follow from its fixed 32-window batches within
each owner. The candidate records the actual exchanges. Counts in the
table cover the complete corpus pass. Each hook also performs a separate
source-focus query. Traces for both passes agree on the entire rank,
nominations and ordered original-window positions in all 24 pairs.
All 48 prompt hooks deliver all three original items, pairwise
byte-identical, on the final proved runtime build. The sampled workload
peaks at 2,525,392 KiB RSS with normal macOS memory pressure.

The benchmark uses one synthetic project and a single warmed question.
Scoring still reads the cached vector rows per query. Sustained multi-project
traffic and the scale target require separate measurements. This candidate
has no model-token adoption evidence, and remains isolated. No answering
model was called.

The indexed numerical suite passed, including long original bodies, equal
scores, exact source-window repair and rejection of a corrupt replacement.
The catalogue and federated search suites fail on both the control and
candidate. The ordinary provider response omits `evidence`, which its
own decoder requires, so those suites cannot establish full-oracle equality.

Build the control from main at the recorded revision and the candidate
from this branch, then use the existing MiniLM model cache.

```sh
LEAN_NUM_THREADS=2 lake build eggshell indexed_scoring_probe
EGGSHELL_PREFIX="$runtime_root" HF_HUB_OFFLINE=1 .lake/build/bin/indexed_scoring_probe \
  "$new_scratch" "$control" .lake/build/bin/eggshell "$models" 10
```

The probe writes actual hook bodies and provider traces to the scratch
directory. The [paired measurements](indexed-scoring-result.json) retain
the published head, body and ranking digests, and individual hook times.
