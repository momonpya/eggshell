# Contributing to Eggshell

Follow [CONTRIBUTING.md](CONTRIBUTING.md) for the build and test entry points.
Keep graph authority, freshness checks, and open-work extraction in Lean.
Document the trusted boundary for native code and the embedding runtime.
Keep experiments out of the default runtime and publish only reproducible
fixtures and reviewed aggregate results.

For runtime behavior changes, use a paired comparison with the current
implementation and a fresh control. Fix the source, saved snapshot, questions,
model, effort, harness, and repetitions before running the comparison. Check
first use and accumulated history separately for all three benchmark topics.
Count input and output, including cached input and failed attempts. Report seed
cost separately. A candidate must improve total token savings over the current
implementation, preserve answer quality and necessary original delivery, and
finish before the hook deadline. Keep raw inputs, outputs, and run receipts in
the local experiment directory.

Use those recurring topics for regression checks. To measure generalization,
freeze separate tasks, snapshots, and evidence criteria before inspecting
delivery. Include different projects and kinds of work. Once a task guides a
selection change, use it as a development task and replace it in the holdout.
