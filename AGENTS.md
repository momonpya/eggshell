# Eggshell agent instructions

Use the [README](README.md) for shared commands and the
[evaluation protocol](README.md#reproduce-and-compare).

Keep graph authority, freshness checks, and extraction in Lean. Prefer simple,
measured designs. Keep experiments out of the default runtime and local run
artifacts out of Git.

Use the strongest verified main configuration as the baseline. Before adopting
a runtime change, use the README protocol on the three benchmark topics,
including first use and accumulated history. Adopt a candidate only when it
improves total token savings over the baseline, preserves answer quality and
required original delivery, and meets the hook deadline. Keep a failed
candidate outside production, release assets, and published results. A task
used to choose a change loses its holdout status.
