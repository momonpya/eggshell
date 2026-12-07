# Evaluation

## Evidence delivery on held-out source tasks

The [measured runtime](https://github.com/momonpya/eggshell/commit/dc4f41c2)
was checked on three source tasks outside the LLVM development suite. The
questions, paraphrases, and required ranges were fixed before the trial
(`b94f3166e96496ef6a03a29b19339f85d4913de0ae73e45b2552ebe2d76eeb70`).

| Source task | Original wording | Paraphrase | Slowest initial hook |
| --- | ---: | ---: | ---: |
| [BitBake variable overrides](https://github.com/openembedded/bitbake/blob/d9773f7a91b09d5ebe04549d300d0937bc626aff/lib/bb/data_smart.py#L852-L913) | 3 / 3 | 2 / 3 | 2.248 s |
| [pyelftools core-dump note routing](https://github.com/eliben/pyelftools/tree/22fc17c7635b761b1a36940b7ae3cd82ef9484b3/elftools/elf) | 3 / 3 | 3 / 3 | 1.917 s |
| [Zephyr settings callbacks](https://github.com/zephyrproject-rtos/zephyr/tree/669baaaa05cfe131108185340226cc55f65bbe6a/subsys/settings/src) | 3 / 3 | 3 / 3 | 2.253 s |

A scripted survey captured 21 native source reads in one DB. The auditor
verified nine original ranges in a pinned publication before opening any
delivery. Six independent chats used the same warmed publication. The audit
compared the actual hook stdout against the original ranges and their
provenance. All six semantic searches completed. The BitBake paraphrase omitted
the original branch that applies an override-specific append.

The questions use one original wording and one paraphrase per task. This
checks delivery across source domains under a controlled workload. A production
trial would also need independent seeds, concurrent use, and measured answer
quality and token consumption.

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
