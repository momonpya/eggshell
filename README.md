<p align="center">
  <a href="docs/assets/brand/eggshell-primary-horizontal-white.svg#gh-dark-mode-only">
    <img src="docs/assets/brand/eggshell-primary-horizontal-white.svg" alt="Eggshell" width="420">
  </a>
  <a href="docs/assets/brand/eggshell-primary-horizontal.svg#gh-light-mode-only">
    <img src="docs/assets/brand/eggshell-primary-horizontal.svg" alt="Eggshell" width="420">
  </a>
</p>

<p align="center">
  <strong>Start a new chat. Keep the evidence.</strong><br>
  Reuse prior work across independent AI agent chats, with local memory and no LLM calls to organize it.
</p>

<p align="center">
  <a href="https://github.com/momonpya/eggshell/actions/workflows/ci.yml"><img src="https://github.com/momonpya/eggshell/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="lean-toolchain"><img src="https://img.shields.io/badge/Lean-4.33-111111" alt="Lean 4.33"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-111111" alt="Apache-2.0 license"></a>
</p>

<p align="center">
  <a href="https://chatgpt.com/plugins/plugins_6aa482a5d9048191a727260b5f898078">Get the plugin</a> ·
  <a href="#install">Install</a> ·
  <a href="docs/try-it.md">Try it yourself</a> ·
  <a href="docs/cli-demo.md">Watch the demo</a> ·
  <a href="#how-it-works">How it works</a> ·
  <a href="#evidence">Evidence</a> ·
  <a href="#control-and-inspection">Controls</a> ·
  <a href="#privacy">Privacy</a>
</p>

Eggshell gives AI agents **local memory of the work behind their answers**.
It saves the work behind an answer, including original tool results, source
excerpts, and their provenance. Start a new chat in the same project and
Eggshell can bring the relevant evidence into the follow-up.

