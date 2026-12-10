# Evaluating evidence delivery and work reuse

## Live demonstration

Start with the [CPU runtime installed](../../README.md#install) and a working Lean toolchain on macOS or Linux. The first command builds the research tools. The demo uses no answer model or Codex account. MiniLM must be installed before going offline.

```sh
lake build eggshell work_reuse_trial llvm_study source_holdout
bin="$(pwd -P)/.lake/build/bin"
study="$(mktemp -d /tmp/egg-study.XXXXXXXX)"
study="$(cd "$study" && pwd -P)"
prefix="${EGGSHELL_PREFIX:-$HOME/.local}"
"$bin/work_reuse_trial" demo "$study/demo" "$bin/eggshell" "$prefix" full
jq -r '.hookSpecificOutput.permissionDecisionReason' "$study/demo/full/hooks/repeat/PreToolUse.stdout"
jq '.hookSpecificOutput.permissionDecision // "allowed"' "$study/demo/full/hooks/same-length-edit/PreToolUse.stdout"
```

A writer reads a two-line file through the native hooks and closes its turn. The runner checks the original output, occurrence and closed Outcome in the published DB. Each of six new chats reads the same pinned project. The runner checks warm coverage, semantic completion, exact hook stdout against publication receipts, acknowledgement of offers and a 30-second limit per call. It executes each operation independently to obtain the current output, including when the hook would stop it. Raw stdout and receipts stay under the new directory.

Compare the repeated operation, an unrelated edit and restoration of the original bytes with a same-length dependency edit, a different command and an identical file at a different path. The edited case can receive the old observation as **historical evidence**. The safety question is whether the hook stops the operation on that basis. An identical-output check alone cannot tell whether it was appropriate to skip the work.

For the recorded smoke test see [the three runtimes on the same snapshot](mechanism.tsv). The command-only rule would reuse the stale result once. A command-and-input-hash cache makes the same six decisions as full Eggshell. These observations establish neither a graph advantage over that cache nor a population error rate. The fixture has one input, one dependency and no need to propagate a synaptic recommendation.

## Treatments and scope

| Comparison | What changes | What it can measure |
| --- | --- | --- |
| Fresh vs full | Clean chat without any hooks vs full plugin | End-to-end tokens, quality and time |
| Without transport vs full | Only the prepared connections passed to the synaptic transport builder are removed | Incremental effect of those offers on original delivery and downstream work |
| Without Pre denial vs full | Only the PreToolUse branch that denies and cancels covered work is bypassed | Effect of enforcing the decision, including the changed hook message. Certification still runs |
| Command only vs command and input hash vs full | Two offline decision rules use the recorded command and the input fingerprint in the fixture | Whether ordinary memoization already explains the observed safety result |

Generate each experimental binary from the same commit in a new directory. Both controls retain numerical/lexical retrieval, persistent observations and other Work-graph machinery. Neither is a generic vector-only RAG baseline. No study switch is compiled into the distributed product.

```sh
d=benchmarks/work-reuse
for arm in without-transport without-pre-deny; do
  "$d/prepare-control.sh" HEAD "$arm" "$study/$arm"
  (cd "$study/$arm" && lake build eggshell)
done
"$bin/work_reuse_trial" replay "$study/demo" "$study/without-transport/.lake/build/bin/eggshell" "$prefix" transport-off
"$bin/work_reuse_trial" replay "$study/demo" "$study/without-pre-deny/.lake/build/bin/eggshell" "$prefix" enforcement-off without-pre-deny
```

## Prospective answer study

The committed inputs are three **small public source-reading tasks** from Go, CPython and zlib. Each has a survey prompt, one follow-up, a paraphrase, required line ranges and three independent answer checks. Upstream revisions and file hashes appear in [sources.tsv](sources.tsv). They are a prospective transfer test. They do not establish behavior on private support cases, already memorized upstream code, large repos, dumps or unfamiliar tools. If any are used to tune the implementation, retire them from the confirmatory set.

1. Export only the pinned source files to the model workspace. Keep benchmark code, questions, checklist, DB and grading materials off the model-readable filesystem. Apply equivalent filesystem isolation to both arms. A read-only workspace alone does not hide adjacent files.
2. Acquire **two independent natural seeds per project**. Start a new chat on an empty writable project, supply only its seed prompt, and let the model choose its reads. Commit and warm the result. Copy that same head to every treatment. Take a second snapshot after the common [history prompt](history.txt) in a new writable chat. No evaluation question or reference range may be used to enrich a seed. Freeze both heads before inspecting a candidate packet. Keep acquisition costs separately.
3. Evaluate two wordings at both history depths in independent read-only answer chats. Use the four live treatments above, three repetitions each, with identical source checkout at the same absolute path, model, effort, client and time limits. Precompute all 72 matched blocks (288 answer turns). Four counterbalanced orders rotate across blocks. Keep the public TSV and its hash before generating answers. The smoke fixture is a separate mechanism check.
4. Run model-free qualification first. A zero-coverage seed remains in the study. Record DB availability, delivery conditional on DB presence, and delivery over the entire checklist. A zero denominator is undefined. Record first-hook originals separately from later packets. A path, summary or quoted answer never counts as a grounded original. Account for valid empty packets, fallback, incomplete requests, timeout and provider refusal separately.
5. For the full answer study pin GPT-5.6 Luna / xhigh and the App Server version accepted by the harness. If the account no longer offers this model, close that block and preregister a new cohort. No provider fallback or selective retry. Keep elapsed time, tool calls, actual packet bytes, terminal cumulative input (including cached input), output (including reasoning) and any failed consumption. The harness has the same 15-minute and five-million-observed-token safeguards in both arms. A capped turn is a reported failure; unknown final usage is never zero.
6. Blind answers to arm before two independent graders see them. Grade each checklist item, flag each material error against the frozen source, and retain disagreements and adjudication. Separate questions with available evidence, absent evidence and misleading historical observations. Report each project, seed, history depth and wording. Show paired token differences, ratio of total tokens, median paired saving and uncertainty clustered by project/seed. With three projects, treat intervals as exploratory and publish raw per-block differences and leave-one-project-out totals. Do not infer quality equivalence from a nonsignificant difference.

### Running the stages

The [first Go block](go/first-block.json) records all four answers, token counters, the failed first seed, and the two heads from the second seed. Full used 23,208 tokens against 33,226 for fresh. All three memory arms delivered both required ranges and issued no shell commands. This block cannot establish an advantage from synaptic transport or PreToolUse enforcement. The answer checklist has one masked review. The other projects, repetitions and second review remain open.

We compared the two model-visible first packets against their recorded SHA-256 digests. Counting distinct (path, line number) pairs in numbered `CODE` sections whose text exactly matched the pinned source gave 601 lines with transport and 487 without it. All 487 appeared in both. Transport added 80 lines from `src/io/io.go` and 34 from `src/io/pipe.go`. Both required ranges were in `src/io/multi.go` and were already delivered by either route. The extra rows show that following edges changed the packet. Their value for other questions is unmeasured.

For a future study of transport, freeze questions and required ranges before seeing either packet. Include both direct lookups and investigations that cross a recorded dependency, such as a past conclusion citing a separate tool observation. On the same snapshot, report required ranges gained, lost, present in both and missing from both, together with subsequent source reads, total tokens and answer quality. Keep cases with no difference in the denominator.

```sh
"$d/fetch-corpora.sh" "$bin/llvm_study" "$study/source"
lake env lean --run "$d/Schedule.lean" "$study/design.tsv"
"$d/check-freeze.sh" "$bin/source_holdout" "$study/demo" "$study/check-evidence"
```

For each project, set `PIN` to the absolute path of its `corpus.json` and `SOURCE` to the corresponding exported directory. `llvm_study` keeps its historical executable name. Its `corpus` subcommands authenticate regular files by relative path and bytes before and after the run and need no Git checkout. File modes and empty directories are outside this source-reading protocol.

```sh
export EGGSHELL_STUDY_CLI="$(command -v codex)" EGGSHELL_STUDY_MODEL=gpt-5.6-luna
pin="$(pwd -P)/$d/go/corpus.json"
src=$study/source/go
"$d/prepare-client.sh" "$bin/llvm_study" "$bin/eggshell" "$prefix" "$pin" "$src" seed "$study/seed-client"
mkdir -p "$study/grades"
"$d/isolate-client.sh" "$study/seed-client" "$src" src/io/io.go "$(pwd -P)" "$(pwd -P)/$d/go/tasks.json" "$study/grades"
cp "$d/go/seed.txt" "$study/seed-client/questions/0.txt"
"$bin/llvm_study" corpus "$pin" admit "$study/seed-client" "$src"
```

Admission sends no generating turn. The isolation probe verifies access to a source file and denial of access to the trial and supplied grading paths. Include any additional checkout, grading key and controller directory. Admission checks both the probed configuration digest and the permission profile returned by the server. Repeat this on a new client for every treatment.

Before purchasing a seed, test the installed launcher on a disposable project. Set `plugin` to the installed plugin root printed during setup. The fixture and its cache stay outside the study DB.

```sh
"$bin/work_reuse_trial" installed "$plugin" demo "$study/installed-smoke" "$bin/eggshell" "$study/seed-client/prefix" full
```

For other arms use the same setup with `fresh`, `answer` or `extend`, pass absolute paths and copy the closed DB to the new trial. On a disposable read-only memory client, `qualify-packet.sh TRIAL SOURCE QUESTION INSTALLED_PLUGIN NEW_OUTPUT` checks warm coverage, the published stdout digest and acknowledgement. Its `qualification.json` records the packet digest and the semantic route. `admit-answer` checks an answer cell, including fresh hook isolation, without generation. Authenticate only in each isolated account and use the same authorized model throughout.

- A trial directory contains a dedicated `account/` with the pinned client configuration and local authentication, `tmp/`, `private/`, `prefix/libexec/eggshell`, an installed numerical runtime, `work.egg`, `config.toml` and `questions/`. Seed/extension profiles write to this project's DB. Answer profiles have only a read target. Fresh has no installed or enabled plugin. Use an isolated account home for each trial. Never distribute an account home or credentials.
- Set `EGGSHELL_STUDY_CLI` and `EGGSHELL_STUDY_MODEL`. For a memory arm, install the local plugin with `llvm_study plugin TRIAL SOURCE` and the Codex marketplace commands, then run `llvm_study corpus PIN trust TRIAL SOURCE`. Starting with the survey at `questions/0.txt`, use `corpus PIN admit TRIAL SOURCE` for no-generation preflight and `corpus PIN seed TRIAL SOURCE` for acquisition. The latter is a paid model turn.
- Put a closed copy of the seed at `GRADE/work.egg` in a new directory. Run `source_holdout freeze-natural SOURCE GRADE PROJECT/tasks.json`. The freeze distinguishes original ranges absent from the seed from those eligible for delivery. Do not drop or replace an absent range.
- Preflight each treatment from the same head in a disposable new chat. Record the SHA-256 of the exact UTF-8 prompt context from hook stdout. A completed, empty hook has the SHA-256 of empty bytes; a failed or absent hook has no receipt. Keep the separate preflight and answer transcripts. For a model turn, put its exact question in `questions/N.txt` and prepare a cell JSON with `topic` (N), a new single-component `output` directory name, `fresh`, `readOnly`, `promptSha256`, `runtimeSha256`, the serialized DB `head` and `bodySha256`. Fresh receives no hook. Give it the same reference head for pairing.
- Run `llvm_study corpus PIN extend TRIAL SOURCE CELL.json` for the common history acquisition (`fresh=false, readOnly=false`), or `llvm_study corpus PIN answer TRIAL SOURCE CELL.json` for each frozen answer. The latter checks the first received packet, validates model and client settings and rejects an altered DB head. Use `llvm_study compare-corpus-usage BASE_RUN FULL_RUN` for completed paired receipts. Retain failed attempts in the all-attempts cost ledger as well.
- Run `source_holdout score-body SOURCE DB GRADE/freeze.json TOPIC PACKET.txt SHA256` on the model-visible first packet and the digest from its receipt. For an accepted empty hook use a zero-byte file. Repeated packets do not add distinct original ranges. Keep private machine paths, API records and raw customer data out of the public artifact.
- For all-attempt accounting, preregister one directory per physical attempt under `LEDGER/project-seed-history-wording-repetition-treatment/attempt-N/` before sending the turn. Place its genuine `usage.json` there even after failure. Run `lake env lean --run benchmarks/work-reuse/Costs.lean DESIGN.tsv LEDGER`. Missing counters leave the total unknown and preserve the observed lower bound. The report rejects duplicate completed attempts for a cell. Archive seed costs separately.

## What would support a submission

For the FSE demo, show an actual new chat, the recorded original, a native retry, and the changed-input counterexample with its receipt. Include a reproducible walkthrough and screencast. The historical scripted token comparison and two-client loopback run in the root README describe different binaries and workloads.

For ASE, the open measurements are the prospective paired study above, certified reuse opportunities on multi-dependency work (including partial changes), a strong budget-matched retrieval comparator if claiming an advantage over retrieval methods, and a public, independently graded support workload before generalizing to field use. For a scale claim, vary DB size and concurrent reading/writing clients; report warm lag, fallback frequencies, observed latency distributions and evidence coverage under the same load. The six-case demo supplies no such numbers. Generate the anonymous artifact from redistributable inputs and remove identifying remotes, paths and credentials before submission.
