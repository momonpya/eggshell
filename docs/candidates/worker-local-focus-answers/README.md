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
