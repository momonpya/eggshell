# Live read/write use on four project databases

Two isolated local Codex clients use the ordinary Eggshell work profile. Each client reads and writes the selected project's DB through the same hooks. There is one live DB per project. The source tree is pinned for each comparison. Linux here is a seven-file Kconfig snapshot.

The trial starts each DB empty and uses a real model seed. Before reading a delivery, the audit freezes which previously defined evidence ranges exist in the stored originals. The audit uses a fixed copy of the DB head. The answering session uses the normal writable DB. An evidence item counts when original source bytes are present in the current hook reply and the reply's digest matches the actual model session. The target for this trial is at least 90% within 30 seconds.

Each fresh control uses the same question, source, harness, and gpt-5.6-luna at xhigh. Fresh has no history DB, hooks, or token cap. Input and output come from the matched terminal usage receipts. Input includes cached input, and output already includes reasoning tokens. Seed usage is separate.

## First question per project, observed results

| Project | Seed tokens | Originals delivered | First memory hook | Fresh total | Memory total | Fresh-relative reduction |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Linux Kconfig | 293,475 | 4/4 | 3.212 s | 128,558 | 49,433 | 61.5% |
| xv6 AArch64 | 284,929 | 4/4 | 5.457 s | 180,975 | 49,869 | 72.4% |
| LLVM | 4,191,195 | 3/3 | 6.330 s | 1,888,065 | 969,621 | 48.6% |
| Redis | 4,559,036 | 3/3 | 7.366 s | 504,201 | 54,573 | 89.2% |

Linux advanced from revision 19 to 20 and xv6 advanced from revision 31 to 32 after the normal memory turns. The xv6 seed's two stopped tool calls were verified as native reuse of stored observations. Its reviewed receipt matches the host's whitespace-trimmed message to the native receipt for each stop. The Linux answers were manually checked against the pinned Kconfig sources for the SCSI dependency, separate USB storage and SCSI disk roles, lack of automatic BLK_DEV_SD selection, and UAS dependencies.

LLVM advanced from revision 39 to 62. The seed did not contain the required range for `-dumpmachine` in Driver.cpp. The memory answer read that range from the live source and cited it. The other three required ranges were in the seed and were all present in the actual first hook. Vector search completed in all four observed initial deliveries.

Redis uncovered two preparation failures before the answering model ran. Its trial runtime lacked the wide-posting repair already on main in 895b60c8. Bringing in that repair let the preparation complete, and doctor still found one pending observation. That observation named a binary RDB fixture alongside text files. The binary had the recorded bytes and fingerprint. The candidate treats it as verified without contributing any line coordinates. Using the same seed head, the operation index had zero pending owners, all 2,232 windows were warm, and the hook delivered all three required originals before the model answered. The normal write advanced Redis from revision 75 to 76. The exit guard observed a numerical daemon for 26 ms after the driver exited, and no owned process survived. [Lean repair candidate](mixed-text-binary-observation.patch)

## Same DB across two normal clients

A second new Linux chat ran from the other client with the same read/write profile. All four required originals were present in its 2.457-second first hook. The normal answer advanced the same project DB from revision 20 to 21. The matched fresh used 54,884 tokens and the memory answer used 42,960, a 21.7% reduction. Both first-wave clients have now read and written that project DB through the ordinary hooks.

These are observations on one machine. Sustained concurrent writes, second-pass interactions, additional matched repetitions, and full-day use remain to be verified. Production adoption still requires a matched comparison against the current implementation, including answer quality. [Fixed sources, questions, and evidence ranges](plan.json) · [Usage and delivery receipts](results.json)
