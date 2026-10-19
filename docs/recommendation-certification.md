# Recommendation and certification

The paper's claim is the separation of retrieval recommendations from certified
reuse of completed Work. Its primary experimental outcomes are incorrect reuse
and executable task success. Token consumption is secondary for the paper;
the repository's controlled, per-cell token improvement gate still applies
before adopting any implementation candidate.

This worktree starts from published `main` commit
`51873167c11c447a0af67e73430b5ab6635b2a65`, verified against GitHub on
2026-10-19. It excludes the unadopted weighted-Union research branch. All changes
here remain an **unadopted candidate**. There has been no token comparison,
release, public README performance update, or merge into the working checkout.

## Phase 0: observations before claims

The native `codex-hook` client creates a random request ID and carries it through
the manager, search worker, indexed semantic exchanges and numerical provider.
Records are atomically published under
`EGGSHELL_DATA_ROOT/sessions/<session>/receipts/<request>/`. Each stage has its
own JSON file. Timestamps are monotonic milliseconds; completed spans also
record their duration. Files containing delivered output are private local
diagnostics and should be treated like the stored tool observations.

Implemented measurement paths:

- `received`, terminal journaling, RPC, manager dispatch, worker search,
  snapshot opening, discovery milestones and source validation.
- Separate transport outcomes for RPC deadline, malformed RPC JSON, explicit
  RPC error, absent output field, invalid hook output, quiet `{}` and output.
  These transport outcomes do not mean that Work was certified.
- Every indexed semantic call has its own start and success/pending/timeout
  outcome. Interrupted calls retain a start record without inventing a result.
  The original error text is retained. Empty corpora are recorded separately.
- The built-in provider records cache hits, misses, successfully encoded
  windows and lookup-based hit rate. Query windows and repeat lookups count.
  Corrupt/identity-mismatched records count as misses. Zero lookups yield a
  null rate. A provider that exits before reporting has **unknown** counts;
  absence of a report is not a zero-miss result.
- Worker and reconciled delivery summaries record completed count and native
  blocking intent. `stdout-flushed` retains the exact returned JSON string and
  its SHA-256. The actual wire writes its trimmed form followed by a newline.
  `ack-reply.rpc_confirmed` means the acknowledgement RPC returned; it does
  not independently prove offer acceptance or model receipt. A context can
  expire before the acknowledgement is processed.

`tests/HookReceiptTests.lean` exercises the real binary and its manager/worker
processes. A lexical provider exercises the semantic protocol without loading
an embedding model or invoking an LLM. Separate cache fixtures check two hits,
three misses and corrupt records. Existing lifecycle tests cover saving,
replay, contention, crashes, lost/stale acknowledgements and cancellation.

The missing-output injection terminates the actual hook client while a hung
provider is outstanding. The client exits 137 with empty stdout, retains its
last entered stages and sends no acknowledgement. This establishes the cause
of that **injected** missing-output condition. It does not establish the cause
of the earlier user-observed `hook output missing` incident. Historical logs
searched in the original checkout did not contain that literal diagnostic.
The first injection attempt had a test cleanup failure caused by waiting on an
already reaped child; its logs are retained, and the corrected test passes.

Validation on 2026-10-19: the candidate binary, `hook_receipt_tests` and
`lifecycle_tests` built successfully; both process suites passed. The existing
`eggshell_tests` suite passed with an isolated data root and offline model
access. `lake env lean Eggshell/ContractAudit.lean` passed. The full regression
process tree's sampled maximum RSS was 2,429,920 KiB; its 3,500,000 KiB guard did
not fire. This is a test-resource observation, not a product capacity limit.
The first full-suite invocation was rejected by its isolation preflight; that
record is also retained. Raw logs, source hashes and commands are kept under
`.lake/phase0/validation-20261019/`; focused request receipts are under the
timestamped `.lake/phase0/receipt-tests-*` directories. No generative model
trial or controlled token comparison was run.

Phase 0 is **incomplete**. Remaining requirements:

- Trace each completed native suppression through all equality dependencies,
  distinguishing explicit Union closure from necessary congruence. Include
  inherited dependencies and All-child membership; classifying just the final
  fragment equality would undercount congruence.
- Cover cache/memo reuse, the terminal fast path, empty/disabled/manual paths,
  malformed input and termination before receipt creation. Receipt coverage
  must be reported, not inferred from successful runs only.
- Diagnose the original missing-output incident or reproduce its actual
  triggering conditions. Initial stdin reading and terminal journaling currently
  precede creation of the RPC deadline; instrumentation is not a latency fix.
- Measure instrumentation overhead and hook deadlines, then run the prescribed
  matched token/quality comparisons before adoption.

## Remaining program

| Phase | Required evidence |
| --- | --- |
| 1: usable cold starts | DB-identity sidecars for vectors and indexing tickets; restart/session-independent queue drain; idempotent `egg warm`; doctor coverage; bounded cold hooks with explicit pending and lexical delivery; full-window scoring curves by DB size; declared ranking agreement for any shortlist; DB/cache deletion; DB-only import reproduces warmed results. |
| 2: certification theorem | Actual completed suppression implies an Exact-preserving Union/congruence chain to original observations, with freshness stated as a premise or IO contract. Move the existing 61 `native_decide` checks into tests. State that `reusableOutcome` does not imply semantic correctness. Audit the production call chain to the theorem's target function. Write Theorem 1 in one paragraph. |
| 3: mechanism gate | Compute the congruence-dependent share among completed deliveries using Phase 0 records and disclose missing coverage. If effectively zero, choose between a Union-Find presentation and the additional sound rules of Phase 4. |
| 4: narrow tool semantics | Prove same-range Read/sed/head equivalence, search-result inclusion as an order, and fingerprint invalidation propagation. Carry soundness evidence on Union edges. Fix flags, ignore rules and other environment premises for the narrowly modeled tools. |
| 5: experiments | Freeze a protocol; pilot one repository before expanding to 4–5 repositories with runnable tests and 3–4 related tasks each. Compare Eggshell, fresh, pasted previous answer, same-chat continuation, lexical-only and similarity-as-identity; add the proved-rules arm if implemented. Apply edits, renames, homonyms and malicious observations. Use at least three repetitions per condition. Judge by executable tests or two blind human evaluators. Count erroneous reuse, test success, amortized seed-inclusive tokens, cold-hook latency and cost; retain failures and unknown usage. |
| 6: paper | Select a verification venue after Phase 2/4 or an empirical SE venue after Phase 5. Verify current venue dates before scheduling. Keep the earlier AAMAS/LLVM figures outside this paper's contribution. |

Order: Phase 0, then Phases 1 and 2, Phase 3, Phase 4, Phase 5 and the paper.
For a verification submission, prioritize Phases 0/2/4 while preserving the
remaining practical and experimental requirements. Passing the diagnostics in
this worktree does not complete any later phase or establish paper readiness.
