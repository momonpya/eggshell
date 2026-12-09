<p align="center">
  <a href="assets/brand/eggshell-primary-horizontal-white.svg#gh-dark-mode-only">
    <img src="assets/brand/eggshell-primary-horizontal-white.svg" alt="Eggshell" width="420">
  </a>
  <a href="assets/brand/eggshell-primary-horizontal.svg#gh-light-mode-only">
    <img src="assets/brand/eggshell-primary-horizontal.svg" alt="Eggshell" width="420">
  </a>
</p>

<p align="center"><strong>Start a new chat. Keep the evidence.</strong></p>

<p align="center">
  <a href="https://github.com/momonpya/eggshell/actions/workflows/ci.yml"><img src="https://github.com/momonpya/eggshell/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="lean-toolchain"><img src="https://img.shields.io/badge/Lean-4.33-111111" alt="Lean 4.33"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-111111" alt="Apache-2.0 license"></a>
</p>

<p align="center">
  <a href="#install">Install</a> ·
  <a href="#try-it-in-two-chats">Try it in two chats</a> ·
  <a href="#commands">Commands</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#evaluation">Evaluation</a> ·
  <a href="#development">Development</a>
</p>

Eggshell records tool results, source excerpts, and answers in a local project
database. When you start a new chat, it can deliver relevant originals with
their source locations. Memory management runs locally without generative LLM
calls. Across 36 matched Codex pairs, Eggshell used **70.1% fewer total tokens**
than fresh chats. [Study conditions and answer quality](#answer-model-comparison)

<p align="center">
  <a href="assets/demo/two-chats.mp4"><img src="assets/demo/two-chats.gif" alt="Two new chats compare source investigation with and without Eggshell. The animation also shows shared project memory." width="860"></a>
</p>

## Install

Use Codex with local command hooks and the `codex` CLI on macOS or Linux
(ARM64 or x86-64).
The runtime needs Python 3.12–3.14 and macOS 14+ on Apple Silicon or glibc
2.28+ on Linux. Intel Macs need macOS 13+ and Python 3.12–3.13.

1. [Install the Codex plugin](https://chatgpt.com/plugins/plugins_6aa482a5d9048191a727260b5f898078).
   In your project, ask **“Set up Eggshell for this project.”**
2. Enable Eggshell in `/hooks` and start a new chat in the project.
3. Look for **“Eggshell session hook connected”** and run `!egg doctor`.

<details>
<summary>Install from a terminal</summary>

```sh
curl --proto '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/momonpya/eggshell/main/install.sh | sh
export PATH="${EGGSHELL_PREFIX:-$HOME/.local}/bin:$PATH"
cd your-project
egg init
```

Set `EGGSHELL_PREFIX` before installing to use a custom path. Rerun the
installer to update, then start a new Codex chat.

</details>

### Try it in two chats

In your project, ask Codex to investigate a question that requires reading
source or running tools. After it answers, run `!egg keep`. Open a **new
chat in the same project**, ask a related question, then run `!egg graph`
to see the earlier evidence that reached the new chat.

<details>
<summary>A sample you can try without a private project</summary>

```sh
git clone --depth 1 https://github.com/momonpya/eggshell.git
cd eggshell/examples/two-chats
egg init
python3 -m unittest -v
```

Open Codex in the [sample directory](examples/two-chats).

- **First chat:** “Explain how `retry_plan.py` combines defaults,
  `settings.json`, environment variables, and command-line flags. Run the
  tests and show where another environment override would go.” Run `!egg keep`
  after the answer.
- **New chat:** “Add a `RETRY_MAX_ATTEMPTS` override above `settings.json` and
  below `--attempts` in precedence. Add a test.” Run `!egg graph` to see
  whether the new chat received the earlier source or test results.

</details>

## Commands

Use `!egg` controls inside Codex and `egg` setup commands in a terminal.

| Command | Action |
| --- | --- |
| `!egg` | Show the current profile and staged turn. |
| `!egg doctor` / `!egg inspect` | Check setup or show the resolved storage paths. |
| `!egg graph` / `!egg why` | Show the delivered context or explain its selection. |
| `!egg diff` / `!egg keep` / `!egg drop` | Preview, save, or clear the staged turn. Published work and queued writes are retained on drop. |
| `!egg use PROFILE` / `!egg next PROFILE` | Set the profile for this chat or the next turn. |
| `!egg off` / `!egg on` | Disable or re-enable memory in this chat. |
| `egg init` / `egg warm [PATH]` | Initialize a project or prepare indexes for later chats. If `egg doctor` reports damaged vectors, `egg warm --verify [PATH]` checks all source windows and repairs invalid entries. |
| `egg uninstall codex` | Remove the plugin and launcher. Saved DBs and recovery data are retained. |

`egg init` creates `.eggshell.toml`. The default `work` profile reads and
writes `.eggs/work.egg`. `private` reads without saving, and `off` disables
both. For an existing DB, configure its path, run `egg warm`, and check
`egg doctor` before opening a new chat. If there is no startup notice,
check `/hooks`. If the handoff is empty, check the profile and run `!egg why`.

<details>
<summary>Multiple databases and optional controls</summary>

A profile reads several DBs and writes to at most one. The write target is
also readable. Project configuration is limited to paths under that project.
For shared paths across projects, use the user-owned global configuration
at `${EGGSHELL_PREFIX:-$HOME/.local}/config/eggshell/config.toml`.

```toml
default = "research"

[eggs]
common = "~/Research/common.egg"
project = "~/Research/project.egg"

[profiles.research]
read = ["common", "project"]
write = "project"
```

Set `semantic_matcher = false` at the top of a configuration for lexical
search only. Use `!egg find TEXT` to search recorded work or
`!egg next graph none` to skip delivery for one turn while keeping the
profile's save settings.

</details>

## How it works

Hooks journal tool results as work happens. The writer publishes immutable
originals and their graph relationships to an indexed `.egg` database.
Each reader works from a committed snapshot.

MiniLM vector search and lexical search find candidate work. Synapses link
it to supporting observations through citations and tool-use relationships.
The handoff delivers selected original passages with source locations.
E-classes track equivalence between recorded work. Completed work can be
reused when its exact dependencies match and its sources are still valid.
Similarity alone cannot authorize reuse.

Lean implements storage, the work graph, selection, and the native hooks.
Python runs FastEmbed inference and NumPy scoring. The [Lean contract audit](Eggshell/Proofs/ContractAudit.lean)
checks properties of the implementation such as provenance and packet bounds.
Delivery rates and answer quality are measured separately.

### Privacy

The database, indexes, and search stay local. Eggshell has no hosted memory
service or telemetry. **Relevant originals sent to the agent become model
input** under the provider's settings and terms. Installation downloads the
release, dependencies, and MiniLM assets.

Saved work can contain earlier prompts, source, commands, and tool results.
MCP arguments and results follow the active write profile, including shared
DBs. Automatic credential filtering before capture is unavailable. For a
sensitive turn, use `!egg next off`. A read-only profile can still deliver
existing memory.

`!egg inspect` shows the database paths. Temporary state, recovery data, and
local caches use `EGGSHELL_DATA_ROOT`, which defaults to
`${EGGSHELL_PREFIX:-$HOME/.local}/share/eggshell/plugin`. To erase history,
remove the relevant DB and retained state after checking those paths.
[Report a vulnerability privately](SECURITY.md).

<a name="evidence"></a>

## Evaluation

### Answer-model comparison

**70.1% fewer total tokens** across 36 matched pairs, with a median reduction
of **85.9%**. Token use fell in **34 of 36** pairs. The memory arm received
all **114/114 required originals** on the frozen checklists. The slowest
prompt hook took **1.608 s**.

The comparison used **GPT-5.6 Luna / xhigh** in Codex App Server 0.145.0.
Twelve question wordings ran three times per arm in independent chats on
the same source. The memory arm read warmed snapshots captured by scripted
tool calls. Fresh chats ran with memory disabled. The tested macOS ARM64
runtime came from [`0f2ae760`](https://github.com/momonpya/eggshell/commit/0f2ae76006ec2d6b1a3e770ca342967f245e2e36).
[Build job](https://github.com/momonpya/eggshell/actions/runs/47849689005/job/146749120637) ·
[Release archive](https://github.com/momonpya/eggshell/releases/download/v0.1.0/eggshell-runtime-macos-aarch64-2590ce02ee237627.tar.gz)

| Workload | Fresh tokens | With Eggshell | Reduction |
| --- | ---: | ---: | ---: |
| Xen vCPU affinity | 2,188,350 | 1,058,633 | 51.6% |
| Android MessageQueue | 899,757 | 86,240 | 90.4% |
| Yocto image tasks | 1,121,969 | 354,564 | 68.4% |
| KVM dirty log | 490,624 | 40,717 | 91.7% |
| Redis RDB LZF | 353,798 | 43,137 | 87.8% |
| LLVM Clang driver | 2,507,868 | 799,686 | 68.1% |
| Linux ELF core dump | 725,282 | 93,230 | 87.1% |
| **Total** | **8,287,648** | **2,476,207** | **70.1%** |

The blinded review found six source projects at 84/90 fixed checks with
Eggshell versus 81/90 fresh, with one material error versus none. On the
core-dump diagnostic, the scores were 9/18 versus 11/18, with six material
errors versus four. Neither arm identified the actual syscall correctly.
Both the debugger label and the register bytes needed to resolve it reached
the memory arm.

<details>
<summary>Token accounting and binary identity</summary>

Token totals include cached input and model output. Reasoning tokens are
part of output. Including two rejected qualification trials gives
9,486,110 fresh versus 2,623,736 Eggshell tokens. Scripted seed collection
used no model tokens. The executable SHA-256 was
`da783c0e512195dbf3530503d2951fc6eb0b369df53930061a87ea725b264203`.

</details>

### Delivery and shared memory

Six source tasks tested original and paraphrased questions against warmed
DBs: BitBake, pyelftools, Zephyr, Linux, Redis, and xv6. The
[`dc4f41c2` runtime](https://github.com/momonpya/eggshell/commit/dc4f41c2)
delivered **35/36** required ranges within **2.253 s** per hook. The BitBake
paraphrase missed one branch.

Two read/write clients shared a publication service on one Mac for **two
hours**. Across Xen, KVM, Android, Yocto, Linux, Redis, xv6, LLVM, and ELF
core-dump triage, the automated workload delivered **496/496** required
originals and committed **160/160** observations. The slowest prompt hook
took **0.885 s**. The audit detected zero cross-project deliveries or writes.
This trial used one host and loopback. Network filesystems and multi-host
operation were outside its scope.

### Reproduce and compare

The [work-reuse experiment](benchmarks/work-reuse/protocol.md) exercises a
repeated operation and a changed input through real hooks without an answer
model. It also provides frozen source tasks and controls for measuring the
separate effects of graph recommendations and certified reuse.

Build a runner from [benchmarks](benchmarks) with `lake build TARGET`.
Use `source_holdout` for original delivery, `llvm_first_hook` with
`project-cases-concurrent 2 PREFIX EXECUTABLE_SHA256 NEW_OUTPUT_DIR` for
the short shared-DB check, or `llvm_study` for matched answer trials. For
answer trials, set `EGGSHELL_STUDY_CLI` and `EGGSHELL_STUDY_MODEL`. Exact
replay of the published answer runs requires their original snapshots,
questions, and receipts.

For a fresh comparison, pin the runtime, source, snapshot, questions,
model, effort, and harness. Use equal predefined repetitions with memory
enabled and disabled. For runtime changes, also compare the candidate
against the current runtime. Check first use and accumulated history
separately. Freeze required originals and quality checks before running,
and keep holdout tasks separate from development. Verify delivery and
latency from actual hooks, review answers blind, and count all input and
output including cached input and failed attempts. Report seed costs
separately.

## Development

Use the [pinned Lean toolchain](lean-toolchain).

```sh
lake build eggshell eggshell_tests
mkdir -p .lake/test-tmp
TMPDIR="$(pwd -P)/.lake/test-tmp" EGGSHELL_DATA_ROOT="$(pwd -P)/.lake/eggshell-tests-data" \
  .lake/build/bin/eggshell_tests
lean --run tools/CheckRepository.lean
```

Run `.lake/build/bin/eggshell install codex` to install your source build.
Use `EGGSHELL_PREFIX` for a separate installation. [CI](.github/workflows/ci.yml)
lists the integration and numerical checks.

The code is organized into [Graph](Eggshell/Graph), [DB](Eggshell/DB),
[Retrieval](Eggshell/Retrieval), and [Codex](Eggshell/Codex).
Logos are under [assets/brand](assets/brand). To replace the demo, update
`assets/demo/two-chats.mp4` and export the matching looping
`assets/demo/two-chats.gif` for inline playback.

### Other agent adapters

The experimental adapters for Claude Code, Gemini CLI, Cursor, and OpenCode
have automated integration tests. The published token comparison covers Codex.

```sh
lake build eggshell
.lake/build/bin/eggshell install runtime
(cd adapters/native && lake build eggshell_bridge)
adapters/native/.lake/build/bin/eggshell_bridge install claude --project /absolute/path/to/project
```

Use `gemini`, `cursor`, or `opencode` in place of `claude` for the other
clients. Enable the project integration in the host, then use the two-chat
exercise. Rerun its install command with `--uninstall` to remove it.

Licensed under [Apache-2.0](LICENSE). [Code of Conduct](CODE_OF_CONDUCT.md)
