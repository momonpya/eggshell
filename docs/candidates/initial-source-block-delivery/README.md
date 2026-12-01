# LLVM first-prompt delivery and matched answer trials

The candidate reads record boundaries prepared for the pinned source publication. A checked citation from a nominated historical answer and a question option already visible in original code can each select a complete recorded block. The hook restricts origins to admitted project and Work owners. A part must fit the remaining character and byte budgets with source status, and passes through ordinary receipt reconciliation. The part has advisory authority.

On the seeded LLVM publication, two independent new clients per question received 5/5, 7/7 and 5/5 eligible original evidence ranges. All six numerical searches completed. Times ranged from 8.415 to 9.042 seconds. The two replicas returned identical bytes for each question. The seed lacked complete observations for two other topic 3 requirements. These first-prompt tests do not generate answers or advance the DB between questions. [First-hook measurements](first-hooks.json)

## Matched answer comparison

Across the first repetition's six completed candidate chats, the first hooks delivered 21 of 36 eligible excerpts (58.33%). The first pass delivered 5/5, 6/7 and 5/5. The second delivered 5/5, 0/7 and 0/7. All six hooks returned in 8.477–18.226 seconds. The four incomplete synapse traversals admitted zero offers. The two complete traversals admitted 321 and 335. This association alone does not identify which input changed the selection. [Six native packet and publication checks](r0-initial-deliveries.json)

### First repetition, first pass

Each row uses one new chat per arm and the same input publication. Previous answers accumulate between rows. Tokens include cached input.

| Topic | Candidate evidence in first hook | Fresh tokens | Development tokens | Candidate tokens | Candidate vs fresh | Candidate vs development |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| [1](r0-pass1-topic1-pair.json) | 5/5 | 1,717,494 | 746,505 | 462,758 | 73.06% lower | 38.01% lower |
| [2](r0-pass1-topic2-pair.json) | 6/7 | 3,876,688 | 197,272 | 310,671 | 91.99% lower | 57.48% higher |
| [3](r0-pass1-topic3-pair.json) | 5/5 | 4,591,634 | 1,480,790 | 1,554,976 | 66.13% lower | 5.01% higher |

The candidate delivered 16 of 17 eligible ranges across these three actual first hooks. Topic 2 omitted four implementation lines already stored in the DB. Separate blind checks documented the candidate's incorrect API visibility claim for topic 2 and its correct account of the language and ToolChain interaction for topic 3. [Topic 2 review](r0-pass1-topic2-review.md) · [Topic 3 review](r0-pass1-topic3-review.md)

### Second pass, first repetition

For topic 1 on revision 104, the fresh answer used 3,315,419 tokens (3,295,250 input including cached input, and 20,169 output). The candidate delivered all five eligible ranges on both attempts. The completed answer used 199,202 tokens. The interrupted attempt had already used 281,845 tokens when the resource guard stopped a diagnostic build and the measured job together. Across both attempts the candidate used at least 481,047 tokens, so 85.49% is an upper bound on savings against fresh. The interruption prevented recovery of exact total savings. [Candidate receipt](r0-pass2-topic1-candidate.json) · [Interrupted attempt](r0-pass2-topic1-interrupted.json)

The development control used 223,966 tokens and delivered 3/5 ranges. Including the interrupted attempt, the candidate used at least 114.79% more tokens than development. In the blinded review, fresh traced an option-ordering problem that both memory arms left open. [Matched usage](r0-pass2-topic1-pair.json) · [Answer review](r0-pass2-topic1-review.md)

The next input at revision 115 contains all ten original tool results and the completed answer. For one command the native completion event had a null body. The immutable PostToolUse receipt, journal and stored Work agreed on the 404 captured bytes, and the native command action matched the saved arguments. The independent terminal body is unavailable. Removing that owner and all its original ranges left all three frozen evidence sets identical. Changing one byte in a copy of the receipt made the stage audit fail even with the original DB intact. Seed acquisition still requires the terminal evidence. [Stage audit and negative control](r0-pass2-topic2-input.json)

