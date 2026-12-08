# Evaluation

## Evidence delivery on held-out source tasks

The [measured runtime](https://github.com/momonpya/eggshell/commit/dc4f41c2)
was checked on three source tasks outside the LLVM development suite. The
questions, paraphrases, and required ranges were fixed before the trial
(`b94f3166e96496ef6a03a29b19339f85d4913de0ae73e45b2552ebe2d76eeb70`).

| Source task | Original wording | Paraphrase |
| --- | ---: | ---: |
| [BitBake variable overrides](https://github.com/openembedded/bitbake/blob/d9773f7a91b09d5ebe04549d300d0937bc626aff/lib/bb/data_smart.py#L852-L913) | 3 / 3 in 2.248 s | 2 / 3 in 2.247 s |
| [pyelftools core-dump note routing](https://github.com/eliben/pyelftools/tree/22fc17c7635b761b1a36940b7ae3cd82ef9484b3/elftools/elf) | 3 / 3 in 1.917 s | 3 / 3 in 1.903 s |
| [Zephyr settings callbacks](https://github.com/zephyrproject-rtos/zephyr/tree/669baaaa05cfe131108185340226cc55f65bbe6a/subsys/settings/src) | 3 / 3 in 2.233 s | 3 / 3 in 2.253 s |

A scripted survey captured 21 native source reads in one DB. The auditor
verified nine original ranges in a pinned publication before opening any
delivery. Six independent chats used the same warmed publication. The audit
compared the actual hook stdout against the original ranges and their
provenance. All six semantic searches completed. The BitBake paraphrase omitted
the original branch that applies an override-specific append.

The questions use one original wording and one paraphrase per task. This
checks delivery across source domains under a controlled workload. The
answer-model comparison below measures total tokens and factual accuracy.

## Linux, Redis, and xv6 regression runs

The same binary captured 19 source reads into a separate DB. All nine required
ranges were verified in its warm publication before the six independent
first-prompt hooks. The questions and paraphrases were frozen in advance.

| Source task | Original wording | Paraphrase |
| --- | ---: | ---: |
| [Linux `seq_file` record skipping](https://github.com/torvalds/linux/blob/292ac9b693fa0ccb541abb54c60a8507507ce364/fs/seq_file.c#L224-L282) | 3 / 3 in 1.889 s | 3 / 3 in 1.846 s |
| [Redis RDB compression and fallback](https://github.com/redis/redis/blob/ff28c55fcc15a84016b2e5571713406d09b8fc01/src/rdb.c#L383-L488) | 3 / 3 in 1.887 s | 3 / 3 in 1.895 s |
| [xv6 pipe closure](https://github.com/mit-pdos/xv6-riscv/blob/fa2ddcb7ca87a77af579380a6eafd5aff163b44f/kernel/pipe.c#L58-L143) | 3 / 3 in 2.106 s | 3 / 3 in 2.102 s |

All six semantic searches completed and all 18 required ranges reached the
actual hook stdout.

## Two users sharing three project databases

One Mac ran two independent Eggshell data roots, representing two users.
Each registered two chats in each project. Six chats were active together,
one per user per project. Each chat used its normal read/write profile.
All writes ran through one configured local publication host with a scoped
grant for each project.

| Check | Observed result |
| --- | --- |
| New-chat original lines delivered | 12 / 12 across six hooks |
| New observations committed in their selected DB | 6 / 6, two per project |
| Peer original lines delivered after chat-manager restart and resume | 12 / 12 across six hooks |
| Cross-project reads / writes detected | 0 / 0 |
| Semantic searches completed | 12 / 12 |
| Slowest new-chat / resumed prompt hook | 0.696 s / 0.750 s |
| Peak sampled process RSS | 2.39 GiB |

Before attaching both users to the shared publication service, their separate
local publishers competed for project ownership and the trial could not verify
both writes to the first DB. The successful run used the shared service.
This is a short one-machine test with scripted hook events. It does not
measure network filesystems or sustained daily use.

The reproducible runner is [`project-cases-concurrent`](../benchmarks/Runner/LLVMFirstHook.lean).
Pass `2`, the installation prefix, the native executable SHA-256, and a new
output directory to the `llvm_first_hook` executable.

## Two-hour shared project trial

Two automated clients with separate data roots used their normal read/write
profiles and one loopback publication host with a grant for each project.
The pinned runtime completed a 7,200-second schedule after seeding and warmup.
Each of 80 rounds ran both clients concurrently in one project. The rounds
rotated through nine project databases and included new chats and resumed
chats. The clients executed real source reads and native diagnostics of a
public Linux ELF core. Each round verified its observations in the committed
DB. The evidence audit bound the actual hook stdout to the required original
ranges frozen from the seed before the trial.

| Project | Prompt hooks | Required original items delivered | Slowest prompt hook |
| --- | ---: | ---: | ---: |
| Linux ELF core-dump triage | 16 | 64/64 | 0.514 s |
| Xen vCPU affinity | 18 | 54/54 | 0.697 s |
| Android MessageQueue | 18 | 54/54 | 0.707 s |
| Yocto image tasks | 18 | 54/54 | 0.674 s |
| KVM dirty log | 18 | 54/54 | 0.721 s |
| Linux seq_file | 18 | 54/54 | 0.885 s |
| Redis RDB LZF | 18 | 54/54 | 0.829 s |
| xv6 pipe EOF | 18 | 54/54 | 0.668 s |
| LLVM Clang driver | 18 | 54/54 | 0.743 s |

| Check | Result |
| --- | ---: |
| New chat delivery | 160/160 across 52 hooks |
| Resumed chat delivery | 336/336 across 108 hooks |
| Prompt hooks at or above 30 s | 0/160 |
| Prompt hook p50 / p95 / p99 | 0.576 s / 0.743 s / 0.882 s |
| PreToolUse / PostToolUse p95 | 0.271 s / 0.289 s |
| Completed semantic searches | 160/160 |
| New observations committed | 160/160 |
| Detected cross-project deliveries / writes | 0 / 0 |
| Project caches warm at the end | 9/9, 1,833 live windows |
| Peak sampled RSS for experiment-owned processes | 3.74 GiB |

The publisher logged one `File exists` error during setup. The required seed
observations and subsequent writes were verified after that event. The
combined launcher returned an error from its initial answer setup. The native
workload recorded all 80 rounds and its processes exited. The separate answer
run is reported below. The RSS
monitor also included a short concurrent build of the release test fixture.
The workload uses pinned source subsets, scripted tool calls, and local
loopback sharing. Multi-host deployment, SMB, NFS and client behavior
under a network outage require separate trials.

## Answer-model comparison

This preliminary trial ran one fresh/Eggshell pair per wording. The
[repeated comparison](#matched-repetitions-and-tool-trace-audit) uses three
pairs per wording.

The measured executable was built from [`dc4f41c2`](https://github.com/momonpya/eggshell/commit/dc4f41c2ef85e4d12d9afd77b99828ea7ea7c33f).
Its SHA-256 was `80ac8f4d60fc3b8fc93f198716a25187cce3b31ff13b2e89820915aaf4812a00`.

Two independently worded questions in each of nine project snapshots ran
through Codex with GPT-5.6 Luna / xhigh. Each memory-enabled chat used the
current native hooks and a separate copy of its warmed seed DB. Each fresh
chat used the same question and source directory with memory hooks disabled.
The seed came from scripted native tool calls, so seeding incurred no model
tokens. The inputs include real ELF and LLDB diagnostics from the pinned
[Linux core fixture](https://github.com/eliben/pyelftools/blob/22fc17c7635b761b1a36940b7ae3cd82ef9484b3/test/testfiles_for_unittests/core_linux64.elf).

| Project | Wording | Fresh tokens | With Eggshell | Reduction | Delivered originals | Fresh checks | Eggshell checks |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Linux ELF core-dump triage | 1 | 103,654 | 16,159 | 84.4% | 4/4 | 3/3 | 3/3 |
| Linux ELF core-dump triage | 2 | 389,248 | 15,827 | 95.9% | 4/4 | 2/3 | 2/3 |
| Xen vCPU affinity | 1 | 327,307 | 178,117 | 45.6% | 3/3 | 2/3 | 3/3 |
| Xen vCPU affinity | 2 | 415,452 | 210,512 | 49.3% | 3/3 | 3/3 | 3/3 |
| Android MessageQueue | 1 | 173,011 | 15,396 | 91.1% | 3/3 | 3/3 | 2/3 |
| Android MessageQueue | 2 | 125,257 | 134,135 | -7.1% | 3/3 | 2/3 | 3/3 |
| Yocto image tasks | 1 | 179,528 | 141,457 | 21.2% | 3/3 | 3/3 | 3/3 |
| Yocto image tasks | 2 | 308,972 | 106,776 | 65.4% | 3/3 | 3/3 | 3/3 |
| KVM dirty log | 1 | 277,047 | 49,639 | 82.1% | 3/3 | 3/3 | 3/3 |
| KVM dirty log | 2 | 172,267 | 15,344 | 91.1% | 3/3 | 2/3 | 2/3 |
| Linux seq_file | 1 | 42,771 | 16,032 | 62.5% | 3/3 | 2/3 | 2/3 |
| Linux seq_file | 2 | 112,616 | 16,803 | 85.1% | 3/3 | 3/3 | 3/3 |
| Redis RDB LZF | 1 | 121,603 | 16,475 | 86.5% | 3/3 | 3/3 | 3/3 |
| Redis RDB LZF | 2 | 138,811 | 16,548 | 88.1% | 3/3 | 3/3 | 3/3 |
| xv6 pipe EOF | 1 | 76,805 | 14,445 | 81.2% | 3/3 | 2/3 | 2/3 |
| xv6 pipe EOF | 2 | 75,257 | 14,478 | 80.8% | 3/3 | 2/3 | 2/3 |
| LLVM Clang driver | 1 | 360,482 | 306,189 | 15.1% | 3/3 | 2/3 | 2/3 |
| LLVM Clang driver | 2 | 520,590 | 253,321 | 51.3% | 3/3 | 2/3 | 2/3 |
| **Total** | 18 | **3,920,678** | **1,537,653** | **60.8%** | **56/56** | **45/54** | **46/54** |

Token totals include cached input and model output. Reasoning tokens are
part of output. The table uses the terminal usage receipts for the matched
runs. The initial dump fresh chat inspected experiment artifacts, so both
dump pairs were repeated under a Codex filesystem profile that denied trial
data to diagnostic commands. A separately rejected attempt used a nested
sandbox, preventing the CLI shell from starting. The accepted dump retry
disabled delegation and web search. Discarded dump attempts cost at least
714,356 additional model tokens across both arms. No terminal usage receipt
was available for one stopped attempt.

The reviewer used three fixed source checks per question and masked the
arm labels. The checklist and review of incorrect claims capture different
things. The review found two fresh answers and three memory-enabled answers
with material errors. A Xen fresh answer made migration start conditional on
whether the current CPU remains allowed. An Android memory answer treated a
non-null target as requiring a synchronous message and missed the wake on
an asynchronous new head.

In the dump exercise, all four required recorded items reached both
memory-enabled chats. The LLDB stop label says `tkill`. The saved and
delivered `NT_PRSTATUS` bytes also contain `orig_rax = 234`, identifying
`tgkill` on x86-64. Both answers to the first wording repeated the label as
the syscall. For the second wording, the fresh answer decoded the register
and the memory answer repeated the label. This case shows why evidence
coverage and factual quality are measured independently.
[Pinned Linux x86-64 syscall table](https://github.com/torvalds/linux/blob/292ac9b693fa0ccb541abb54c60a8507507ce364/arch/x86/entry/syscalls/syscall_64.tbl)

The median reduction per question was 81.0%, computed from the unrounded
token totals. Ten memory-enabled chats used 14,445–16,803 tokens. The
other eight used 49,639–306,189 tokens and accounted for 89.8% of the
memory-enabled token total. All eight received every original on their
frozen checklists. The token and coverage totals leave the model's actions
after handoff unresolved. The short second dump response also shows
that a low token count can accompany a material error.

This sample uses fixed source subsets and one completed pair per wording.
The fresh dump wordings used 103,654 and 389,248 tokens. Repeating each
wording with the same inputs is needed to measure within-question variation
and to assess answer quality across repeated trials. The quality counts
describe this sample, with no predefined equivalence margin.

For a follow-up on Xen, Android, Yocto, LLVM and dump triage, repeat each
fixed wording at least three times per arm on the same warmed snapshot,
source, model and harness. Compare the original bytes in the first handoff
with each later tool result and the final answer. Count exact rereads of
already delivered evidence, new evidence present in the snapshot but
absent from the handoff, and evidence obtained outside the snapshot.
Use file identity, source range and content for matching. For opaque tool
outputs, use their recorded identity and result digest. Keep overlapping
reads, failed calls and calls with unverified evidence visible. Keep usage
updates alongside tool events and capture the final total for each turn.
Review answers with the memory condition masked. These measurements
distinguish gaps in delivery from repeated verification and genuinely
new investigation.

## Matched repetitions and tool-trace audit

Twelve fixed wordings across seven projects ran three times per arm.
The study concentrated on Xen, Android, Yocto, LLVM, KVM, and core-dump
triage, with Redis as an additional control. Each pair used independent
new chats, the same pinned source subset and the same question. The memory
arm read the same warmed, pinned seed for all repetitions of that project.
Scripted native tool calls populated the seeds before any answer generation.
What a seed contains affects how much investigation a later chat can avoid.
The model was GPT-5.6 Luna / xhigh, run through Codex App Server 0.145.0.
The measured macOS arm64 executable was built from
[`0f2ae760`](https://github.com/momonpya/eggshell/commit/0f2ae76006ec2d6b1a3e770ca342967f245e2e36).
The Plugin package workflow published the archive to the existing
`v0.1.0` release. [Build job](https://github.com/momonpya/eggshell/actions/runs/47849689005/job/146749120637) ·
[Release archive](https://github.com/momonpya/eggshell/releases/download/v0.1.0/eggshell-runtime-macos-aarch64-2590ce02ee237627.tar.gz)
The archive SHA-256 was
`2590ce02ee237627d9b1e0580fb7367327e50ca8186d06e49847e4dabac6200c`.
The enclosed `eggshell` executable SHA-256 was
`da783c0e512195dbf3530503d2951fc6eb0b369df53930061a87ea725b264203`.

| Project | Wording | Pairs | Fresh tokens | Eggshell tokens | Combined reduction |
| --- | ---: | ---: | ---: | ---: | ---: |
| Xen vCPU affinity | 1 | 3 | 1,140,293 | 483,930 | 57.6% |
| Xen vCPU affinity | 2 | 3 | 1,048,057 | 574,703 | 45.2% |
| Android MessageQueue | 1 | 3 | 340,905 | 42,626 | 87.5% |
| Android MessageQueue | 2 | 3 | 558,852 | 43,614 | 92.2% |
| Yocto image tasks | 1 | 3 | 669,189 | 209,299 | 68.7% |
| Yocto image tasks | 2 | 3 | 452,780 | 145,265 | 67.9% |
| KVM dirty log | 1 | 3 | 490,624 | 40,717 | 91.7% |
| Redis RDB LZF | 1 | 3 | 353,798 | 43,137 | 87.8% |
| LLVM Clang driver | 1 | 3 | 1,086,518 | 397,469 | 63.4% |
| LLVM Clang driver | 2 | 3 | 1,421,350 | 402,217 | 71.7% |
| Linux ELF core dump | 1 | 3 | 309,990 | 47,038 | 84.8% |
| Linux ELF core dump | 2 | 3 | 415,292 | 46,192 | 88.9% |
| **Total** | 12 | 36 | **8,287,648** | **2,476,207** | **70.1%** |

The median reduction across the 36 pairs was 85.9%. Eggshell reduced
tokens in 34 pairs. Xen wording 2 had one 13.4% increase and Yocto wording
2 had one 16.8% increase. Android wording 2 used 14,349–14,823 tokens
across its three memory-enabled runs. The same frozen question led to
116,218–305,904 tokens in its three fresh runs.

All 114 frozen originals were delivered within the prompt-hook deadline.
The longest of the 36 prompt hooks was 1.608 s. The 23 memory-enabled
answers with zero tool calls used 13,034–15,705 tokens each. The 13 answers
with tool calls used 92,818–278,445 each and accounted for 86.6% of these
memory-enabled tokens.

We checked attributed tool output lines against the pinned source bytes
and classified each line by whether it had already been delivered, was
in the seed and missed, or was outside the seed. Counting distinct
lines within each run and summing those counts gave 1,094 rereads, 7,644
lines outside the seed, and zero lines from the seed that delivery had
missed when the command ran. A further 1,584 nonblank output
rows were unattributed. Outside the seed includes both investigation
needed for the question and additional context the model chose to inspect.

| Example run | Already delivered lines reread | Lines outside the seed | Later tool calls |
| --- | ---: | ---: | ---: |
| LLVM wording 1, repetition 1 | 94 | 1,450 | 3 |
| Yocto wording 1, repetition 1 | 97 | 276 | 4 |
| Xen wording 2, repetition 1 | 55 | 385 | 11 |

In LLVM, the freeze included the caller but excluded the implementation of
`computeTargetTriple`. In Xen, the affinity setter and lock boundary were
delivered; the model looked up the separate migration and domctl helpers.
In Yocto, some calls returned delivered lines along with the unsaved
per-image manifest writer. These traces show why delivering every item on a
freeze checklist can still leave investigation work. They also locate the
repeated reads without inferring whether the model trusted its handoff.

### Answer quality by task group

The masked review recorded fixed checks passed and answers with material
errors. Each answer had three fixed checks.

| Task group | Fixed checks passed, fresh | Fixed checks passed, Eggshell | Material errors, fresh | Material errors, Eggshell |
| --- | ---: | ---: | ---: | ---: |
| Six source projects | 81/90 | 84/90 | 0/30 | 1/30 |
| ELF core-dump diagnostic | 11/18 | 9/18 | 4/6 | 6/6 |
| All answers | 92/108 | 93/108 | 4/36 | 7/36 |

The one material error on the source projects was an Android answer
that excluded an asynchronous new head from the wake condition. The
delivered `removeSyncBarrier` source contains the `target != null`
test. LLVM answers in both arms also missed the successful-parse guard
on appending generated definitions.

### Diagnostic stress case

Across the six dump answers per arm, no answer identified the actual
syscall as `tgkill`. Wording 1 asked why the thread stopped. Fresh
named `tkill` once and left the syscall unnamed twice. All three
Eggshell answers named `tkill`. Wording 2 asked which syscall appeared
in the stopped thread. All three answers in each arm treated `tkill`
as the actual syscall. The wording can also be read as asking what the
debugger displayed.

Eggshell delivered both the LLDB label and the original register bytes.
Linux uses the signal classification `SI_TKILL` for both `tkill` and
`tgkill`. The saved `orig_rax` value 234 maps to `tgkill` under the
x86-64 ABI. The delivery did not prevent the model from reading the label
as the actual syscall. With three runs per wording and arm, the effect
of delivery on how often the model volunteered a syscall name remains
uncertain. This fixture informed rendering trials and is a development
case for future changes.
[Linux signal implementation](https://github.com/torvalds/linux/blob/292ac9b693fa0ccb541abb54c60a8507507ce364/kernel/signal.c#L4239-L4282),
[x86-64 syscall table](https://github.com/torvalds/linux/blob/292ac9b693fa0ccb541abb54c60a8507507ce364/arch/x86/entry/syscalls/syscall_64.tbl#L246)

With Eggshell, seven of 23 answers with zero recorded commands had
material errors. The 13 answers with commands had none. The dump
fixture accounts for six of those seven errors. On the six source
projects, the counts were 1/17 with zero commands and 0/13 with
commands. The overall pattern is driven by the single dump fixture.

### Presentation trials and usage accounting

A source-first rendering moved the original source block ahead of the
Work graph and omitted the duplicate current request. It delivered all 36
frozen originals across the tested wordings. In three repetitions each,
the change reduced Yocto wording 1 from 209,299 to 40,987 tokens and Xen
wording 1 from 483,930 to 41,005. LLVM wording 1 rose from 397,469 to
492,078 and Android wording 2 rose from 43,614 to 133,569. The Android
candidate also increased material errors on that wording from one to
two. The results disqualified it as a default. A separate shortened
instruction pilot increased consumption in the first checks for all
three of LLVM, Yocto, and Xen, and was dropped.

Usage includes cached input and output, with reasoning counted within
output. Two qualification trials were rejected. A startup alias error
affected one Xen pair, and one LLVM fresh run listed experiment staging
paths. After the latter, the harness denied that directory while
allowing the pinned source tree. The two rejected trials used 1,198,462
fresh and 147,529 memory tokens. Including these in the corresponding
totals gives 9,486,110 fresh versus 2,623,736 memory, a 72.3% reduction.
The source-first experiment is accounted for separately.

## How to evaluate a change

- Pin the executable, source, question list, model, effort and harness. Compare
  the current and candidate implementation with the same saved DB snapshot.
  Use an independent fresh control with memory disabled.
- For a generalization claim, freeze a separate set of tasks and their eligible
  original evidence before inspecting delivery. Include workloads outside the
  development topics. Once a task guides a change, replace it in the holdout.
- For workload measurements, capture the seed from the tools an earlier
  model-driven chat actually used. Pin its publication before opening later
  chats. Audit material evidence absent from the seed separately from stored
  evidence that the handoff omits. Keep answer rubrics outside model input.
- Verify required ranges against native hook output before the deadline.
  Record original coverage and latency separately.
- Use the same predefined number of repetitions per arm. Count all input and
  output tokens, including cached input and failed attempts. Report seed cost
  separately. Review answers against source while keeping the arm labels hidden.
- In diagnostic tasks, distinguish a tool’s display label from what the
  underlying record establishes. State which claim the question asks for,
  and fix that distinction in the scoring rubric before running the trial.
- Keep actual prompts, saved DBs, answers, tool output and receipts local.
  Publish sanitized aggregates and pinned revisions.

The [two-chat walkthrough](cli-demo.md) replays source excerpts from the
core-dump note trial. The [public setup exercise](try-it.md) lets you try
new-chat delivery in Codex.
