# Delivery as stored history grows

This candidate is based on main at `51873167`. It is isolated for evaluation.

The fixture publishes one Work with an original All relation and three
observations of different kinds. The frozen evidence is one statement each
from source, a log, and a release ticket. The fixture first appends 128
unrelated observations, then 24 similar observations from a different
release. Each step checks that the original evidence and the All relation
remain live and that the published Work index covers the corpus. Both arms
open the same read-only head, use the same MiniLM hybrid provider settings
and request, and measure two fresh chats in opposite arm order after a
separate cache preparation request. The validation reads the actual
`UserPromptSubmit` output. Exact source strings are used only in the fixture.

The candidate prices a graph's prospective freshness row only when its
original receipts include a valid record. Invalid and absent records retain
their original data and provenance. The lemma
`invalid_source_use_status` proves that a use with no valid receipt can
produce neither a match nor an observed change for any file ledger.
The policy, checked status renderer, search ranking, and completion rules
are shared across arms.

| Handoff character cap | 4 observations | 132 observations | 156 observations |
| ---: | ---: | ---: | ---: |
| 6,000 | 1 → 1 | 1 → 1 | 1 → 2 |
| 6,500 | 2 → 2 | 1 → 2 | 2 → 3 |
| 7,000 | 2 → 3 | 2 → 2 | 3 → 3 |
| 7,500 | 3 → 3 | 2 → 3 | 3 → 3 |
| 8,000 | 3 → 3 | 3 → 3 | 3 → 3 |
| 120,000 | 3 → 3 | 3 → 3 | 3 → 3 |

Entries are exact evidence items in the control and candidate handoff,
out of three per repetition. Both repetitions agree in each cell. Across
36 pairs, the candidate restores ten item occurrences and loses zero.
The 7,500-character control loses the ticket after growth from 4 to 132
observations. The candidate retains it. With the 120,000-character cap,
six pairs are byte-identical; the measured packet still grows from 7,097
to 10,799 bytes after adding near matches. In the 8,000-character, 156-item
cell, the candidate also uses some reclaimed budget for additional context
with no change in required coverage. This is a reason to measure total
tokens before adoption.

All 90 prompt hooks, including 18 cache preparation requests, completed.
Every measured pair used a byte-identical committed head. The maximum was
516 ms in the 72 measured hooks and 2,062 ms in the preparation requests.
This is a serial synthetic fixture with at most 156 observations. No response
model was called. The six-cell model-token and quality comparison, held-out
history coverage, and shared production-scale load remain open.

The source evidence, source observation, flexible context,
delivery reconciliation, and actual handoff delivery suites passed.
Lean reports only `propext`, `Classical.choice`, and `Quot.sound` for
the new lemma. The bounded fit and final frame guards remain in the
production path.

Build the control at the main revision above and the candidate on this branch.
Then run the probe with a fresh scratch path and an installed MiniLM runtime.

```sh
LEAN_NUM_THREADS=2 lake build eggshell history_growth_probe
HF_HUB_OFFLINE=1 .lake/build/bin/history_growth_probe \
  "$scratch" hybrid "$runtime_root" "$models" 7500 "$control_binary"
```

The probe preserves the source head and writes the actual handoff bodies
and diagnostic traces to the scratch path. The fixed question, observations
and expected original fragments are in [HistoryGrowth.lean](HistoryGrowth.lean).
The [comparison record](history-growth-result.json) retains per-probe body
hashes, evidence membership and deadlines.
