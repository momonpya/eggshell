# Share one checked context layout per admitted owner

The runtime previously rebuilt the decoded original, record boundaries and
headings during minimum allowance calculation, demand estimation and
rendering. A context layout now carries the exact source string. Each of
those uses receives the same prepared value. The Lean equalities for
allowance, demand and prepared rendering hold for every supplied cache,
including a cache that belongs to a different original. That case computes
the canonical layout for the actual requested source. The ASCII JSON
character table also supplies the already certified width computation.

The control is the checked scalar-position runtime at `2a3c817d`. Both
arms used the same frozen LLVM head and prepared vectors. Each wave has
one fresh chat per topic, and the arm order reverses for the second wave.

| Metric | Control | Shared layout |
| --- | ---: | ---: |
| 3 concurrent hooks, maximum of 6 | 13.924 s | 9.694 s |
| Range rendering across paired requests | 7.656–8.219 s | 3.563–4.111 s |
| Verified original items per topic | 1/2, 3/5, 0/4 | 1/2, 3/5, 0/4 |

Every paired body and both ranking passes agree byte-for-byte. In a
separate load test of the shared-layout binary, each of two waves opened
ten fresh chats across the same three questions. All 20 hooks returned
a body. The maximum hook was 18.378 s and sampled RSS peaked at
2,737,456 KiB with normal macOS memory pressure. Each wave delivered
13 of its 35 frozen original item occurrences. The same topic always
produced the same body. To repeat a load-only run, pass the same binary
for both binary arguments in the [published probe](published-scoring.md).

Both layout proofs and the actual hook test cover the original evidence
format under the current contract. The earlier 10-client attempt was
interrupted when a concurrent build was counted by its guard. This load
test was run in isolation. The compiled half-open interval oracle,
handoff delivery and source parts suites passed. The paired and load
probes made no answering-model calls. The 98% delivery target,
token-savings adoption gate, retained-memory rounds and 80-user
sustained workloads remain open.

See the [paired and load records](shared-context-layout-result.json).

## Reusing checked positions through packet assembly

The next isolated candidate uses the UTF-8 position table to copy original
fragments at their final coordinates. Its scalar-window scan carries the
same endpoints in tail-call arguments. The fitter adds exact character and
byte counts including separators instead of allocating a packet for each
proposal. An empty receipt list also bypasses original-range key creation.
Lean proves these transformations for arbitrary input lengths, scalar widths,
Unicode content and receipt lists. ContractAudit checks the four equalities.

The same read-only LLVM head
`d6e48543272c289b889630b10c560ee48a87d0f0d342a35489d2a40525bf0c16`
served both arms. Each wave started three new chats. The second repetition
reversed the arm order. Both provider ranking passes and the final body
matched in all six pairs. Times below measure UserPromptSubmit in seconds.

| Repetition | Topic | Shared layout | Exact rendering |
| --- | --- | ---: | ---: |
| 1 | 1 | 9.898 | 9.294 |
| 1 | 2 | 9.901 | 9.149 |
| 1 | 3 | 9.791 | 9.263 |
| 2 | 1 | 9.715 | 9.403 |
| 2 | 2 | 9.728 | 9.362 |
| 2 | 3 | 9.676 | 9.271 |

The same trace interval, from `source focus` to `render complete`, fell
from 3.813–4.167 s to 3.347–3.609 s. Arithmetic-only fitting did not
show an end-to-end improvement in its standalone trial.

Four further waves opened ten new chats each. All 40 hooks returned a body,
and both traces and body bytes matched in all 20 pairs. This run sampled
a peak of 2,721,376 KiB of RSS with normal memory pressure.

| Repetition | Shared layout hook range | Exact rendering hook range |
| --- | ---: | ---: |
| 1 | 18.089–18.678 s | 17.284–17.645 s |
| 2 | 9.200–16.877 s | 17.017–17.533 s |

Each chat starts its prompt hook after its own SessionStart returns.
The ten-chat waves show mixed latency under concurrent startup. The
three-chat comparison observed a speedup in all six pairs.

Delivery stayed at 1/2, 3/5 and 0/4 frozen items. The probe now compares
each missing item against the actual ranked windows and the delivered
original. For four of the seven missing items, at least one verified
original occurrence was fully inside the renderer's ranked windows. The
other three already lacked part of the necessary interval in those windows.
The probe computes both counts on original coordinates and records the
uncovered character counts per occurrence. Experiments used the same local
encoder and made no answering-model calls. Whole-turn token savings and
answer quality are still required to adopt the candidate.

The flexible context, handoff delivery and source parts suites passed.

## Locate the delivery loss after ranking

The trace now records the original coordinates and cost of each rendered
alternative and the coordinates chosen before receipt reconciliation. It
records no fragment text. The frozen-range audit compares every alternative
on its own against each eligible original occurrence. All six paired hooks
on the same published LLVM head matched both the uninstrumented provider
trace and the final body byte for byte.

| Topic | Missing original | Required original characters | Cheapest full alternative |
| --- | --- | ---: | ---: |
| 1 | HLSL branch | 523 | 25,745 |
| 2 | HLSL branch | 523 | 27,974 |
| 2 | Default toolchain | 128 | 15,367 |
| 3 | Toolchain cache key | 294 | 5,327 |
| 3 | HLSL branch | 523 | 27,039 |
| 3 | Default toolchain | 128 | 15,365 |
| 3 | Compile cutoff | 935 | 28,041 |

All seven omissions were present in at least one alternative before the
fitter. For three of them, contextual expansion supplied the portion missing
from the ranked windows. The fitted coordinates already lacked the same
positions as the final body. The fitted packet included 21–22 of 25 owners,
with most slices costing around 4,000–6,000 characters. The table measures
whole alternatives per item, including their slice text and any other
excerpts. It does not establish the feasibility or aggregate cost of fitting
all originals together.

## Offer compact original ranges before expanding surrounding context

A separate candidate offers the compact recorded interval with its
prerequisites for each ranked cue before offering the larger neighborhoods.
The existing range checks still validate every escaped scalar slice.
`prepared_cues_offer_compact_prefix` proves the order for any source,
including the optional decoded representation. ContractAudit and the
flexible context, handoff delivery and source parts suites passed.

The candidate returned 1/2, 3/5 and 1/4 originals on the three frozen LLVM
topics in each of two three-client repetitions. Both repetitions recovered
the toolchain cache key for topic 3. The instrumented control returned
1/2, 3/5 and 0/4. Provider traces matched byte for byte between arms.
The candidate took 9.306–9.502 s and the control 9.281–9.382 s.
The cheapest alternative containing the whole missing HLSL branch in topic
1 fell from 25,745 to 16,669 characters. It still did not fit the chosen
packet.

This is an initial-hook result on one fixed publication. The candidate
remains isolated pending full evidence coverage, retained-memory evaluation,
matched total-token reduction and answer quality.
