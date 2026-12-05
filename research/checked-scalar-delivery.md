# Indexed scalar positions on the native LLVM hook

The batched-scoring runtime was the control. Its search completed, but
original-result preparation exhausted the hook deadline. The candidate
ports the checked original-scalar positions from research commit
`a0f0f95a` and its cursor lookup implementation to the installed
handoff path. It keeps the scoring and selection rules fixed.

Each decoded tool result prepares a position index and checks the full
canonical encoding once. The position witness binds an encoded boundary
to the original character index. The Lean compiler rewrite proves that
a range lookup can skip its verified prefix and use indexed slices for
the same local reencoding check. The prefix and the bounded original
fragment still have to come from the same stored scalar. The flexible
context, handoff delivery, and source parts test suites passed. The new
compiler equality and occurrence proof depend only on ordinary Lean axioms.

| LLVM topic | Frozen original items | Control, seconds | Candidate, seconds | Delivered per candidate repeat |
| --- | ---: | ---: | ---: | ---: |
| 1 | 2 | 28.818 / 28.816 | 13.665 / 13.644 | 1/2 |
| 2 | 5 | 28.812 / 28.815 | 13.672 / 13.769 | 3/5 |
| 3 | 4 | 28.821 / 28.809 | 13.524 / 13.501 | 0/4 |

Three distinct fresh chats run concurrently, one per topic. Each arm
opens the same audited head and uses the same question, local model
and prepared vectors. The second repetition reverses arm order. Ranking
and focus traces match across all six pairs. All control hooks emitted
incomplete-search notices. All candidate hooks emitted handoff bodies.
The candidate restores eight frozen original item occurrences in total.
The first repetition still misses seven units although every bound owner
has a rendered block. For topic 3 no rendered range overlaps any bound
required interval. The evidence supports a range-selection failure after
owner admission.

Rendering still takes approximately eight seconds in the paired
candidate probes. A separate worker sample after the change shows the
prefix scan has ceased to dominate. Record and heading preparation and
the remaining context fitting continue to cost time. This test covers
three concurrent requests on one real project and first responses only.
No answering model or model-token comparison was run. The candidate is
isolated, and the 98% delivery and sustained team-load gates remain open.

The [probe](published-scoring.md) and
[record](checked-scalar-delivery-result.json) describe the exact
publication, measurements, evidence names and binary digests.
