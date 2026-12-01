# Answer trials on a new LLVM project

Freeze this comparison before any follow-up is submitted. Create the seed in a new chat in an empty project using the candidate runtime. Use the pinned LLVM checkout, question templates and original source requirements from the LLVM delivery benchmark. Validate the actual model, effort, empty instructions, initial context, original tool observations, final answer and durable publication before using this history. Count the seed separately even if acquisition is interrupted.

| Component | Frozen value |
| --- | --- |
| Source | LLVM 6dfe1677ab8dffbc6ec13d53a1e0215d75147689 |
| Candidate | 98a05b47128c2f0c4351a00353c4a58cc4a8d461, executable SHA-256 5c5e4e60f524c7736bf17b0c518f8748f54775676e602c669cbbe8c53d452014 |
| Current development control | 9628da4c9b2ed889269c45013d90ec2217b7c4e4, executable SHA-256 fafae7b8820d9ced2e4598a5b25ed1297da98b4b8dd1dcc0cf7188071ba27efc |
| Answering environment | gpt-5.6-luna, xhigh, Codex 0.145.0, fixed read-only LLVM workspace, no project instructions, 120,000-character memory allowance |
| Answer harness | llvm_study SHA-256 29e7035a8ccd5451d2831f8bc84b311c7de4be46c09040d35cab1e0f373ad1dd; include cached input and all observed failed usage |
| Repetitions | Two separate trajectories starting at the same audited seed. Each trajectory asks topics 1, 2, 3 then 1, 2, 3. Each question gets a new chat. |

At each stage pin the input publication before looking at delivery. Recompute which of the original fixed ranges are present, including new originals saved since the seed. Give both memory arms independent writable copies of the same input and their own ordinarily prepared views. The candidate's completed turn supplies the common source history for the next stage; this estimates the delivery treatment conditional on that trajectory. Record otherwise eligible ranges that were absent from the DB separately. The fresh arm uses the same source, prompt, model, effort and harness with no enabled memory hooks. Run candidate, control, fresh for the first stage and rotate that order at successive stages; reverse each order for repetition two.

Before charging for downstream answers, probe the candidate on each of the three initial questions against disposable copies with the answering profile. Check the real stdout and original evidence against its native published receipt, required ranges and the 30-second deadline. Explicitly prepare the candidate's compiler-derived view for this publication. Capture the actual body in each answering session and reconcile its receipt. If the initial evidence gate misses 98% or an answering call gets a different body, retain the result, locate the stage of the discrepancy and report the comparison as incomplete. Count a timeout as a miss. A location hint alone does not satisfy an original range.

For completed comparisons report each topic, round and repetition, total input plus output, reduction from fresh and from the control, initial evidence, hook time, and blinded answer-quality review. Unknown usage stays unknown. A passed delivery probe on familiar questions does not qualify the product for adoption or establish team-scale performance.

## Independent seed and actual first hooks

The new seed used 2,905,712 input tokens (including 2,685,184 cached) and 21,800 output tokens, for 2,927,512 total. All 143 hook calls succeeded. The project saved the original work and captured output for all 70 commands. Three tool responses already contained host-generated excerpts. We checked both visible ends against the complete terminal output. Across the 19 predefined question–requirement pairs, 11 were present in the DB before delivery. An independent scan of complete terminal outputs found those same 11 literal contiguous source blocks. It also checked the fingerprint of the reference file against the pinned publication. [Seed and storage audit](seed.json)

The same candidate executable, LLVM source, three prompts and 120,000-character allowance were used for both publications. Each probe started a new chat. The candidate's compiler-derived index was prepared separately for each publication. On the new publication MiniLM was ready for all 2,371 windows. The cells show complete original ranges in the real first-hook body. The last column is the elapsed time for the new writable-project probe.

| Question | Earlier seed, read only | Earlier seed, writable | New seed, read only | New seed, writable | New hook |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 5/5 | 5/5 | 1/2 | 1/2 | 10.009 s |
| 2 | 7/7 | 7/7 | 3/5 | 3/5 | 8.778 s |
| 3 | 6/6 | 6/6 | 1/4 | 1/4 | 9.313 s |

Within each publication the two roles produced byte-identical bodies on every question. All 12 semantic searches finished within the hook deadline, and recording the intermediate window lists on the new seed also preserved each body. The earlier 18/18 result reproduced. On the independently acquired seed the actual result was 5/11. The prospective gate stopped both rounds before any follow-up answer was requested. Fresh-relative token savings and answer quality remain unmeasured. [Hook body hashes, coverage, stages and graph receipts](initial-delivery.json)

Of the six missing question–requirement pairs on the new seed, four were already fully covered by windows handed to the renderer. On question 2 these were the ToolChain cache key and HLSL branch. On question 3 these were the cache key and the compile cutoff. For the remaining two, the HLSL branch was only partially covered on questions 1 and 3. The graph walk finished on question 1. On questions 2 and 3 the bounded walk examined 385 and 407 facts respectively and admitted no offers from the partial results. Partial graph traversal alone cannot explain all six misses. As a capacity diagnostic, choosing the four whole observations with knowledge of the labels fit all eleven requirements in 36,800 framed characters. Choosing their exact source spans cost 3,230 characters in total.

## Existing selection rule on the new history

We replayed the previously frozen witnessed-region rule using the new renderer windows. It chooses the file with the most distinct observing Works, splits at gaps and changes of the observing Works, and orders the resulting regions by inherited window rank. It selected one file out of 37, observed by 26 Works, with 3,299 lines in 45 regions. At 60,000 characters the standalone packets contained 2/2, 5/5 and 2/4. At 120,000 they contained 2/2, 5/5 and 3/4. The compile cutoff still fell outside the last packet. The counts come from decoding the generated packets offline. The frozen reference ranges are used to assess the packets after selection. [Region packet hashes and standalone coverage](observed-regions.json)

This rule had also displaced relevant evidence on the earlier history. Selecting a single frequently observed file is especially limiting for investigations spanning several files or tools. Before changing graph weights, trace the four complete window hits through owner selection, source-range packing and the actual body. Those losses can be investigated without predicting any new work or calling the answer model. [Earlier independent replay, including per-topic losses](../observed-consumer-results/README.md)
