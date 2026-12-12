# Gaps within a saved observation

Compare main `5e9ce4a2` with the native candidate from `0a827448` on the research branch. The additional reconciliation test entry in `255df449` leaves the executable unchanged. No adoption or release follows from a packet score.

## Development replays

Use the [CPython](../python.json) and [zlib](../zlib.json) questions and their paraphrases on each project's original and accumulated publications. Qualify a new chat for every question with the product hook. Check the exact published stdout and receipt, extract the context, and rescore against the frozen publication with `source_holdout score-body`. [Packet hashes and measurements](packets.json) count a range once per question and publication. There are nine distinct requirements across the two projects. Repeated wordings and publications are correlated.

| Project | Publication | Main | Candidate | Longest candidate flush |
| --- | --- | ---: | ---: | ---: |
| CPython | Initial | 8/8 | 8/8 | 5.521 s |
| CPython | Accumulated | 6/8 | 8/8 | 3.429 s |
| zlib | Initial | 10/10 | 10/10 | 2.152 s |
| zlib | Accumulated | 10/10 | 10/10 | 3.933 s |

Every candidate request completed semantic retrieval within its deadline. Both accumulated misses concern the same CPython requirement. The saved handler observations were present, but their excerpts omitted the assignment that passes the replacement exception to the next handler. The candidate retains exact original fragments, joins adjacent captions and offers bounded interior text under the existing character and byte limits. A partial offer must end on a complete record and match the stored prefix. Only advisory output changes. The check does not measure general recall, answer correctness or token savings.

A separate change to paragraph expansion passed the flexible context suite but reduced accumulated CPython question 2 from 3/3 to 1/3 on the original wording. A narrower variant also scored 1/3. Neither is in this candidate. The unrelated paragraph assertion in `flexible-context-tests` fails on both the original main and the candidate. The interval, provenance and receipt checks run independently under `delivery-reconciliation-tests`.

## LLVM comparison

The old LLVM publication data files were unavailable. A new baseline seed uses the runner's fixed prompt and source at `6dfe1677ab8dffbc6ec13d53a1e0215d75147689`. Never pair across seeds. Freeze the accepted publication and the publication after the three ordinary follow-ups. Use the same snapshot, MiniLM runtime, CLI, question bytes and GPT-5.6 Luna xhigh settings for both arms in each cell. Use two pairs for each of three topics at each publication, reversing arm order for the second pair. Separate setup from measured answers. Include cached inputs and failed attempts, with reasoning counted only within output. Compare published originals, model-visible hook entries, deadlines and blind answer checks. Record each cell before judging the total.
