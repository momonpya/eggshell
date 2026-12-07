<picture>
  <source media="(prefers-color-scheme: dark)" srcset="docs/assets/brand/eggshell-primary-horizontal-white.svg">
  <img src="docs/assets/brand/eggshell-primary-horizontal.svg" alt="Eggshell" width="310">
</picture>

# Start a new chat. Keep the evidence.

Eggshell gives Codex a local memory of work it has already done. It saves original
tool results and their links to the work that produced them in a project database.
When a new chat asks a related question, Eggshell sends relevant excerpts with
their source locations. The agent can pick up the investigation where it left off.

Eggshell organizes and searches memory locally, without extra LLM calls. Your
agent still uses its normal model tokens, including the context Eggshell sends.

[Install](#install) · [Try two chats](docs/try-it.md) · [How it works](#how-it-works) · [Evaluation](#evaluation)

[![Two independent chat sessions. The first saves original source lines. The second receives them from the same project database.](docs/assets/demo/two-chats.webp)](docs/cli-demo.md)

[Watch the walkthrough](docs/cli-demo.md). The current engine runs the real Codex
hooks over two scripted sessions with the public example project.

## Install

**[Get the Codex plugin](https://chatgpt.com/plugins/plugins_6aa482a5d9048191a727260b5f898078)**,
then ask Codex to **“Set up Eggshell for this project.”** Review and enable its
command hooks in `/hooks`, start a new chat in that project, and run `!egg doctor`.
The integration needs Codex command hooks, Python 3, and macOS or Linux
(ARM64 or x86-64). Setup downloads the runtime and local MiniLM model.

<details>
<summary>Install the released build from a terminal</summary>

```sh
curl --proto '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/momonpya/eggshell/main/install.sh | sh
export PATH="${EGGSHELL_PREFIX:-$HOME/.local}/bin:$PATH"
cd your-project
egg init
```

Review and enable the hooks in Codex with `/hooks`, then open a fresh chat.
See the [plugin guide](docs/codex-plugin.md) for configuration.

</details>

[Build from source](#build-from-source) to run the development version shown
in the walkthrough. Experimental [Claude Code, Gemini CLI, Cursor, and OpenCode
adapters](adapters/README.md) use the same engine and have their own setup.

## Use it across chats

1. **Investigate in chat 1.** Ask Codex a real question about the project. Eggshell
   saves completed tool observations as work progresses. Run `!egg keep` after
   the answer if you want to flush the finished turn before opening another chat.
2. **Continue in chat 2.** Start an independent chat in the same project and ask a
   related question. The new chat can read the project’s saved memory. Run
   `!egg graph` to see exactly what Eggshell delivered to that turn.
3. **Bring an existing DB.** Point the project’s profile at that DB. With the
   source build, run `egg warm` from the project directory to prepare its readable
   databases. Check that `egg doctor` reports `warm` before opening a new chat.

The [public two-chat exercise](docs/try-it.md) supplies copyable prompts and a small
offline project. By default, `egg init` configures one project database at
`.eggs/work.egg`. A profile can read several configured databases and choose one
write target. [Storage and profiles](docs/codex-plugin.md#profiles-and-shared-files)

## How it works

- **Save the original work.** Hooks journal tool results and an independent writer
  publishes observations to the project database. Immutable records preserve what
  the agent actually saw, including earlier contents of a file that later changed.
- **Find the supporting evidence.** Local MiniLM vectors and lexical search nominate
  related work. The work graph connects those candidates to original observations
  through recorded dependencies, citations, and tool-use links. The handoff
  delivers selected excerpts with their provenance.
- **Check what can be reused.** Eggshell uses a Lean work graph with e-classes to
  match previously completed work. Recognition depends on recorded inputs and
  checked dependencies. Semantic similarity can suggest evidence for the agent
  to inspect. It cannot certify that an earlier result still applies.

[Architecture](docs/architecture.md) · [Lean contracts and their boundaries](docs/lean-boundaries.md)

| Codex command | What it does |
| --- | --- |
| `!egg graph` | Show the handoff delivered to this chat. |
| `!egg why` | Explain the selection and identify the databases used. |
| `!egg inspect` | Show the resolved storage paths. |
| `!egg next private` | Read memory without saving the next turn. |
| `!egg off` | Disable saves and handoffs for this chat. |

## Evaluation

In one earlier [LLVM study](docs/evaluation.md#the-october-llvm-study) with
GPT-6 Luna at xhigh, three related investigations together used **76.0% fewer
total tokens** on the first pass and **96.4% fewer** with the accumulated history,
compared with independent fresh chats. The seed cost **766,235 tokens** separately.
[Per-question totals, answer review, and later measurements](docs/evaluation.md)

## Privacy

Eggshell stores and searches memory locally. **Selected prior work is sent to your
agent as model input.** The active write target also receives supported MCP
observations, so set the read and write profiles before using a shared database
with sensitive tools. [Data handling and removal](PRIVACY.md)

## Build from source

Use the Lean toolchain pinned in [`lean-toolchain`](lean-toolchain).

```sh
lake build eggshell
export EGGSHELL_PREFIX="$HOME/.local/eggshell-dev"
export PATH="$EGGSHELL_PREFIX/bin:$PATH"
.lake/build/bin/eggshell install codex
```

Then run `egg init` in your project. See [CONTRIBUTING.md](CONTRIBUTING.md) for
the test suite and evaluation rules. Development builds can change the database format.

[Apache-2.0](LICENSE) · [Security reporting](SECURITY.md)
