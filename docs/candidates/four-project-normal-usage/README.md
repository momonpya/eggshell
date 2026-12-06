# Live read/write use on four project databases

Two isolated local Codex clients use the ordinary Eggshell work profile. Each client reads and writes the selected project's DB through the same hooks. There is one live DB per project. The source tree is pinned for each comparison. Linux here is a seven-file Kconfig snapshot.

The trial starts each DB empty and uses a real model seed. Before reading a delivery, the audit freezes which previously defined evidence ranges exist in the stored originals. The audit uses a fixed copy of the DB head. The answering session uses the normal writable DB. An evidence item counts when original source bytes are present in the current hook reply and the reply's digest matches the actual model session. The target for this trial is at least 90% within 30 seconds.

Each fresh control uses the same question, source, harness, and gpt-5.6-luna at xhigh. Fresh has no history DB, hooks, or token cap. Input and output come from the matched terminal usage receipts. Input includes cached input, and output already includes reasoning tokens. Seed usage is separate.

## First question per project, interim results

| Project | Seed tokens | Originals delivered | First memory hook | Fresh total | Memory total | Fresh-relative reduction |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Linux Kconfig | 293,475 | 4/4 | 3.212 s | 128,558 | 49,433 | 61.5% |
| xv6 AArch64 | 284,929 | 4/4 | 5.457 s | 180,975 | 49,869 | 72.4% |
| LLVM | 4,191,195 | Pending | Pending | Pending | Pending | Pending |
| Redis | Pending | Pending | Pending | Pending | Pending | Pending |

Linux advanced from revision 19 to 20 and xv6 advanced from revision 31 to 32 after the normal memory turns. The xv6 seed's two stopped tool calls were verified as native reuse of stored observations. Its reviewed receipt matches the host's whitespace-trimmed message to the native receipt for each stop. The Linux answers were manually checked against the pinned Kconfig sources for the SCSI dependency, separate USB storage and SCSI disk roles, lack of automatic BLK_DEV_SD selection, and UAS dependencies.

These are first-question observations on one machine. A shared-project trial with both clients, second-pass interactions, additional matched repetitions, and full-day use remain to be verified. The results do not establish a production change's token or quality benefit over the current implementation. [Fixed sources, questions, and evidence ranges](plan.json) · [Usage and delivery receipts](results.json)
