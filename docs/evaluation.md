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
checks delivery across source domains under a controlled workload. A production
trial would also need independent seeds, sustained use, and measured answer
quality and token consumption.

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

## How to evaluate a change

- Pin the executable, source, question list, model, effort and harness. Compare
  the current and candidate implementation with the same saved DB snapshot.
  Use an independent fresh control with memory disabled.
- For a generalization claim, freeze a separate set of tasks and their eligible
  original evidence before inspecting delivery. Include workloads outside the
  development topics. Once a task guides a change, replace it in the holdout.
- Verify required ranges against native hook output before the deadline.
  Record original coverage and latency separately.
- Use the same predefined number of repetitions per arm. Count all input and
  output tokens, including cached input and failed attempts. Report seed cost
  separately. Review answers against source while keeping the arm labels hidden.
- Keep actual prompts, saved DBs, answers, tool output and receipts local.
  Publish sanitized aggregates and pinned revisions.

The [two-chat walkthrough](cli-demo.md) replays source excerpts from the
core-dump note trial. The [public setup exercise](try-it.md) lets you try
new-chat delivery in Codex.
