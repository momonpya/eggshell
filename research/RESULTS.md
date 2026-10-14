# Latest source Work/All comparison

The source-backed, observed-frontier candidate was measured in all six cells:
initial topics 1/2/3, followed by retained-memory topics 1/2/3. Each cell has two
balanced repetitions per arm, for **24 completed native GPT-6 Luna xhigh
trials**. All arms/repetitions within a cell used the same committed/indexed
snapshot, source, question, shared hook engine, renderer and packet budget.
Only the numerical provider differed. The runtime was frozen at `39adbe5`;
later proof and integration-test commits did not change its scoring code.

| Cell | Repetition | Current total tokens | Candidate total tokens |
|---|---:|---:|---:|
| Initial topic 1 | 1 | 575,506 | 274,256 |
| Initial topic 1 | 2 | 363,983 | 108,510 |
| Initial topic 2 | 1 | 180,376 | 181,439 |
| Initial topic 2 | 2 | 382,165 | 173,135 |
| Initial topic 3 | 1 | 1,562,219 | 972,174 |
| Initial topic 3 | 2 | 944,939 | 988,516 |
| Retained topic 1 | 1 | 51,817 | 54,361 |
| Retained topic 1 | 2 | 55,651 | 606,455 |
| Retained topic 2 | 1 | 105,551 | 53,348 |
| Retained topic 2 | 2 | 55,837 | 166,659 |
| Retained topic 3 | 1 | 53,087 | 53,090 |
| Retained topic 3 | 2 | 52,923 | 108,312 |

| Cell | Current mean | Candidate mean | Candidate change |
|---|---:|---:|---:|
| Initial topic 1 | 469,744.5 | 191,383 | 59.3% fewer |
| Initial topic 2 | 281,270.5 | 177,287 | 37.0% fewer |
| Initial topic 3 | 1,253,579 | 980,345 | 21.8% fewer |
| Retained topic 1 | 53,734 | 330,408 | 514.9% more |
| Retained topic 2 | 80,694 | 110,003.5 | 36.3% more |
| Retained topic 3 | 53,005 | 80,701 | 52.3% more |

The candidate remains **unadopted**. It fails the per-cell improvement gate in
all three retained-memory cells. These percentages compare candidate with
current, **not with fresh**. Initial-cell means and an overall aggregate cannot
hide retained-cell regressions or opposite-direction paired differences. Two
repetitions per cell are a diagnostic comparison, not statistical evidence of
stable superiority or proof that the implementation caused every difference.

Input plus output includes cached input, output reasoning and the wrong-answer
trial. The existing seed acquisition cost is **812,439 tokens**, separate from
the follow-up comparison; no new seed was acquired for this matrix. Earlier
setup attempts with unknown consumption and other runtime revisions remain
separate and do not support an all-attempt inclusive improvement claim.

All 24 trials completed publication/indexing with zero pending items. Every
recorded hook returned successfully within its event deadline; the longest was
**22.990 seconds**. No observed owner outside the structural frontier moved.
The initial packet was identical across all four trials in five cells.
Retained topic 1 had one packet per arm, identical within each arm: one search
entry label, graph presentation/order and one source-line window differed.
Both packets retained 25 supporting-evidence blocks and nearly the same byte
length. The 606,455-token candidate run performed eight distinct read-only
commands and investigated an additional `.hlsl`/`-x c` case. No large evidence
omission or hook failure was found to explain it. Presentation effects and
model variance remain causally unresolved.

Every answer was read against the fixed source. Current initial-topic-1
repetition 1 proposed an invalid generic-`spirv` language contrast. Before
topic 2, the protocol was explicitly amended to continue from current
repetition 2, the first correct current answer among the same two measured
trials. Its selection was based on correctness, not tokens. The wrong answer's
cost stays included. Candidate outputs never entered the common history.
This amendment limits a strict preregistration claim. Other answers covered
the requested source-level questions; prose guard abbreviations remain noted
in the reviews. No executed LLVM compiler-test pass is claimed.

Native traces contain **zero additional parent Unions through All inference**.
The weighted All producer has support/completeness/totality proofs and is
exercised through original source All relations in the native DB integration
fixture. Its independent benefit is not established by this LLVM experiment.
Weighted Work correspondence and original evidence-window affinity can affect
later nominations and ordering; those effects are not isolated from divergent
model actions by the present samples.

See [all trials, protocol, delivery and decision](llvm-six-cell-result.json).
Raw model events, answers, hook input/output, numerical/source-graph traces and
frozen snapshots remain under `.lake/semantic-union/native-validation`.
Public README measurements, installed defaults and release binaries are
unchanged.

## Earlier window-descriptor comparison

The candidate remains **unadopted**. These results concern the first window-
descriptor prototype, not embedding substitution of the entire production
Work/All graph.

GPT-6 Luna, xhigh, native macOS CLI `0.162.0-alpha.17.2`, independent
`--ephemeral` runs. Both arms/repetitions started from the same newly acquired,
fully committed/indexed seed snapshot and used the same source, question,
renderer and packet limits. Only the provider differed. Seed acquisition cost
was **812,439 input-plus-output tokens**, recorded separately.

| Initial topic 1 | Current total tokens | Candidate total tokens | Change |
|---|---:|---:|---:|
| Repetition 1, current then candidate | 274,048 | 217,511 | 20.6% fewer |
| Repetition 2, candidate then current | 541,670 | 502,275 | 7.3% fewer |
| Mean | 407,859 | 359,893 | 11.8% fewer |

