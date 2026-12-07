# Evaluation

The [two-chat video](cli-demo.md) shows a separate historical Codex CLI
comparison. The same LLVM follow-up used 1,074,497 tokens from a fresh chat
and 195,368 from a chat using Eggshell. The video reports one recorded pair.

## New chats and accumulated history

The [October 2026 LLVM study](../README.md#evidence) measured Eggshell
[237058c](https://github.com/momonpya/eggshell/commit/237058c) with GPT-6 Luna
at xhigh effort. Three fresh chats established the references, one per question.
One new seed supplied the first pass through the three questions. A second pass
reused the accumulated work. All seven memory-side chats completed. Across the
three questions the observed reduction was 76.0% on the first pass and 96.4%
on the second. The seed cost 766,235 tokens. The README records each question's
totals, the source revision, and the limits of the static answer review.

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
- For a generalization claim, freeze a separate set of tasks and their eligible
  original evidence before inspecting delivery. Include workloads outside the
  LLVM development topics, such as dump analysis and multi-version source work.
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
