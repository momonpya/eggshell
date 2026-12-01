# Concurrent first prompts on one prepared project

Tested on LLVM publication 30 at source commit `6dfe1677ab8dffbc6ec13d53a1e0215d75147689`. Each separate chat finished SessionStart, then submitted its first prompt at a common barrier. The warm discovery inventory contained 2,188 windows and the focus inventory 2,185. Original and reworded prompts use the frozen topic and evidence lists. Each wave began with a fresh private reader directory and a primed MiniLM process. The source was opened read-only and its checked graph, numerical projection and compiler-derived receiver postings were available to every chat. All arms used a 120,000-character allowance. Each request still makes its own selection.

Two changes were isolated. The first executes the installed focus provider inside the search worker when every document has a durable original. The manager times this operation against the earlier of its existing deadline and the provider's 15-second window. The local and external paths use the same scorer and validate the full ranking and all returned window indices. Custom executables and transient documents keep their original transport and repair protocol. The second change lets a reader use the project's prepared views when their readiness checks succeed and it has no personal preparation to perform. It checks private journal and repair state. A writer or a reader with pending tickets still enters the ordinary preparation path. The source project grants no write access to a reader.

## Results

The ten-chat waves used topics 1, 2 and 3 four, three and three times respectively. This gives 59 evidence checks on 18 distinct original requirements. Each verified body had a matching native publication receipt. Every participating chat had its own state and read the same pinned project publication.

| Fresh chats and monitor | Parent | Worker-local focus | Worker-local focus and shared project preparation |
| --- | --- | --- | --- |
| 3, original wording, 3,870,000 KiB | 18/18 in 9.394 s | 18/18 in 9.717 s | 18/18 in 9.037 s |
| 10, original wording, 3,870,000 KiB | Stopped before any captured stdout | 9 captured bodies, 52/52 | 1 published receipt, no captured stdout before stop |
| 10, original wording, 4,200,000 KiB, two waves | Both produced 10 verified bodies, 59/59 each. Both stopped before normal harness completion | — | 59/59 in 17.096 s and 59/59 in 17.003 s, both closed normally |
| 10, frozen paraphrases, 4,200,000 KiB | — | — | 59/59 in 17.142 s, closed normally, peak 3,936,768 KiB |

In three independent new chats the same paraphrases yielded 5/5, 7/7 and 6/6 in 9.121, 8.452 and 9.053 s. Each byte sequence matched the previously published receiver candidate. The ten-chat paraphrase wave also included the previously missing tool invocation on all three copies of topic 3.

The 4,200,000 KiB monitor sampled the trial process tree and detached Eggshell processes every 100 ms and stopped for elevated macOS memory pressure. Sampled aggregate RSS includes shared pages charged to multiple processes. The parent's peaks were 4,487,264 and 4,294,896 KiB. The combined candidate's peaks were 3,889,600 and 3,849,712 KiB. Pressure remained normal. The earlier 3,870,000 KiB monitor sampled every 300 ms and the combined candidate also crossed that lower threshold. A stopped run can contain completed calls. The independent `audit-burst` path reread the saved stdout, its original receipt and the frozen evidence before counting each captured body.

At ten clients the parent launched separate focus providers and a background index worker. Neither appeared in the combined candidate's process samples. One fresh private reader containing pending repair debt or a private journal continued to request work in negative checks. Removing the separate provider preserved the three-topic body digests at matched concurrency. Changing from three chats to ten changed the bytes for each topic in both arms. All 18 unique frozen requirements survived. The native producer-use lookup reported complete at three and partial at ten in the inspected per-topic receipts.

For the two completed ten-chat original waves, 7.761–9.557 s elapsed per chat between opening the verified source-row index and recording the final synaptic delivery. Focus scoring itself took 0.506–1.526 s. These are wall-clock intervals at load. The longer interval includes evidence selection, materializing excerpts, rendering and instrumentation.

The checks used a single project, one short burst at a time and a warm resident encoder. They establish neither sustained throughput nor answer-model token savings. The complete answer-model trial on the same snapshot, both rounds and multiple repetitions is still required for adoption. [Per-chat timing, evidence and resource records](results.json)

## Reproduction

Build `eggshell`, `receiver_uses`, `llvm_first_hook` and `read_only_preparation_checks` in the candidate branch. Publish the [frozen receiver index](../witnessed-receiver-uses/compiler-index.json) into a disposable clone of the study DB, then warm and inspect the project with the tested binary. Run `llvm_first_hook burst-resident TRIAL LLVM MANIFEST PREFIX BINARY_SHA COUNT OUTPUT` for each fresh wave. Prepending `paraphrase PLAN PLAN_SHA` applies the [frozen rewordings](../direct-numerical-client/paraphrases.json). For stopped original waves, use `llvm_first_hook audit-burst TRIAL MANIFEST OUTPUT COUNT` to score only captured stdout with matching native receipts. The tests for the new boundary are `lake env lean --run tools/research/FocusSupervisorChecks.lean` and `read_only_preparation_checks PREPARED_DB` with an empty private data root.
