# Contributing

Eggshell keeps a deliberately small semantic core. Before proposing a new
operator or persistent data type, show why the behavior cannot be expressed by
the existing `Value`, `All`, `Outcome`, `Occurrence`, `Inquiry`, `Receipt`, and
scoped Union machinery.

## Development check

Install the toolchain pinned in `lean-toolchain`, then run:

```sh
lake build eggshell eggshell_tests
mkdir -p .lake/test-tmp
TMPDIR="$(pwd -P)/.lake/test-tmp" EGGSHELL_DATA_ROOT="$(pwd -P)/.lake/eggshell-tests-data" \
  .lake/build/bin/eggshell_tests
```

Tests must use an isolated absolute `EGGSHELL_DATA_ROOT`; they refuse the normal
user data directory. Keep public claims tied to completed, reproducible measurements.
Build `search_tests` and run `.lake/build/bin/search_tests` to exercise the shipped
local search provider. Its MiniLM numerical runtime and model must already be
cached; the test uses offline mode and makes no generative model requests.
Report input and output tokens including cached input and all attempts. See
the [evaluation protocol](docs/evaluation.md#how-to-evaluate-a-change) for the
matching and accounting rules.

## Source layout

- **Eggshell/Graph** defines work, equality, matching, and extraction.
- **Eggshell/DB** owns PageMap, storage, publication, warm, and replay.
- **Eggshell/Retrieval** holds lexical, vector, synapse, and original delivery code.
- **Eggshell/Codex** handles the CLI, hooks, turn state, and worker lifecycle.
- **tests/** contains unit, proof, and native integration checks. **benchmarks/**
  contains reproducible workloads and the optional evaluation executables.
- **tools/** contains release packaging and checks for tracked public contents.

## Pull requests

Keep changes focused, remove replaced code, update user documentation with the
same change, and explain the invariant being preserved. Do not commit models,
vector caches, `.egg` authorities, generated build output, credentials, or
private benchmark transcripts. Run the repository content check with
`lean --run tools/CheckRepository.lean`. Put generated local runs under
`.artifacts/` and publish reviewed aggregate results in [evaluation](docs/evaluation.md).

## Plugin packaging

`plugins/eggshell` contains the directory package's skill, hooks, and portable
launcher. The standalone installer embeds its manifest and hooks in
`Eggshell/Codex/Install.lean`; the existing test enforces that those definitions match.

Build `eggshell`, `eggshell_package`, and `setup_package_tests`, then run
`.lake/build/bin/setup_package_tests` when changing setup or packaging.
These native tests check configuration preservation, read-only inspection,
runtime checksums, ZIP readability, and deterministic packaging.

The manually dispatched **Plugin package** workflow builds and tests all four
platform runtimes, then runs the Lean `eggshell_package` executable. It publishes a small
`eggshell-codex-plugin.zip` and runtime archives whose names include their content
hashes on the release matching the plugin version. The same tested archives also
replace the standalone downloads and their SHA-256 files; `runtime.json` records
the source commit and archive checksums. The version and release tag stay unchanged.
The ZIP pins the exact runtime
URLs and SHA-256 values; hooks never download dependencies.

A package build is separate from OpenAI directory submission and approval.
Before publishing a listing, inspect the uploaded package, confirm the hooks
and helpers survive normalization, and test setup and a related two-chat handoff
in the target Codex environment.
