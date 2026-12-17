<p align="center">
  <a href="assets/brand/eggshell-primary-horizontal-white.svg#gh-dark-mode-only">
    <img src="assets/brand/eggshell-primary-horizontal-white.svg" alt="Eggshell" width="420">
  </a>
  <a href="assets/brand/eggshell-primary-horizontal.svg#gh-light-mode-only">
    <img src="assets/brand/eggshell-primary-horizontal.svg" alt="Eggshell" width="420">
  </a>
</p>

<p align="center">
  <strong>Start a new chat. Keep the evidence.</strong><br>
  Agent memory is a cache invalidation problem, not a summarization problem.
</p>

<p align="center">
  <a href="https://github.com/momonpya/eggshell/actions/workflows/ci.yml"><img src="https://github.com/momonpya/eggshell/actions/workflows/ci.yml/badge.svg" alt="CI"></a>
  <a href="lean-toolchain"><img src="https://img.shields.io/badge/Lean-4.33-111111" alt="Lean 4.33"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-Apache--2.0-111111" alt="Apache-2.0 license"></a>
</p>

<p align="center">
  <a href="#quickstart">Quickstart</a> ·
  <a href="#the-idea-dag--e-graph--synapses">The idea</a> ·
  <a href="#why-not-rag-or-llm-summaries">Why Eggshell</a> ·
  <a href="#supported-agents">Agents</a> ·
  <a href="#evaluation">Benchmarks</a> ·
  <a href="#commands">Commands</a> ·
  <a href="#privacy">Privacy</a>
</p>

---

Every new chat in a large codebase starts from amnesia: your agent re-reads the same files, re-runs the same searches, and burns tokens rediscovering what it already found ten minutes ago.

**Eggshell is local memory for coding agents, built like an incremental work cache.** It stores immutable originals — source excerpts, tool outputs, exact file locations, and dependency hashes — in a local `.egg` database using **zero generative LLM calls** (matching runs locally with Lean + CPU MiniLM). Start a new chat in the same agent or switch harnesses: Eggshell verifies source freshness, shortcuts already-done work, and delivers the verified originals.

