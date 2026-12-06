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

The other client also read and wrote the Redis DB. The RDB LZF question received 4/4 originals in 7.300 seconds, and the write advanced the same DB from revision 76 to 77. The matched fresh used 167,971 tokens and the memory answer used 50,577, a 69.9% reduction.

For the Linux NVMe question, the actual reply delivered 6/6 originals in 2.485 seconds. The memory answer made zero source tool calls and the fresh answer made three. The 121,937-byte memory reply accompanied a 5,139-token input increase. Output fell by 153 tokens, and total usage rose from 42,971 to 47,957, an 11.6% increase. Both answers cited the same TCP TLS and RDMA dependency declarations for the facts checked. This pair demonstrates that delivery and tool-call avoidance can coexist with higher model input cost. It supplies no evidence for adopting a larger memory reply.

## Source evidence checks on the third questions

The xv6 packet scored 3/4 under the strict provenance audit. The apparent miss was `kernel/param.h:9–10`. Both lines matched actual saved numbered `rg` output in the packet, and their raw offsets were verified against the immutable original. The probe rejected the two rows after mutating one byte of the visible text. The original search named directories and supplied no file fingerprint of its own. A different archived read recorded the exact fingerprint. Keep 3/4 until the delivered observation carries the required file attribution.

The Redis packet scored 0/3 under the same audit. For `src/rdb.c:449–463` and `522–537`, the canonical packet printed every nonblank line and omitted the empty lines 455 and 524. The 11 substantive lines at `539–549` were absent from the actual body even though the selector offered `525–551`. The memory response made no source tool calls and consumed 50,428 tokens, versus 568,578 fresh. That saving accompanies an evidence failure.

A model-free Redis replay verified the storage and provenance for that offered range. The actual packet contained lines 525–537 from the same original read. The omitted tail 538–551 was present in the fixed DB and could be rendered with its recorded origins. Appending that verified tail to an offline copy grew it from 108,448 to 109,504 bytes and moved the strict audit from 0/3 to 1/3 by restoring the loader. The two blank-line gaps remained. This isolates a feasible repair to the delivery of the offered unit. Live ranking, deadlines, answer quality and token usage still require the matched replay.

The subsequent live hook replay held the database head, question, model files and budget fixed. Completing overlapping ranges within the ordinary selector kept strict coverage at 0/3. The baseline reproduced the original 108,448-byte body hash in 6.92 seconds. The candidate returned 108,879 bytes in 7.00 seconds and still omitted the loader. It added earlier `src/rdb.c` context and displaced one `src/module.c` range. The offline append established that the original survived storage. The live replay falsifies the proposed generic completion as a repair for this omission. No answering model was invoked and the candidate was not adopted. [Replay receipts](redis-overlap-completion-replay.json)

An offline rendering diagnostic removed the detailed `WORK GRAPH v…` sections from eight already captured replies while retaining shared source data, the selected and related graphs, and source locations. The same original-byte audit returned the same counts in all eight. For Linux NVMe, the diagnostic reduced the body from 121,937 to 36,495 bytes and retained 6/6 verified originals. This identifies substantial advisory context to inspect in the Linux packet. The reduced body was neither shipped nor used for a token or answer-quality comparison.

These are observations on one machine. Sustained concurrent writes, second-pass interactions, additional matched repetitions, and full-day use remain to be verified. Production adoption still requires a matched comparison against the current implementation, including answer quality. [Fixed sources, questions, and evidence ranges](plan.json) · [Usage and delivery receipts](results.json)

## Durable answer verification

The Lean publication audit pins the initial and resulting heads. For each completed answering receipt it verifies the exact session, turn, answer hash, live Outcome and its original occurrence. LLVM, Linux, Redis and xv6 each contain all three answers in the intended DB. The audit rejected a changed answer hash, a receipt from a different project, duplicate inputs, an unchanged head and a turn already present at the initial head. [Publication audit](../../../tools/research/TurnPublicationChecks.lean)

## Complete first pass

The 12 answering turns delivered 39/43 stored evidence items in their actual first hooks. The maximum was 8.135 seconds. Each client both read and wrote each shared project DB during the pass. These 12 paired measurements give the fresh-relative usage per question, with one repetition per cell.

| Project | Originals delivered | Topic 1 | Topic 2 | Topic 3 |
| --- | ---: | ---: | ---: | ---: |
| LLVM | 7/7 | 48.6% | 51.7% | 35.1% |
| Linux Kconfig | 14/14 | 61.5% | 21.7% | −11.6% |
| Redis | 7/10 | 89.2% | 69.9% | 91.1% |
| xv6 AArch64 | 11/12 | 72.4% | 28.6% | 80.5% |

The third LLVM question delivered 2/2 originals in 8.135 seconds. It used 1,201,233 tokens with memory, versus 1,849,775 fresh. Redis topic 3's savings accompany the source delivery failure described above.

## Second pass with two simultaneous Linux chats

Two ordinary writable chats started on Linux revision 22, with isolated client data roots and the same project DB. Their model turns overlapped for 23.890 seconds. Each first hook delivered 4/4 required original ranges, in 2.629 and 2.551 seconds. Each received the body from its pinned input. The two answers cost 48,027 and 43,952 inclusive tokens.

