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

## Decision

Keep the change on the research branch. The [paired records](llvm.json) show **16.61% more known tokens** over 24 completed answers. Six of twelve pairs used fewer tokens. The candidate met the deadline but did not improve original delivery on these publications.

| Publication | Topic | Main tokens | Candidate tokens | Change | Main checks / 8 | Candidate checks / 8 | Originals per prompt in both arms |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Initial | 1 | 1,339,721 | 2,185,298 | +63.12% | 7.5 | 8 | 3/4 |
| Initial | 2 | 2,213,871 | 2,618,652 | +18.28% | 7 | 6 | 1/2 |
| Initial | 3 | 1,746,487 | 1,916,410 | +9.73% | 4 | 6.5 | 0/2 |
| Accumulated | 1 | 657,263 | 561,883 | −14.51% | 7.5 | 8 | 4/4 |
| Accumulated | 2 | 1,087,647 | 451,522 | −58.49% | 6 | 7 | 2/2 |
| Accumulated | 3 | 525,344 | 1,093,968 | +108.24% | 5 | 5.5 | 1/2 |

- The seed used 4,262,922 tokens. All 33 tool starts had a matching finish and stored original. The three setup answers used 2,770,149 tokens. Revisions 35 and 99 of the same DB were pinned. The seed used the LLVM runner's built-in question. This is a new comparison, independent of the earlier LLVM numbers.
- The 12 completed answers per arm cost 7,570,333 and 8,827,733 tokens including cached input. Input increased by 1,266,822 tokens while output decreased by 9,422. The longest observed hook was 10.152 s on main and 9.816 s on the candidate. Both arms covered 11/16 required range occurrences over six distinct cells, or 22/32 with repetitions.
- Initial packets differed. The first input counts differed by at most 347 tokens per pair. Initial answers made 83 versus 96 source commands. Accumulated prompt packets matched byte for byte. Five of the six accumulated pairs also matched on all visible hook content. Repeated model calls can lead to different investigations. The comparison cannot attribute the entire increase to additional evidence.
- In a separate diagnostic, appending all gaps between selected shared file rows could recover the missing item in initial topic 2. Even that expansion missed the remaining three initial items. Shared file rows have different provenance and coordinates from the contiguous observation fragments in this candidate. This diagnostic does not establish a solution within the packet limits.
- The [rubric](rubric.md) gives 1, 0.5 or 0 per check. Review used anonymous files and targeted inspection against the source. Aggregate progress and some usage had already been seen by the same reviewer. These descriptive checks carry a risk of bias. Scores were 37/48 and 41/48. No material contradiction was flagged. Partial or missing explanations still lost credit.

### Trial accounting

The first candidate preflight incorrectly reused the main plugin launcher. The answer harness interrupted initial topic 1 on the packet mismatch before any reported usage. Its final consumption is unknown. The candidate total is therefore a lower bound. The corrected launcher was checked against its own prefix and reproduced the actual candidate packet byte for byte. Preflight was repeated for all three topics. Every completed answer used the exact preflight body, including the retry.

The read-only harness can attempt a final keep without a write target. These post-answer errors were checked by replaying usage and comparing the unchanged DB head. One completed answer in accumulated topic 1 had a blocked PreToolUse at 424 ms. The runner marked this as a protocol failure. Receipt inspection independently matched the accepted offer, selected completed owner, selection digest, output hash, deadline and exact feedback. Its 507,990 tokens remain in the totals. The raw rejection remains visible in the paired records.
