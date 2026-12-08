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

[Watch the 31-second MP4](assets/demo/two-chats.mp4). The animation includes
recorded excerpts from the pyelftools note-routing trial. The token and
shared-memory measurements come from the [evaluation](#evaluation).

## Install

Use a Codex client with local command hooks and the `codex` CLI on macOS or
Linux (ARM64 or x86-64). On Apple Silicon, use macOS 14+ and Python 3.12–3.14.
Intel Macs require macOS 13+ and Python 3.12–3.13. On Linux, use glibc 2.28+
and Python 3.12–3.14. The published plugin and installer use the release
runtime. See [Development](#development) to build from source.

1. [Install the Codex plugin](https://chatgpt.com/plugins/plugins_6aa482a5d9048191a727260b5f898078).
   In your project, ask Codex **“Set up Eggshell for this project.”** Setup
   installs the checked runtime and search model and preserves existing settings.
2. Review and enable Eggshell in `/hooks`, then start a new chat in the project.
3. Look for **“Eggshell session hook connected”** and run `!egg doctor`.
   Use the two-chat exercise below to check that memory reaches the new chat.

Ordinary ChatGPT Chat lacks the local hooks needed for automatic memory.
[Experimental source-built adapters](#other-agent-adapters) support four
other local coding agents.

<details>
<summary>Terminal installation and updates</summary>

```sh
curl --proto '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/momonpya/eggshell/main/install.sh | sh
export PATH="${EGGSHELL_PREFIX:-$HOME/.local}/bin:$PATH"
cd your-project
egg init
```

The installer checks the archive's SHA-256. Set `EGGSHELL_PREFIX` to an
absolute path before installation to use a custom prefix, and add its `bin`
directory to your shell configuration. If you set `CODEX_HOME`, use that
setting for installation and when running Codex. If you switch from the
terminal installer to the packaged plugin, remove the old `eggshell@eggshell`
registration before enabling the packaged hooks.

To update a terminal installation, rerun the installer and open a new chat.
For a read-only check of packaged setup, run
`sh <plugin-root>/scripts/setup.sh --check --project <absolute-project-path>`.

</details>

### Try it in two chats

The [sample](examples/two-chats) uses the Python standard library and runs
offline. The Codex chats use normal model tokens.

```sh
git clone --depth 1 https://github.com/momonpya/eggshell.git
cd eggshell/examples/two-chats
egg init
python3 -m unittest -v
```

Use an existing checkout if you have one. Skip `egg init` if plugin setup has
already initialized the sample directory. The initial test run should pass
five tests.

1. Open Codex in the sample directory and send this prompt.

   > Investigate how retry_plan.py loads settings and computes a retry plan.
   > Explain the precedence of defaults, settings.json, environment variables,
   > and command-line flags. Run the existing tests and identify where another
   > environment override would belong. Do not change files.

   After it finishes, run `!egg keep` and `!egg inspect`. Check that the saved
   path is the sample's `.eggs/work.egg`. From the terminal in that directory,
   `test -s .eggs/work.egg/head` checks that a database head was published.

2. Open a separate Codex chat in the same directory and send this prompt.

   > Add a RETRY_MAX_ATTEMPTS environment override to retry_plan.py. It should
   > override settings.json, while --attempts must still take precedence. Add
   > focused regression coverage, run the tests, and summarize what changed
   > and anything still unverified.

   Run `!egg graph` to check what actually reached the new chat. Look for
   relevant configuration code or the earlier test result. Use `!egg why` for
   the selection details.

[Share first-run feedback](https://github.com/momonpya/eggshell/issues/new?template=first-run.yml).
Keep private prompts, credentials, local paths, and raw DB contents out of
public issues.

## Commands

In a Codex chat, `!` runs a control command without a model turn. Use `egg`
without the `!` in a terminal for setup, warming, and uninstalling.

| Command | Effect |
| --- | --- |
| `!egg` | Show the profile, readable DBs, write target, and staged turn. |
| `!egg doctor` / `!egg inspect` | Check setup without editing settings, or show resolved paths and state. |
| `!egg graph` / `!egg why` | Show the delivered handoff or explain its selection. |
| `!egg diff` | Preview the staged turn. |
| `!egg keep [DB_NAME]` | Save the staged turn now, optionally to a configured DB. |
| `!egg drop` | Clear the active turn. Published observations and queued writes are retained. |
| `!egg use PROFILE` / `!egg next PROFILE` | Set the chat's profile or override it for one turn. |
| `!egg off` / `!egg on` | Disable or re-enable memory for the chat. |
| `egg init` | Initialize a project while preserving existing settings. |
| `egg warm [PATH]` | Prepare indexes for the current profile or a specified DB. |
| `egg uninstall codex` | Remove the owned plugin registration and launcher. See [retained data](#privacy). |

<details>
<summary>Search, graph inspection, and manual equivalence</summary>

| Command | Effect |
| --- | --- |
| `!egg find TEXT` | Search the selected work files. |
| `!egg graph VALUE...` / `!egg class VALUE` | Inspect graph roots or an e-class by displayed value ID. |
| `!egg next graph none` | Skip context delivery for the next turn. Saving follows the profile. |
| `!egg next graph VALUE` / `!egg next graph auto` | Select a value for the next handoff or restore automatic selection. |
| `!egg union LEFT RIGHT` / `!egg split UNION` | Record equivalence in the writable DB or remove an exact Union it owns. |

</details>

### Configuration

`egg init` creates `.eggshell.toml` and ignores `.eggs` in Git. The default
`work` profile reads and writes `.eggs/work.egg`, created on the first save.
`private` reads existing memory without saving new work. `off` disables both.
For an existing DB, configure its path, run `egg warm`, and open a new chat
once `egg doctor` reports it warm.

A profile can read several DBs and write to at most one. The write DB is
included in the read set. Project files can name only their own non-symlinked
paths. Define files from different project roots in the user-owned global
configuration at `${EGGSHELL_PREFIX:-$HOME/.local}/config/eggshell/config.toml`.

```toml
default = "research"

[eggs]
common = "~/.local/share/eggshell/common.egg"
papers = "~/Research/papers.egg"

[profiles.research]
read = ["common", "papers"]
write = "papers"

[profiles.private]
read = ["common", "papers"]

[profiles.off]
read = []
```

Settings resolve from global configuration, the nearest project configuration,
then chat and one-turn overrides. Set `semantic_matcher = false` at the top of
a configuration to disable semantic search. Custom matcher executables
require user-owned global configuration.

For local read/write clients sharing a DB, start `egg publication-host SETTINGS`
and use `egg publication-attach DATABASE GRANT` from each client's data root.
Give each project a scoped grant and select its DB as the write target. The
[shared trial runner](benchmarks/Runner/LLVMFirstHook.lean) configures this setup.

### Troubleshooting

| Symptom | Check |
| --- | --- |
| Startup notice is missing | Review `/hooks` and restart the chat. An untrusted hook cannot display a notice. |
| `egg` is missing | Check the installation prefix and PATH. |
| No saved work | Check the write target, profile, and filesystem permissions. Try `!egg keep` after the turn. |
| Saved work, empty handoff | Check that the question relates to saved work, the profile reads its DB, and its indexes are warm. Use `!egg why`. |
| Semantic search is unavailable | Check `egg doctor` and the Python and MiniLM setup. Lexical matching can still supply context. |
| A turn was interrupted | Resume the chat. Captured tool outcomes can be saved while unfinished operations remain open. |

### Other agent adapters

<details>
<summary>Claude Code, Gemini CLI, Cursor, and OpenCode</summary>

These experimental adapters have automated engine integration tests. Live
sessions and token savings have only been measured with Codex.

| Agent | Project integration | Where context can arrive |
| --- | --- | --- |
| Claude Code | `.claude/settings.json` | Prompt or tool hooks |
| Gemini CLI | `.gemini/settings.json` | Prompt or post-tool hooks |
| Cursor | `.cursor/hooks.json` | Post-tool hooks |
| OpenCode | `.opencode/plugins/eggshell.js` | A separate message part or a tool result |

From the source checkout, build the runtime and the adapter companion.

```sh
lake build eggshell
.lake/build/bin/eggshell install runtime
export PATH="${EGGSHELL_PREFIX:-$HOME/.local}/bin:$PATH"
(cd adapters/native && lake build eggshell_bridge)
adapters/native/.lake/build/bin/eggshell_bridge install claude --project /absolute/path/to/project
```

Choose `claude`, `gemini`, `cursor`, or `opencode`. Initialize the project with
`egg init` if it has no Eggshell configuration. Review the hooks or plugin
and restart the agent. To verify delivery, run the two-chat example and
inspect from that project with the agent's native session ID.

```sh
"${EGGSHELL_PREFIX:-$HOME/.local}/share/eggshell-adapters/eggshell-bridge" \
  control claude --session NATIVE_SESSION_ID graph
```

Replace `graph` with `doctor`, `why`, `inspect`, `off`, or `on` as needed.
Rerun the adapter's `install` command with `--uninstall` to remove its owned
entries. Unrelated settings, runtime files, and saved work remain available.

Cursor cannot inject context at its prompt hook. Gemini correlates events
without native call IDs, so ambiguous results may be retained privately
without attaching them to a turn.
[Adapter ownership and delivery contracts](adapters/native/Adapter/Contracts.lean)

</details>

## How it works

1. **Record and publish.** Hooks journal tool results before search and queue
   them for an independent writer. The final answer is queued when the turn
   stops. The writer acknowledges saves after commit. Each `.egg` DB stores
   immutable original bodies, graph relations, and indexes in an append-only
   page file. Readers use a fixed committed snapshot.
2. **Search and follow dependencies.** MiniLM vectors and lexical postings
   nominate work. Synapses connect tool use, citations, and supporting
   observations. Indexed owner and window locators let search rank candidates
   before loading original bodies. Selection fits evidence and provenance
   into a bounded handoff.
3. **Check reuse.** The graph uses `All`, `Outcome`, `Occurrence`, `Inquiry`,
   and `Receipt` relations. Scoped Union and congruence track e-classes over
   semantic references while exact references preserve identity. Matching
   recorded dependencies establishes whether prior work can count as completed.
   A similar result can be delivered as context. Similarity alone grants
   neither equivalence nor permission to skip a tool operation.
4. **Deliver and acknowledge.** The handoff includes selected original ranges,
   source locations, and relevant graph relationships. Historical outcomes are
   evidence. An acknowledged range need not be resent in the same visible
   context. A new chat or compaction can make it eligible to be sent again.

Local observations carry workspace-relative paths and content fingerprints.
Changed or missing inputs can invalidate reuse while preserving the original.
Freshness checks of local files cannot certify a remote MCP result. Memos
check dependencies such as point lookups, missing keys, ranges, and immutable
body references before reusing a graph or ranking computation.

The engine, selection, setup, and native adapters are in Lean.
[`runtime/`](runtime) uses FastEmbed and NumPy for numerical inference and
scoring. OpenCode uses JavaScript host callbacks, and the release bootstrap
uses shell. The source installer verifies hash-locked wheels and pinned
MiniLM assets. Embeddings can be rebuilt from stored observations.

[Production contract checks](Eggshell/Proofs/ContractAudit.lean) cover
properties such as original coordinates, packet bounds, provenance, and memo
replay. Numerical results, host event coverage, power-loss durability, and
factual answer quality remain outside these proofs.

### Privacy

Eggshell has no hosted service, telemetry, or account system. Its publication
service listens on loopback. Installation downloads the release, dependencies,
and model assets. **Delivered history becomes model input** under the agent
provider's settings and terms. Normal task and handoff tokens apply.

Hooks can record prompts, supported tool arguments and results, the final answer,
session and turn identifiers, and the working directory. They receive only the
events the host exposes, which exclude hidden reasoning. MCP inputs and outputs
follow the active write profile, including for a shared DB. Per-server
controls and credential filtering before journal writes are unavailable.
Use `!egg next off` for a sensitive next turn or `!egg off` for the chat.
A read-only profile still permits delivery of existing memory.

| Data | Location |
| --- | --- |
| Original observations and answers | DBs shown by `!egg inspect`, usually `.eggs/work.egg` |
| Search and evidence indexes | DB-derived data or a local read cache for a read-only DB |
| Staged turns, recovery state, adapter correlation, and local caches | `EGGSHELL_DATA_ROOT`, defaulting to `${EGGSHELL_PREFIX:-$HOME/.local}/share/eggshell/plugin` |
| MiniLM runtime and model | `${EGGSHELL_PREFIX:-$HOME/.local}/share/eggshell/minilm` |

The data root controls local state and cache paths. The profile selects the
DBs. Eggshell creates private state and DB files with owner-only permissions.
Uninstalling retains DBs and recovery data. To erase history, inspect the
exact DB paths and data root before removing the data you intend to erase.
Report security issues through [private vulnerability reporting](SECURITY.md).

<a name="evidence"></a>

## Evaluation

### Answer-model comparison

The repeated trial used **GPT-5.6 Luna / xhigh** through Codex App Server
0.145.0. Twelve fixed wordings across seven projects ran three times per arm.
Each pair used independent chats with the same source, question, and model
settings. The memory arm used the same warmed seed for each project. Scripted
native calls populated the seeds without model tokens. Fresh chats had memory
hooks disabled.

Eggshell used **2,476,207 tokens** versus **8,287,648 fresh** across 36 matched
pairs. The median reduction was **85.9%**, and 34 of 36 pairs used fewer tokens.
All **114/114** frozen originals were delivered. The slowest first-prompt
hook was **1.608 s**.

The tested macOS ARM64 executable came from
[`0f2ae760`](https://github.com/momonpya/eggshell/commit/0f2ae76006ec2d6b1a3e770ca342967f245e2e36).
[Build job](https://github.com/momonpya/eggshell/actions/runs/47849689005/job/146749120637) ·
[Release archive](https://github.com/momonpya/eggshell/releases/download/v0.1.0/eggshell-runtime-macos-aarch64-2590ce02ee237627.tar.gz).
The archive SHA-256 was
`2590ce02ee237627d9b1e0580fb7367327e50ca8186d06e49847e4dabac6200c`. The
executable SHA-256 was
`da783c0e512195dbf3530503d2951fc6eb0b369df53930061a87ea725b264203`.

| Task group | Fixed checks passed, fresh | Fixed checks passed, Eggshell | Material errors, fresh | Material errors, Eggshell |
| --- | ---: | ---: | ---: | ---: |
| Six source projects | 81/90 | 84/90 | 0/30 | 1/30 |
| ELF core-dump diagnostic | 11/18 | 9/18 | 4/6 | 6/6 |
| All answers | 92/108 | 93/108 | 4/36 | 7/36 |

The blinded review used three fixed checks per answer. The core-dump case had
zero correct identifications of the underlying syscall in either arm. The
handoff delivered the debugger label and the register bytes needed to establish
the actual syscall. Coverage and answer quality are measured independently.

<details>
<summary>Token totals by question, failed attempts, and tool traces</summary>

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

One Xen wording 2 pair used 13.4% more with memory, and one Yocto wording 2
pair used 16.8% more. The 13 Eggshell runs with tool calls accounted for
86.6% of all memory-arm tokens. The attributed source-line audit found 1,094
rereads, 7,644 lines outside the seed, and zero lines present in the seed
that the handoff had missed when the tool ran. A further 1,584 nonblank
rows had no source attribution. Coverage of the frozen checklist can still
leave additional investigation to the agent.

In the [core fixture](https://github.com/eliben/pyelftools/blob/22fc17c7635b761b1a36940b7ae3cd82ef9484b3/test/testfiles_for_unittests/core_linux64.elf),
the displayed `SI_TKILL` classification covers `tkill` and `tgkill`.
The saved `orig_rax = 234` identifies `tgkill` on x86-64. All six memory
answers and four fresh answers named `tkill`. Two fresh answers left the
syscall unnamed. Three runs per wording per arm leave the effect of
delivery on the model's interpretation uncertain. This is a development case.
[Linux signal source](https://github.com/torvalds/linux/blob/292ac9b693fa0ccb541abb54c60a8507507ce364/kernel/signal.c#L4239-L4282) ·
[x86-64 syscall table](https://github.com/torvalds/linux/blob/292ac9b693fa0ccb541abb54c60a8507507ce364/arch/x86/entry/syscalls/syscall_64.tbl#L246)

Totals include cached input and model output. Reasoning is counted within
output. Two rejected qualification trials added 1,198,462 fresh and 147,529
memory tokens. Including both gives 9,486,110 fresh versus 2,623,736 memory,
a 72.3% reduction. The earlier one-run-per-wording pilot on
[`dc4f41c2`](https://github.com/momonpya/eggshell/commit/dc4f41c2ef85e4d12d9afd77b99828ea7ea7c33f)
measured 60.8% fewer tokens across 18 completed pairs. Its discarded attempts
cost at least 714,356 additional tokens, with one missing terminal usage receipt.

</details>

### Original evidence and shared memory

<details>
<summary>Held-out and regression delivery checks</summary>

The checks used the [`dc4f41c2` runtime](https://github.com/momonpya/eggshell/commit/dc4f41c2).
The BitBake, pyelftools, and Zephyr holdout survey captured 21 native reads.
Linux, Redis, and xv6 used a separate regression survey of 19 reads.
Required original ranges and both wordings were fixed before checking
delivery. Twelve independent chats used warmed publications. All twelve
semantic searches completed. The three-task holdout freeze SHA-256 was
`b94f3166e96496ef6a03a29b19339f85d4913de0ae73e45b2552ebe2d76eeb70`.

| Source task | Original wording | Paraphrase |
| --- | ---: | ---: |
| [BitBake variable overrides](https://github.com/openembedded/bitbake/blob/d9773f7a91b09d5ebe04549d300d0937bc626aff/lib/bb/data_smart.py#L852-L913) | 3 / 3 in 2.248 s | 2 / 3 in 2.247 s |
| [pyelftools core-dump note routing](https://github.com/eliben/pyelftools/tree/22fc17c7635b761b1a36940b7ae3cd82ef9484b3/elftools/elf) | 3 / 3 in 1.917 s | 3 / 3 in 1.903 s |
| [Zephyr settings callbacks](https://github.com/zephyrproject-rtos/zephyr/tree/669baaaa05cfe131108185340226cc55f65bbe6a/subsys/settings/src) | 3 / 3 in 2.233 s | 3 / 3 in 2.253 s |
| [Linux `seq_file` record skipping](https://github.com/torvalds/linux/blob/292ac9b693fa0ccb541abb54c60a8507507ce364/fs/seq_file.c#L224-L282) | 3 / 3 in 1.889 s | 3 / 3 in 1.846 s |
| [Redis RDB compression and fallback](https://github.com/redis/redis/blob/ff28c55fcc15a84016b2e5571713406d09b8fc01/src/rdb.c#L383-L488) | 3 / 3 in 1.887 s | 3 / 3 in 1.895 s |
| [xv6 pipe closure](https://github.com/mit-pdos/xv6-riscv/blob/fa2ddcb7ca87a77af579380a6eafd5aff163b44f/kernel/pipe.c#L58-L143) | 3 / 3 in 2.106 s | 3 / 3 in 2.102 s |

The BitBake paraphrase missed an override-specific append branch. These
checks compared original ranges against native hook stdout without answer
generation. The video excerpts come from the original-wording pyelftools hook.

</details>

**Two hours, two read/write clients, nine projects.** The automated clients
shared a publication host on one Mac. They delivered **496/496 required
originals**, published **160/160 new observations**, and had no detected
cross-project deliveries or writes. The slowest prompt hook was **0.885 s**.

<details>
<summary>Shared publication setup and timings</summary>

Two isolated data roots used ordinary read/write profiles and project-scoped
grants. Across 80 rounds, both clients were active in the same project.
The schedule included 52 new and 108 resumed prompt hooks. The two-hour
window started after seeding and warmup.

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

Prompt hook p50/p95/p99 was 0.576/0.743/0.882 s. PreToolUse and PostToolUse
p95 were 0.271 and 0.289 s. All 160 semantic searches completed. The run
ended with nine warm DBs and 1,833 live windows. Peak sampled RSS was
3.74 GiB, including a short concurrent fixture build. A setup publisher
logged one `File exists` error. The audit verified the required seed
observations and subsequent writes.

A short test used two clients across three DBs, with six concurrent
chats. It delivered 12/12 ranges on startup and 12/12 peer ranges after
restarting chat managers. All six writes landed in the selected project.
The slowest prompt hook was 0.750 s. Both tests used local loopback and
scripted tool calls. Multi-host deployment, SMB, NFS, and client behavior
under a network outage remain unmeasured.

</details>

### Reproduce and compare

Build a runner with `lake build TARGET` and run its executable without
arguments for accepted commands. Use a new output directory under
`.artifacts/`. The tables report aggregate results. Exact replay of the
answer trials requires the original snapshots, question files, and receipts
from those runs.

| Target | Workload |
| --- | --- |
| `llvm_study` | Codex seed and answer trials, or usage replay |
| `llvm_seed_evidence` / `llvm_first_hook` | Stored LLVM evidence and native hook delivery |
| `source_holdout` / `native_output_holdout` | Freeze and check original ranges from source and tool output |
| `semantic_latency` / `project_read_trial` | Search latency and isolated project reads |

For the two-user, three-project test, pass
`project-cases-concurrent 2 PREFIX EXECUTABLE_SHA256 NEW_OUTPUT_DIR` to
`llvm_first_hook`. See the [public regression workload](benchmarks/itsdangerous)
for supplied inputs. For answer trials, set `EGGSHELL_STUDY_CLI` and
`EGGSHELL_STUDY_MODEL` to the intended Codex CLI and exact model for both
arms. The runner requests xhigh and rejects substitution.

For a runtime change, fix the source, stored snapshot, questions, model,
effort, harness, and equal repetition count before testing. Compare the
candidate with the current runtime and an independent fresh control.
Evaluate first use and accumulated history separately. Freeze separate
holdout tasks and eligible original ranges before inspecting delivery.
Use projects beyond the development topics, and replace a holdout after
using it to guide a change.

Check actual hook payloads against the required originals and verify the
deadline. Distinguish stored evidence from information the agent obtained
outside the snapshot. Mask condition labels for answer review. Count input
and output including cached input and failed attempts, and report seed costs
separately. Publish reviewed aggregates with pinned build revisions.

## Development

Use the toolchain pinned in [`lean-toolchain`](lean-toolchain).

```sh
lake build eggshell eggshell_tests
mkdir -p .lake/test-tmp
TMPDIR="$(pwd -P)/.lake/test-tmp" EGGSHELL_DATA_ROOT="$(pwd -P)/.lake/eggshell-tests-data" \
  .lake/build/bin/eggshell_tests
lean --run tools/CheckRepository.lean
```

Use an isolated absolute data root for testing. To install from source,
run `EGGSHELL_PREFIX=/absolute/install/root .lake/build/bin/eggshell install codex`
and put that prefix's `bin` on PATH. Initialize the target project from its directory.

| Path | Responsibility |
| --- | --- |
| [`Eggshell/Graph`](Eggshell/Graph) | Work, e-classes, matching, and extraction |
| [`Eggshell/DB`](Eggshell/DB) | PageMap, publication, replay, warming, and read dependencies |
| [`Eggshell/Retrieval`](Eggshell/Retrieval) | Lexical and vector search, synapses, and original delivery |
| [`Eggshell/Codex`](Eggshell/Codex) | CLI, hooks, configuration, and worker lifecycle |
| [`runtime`](runtime), [`adapters`](adapters), [`plugins/eggshell`](plugins/eggshell) | Numerical bridge and agent integrations |
| [`tests`](tests), [`benchmarks`](benchmarks), [`tools`](tools) | Tests, evaluation runners, and packaging |

<details>
<summary>Additional checks, release packaging, and artwork</summary>

```sh
lake build proof_fixture_tests lifecycle_tests eggshell_package setup_package_tests search_tests
.lake/build/bin/proof_fixture_tests
.lake/build/bin/lifecycle_tests
.lake/build/bin/setup_package_tests
.lake/build/bin/search_tests
(cd adapters/native && lake build eggshell_bridge adapter_tests && .lake/build/bin/adapter_tests)
node --test tests/test_opencode_adapter.mjs
```

Install the pinned MiniLM runtime before running `search_tests`. The
[golden fixture](tests/fixtures/search-golden.jsonl) checks 24 lexical,
semantic, and hybrid selections including Unicode, exact identifiers, long
records, and changed text under a reused ID. Model downloads are disabled
during that check. [CI](.github/workflows/ci.yml) runs the broader suite.

The [Plugin package workflow](.github/workflows/plugin-package.yml) builds
and tests four platform runtimes and updates the existing GitHub Release.
`runtime.json` identifies the source commit and archive hashes. The ZIP pins
the exact runtime downloads. Plugin directory submission is separate.
Verify the package's hooks and two-chat delivery in the target client
before submitting.

Logos and editable social previews are under [`assets/brand/`](assets/brand).
Export the light preview and upload the PNG under
**Settings → General → Social preview** on GitHub.

```sh
rsvg-convert -w 1280 -h 640 assets/brand/github-social-preview-light-1280x640.svg \
  -o assets/brand/github-social-preview-light-1280x640.png
```

Place the updated MP4 at `assets/demo/two-chats.mp4`. Generate the inline
loop from the same cut with FFmpeg.

```sh
ffmpeg -i assets/demo/two-chats.mp4 \
  -filter_complex 'fps=20,scale=960:-2:flags=lanczos,split[frames][source];[source]palettegen=max_colors=128:stats_mode=diff[palette];[frames][palette]paletteuse=dither=bayer:bayer_scale=5:diff_mode=rectangle' \
  -loop 0 -y assets/demo/two-chats.gif
```

Check the animation at README width and verify measured claims against
the evaluation. Keep generated builds, models, caches, DBs, and private
benchmark artifacts out of Git.

</details>

## License

Licensed under [Apache-2.0](LICENSE). See the [Code of Conduct](CODE_OF_CONDUCT.md)
and [security policy](SECURITY.md).