Only one answer was present when the clients first exited. Each private data root had started its own local publisher, and the database lease rejected the second publisher. The Stop hook returned successfully while retaining the uncommitted answer in its journal. In recovery, both clients attached to one authenticated project publisher. Restarting the affected chat's save manager replayed its journal, advanced revision 23 to 24, and left both original answers present exactly once. Recovery made no model calls. The original run exposed a publication configuration failure. Validate both clients writing concurrently through the shared endpoint before treating it as a pass. [Overlap, actual delivery, and recovery receipts](linux-round-2-parallel.json)

The third question ran after recovery on revision 24. It delivered all six required originals in 2.607 seconds and saved the answer at revision 25. The audit verified all three second-pass answers and all 14 source items. Each fresh control used the same prompt, source and model configuration without a history DB. [Usage and delivery for all three second-pass questions](linux-round-2-parallel.json)

| Topic | Fresh total | Memory total | Fresh-relative reduction |
| --- | ---: | ---: | ---: |
| 1 | 219,962 | 48,027 | 78.2% |
| 2 | 72,846 | 43,952 | 39.7% |
| 3 | 67,913 | 47,481 | 30.1% |

## Simultaneous xv6 cold open

Both normal clients were attached to the same project publisher. At first prompt, each received a 356-byte incomplete-search notice in about 1.1 seconds. Both native receipts say the chat manager did not become ready. The failure occurred before search or publication. The harness interrupted both turns before accepting an answer. There were zero usage notifications and the terminal usage was unknown. This attempt has no usable token comparison.

The trial runtime still used a fixed 80-iteration readiness wait for its chat manager. The startup experiment at `e6e9e2e5` had already demonstrated waiting within the request's absolute deadline. The combined candidate reuses that deadline and cancellation check with the current authenticated readiness handshake. Ready managers can be reused while a starter still owns the guard. Only the starter can launch a manager. [Interrupted hook receipts](xv6-round-2-cold-start.json) · [Lean candidate](startup-deadline.patch)

A replay of both first prompts used the same xv6 publication and imposed a 1,300 ms delay on each cold manager launch. The baseline reproduced the original incomplete notice twice, delivering 0/8 stored originals in 1.090 and 1.080 seconds. The candidate delivered 8/8 in 6.940 and 6.630 seconds, with bodies matching the successful preflight. The subsequent actual Codex retry, without the added launch delay, delivered the same 8/8 originals in 5.335 and 5.153 seconds. These checks validate delivery through cold startup. Matched token and quality evidence is still required for adoption. [Controlled replay receipts](xv6-startup-deadline-replay.json)

With both clients attached to the shared publisher from the start, the actual Codex turns overlapped for 58.382 seconds. Both used the same ordinary work profile with read and write access to xv6. Both original answers were already present exactly once when the turns closed, at revision 36 from revision 34. There was no journal recovery step. Their successful runs used 50,518 and 53,496 tokens. The first attempt's terminal usage remains unknown. [Durable answer and overlap receipts](xv6-round-2-parallel.json)

The third question brought the second pass to 11/12 delivered originals and three verified answers in revision 37. Its 4.753-second packet listed `kernel/param.h:1–13` as an available location. The frozen requirement was lines 9–10, which neither appeared as attributed source nor as literal lines in the packet. The selector had offered the complete source interval. Delivery of the missing item still requires an actual excerpt.

| Topic | Originals delivered | Fresh total | Memory total | Fresh-relative reduction |
| --- | ---: | ---: | ---: | ---: |
| 1 | 4/4 | 151,692 | 50,518 | 66.7% |
| 2 | 4/4 | 122,235 | 53,496 | 56.2% |
| 3 | 3/4 | 185,064 | 55,891 | 69.8% |

These paired totals describe the successful turns. The two interrupted cold starts had unknown terminal usage, so an inclusive aggregate across attempts is unavailable. [Second-pass receipts](xv6-round-2-parallel.json)

## Source review of the second-pass Linux and xv6 answers

For the six successful question pairs, one reviewer fixed four factual criteria per question from the pinned source, graded the two answers under shuffled labels, then opened the arm mapping. Both arms scored 21/24, with identical criterion results for every question. Both omitted the explicit declaration type in two Linux questions and the wait while another commit is in progress in xv6 topic 3. This is one source-reading comparison per question. [Rubric, grades and answer hashes](round-2-answer-audit.json)

The xv6 memory answer cited the correct 3,072-byte chunk size even though its received packet only had the location of the capacity constants and the session made zero tool calls. The fresh answer read the actual constants and also computed the 30-block log capacity. The equality of scores does not fill the memory packet's original-evidence gap.

For a model-free capacity check, the two missing lines were added to an offline copy of the actual packet with their original file fingerprint and recorded read identity. The 117,212-character body grew to 117,802 characters under the 120,000-character limit. Strict original coverage went from 3/4 to 4/4. Changing one row or its read owner returned 3/4. This isolates the capacity of the rendered packet; it does not establish which live selection step should choose the original excerpt. [Reconstruction and negative controls](round-2-answer-audit.json)