Memory is built and organized locally, **without LLM calls or additional billed
tokens for memory management**. Your agent still consumes normal task and
handoff tokens. See the [current delivery checks and their scope](#evidence).

Across 36 matched Codex pairs, Eggshell used **70.1% fewer total tokens**
than fresh chats. The median reduction was **85.9%**, and token use fell
in **34 of 36** pairs. [Answer quality and trial details](#answer-model-comparison)

### Why a graph of evidence?

A useful memory needs more than a previous answer. It needs the observations
that support that answer, the conditions under which it holds, and a way to
find the relevant parts when the next question is different.

Eggshell keeps those connections in a **graph of original work and evidence**.
Local semantic and lexical search find related work. The graph connects it to
supporting observations through citations and recorded tool-use relationships.
The handoff carries selected original passages and their source locations.
Code, natural language, documents, and command output use the same structure.

The combination is the core of Eggshell: **semantic retrieval, connected
evidence, immutable history, and reusable graph calculations**, implemented
with Lean contracts. Saved work stays inspectable, while indexed, bounded
reads let the engine retrieve context without reconstructing the entire memory
for each search. [How it works](#how-it-works) explains the design.

**Open a new chat. Keep the investigation.**

<p align="center">
  <a href="docs/cli-demo.md"><img src="docs/assets/demo/two-chats.gif" alt="Two new Codex chats investigate the same question. Eggshell brings original code from earlier work into the new chat and shares project memory across clients." width="860"></a>
</p>

The demo shows how Eggshell brings original source into a new chat and
shares project memory across clients. It includes recorded excerpts from
an ELF core-dump investigation. [About the demo](docs/cli-demo.md) ·
[Try it in two chats](docs/try-it.md).

Use the published **Codex plugin**, or the separate, experimental
[adapters for Claude Code, Gemini CLI, Cursor, and OpenCode](adapters/README.md).
The adapters use the same memory engine and are built and installed separately.
They have automated engine integration tests; live agent sessions and token
savings have not yet been evaluated for those four clients.

## Install

For **Claude Code, Gemini CLI, Cursor, or OpenCode**, follow the
[adapter installation guide](adapters/README.md#install). The steps below install
the **Codex plugin**.

You need macOS or Linux on Apple Silicon/ARM64 or x86-64, and the Codex CLI
available as `codex`. Your Codex client must support plugins and command
hooks. The source build uses Python 3.12–3.14 with macOS 14+ on Apple
Silicon or Linux with glibc 2.28+. Intel macOS requires macOS 13+ and
Python 3.12–3.13. The plugin and shell installer use the published release.
To run the source build on this branch, see [Development](#development).

1. **[Install the plugin](https://chatgpt.com/plugins/plugins_6aa482a5d9048191a727260b5f898078)**,
   then ask Codex: **“Set up Eggshell for this project.”** Setup installs the
   runtime and search model and prepares the project, preserving existing settings.
2. **Enable it in `/hooks`**, then start a new chat in the project.
3. **Check the startup message:** “Eggshell session hook connected”. Run
   **`!egg doctor`** to check setup. If the message is absent, check `/hooks`.
   Complete the [two-chat example](docs/try-it.md) and use **`!egg graph`** to
   confirm that saved work reaches the follow-up.

After initial setup, recording and relevant handoffs are automatic; ordinary
tasks need no special prompts. Missing setup produces a startup notice once the
hooks are trusted. **This integration requires Codex command hooks; ordinary
ChatGPT Chat does not provide automatic Eggshell memory.**

<details>
<summary>Install from a terminal instead</summary>

```sh
curl --proto '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/momonpya/eggshell/main/install.sh | sh
export PATH="${EGGSHELL_PREFIX:-$HOME/.local}/bin:$PATH"
cd your-project
egg init
```

The installer checks the release checksum, installs the plugin and `egg`
command, and prepares local search. Add the same PATH setting to your shell
configuration if needed. In Codex, review and enable Eggshell's hooks through
`/hooks`, then start a new chat in the project.

</details>

`egg init` creates `.eggshell.toml` and configures `.eggs/work.egg`, the project's
local memory database. It is stored as a directory with
an append-only page file and a committed head. The `.eggs` directory is ignored
by Git. The database appears when the first turn is saved.

To use an existing DB with the source build, point the project profile at the
DB and run `egg warm` from the project directory. When `egg doctor` reports
`warm`, open an independent chat in that project. The same prepared indexes
serve the new chat.

### Try it in two chats

**[Use the small public sample](docs/try-it.md)** for copyable task prompts,
baseline tests, and checkpoints for saved work and the delivered handoff.
It needs no private repository. To try Eggshell in your own project:

1. In a Codex chat in the initialized project, ask a real investigation question,
   such as “Find how configuration is loaded and identify the relevant tests.”
2. Let Eggshell save tool results as the investigation progresses and the final
   answer when the turn stops. `!egg keep` can explicitly flush the finished turn.
3. Open a separate Codex chat in the same project and ask a related follow-up,
   such as “Which tests should change if we add a new configuration option?”
4. Run `!egg graph` to inspect the prior work that was actually sent to Codex.

The leading `!` runs an Eggshell control command in Codex without a model turn.
In a terminal, use `egg init` or `egg uninstall codex` without the `!`.

**[Tell us how your first run went](https://github.com/momonpya/eggshell/issues/new?template=first-run.yml)**—
whether it worked or stopped at setup, saving, or delivery. A short report helps
us improve the steps that get in your way.

Eggshell journals each tool result before searching for related work. A separate
writer saves those observations to `.egg` while the turn is still running; the
final answer is saved when the turn stops. Interrupted writes remain queued and
retry automatically. `!egg keep` can explicitly save a finished turn; `!egg drop`
clears the active turn without removing saved observations or queued commits.

For reading multiple memory databases, custom install locations, and troubleshooting, see the
[Plugin guide](docs/codex-plugin.md).

## How it works

1. **Save original observations.** Hooks journal tool results during the turn.
   An independent writer adds immutable work and outcomes to the local page
   database, with chunked bodies, source records, and search indexes.
2. **Search the index, follow the graph.** Local MiniLM and text rankings find
   related work. Eggshell ranks the original evidence in its supporting graph
   before spending the body-read budget. It loads selected context rather than
   rebuilding the entire saved graph for every hook.
3. **Reuse checked calculations.** E-classes track equivalence between recorded
   work. Reusing a completed result requires matching its inputs and checking
   its dependencies. Persisted dependencies cover positive hits,
   missing keys, ranges, and original body references. Rankings and graph
   calculations can be reused when those dependencies agree; a new matching
   record or changed source can invalidate the relevant cached result.
4. **Deliver useful evidence.** Eggshell selects original passages and supporting
   graph context for the current question within a bounded handoff. It keeps
   source locations, conditions, and exceptions with the relevant explanation,
   and avoids resending passages already delivered in the visible chat context.

Eggshell checks the recorded local file dependencies before reuse. Changed or
deleted files do not rewrite the original observation: its earlier contents
remain history, and confirmed new contents become separate observations.
Workspace-relative paths and content fingerprints support moving memory between
checkouts. A matching file name alone cannot certify an external or MCP result.

The design follows three principles:

- **Preserve evidence.** Original observations remain unchanged. New contents
  and corrections are separate records, with their own source and conditions.
- **Reuse only applicable work.** Similarity finds useful context; recorded
  dependencies determine whether local evidence still applies. The agent uses
  checked evidence and investigates only facts missing from the current request.
- **Keep users in control.** Memory stays local, recording can be disabled, and
  the exact delivered context and its selection can be inspected.

Search and graph processing run locally. Eggshell does not ask an LLM to write
summaries, classify memories, or maintain the graph. Selected memory and the
agent's subsequent work still consume the model's normal input and output tokens.
The engine, adapters, retrieval selection, setup logic, and package builder are
written in Lean. Python is confined to FastEmbed inference and the existing
NumPy numerical kernels; it does not organize memory or select handoffs.
See [verified contracts and runtime boundaries](docs/lean-boundaries.md).
See the [architecture reference](docs/architecture.md) for matching, graph
operations, and the Lean core.

## Control and inspection

Run these inside the relevant Codex chat:

```text
!egg                  show active settings and staged turn
!egg keep             save the staged turn now
!egg drop             clear the active turn (saved work is retained)
!egg diff             preview what would be saved
!egg graph            show the exact handoff sent to Codex
!egg why              explain the handoff selection
!egg inspect          show resolved storage paths
!egg doctor           check setup without changing settings or memory
!egg off              disable memory and clear the active turn (saved work is retained)
!egg on               enable memory again
!egg next private     read memory without saving the next turn
!egg next off         disable memory for the next turn
```

Profiles specify which memory databases can be read and where new work is saved.
The default `work` profile reads and writes the project's memory. `private`
is read-only; it still sends relevant saved work to Codex. `off` disables both
recording and handoffs. [More controls and configuration](docs/codex-plugin.md).

## Evidence

We froze the required original evidence before running each first-prompt
hook on the current implementation. Every query ran in a separate chat with
a warmed DB.

| Source task | Original wording | Paraphrase | Slowest hook |
| --- | ---: | ---: | ---: |
| BitBake variable overrides | 3 / 3 | 2 / 3 | 2.248 s |
| pyelftools core-dump note routing | 3 / 3 | 3 / 3 | 1.917 s |
| Zephyr settings callbacks | 3 / 3 | 3 / 3 | 2.253 s |
| Linux `seq_file` record skipping | 3 / 3 | 3 / 3 | 1.889 s |
| Redis RDB compression and fallback | 3 / 3 | 3 / 3 | 1.895 s |
| xv6 pipe closure | 3 / 3 | 3 / 3 | 2.106 s |

All 12 semantic searches completed. The BitBake paraphrase missed the
branch that applies an override-specific append. These checks verify delivery of original evidence.
[Full results, revisions, and method](docs/evaluation.md)

With **two simulated users sharing three project DBs**, six concurrent chats
received the saved originals and published all six new observations. After
restarting their chat managers, all six received the other user's original
evidence from the correct project. The longest prompt hook was **0.750 s**,
and the audit found **zero cross-project reads or writes**.
[Two-user verification and setup](docs/evaluation.md#two-users-sharing-three-project-databases)

### Two-hour shared project trial

Two independent read/write clients on one Mac rotated through nine project
databases for two hours. Both clients used the same project concurrently in
each round, delivering **496/496 required original items (100.0%)** across
160 prompt hooks. All 160 new observations were found in their project DBs.
The slowest prompt hook took **0.885 s**, with 0 at or above 30 s
and 0 detected cross-project deliveries or writes.
[Trial setup and timings](docs/evaluation.md#two-hour-shared-project-trial)

### Answer-model comparison

The repeated Codex study used GPT-5.6 Luna / xhigh on 12 fixed question
wordings across seven projects, with three matched fresh/Eggshell pairs
per wording. All 114 required items on the frozen evidence checklists
reached the model. The slowest first-prompt hook took 1.608 s.

| Project | Fresh tokens | With Eggshell | Reduction |
| --- | ---: | ---: | ---: |
| Xen vCPU affinity | 2,188,350 | 1,058,633 | 51.6% |
| Android MessageQueue | 899,757 | 86,240 | 90.4% |
| Yocto image tasks | 1,121,969 | 354,564 | 68.4% |
| KVM dirty log | 490,624 | 40,717 | 91.7% |
| Redis RDB LZF | 353,798 | 43,137 | 87.8% |
| LLVM Clang driver | 2,507,868 | 799,686 | 68.1% |
| Linux ELF core dump | 725,282 | 93,230 | 87.1% |
| **Total** | **8,287,648** | **2,476,207** | **70.1%** |

The blinded answer review used three fixed checks per answer and counted
material errors by task group.

| Task group | Fixed checks passed, fresh | Fixed checks passed, Eggshell | Material errors, fresh | Material errors, Eggshell |
| --- | ---: | ---: | ---: | ---: |
| Six source projects | 81/90 | 84/90 | 0/30 | 1/30 |
| ELF core-dump diagnostic | 11/18 | 9/18 | 4/6 | 6/6 |
| All answers | 92/108 | 93/108 | 4/36 | 7/36 |

[Full repeated comparison and diagnostic analysis](docs/evaluation.md#matched-repetitions-and-tool-trace-audit)

An earlier preliminary trial used one pair per wording for 18 questions
and measured 60.8% fewer total tokens.
[Preliminary trial](docs/evaluation.md#answer-model-comparison)

## Privacy

Eggshell has no hosted service, telemetry, or account system. Saved work,
embeddings, and search processing stay on your machine. **Selected prior work
is passed to your agent as model input** and is handled under the settings and
terms of its model provider, just like other context in the chat.

Installation downloads the release, Python dependencies, and MiniLM model.
Work files may contain prompts, source code, and tool results; choose carefully
which files a project can read. Read-only mode prevents saving new work but
does not prevent sending existing memory to the agent.

See [PRIVACY.md](PRIVACY.md) for storage locations, network behavior, and
removal. Report vulnerabilities through the private channel in
[SECURITY.md](SECURITY.md).

## Development

Source builds use the toolchain pinned in [`lean-toolchain`](lean-toolchain).

```sh
lake build eggshell eggshell_tests
mkdir -p .lake/test-tmp
TMPDIR="$(pwd -P)/.lake/test-tmp" EGGSHELL_DATA_ROOT="$(pwd -P)/.lake/eggshell-tests-data" \
  .lake/build/bin/eggshell_tests
```

To install a source build:

```sh
lake build eggshell
EGGSHELL_PREFIX=/absolute/install/root \
  .lake/build/bin/eggshell install codex
export PATH="/absolute/install/root/bin:$PATH"
egg init
```

See [CONTRIBUTING.md](CONTRIBUTING.md) before changing the persistent graph or
making performance claims. Brand assets are documented in
[docs/brand.md](docs/brand.md).

Eggshell is pre-release software. Persisted data created by an incompatible
development checkout may be rejected rather than silently reinterpreted.

## License

Licensed under [Apache-2.0](LICENSE).