On revision 115, both memory arms delivered zero of seven complete eligible ranges on topic 2. The candidate hook took 17.780 seconds and the development hook took 14.314 seconds. Candidate used 52,753 total tokens against 3,062,855 fresh, a 98.28% reduction. Development used 363,095 tokens on the completed retry. Its interrupted first attempt ended before a usage notification so its all-attempt total is unknown. The candidate answered without tools and proposed a test already present in the checkout. Fresh traced the public API, config and a Tooling caller and proposed a distinct test. [Matched usage](r0-pass2-topic2-pair.json) · [Blind review](r0-pass2-topic2-review.md)

On revision 116, both memory arms again delivered 0/7 complete excerpts on topic 3. The candidate used 2,108,632 tokens, 9.39% more than development's 1,927,589. Fresh reached the study token limit with 5,067,057 tokens already observed. It returned no final answer or terminal usage, so the all-attempt fresh total and the reduction against a completed fresh answer are unknown. The blind review found both completed answers supported on the principal path. [Matched receipts](r0-pass2-topic3-pair.json) · [Answer review](r0-pass2-topic3-review.md)

### Study protocol

The early first-hook probes used a read-only profile and an empty reader cache. For the first four stages in each arm, the actual answering chat received the same bytes as its probe. In second-pass topic 2 the development control diverged. Its read-only probe delivered 4/7 requirements. In the answering profile the shared synapse index was available, 312 offers were admitted, and the actual first body delivered 0/7. The frozen harness interrupted on the mismatch before receiving a usage notification. The final consumption of that attempt is unknown. The profile also changes which canonical source index is visible, so the difference cannot be attributed to the 312 offers alone.

The `answer-preflight` mode gives the probe a snapshot of the arm's DB, including the DB-owned indexes and its user-private project cache, and applies the same read/write profile on that copy. Two probes reproduced the interrupted chat's exact 94,364 bytes. Copying only the private cache left the read-only result unchanged in two probes. No answering runtime, question, snapshot or model setting was changed. [Receipt comparison for all nine observed arm/stage pairs](r0-reader-comparison.json)

Before answer generation, fix two repetitions of the sequence 1, 2, 3, 1, 2, 3. Each stage opens a new chat. Candidate code is `8030cdcf`, the development control is `d7e8cd91`, and the fresh arm has hooks disabled. Use the source, question bytes, model and reasoning effort from the common LLVM seed. Seed generation cost 3,584,131 inclusive tokens.

For each repetition start from seed revision 69. Pin each stage's input before either memory arm answers. Run both memory arms on separate copies of that input. Advance the shared trajectory from the candidate's completed publication. This measures treatment effects on the same historical input at a stage. Later stages are conditional on candidate-generated history. Fresh receives only the same question and source. Run one process family at a time. Rotate the three arms in the order candidate/fresh/control, fresh/control/candidate, control/candidate/fresh across stages, offset by one stage in the second repetition.

Capture the actual first hook, compare its digest to that runtime's preflight, and retain the App Server exchange, all hook packets, answer, hook timings and terminal usage for each trial. Report input plus output, including cached input and failed attempts. Report missing terminal usage explicitly. Compare all six cells and both repetitions individually and assess answers blind to arm. Adoption requires matched token improvement, preserved quality and hooks within deadline.

### Answer review

Review the three final answers under shuffled labels for each cell. Give the reviewer the original question and pinned LLVM source. Withhold the arm mapping, usage and delivery receipts until the judgments are saved. Check concrete claims against that checkout. Record each of the following as supported, partial or contradicted, with the fact that determined the judgment.

| Question | What the answer needs to establish |
| --- | --- |
| 1 | Identify a target/language edge case and explain its effect on the selected tool chain or forwarded arguments. Give a reproducible fixture or Driver test and distinguish observed output, source expectations and any limitations of the available compiler. Justify the fix or no-change decision. |
| 2 | Trace the option through the driver and tool chain to an affected caller, configuration, public interface or documentation. Ground compatibility and rollout implications in the observed behavior and identify a minimal test that distinguishes the cases. |
| 3 | Trace the interaction of target, input language and syntax-only mode through argument handling, final phase, tool chain and job construction. Check the Driver test expectation, qualify the provenance of any reproduction and justify the change decision. |

Record factual errors separately, including unsupported claims that a checkout-built compiler or test was run. Review the relative severity of omissions as well as correctness. A concise answer can satisfy a question without mentioning every frozen retrieval span. The evidence-delivery measurement still checks each eligible span independently.