Across **36 matched Codex pairs** (12 questions across 7 large codebases × 3 independent chats per arm), Eggshell reduced total tokens by **70.1%** (median **85.9%**, e.g. KVM dirty log **490k → 40.7k**, Android MessageQueue **900k → 86.2k**) while delivering **114/114** required originals. [Benchmarks & honest caveats](#evaluation)

```text
Chat 1 (investigates retry_plan.py + runs unittest):
  → records immutable originals, file hashes & work DAG into .eggs/work.egg

Chat 2 (fresh chat — same agent or another supported agent):
  → checks file hashes (= unchanged), links prior work, injects exact lines & test results
  → answers directly without re-reading unchanged files

Edit retry_plan.py:
  → file hash changes (! changed)
  → downgraded to historical-only advice; completed reuse is rejected by exact-dependency checks
```

### Quickstart

```sh
curl --proto '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/momonpya/eggshell/main/install.sh | sh
export PATH="${EGGSHELL_PREFIX:-$HOME/.local}/bin:$PATH"

cd your-project
egg init
egg install claude    # or: codex | opencode | pi | agy | gemini | cursor
```

*(Requires macOS 14+ Apple Silicon or Linux ARM64/x86-64 with Python 3.12–3.14 for local CPU MiniLM; Intel Macs require macOS 13+ and Python 3.12–3.13. Set `semantic_matcher = false` for lexical-only mode. Codex users can also install the [Codex plugin](https://chatgpt.com/plugins/plugins_6aa482a5d9048191a727260b5f898078) directly.)*

<details>
<summary>Inspect the installer script, verify release checksums, or pass flags</summary>

Inspect the script before running, or verify a downloaded archive directly against its `.sha256` file:

```sh
curl --proto '=https' --tlsv1.2 -fsSL \
  https://raw.githubusercontent.com/momonpya/eggshell/main/install.sh -o install.sh
sh -n install.sh
sh install.sh                          # runtime only (recommended)
sh install.sh --host codex             # runtime + Codex plugin
sh install.sh --host claude --project /absolute/path/to/project
```

To verify a release tarball manually before extraction:

```sh
curl --proto '=https' --tlsv1.2 -fsSLO https://github.com/momonpya/eggshell/releases/latest/download/eggshell-macos-aarch64.tar.gz
curl --proto '=https' --tlsv1.2 -fsSLO https://github.com/momonpya/eggshell/releases/latest/download/eggshell-macos-aarch64.tar.gz.sha256
printf '%s  %s\n' "$(tr -d '[:space:]' < eggshell-macos-aarch64.tar.gz.sha256)" \
  eggshell-macos-aarch64.tar.gz | shasum -a 256 -c -
```

To pass flags through a pipe, use `sh -s -- --host codex`.

</details>

<p align="center">
  <a href="assets/demo/two-chats.mp4"><img src="assets/demo/two-chats.gif" alt="Two new chats compare source investigation with and without Eggshell. The animation also shows shared project memory." width="860"></a>
</p>

## The idea: DAG + E-graph + Synapses

Eggshell grew out of three observations about how real engineering investigations work:

1. **Work is recorded as an immutable DAG.**
   Every investigation is stored as a directed acyclic graph of immutable values ([Value.lean](Eggshell/Graph/Value.lean)): tasks (`All`) decompose into file reads, searches, and commands (`Outcome`), each pinned to exact source locations and file hashes.
2. **Similar work deserves a shortcut — so we quotient it in an e-graph.**
   Over that immutable DAG, Eggshell builds an **e-graph** via demand-driven **congruence closure** ([CongruenceSound.lean](Eggshell/Graph/CongruenceSound.lean), [Quotient.lean](Eggshell/Graph/Quotient.lean)) and **cost-based extraction** ([Extract.lean](Eggshell/Graph/Extract.lean)) — selecting the valid plan that minimizes remaining open work (`openCount`, then payload size). Every reference is tagged `semantic` (substitutable through equivalence) or `exact` (literal provenance and dependencies): **similarity alone never authorizes reuse** — only matching exact dependencies and unchanged files do.
3. **Strict shortcuts alone lack association — so we added Synapses.**
   Equivalence alone is too narrow when a new question isn't identical to an old task, yet earlier reads and tool outputs hold the exact clue you need. **Synapses** connect work through recorded citations and tool-use links, pairing local CPU MiniLM + lexical entry points with associative traversal so related original evidence actually reaches the new chat.

```mermaid
flowchart LR
  Q["New Chat Request"]

  subgraph DAG["1. Immutable Work DAG"]
    W1["Prior Task"] --> S1["Sub-work (read / test)"]
    S1 --> O1["Original Outcome + File Hash"]
  end

  subgraph EG["2. E-graph (congruence & extraction)"]
    E1["E-class shortcut (exact deps)"]
  end

  subgraph SYN["3. Synapses (association)"]
    A1["Citation & tool-use links"]
  end

  Q --> E1
  Q --> A1
  E1 -.-> S1
  A1 -.-> O1
  S1 --> G{"Source fresh?"}
  O1 --> G
  G -- "= unchanged" --> R["Deliver verified originals & min remaining work"]
  G -- "! changed" --> H["Historical only (no completed reuse)"]
```

### Architecture & verification boundaries

Core storage, the work DAG, e-graph quotient authority, Synapses, extraction, and the native hook/CLI binary are written in **Lean 4** (zero `native_decide`). OpenCode and Pi connect via thin JS/TS host wrappers ([hosts/opencode/eggshell.mjs](hosts/opencode/eggshell.mjs), [hosts/pi/eggshell.ts](hosts/pi/eggshell.ts)), and Python runs local CPU FastEmbed (MiniLM) inference and NumPy scoring.

| Layer | How it is verified | Scope / limits |
| :--- | :--- | :--- |
| **Core graph, quotient, extraction & packet bounds** | Lean 4 kernel proofs ([ContractAudit.lean](Eggshell/Proofs/ContractAudit.lean), standard axioms only) | Proves algebraic/structural invariants (`Equivalent.exactAuthority`, `Extract.solve_provenance`, packet bounds, host reply projections) |
| **Native hooks, DB concurrency & host integrations** | Automated tests (`eggshell_tests`, `lifecycle_tests`, `host_adapter_tests`, Node tests) | Tests real DB/daemon I/O; non-Codex host tests use synthetic hook payloads |
| **Token savings & answer quality** | Empirical benchmarks ([Evaluation](#evaluation)) | Measured on 36 matched Codex pairs; filesystem I/O and LLM answer quality are outside Lean proofs |

## Why not RAG or LLM summaries?

Most agent memory tools either ask an LLM to rewrite chats into lossy prose summaries or stuff vector-similar chunks into the prompt. Summaries hallucinate and go stale; similarity search alone cannot tell whether cached work is still safe to reuse.

| | LLM-Summary Memory | Plain Vector RAG | **Eggshell** |
| :--- | :--- | :--- | :--- |
| **Mental model** | Notes rewritten by an LLM | Fuzzy text search | **Incremental work cache (DAG + e-graph + Synapses)** |
| **What it stores** | Lossy prose summaries | Isolated text chunks | **Immutable originals, tool outputs & exact line locations** |
| **Memory overhead** | Extra background LLM calls | Re-chunking & embeddings | **Zero generative LLM calls** (local Lean + CPU MiniLM) |
| **Reuse safety** | Stale summaries pollute chats | Similar ≠ still valid | **`exact` dependency hashes + file freshness checks** |
| **Association** | Flat notes or guessed entities | Cosine similarity only | **Synapses** follow real citation & tool-use edges |
| **Cross-agent** | Usually locked to one harness | Custom glue per tool | **One `.egg` cache shared across 7 coding agents** |

## Supported Agents

Eggshell ships as **one unified native binary** with integrations for seven coding agents sharing the same `.eggs/work.egg` format.

| Agent | Maturity | Install command | Project config | Controls |
| :--- | :--- | :--- | :--- | :--- |
| **Codex** | **Benchmarked** (36 matched pairs) | `egg install codex` (or [Codex plugin](https://chatgpt.com/plugins/plugins_6aa482a5d9048191a727260b5f898078)) | Codex plugin hooks | `!egg` inside Codex `!` shell |
| **Claude Code** | Unified binary + synthetic contract tests | `egg install claude` | `.claude/settings.json` | `egg control claude --session ID ...` |
| **OpenCode** | Unified binary + JS/synthetic contract tests | `egg install opencode` | `.opencode/plugins/eggshell.js` | `egg control opencode --session ID ...` |
| **Pi** | Unified binary + TS/synthetic contract tests | `egg install pi` | `.pi/extensions/eggshell.ts` | `/egg` in Pi TUI or `egg control pi ...` |
| **Antigravity (`agy`)** | Unified binary + synthetic contract tests | `egg install agy` | `.agents/hooks.json` | Zero-token `!egg` (`PreInvocation` terminate) or `egg control agy ...` |
| **Gemini CLI** | Unified binary + synthetic contract tests | `egg install gemini` | `.gemini/settings.json` | `egg control gemini --session ID ...` |
| **Cursor** | Unified binary + synthetic contract tests | `egg install cursor` | `.cursor/hooks.json` | `egg control cursor --session ID ...` (post-tool delivery; prompt hook cannot inject context) |

Notes on host boundaries:
* **Project installers** preserve unrelated settings, keep `chmod 700` scoped to Eggshell's owned subdirectory (never tightening `~/.local`), use crash-safe write-ahead receipts, and remove only Eggshell-owned entries on `egg uninstall <agent>` while keeping `.egg` databases intact.
* **Antigravity (`agy`) capture**: Antigravity's `PostToolUse` hook omits raw tool output from stdin. Eggshell recovers tool results from untruncated `GENERIC` entries within the bounded 2 MiB tail of `transcript_full.jsonl` once flushed (and observes modified/read files from disk with hash certificates once captured). Compact-only truncated entries (`truncated_fields`), outputs exceeding the 2 MiB tail window, or events without `transcriptPath` are omitted rather than sealed into immutable records.
* **In-chat controls**: Codex (`!` shell, full CLI), Pi (`/egg`), and Antigravity (`!egg` via `PreInvocation` with empty `systemMessage` + `user_markdown` + `terminate`) support in-chat controls directly. Both Pi `/egg` and Antigravity inline `!egg` enforce the same allowlist of fast session/inspection verbs with a 5-second timeout (`install`, `uninstall`, `init`, `warm`, `union`, `split` require a terminal). On Claude Code, OpenCode, Gemini CLI, and Cursor, `!egg` is not interpreted by prompt hooks; use `egg control <agent> --session ID <cmd>` from a terminal instead.

## Evaluation

Across **36 matched Codex pairs** (12 questions distributed across the 7 workloads below × 3 independent chats per arm, **GPT-5.6 Luna / xhigh** on Codex App Server 0.145.0):

* **70.1% fewer total tokens** (median reduction **85.9%**; reduced in **34/36** pairs)
* **114/114** required originals delivered on frozen checklists
* **1.608 s** slowest prompt hook

| Workload | Fresh tokens | With Eggshell | Reduction |
| --- | ---: | ---: | ---: |
| Xen vCPU affinity | 2,188,350 | 1,058,633 | **51.6%** |
| Android MessageQueue | 899,757 | 86,240 | **90.4%** |
| Yocto image tasks | 1,121,969 | 354,564 | **68.4%** |
| KVM dirty log | 490,624 | 40,717 | **91.7%** |
| Redis RDB LZF | 353,798 | 43,137 | **87.8%** |
| LLVM Clang driver | 2,507,868 | 799,686 | **68.1%** |
| Linux ELF core dump | 725,282 | 93,230 | **87.1%** |
| **Total** | **8,287,648** | **2,476,207** | **70.1%** |

*(Token totals include cached input, uncached input, model output, and reasoning tokens. Because cached input is priced lower than uncached input, dollar cost reduction depends on your provider's cache pricing. The published study covers Codex on commit [`0f2ae760`](https://github.com/momonpya/eggshell/commit/0f2ae76006ec2d6b1a3e770ca342967f245e2e36); per-agent token studies for the other six hosts have not yet been published separately.)*

**Answer quality (blinded review — including where it lost):**
* On the **six source-investigation projects**, Eggshell scored **84/90** fixed checks vs **81/90** fresh (1 material error vs 0).
* On the **ELF core-dump diagnostic**, Eggshell scored **9/18** vs **11/18** (6 material errors vs 4). Neither arm identified the actual syscall correctly, even though both the debugger label and register bytes reached the memory arm.

**Holdout delivery & concurrent shared DB:**
* **35/36** required source ranges delivered within **2.253 s** per hook on original and paraphrased queries across BitBake, pyelftools, Zephyr, Linux, Redis, and xv6 (one BitBake paraphrase missed a branch).
* **496/496** required originals delivered and **160/160** observations committed across a **2-hour** two-client shared-DB soak test (slowest hook **0.885 s**, zero cross-project leaks).

<details>
<summary>Reproducibility, token accounting, and binary identity</summary>

* Including two rejected qualification trials gives 9,486,110 fresh vs 2,623,736 Eggshell tokens. Scripted seed collection used no model tokens.
* Tested macOS ARM64 runtime: commit [`0f2ae760`](https://github.com/momonpya/eggshell/commit/0f2ae76006ec2d6b1a3e770ca342967f245e2e36), [build job](https://github.com/momonpya/eggshell/actions/runs/47849689005/job/146749120637), [release archive](https://github.com/momonpya/eggshell/releases/download/v0.1.0/eggshell-runtime-macos-aarch64-2590ce02ee237627.tar.gz), executable SHA-256 `da783c0e512195dbf3530503d2951fc6eb0b369df53930061a87ea725b264203`.
* Delivery holdout runtime: [`dc4f41c2`](https://github.com/momonpya/eggshell/commit/dc4f41c2).
* Shared-DB soak test ran on one host over loopback; network filesystems and multi-host setups are out of scope.
* Build runners from [benchmarks](benchmarks) with `lake build TARGET` (`source_holdout`, `llvm_first_hook`, or `llvm_study` with `EGGSHELL_STUDY_CLI` and `EGGSHELL_STUDY_MODEL`). Exact replay of the published runs requires their original snapshots, questions, and receipts.

For fresh comparisons, pin the runtime, source, snapshot, questions, model, effort, and harness; run equal repetitions with memory enabled and disabled; check first use and accumulated history separately; keep holdout tasks separate from development; review answers blind; and count all input/output tokens including cached input and failed attempts.

</details>

## Try it in two chats

1. In your project, ask your agent to investigate a question that requires reading source files or running tools.
2. Let the turn finish (or save explicitly in read-only profiles: `!egg keep` in Codex/Antigravity, `/egg keep` in Pi, or `egg control <agent> --session ID keep`).
3. Open a **new chat in the same project** — in the same agent or a different one — ask a follow-up question, and inspect what was delivered (`!egg graph` in Codex/Antigravity, `/egg graph` in Pi, or `egg control <agent> --session ID graph`).

<details>
<summary>Self-contained sample project (no private repo needed)</summary>

```sh
git clone --depth 1 https://github.com/momonpya/eggshell.git
cd eggshell/examples/two-chats
egg init
egg install claude   # or codex | opencode | pi | agy | gemini | cursor
python3 -m unittest -v
```

Open your agent in [examples/two-chats](examples/two-chats):
* **First chat:** “Explain how `retry_plan.py` combines defaults, `settings.json`, environment variables, and command-line flags. Run the tests and show where another environment override would go.”
* **New chat:** “Add a `RETRY_MAX_ATTEMPTS` override above `settings.json` and below `--attempts` in precedence. Add a test.” Inspect the carried source and test results via `graph`.

</details>

## Commands

Use `egg` in a terminal (and `!egg` in Codex/Antigravity, `/egg` in Pi).

| Command | Action |
| --- | --- |
| `egg` / `!egg` | Show the current profile and staged turn. |
| `graph` / `why` | Show delivered context or explain its selection. |
| `diff` / `keep` / `drop` | Preview, save, or clear the staged turn. Published work and queued writes are retained on drop. |
| `find TEXT` | Search recorded work in the active database(s). |
| `use PROFILE` / `next PROFILE` | Set the profile for this chat or the next turn only. |
| `off` / `on` / `next off` | Disable/enable memory, or skip capture for one sensitive turn. |
| `doctor` / `inspect` | Check setup health or show resolved storage paths. |
| `egg init` / `egg warm [--verify] [PATH]` | Initialize `.eggshell.toml` or pre-build / repair indexes. |
| `egg install <agent>` / `egg uninstall <agent>` | Configure or remove a host integration (`codex`, `claude`, `opencode`, `pi`, `agy`, `gemini`, `cursor`). |
| `egg control <agent> --session ID CMD` | Run any session control command from a terminal against an active host chat. |

<details>
<summary>Profiles, multiple databases, and lexical-only mode</summary>

`egg init` creates `.eggshell.toml`. The default `work` profile reads and writes `.eggs/work.egg`; `private` reads without automatic DB publication; `off` disables both.

For shared databases across projects, configure `${EGGSHELL_PREFIX:-$HOME/.local}/config/eggshell/config.toml`:

```toml
default = "research"

[eggs]
common = "~/Research/common.egg"
project = "~/Research/project.egg"

[profiles.research]
read = ["common", "project"]
write = "project"
```

Set `semantic_matcher = false` at the top of a configuration for lexical search only, or run `next graph none` to skip delivery for one turn while keeping save settings.

</details>

## Privacy

* **Local-only:** Databases, indexes, and search stay on your machine. No hosted memory service, no telemetry. Installation downloads the release binary, Python dependencies, and MiniLM assets.
* **Model input:** Relevant originals delivered to your agent become model input under your provider's settings and terms.
* **Sensitive turns:** Saved work can contain earlier prompts, source excerpts, commands, tool results, and MCP payloads. **Automatic credential filtering before capture is not yet available** — use `next off` for sensitive turns and avoid publishing secrets into shared DBs.
* **Erasing history:** Run `inspect` to locate `.egg` files, and remove the relevant database together with retained local state under `EGGSHELL_DATA_ROOT` (default `${EGGSHELL_PREFIX:-$HOME/.local}/share/eggshell/plugin`, including `sessions/`, `adapters/`, and `adapters/unattributed/`) and installer receipts under `${EGGSHELL_PREFIX:-$HOME/.local}/share/eggshell-adapters/receipts/`. [Report a vulnerability privately](SECURITY.md).

## Development

Build and test with the [pinned Lean toolchain](lean-toolchain):

```sh
lake build eggshell eggshell_tests host_adapter_tests
mkdir -p .lake/test-tmp
TMPDIR="$(pwd -P)/.lake/test-tmp" EGGSHELL_DATA_ROOT="$(pwd -P)/.lake/eggshell-tests-data" \
  .lake/build/bin/eggshell_tests
.lake/build/bin/host_adapter_tests
node --test tests/test_opencode_adapter.mjs tests/test_pi_adapter.mjs
lean --run tools/CheckRepository.lean
```

Run `.lake/build/bin/eggshell install runtime` (or `install <agent>`) to install from a source build. [CI](.github/workflows/ci.yml) lists all integration, proof, and numerical checks.

The codebase is organized into [Graph](Eggshell/Graph), [DB](Eggshell/DB), [Retrieval](Eggshell/Retrieval), [Hosts](Eggshell/Hosts), [Proofs](Eggshell/Proofs), and [Codex](Eggshell/Codex). Logos live under [assets/brand](assets/brand).

Licensed under [Apache-2.0](LICENSE) · [Code of Conduct](CODE_OF_CONDUCT.md)
