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
