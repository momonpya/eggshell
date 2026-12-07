# Evaluation

## New chats and accumulated history

### The October LLVM study

The October 10, 2026 comparison used the native macOS Codex CLI, GPT-6 Luna at
xhigh, and independent ephemeral chats. The three questions covered a
target/language edge case, downstream effects and a minimal test, and the
interaction of `--target`, `-x`, and `-fsyntax-only`. The recorded revisions were
[Eggshell 237058c](https://github.com/momonpya/eggshell/commit/237058c) and
[LLVM 6dfe1677](https://github.com/llvm/llvm-project/tree/6dfe1677ab8dffbc6ec13d53a1e0215d75147689).

One new seed supplied the first pass through the three questions. The second
pass reused the accumulated work and continued saving. One independent fresh
chat per question supplied the reference for both passes, under the same
source, prompt, model, effort, and harness.

| Topic | Fresh tokens | First pass | Reduction | Second pass | Reduction |
| --- | ---: | ---: | ---: | ---: | ---: |
| 1 | 1,284,909 | 224,815 | 82.5% | 52,029 | 96.0% |
| 2 | 799,753 | 170,441 | 78.7% | 52,007 | 93.5% |
| 3 | 2,302,471 | 657,499 | 71.4% | 52,189 | 97.7% |
| **Total** | **4,387,133** | **1,052,755** | **76.0%** | **156,225** | **96.4%** |

Totals include input, cached input, and output. Reasoning is included in
output. All seven memory-side chats completed, including the **766,235-token
seed**. With the seed, both passes used **1,975,215 tokens**. The longest hooks
were 17.3 seconds on the first pass and 23.6 seconds on the second. The second
pass ran zero additional tools.

One reviewer checked the answers against the source and noted minor corrections
to a proposed test fixture and source links. The source review was unblinded
and LLVM runtime tests were unavailable. The comparison used one sequence per
pass and did not measure run-to-run model variance.

### The December integrated build

The [December integrated build](https://github.com/momonpya/eggshell/commit/50bdfebe895e7bb041b6ac7199828d1a37f936db)
delivered 15/15 eligible original evidence items over six LLVM hooks. The
longest hook took 10.403 seconds. Answer trials used GPT-5.6 Luna at xhigh effort,
with two completed repetitions per arm and question. The following percentages
compare completed trial totals. Two fresh attempts had incomplete terminal
accounting, so the affected cells provide no exact all-attempt total.

| Scenario | Topic 1 | Topic 2 | Topic 3 |
| --- | ---: | ---: | ---: |
| First use | 72.6% | 59.2%* | 63.0% |
| Accumulated history | 83.8% | 83.4%* | 58.2% |

\* A fresh attempt had incomplete terminal accounting. The blinded source
review found no material answer errors in the completed comparisons.

## Project isolation and recovery

The December build was checked with stored records from LLVM, Linux, Redis
and xv6. In a two-client recovery case it recovered two interrupted
publications, and a second replay left the resulting publication unchanged.
A scoped test detected no cross-project writes. New chats and chats after
compaction each received 4/4 eligible items, while resumed chats received
2/4. These checks used controlled workloads. Eight hours of routine work
by two people, real MCP integrations across tenants, and GPT-6 Luna token
savings on the December build remain unverified.

## How to evaluate a change

- Pin the executable, source, question list, model, effort and harness. Compare
  the current and candidate implementation with the same saved DB snapshot.
  Use an independent fresh control with memory disabled.
- Freeze the required originals present in the DB before reading deliveries.
  Verify each item's bytes and provenance in actual hook output before the
  deadline. Record original coverage and latency separately.
- Use the same predefined number of repetitions per arm. Count all input and
  output tokens, including cached input and failed attempts. Report seed cost
  separately and label incomplete accounting. Review answers against source
  evidence while keeping the arm labels hidden.
- Keep actual prompts, saved DBs, answers, tool output and receipts in a local
  experiment directory. Publish sanitized aggregates, pinned revisions and
  enough methodology to interpret the result.

The [two-chat example](try-it.md) and [verification checks](lean-boundaries.md#verification)
exercise new-chat delivery without depending on a stored production DB.
