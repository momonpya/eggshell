# Benchmarks

Use the [evaluation protocol](../docs/evaluation.md#how-to-evaluate-a-change) to
fix the source, stored DB snapshot, questions, model, and repetitions. Run
benchmarks in the ignored .artifacts directory. The files in
[itsdangerous](itsdangerous/) are a public source-based regression workload.

| Entry point | What it checks |
| --- | --- |
| llvm_study | Executed Codex seed and answer trials, plus replay of captured token usage. |
| llvm_seed_evidence | Original evidence in a saved LLVM DB. |
| llvm_first_hook | Evidence in the body delivered by native hooks. |
| source_holdout, native_output_holdout | Freeze eligible originals and audit observed file or tool output. |
| semantic_latency | Local search latency over an isolated benchmark DB. |
| project_read_trial | Native reads from one prepared project alongside other project DBs. |

Use **lake build TARGET** to build a runner. Run its executable without
arguments for the accepted commands. For answer trials, set
**EGGSHELL_STUDY_CLI** to the intended Codex CLI and **EGGSHELL_STUDY_MODEL** to the
exact model for both arms. The runner requests xhigh effort and rejects
substitution. Native audits and usage replay make no generative model calls.

Keep raw run artifacts local. Publish the completed comparison and known limits
in [evaluation](../docs/evaluation.md) after review.