Totals include cached input and output reasoning. This is a comparison against
the current implementation, **not a fresh-relative reduction percentage**.
It is two matched repetitions in one cell, not a stable or statistically
established overall improvement. Within-arm variation is substantial.

All four completed their hooks and publication/index queues. Exact hook
timings, original model outputs and delivery are retained in the local study
records. Packet size alone was not treated as an outcome.

Quality prevented advancement: candidate repetition 2 proposed a language
comparison using `spirv-unknown-vulkan-compute`. The relevant non-HLSL
`SPIRVToolChain` branch requires `spirv32` or `spirv64`; generic `spirv` is a
distinct architecture. The central source observation was correct, but that
proposed reproducer does not demonstrate it. No LLVM runtime pass was claimed.

The bitness guards were present in the actual initial handoff in all four
runs. Both repetitions of each arm received the same initial packet hash.
Thus the mistaken command is not explained by missing guard text, and these
samples do not isolate an algorithm-caused error from model variation or
presentation effects. No benchmark-specific repair or prompt rewrite was
introduced to make the sample pass.

The remaining five cells were not run after this quality gate. The planned
full matrix therefore remains incomplete. Production code, public README
measurements, default installation and release binaries are unchanged.

The older standalone CLI rejected `gpt-6-luna` before a model completion or
usage receipt; its local setup-failure records are retained with consumption
marked unknown. The app-bundled CLI supported the requested model. No model
substitution or credential copying was used.

See [machine-readable result](llvm-topic1-result.json) and [method](README.md).

## Source Work/All candidate

The next candidate uses actual Work and complete source All relations. It was
compared on the same completed seed, source, question, model and harness with
two repetitions per arm, reversing the arm order in repetition 2.

| Initial topic 1 | Current total tokens | Candidate total tokens | Candidate change |
|---|---:|---:|---:|
| Repetition 1 | 160,193 | 471,453 | 194.3% more |
| Repetition 2 | 549,010 | 234,884 | 57.2% fewer |
| Mean | 354,601.5 | 353,168.5 | 0.4% fewer |

These are completed-trial input-plus-output totals including cached input.
They do **not** establish improvement: differences reverse across repetitions
and are much larger than the mean difference. The native initial hook output
was byte-identical in all four runs. Candidate traces report no change of
nominated owner sets and zero additional parent Unions through All inference.
Whole-Work affinities did raise some scores; ranking/presentation effects on
later requests are not isolated from divergent model actions by these samples.

Read-only vertical probes exercised 14 Work Values / 13 original All relations
from the seed, and 22 Work Values / 16 All relations after topic 1. The
two-phase source protocol subsequently reproduced the same seed packet in
13.6 seconds. These are local probes, not a general latency guarantee.

One earlier setup attempt supplied relative paths to a CLI that changes its
working directory. Hooks rejected the data root, and the attempt was stopped.
Its records are retained; it produced no usage receipt, so its model cost is
**unknown**, not zero. The corrected harness resolves absolute paths and
checks the isolated read/write configuration before starting the model.
Consequently, an all-attempt inclusive improvement cannot be claimed either.

The typed phase-two observation and metadata resource guards were completed
after the four model trials; the scoring rule was retained, and the unchanged
seed packet was checked again. The full initial/retained topics 1/2/3 matrix
has not been completed for this revision. The candidate remains unadopted.

The weighted kernel tests, metadata resource tests, axiom audit, production
contract audit and native lifecycle suite passed. The legacy search-golden
test did not pass: its lexical fixture expects only `related`, while the
current provider also emits `ranked`. The provider, rank implementation and
fixture used by that failure are unchanged from the current main revision;
this is not presented as a passing full search suite.

See [completed-trial record](llvm-work-all-topic1-result.json). Raw packets,
hook events, source/CLI/binary hashes, model answers and readiness receipts
are retained under the local `.lake/semantic-union` experiment directory.

## Observed-frontier ordering correction

A later four-trial diagnostic uses the frozen initial-topic-2 snapshot after
correcting a global re-fusion bug. The old candidate could move an owner that
was outside its observed Work graph. Refinement now carries a checked
permutation and preserves the exact positions of unobserved owners.

| Initial topic 2 diagnostic | Current total tokens | Candidate total tokens | Candidate change |
|---|---:|---:|---:|
| Repetition 1 | 628,009 | 449,822 | 28.4% fewer |
| Repetition 2 | 270,379 | 558,048 | 106.4% more |
| Mean | 449,194 | 503,935 | 12.2% more |

The ordering defect was absent in every recorded candidate response. The
initial native hook packet was identical in all four trials. Later requests
changed rankings and nominations; no additional parent Union through All was
needed in this snapshot. All four completed publication/indexing and hooks;
the largest observed hook time was 16.331 seconds. Source-based answers covered
the API, configuration, callers/documentation and a same-Driver additional test.
No executed LLVM test pass was claimed.

This diagnostic does **not** justify adoption. Opposite-direction paired
differences do not identify model variance or later ordering as the cause of
the mean difference. It is also not a completed initial/retained six-cell
comparison. A separate full matrix uses this fixed runtime revision; earlier
candidate revisions and this diagnostic cannot be pooled into that result.

See [diagnostic record](llvm-frontier-topic2-result.json).
