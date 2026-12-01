# Inquiry-local weighted Union experiment

This is an isolated research candidate on `semantic-union-saturation`.
Default retrieval, Matcher completion rules, handoff prompt and packet budget
are retained. The installed plugin, public README measurements and releases
are unchanged. It is not adopted.

`WeightedUnion.lean` defines graded, inquiry-local correspondence over ordinary
Eggshell Values. Embedding affinities are quantized into `Fin 1001`; they are
neither probabilities nor evidence of factual equality. At each distinct
positive input level, the existing certified congruence engine closes the
eligible Union edges. Chains use their weakest supporting edge; alternatives
use their strongest supported level. Semantic Apply arguments may participate
in congruence. Exact provenance remains protected.

The Lean contracts establish inquiry scope, input support, weakening,
max/min chaining, Exact-footprint preservation, rejection above every input
level, finite level count, and soundness/completeness of each computed layer
against its explicit congruence semantics. These contracts do not establish
natural-language equivalence, retrieval relevance or answer correctness.

`AllUnion.lean` adds correspondence of original Work decompositions. At each
threshold, both complete child sets must cover each other in the current
congruence classes before a new parent Union is justified. Child order does
not matter. Newly inferred parent correspondence can enable ancestor
correspondence. Every returned layer carries a checked congruence quotient,
input/source support and a certificate of closure over its source All pairs.
The proof is conditional on the numerical hypotheses. It does not prove that
two natural-language tasks mean the same thing.

`Completeness.lean` connects that source-All semantics to the actual quotient,
including derivations through intermediate terms outside the finite source
domain. `ScoreContract.lean` proves that a positive report is supported by a
checked layer, stays within its numerical range, and preserves Exact authority.
The successful runtime producer retains the original thresholds in descending
order; its reported value is the greatest supported threshold and cannot omit
a source-All consequence at an evaluated threshold. `Totality.lean` proves
that the actual pure producer always returns certified layers for typed
inputs: the quotient certificate succeeds, previously consumed source pairs
remain represented, and the original source-pair fuel reaches a fixed point.
This does not guarantee successful I/O, numerical encoding or wall-clock hook
completion; those remain measured integration requirements.

`FrontierOrder.lean` checks that refinement is a permutation of the observed
owner positions. It proves that every unobserved owner keeps its exact original
position. A malformed replacement cannot omit, duplicate or introduce an owner.

`Provider.lean` embeds actual Work Values and the children of original All
relations, then evaluates this graded closure. Original evidence-window
affinity remains an independent ranking signal and tie break. Embedding
correspondence supplies advisory nominations; it cannot certify an operation
as completed. The existing renderer delivers original source ranges and
supporting graph context.

The indexed protocol has an optional source-owned Work pull. Only the research
provider requests it, after sending its completed numerical observation.
`SelectedWorkPull` checks the complete original ranking, owned window
positions and exact demanded frontier before any Work reader is called.
A dependent pull type admits at most 16 distinct positions in the closed
requesting corpus; it supplies no DB path. The source
reader resolves those positions against the pinned snapshot, reads Work only,
and includes complete incident All relations. It checks reference frames and
Atom lengths before hydrating potentially large bodies. The demanded
projection allows up to 64 distinct Work Values, 16 All relations and 256 KiB
of structural content. Larger decompositions are omitted whole. A Work that
exceeds the projection budget leaves the original retrieval result intact and
records the skipped experiment; it is never reported as a negative search.
These are computation budgets, not DB or user-capacity limits. No full graph
or Outcome body is loaded to build the numerical graph.

Resource tests use a 1 GiB declared Atom with deliberately absent body chunks
and a compact repeated-reference DAG with exponential expansion. Both are
rejected using metadata only; no large body is created or expanded. The DB
frame checker bounds the expanded structural cost with memoized, saturating
arithmetic, not just the sum of distinct stored byte lengths.

The earlier window-descriptor prototype is documented separately in
`RESULTS.md`. Its model results do not apply to the new Work/All candidate.

```sh
LEAN_NUM_THREADS=2 lake build semantic_union_tests semantic_union_provider
.lake/build/bin/semantic_union_tests
lake env lean research/Audit.lean
LEAN_NUM_THREADS=2 lake build semantic_union_integration_tests
.lake/build/bin/semantic_union_integration_tests
```

The tests cover bottleneck chains, structured congruence, Exact before/after
separation, duplicate inputs, retraction, input order, 64 exhaustive three-node
widest-path oracle cases, source All bottlenecks, ancestor activation,
unordered child sets, missing children/source relations, and rejected
foreign/duplicate/unbounded Work pulls. The axiom audit reports only the
ordinary Lean axioms `propext`, `Quot.sound` and `Classical.choice`.

The native integration fixture publishes original Work, Outcome and All values
in a real page DB, then uses `SelectedWorkPull` and the production source-owned
reader. The inferred parent correspondence has the weakest supporting child
score; an unmatched original child prevents it. The authoritative head remains
byte-identical. Its affinities are explicit test inputs, not measured embedding
quality or model-token evidence.

`GraphProbe.lean` exercises indexed search through actual handoff rendering
on an unchanged source DB. It retains the exact packet and head hash. An
incomplete-search notice is a failed probe, not a fast successful search.

`Hook.lean`, `Trial.lean` and `Study.lean` are native measurement tools. They
forward and retain exact hook events and delivered output, use GPT-6 Luna with
xhigh reasoning and `--ephemeral`, and do not copy credentials or change the
user's Codex configuration. Hook configuration and Eggshell data are scoped to
each invocation. Unknown model consumption stays unknown, not zero.

The comparison has two prespecified repetitions in each of six cells:
initial topics 1/2/3, then retained-memory topics 1/2/3. Every arm and repetition
starts from a byte-identical common committed/indexed snapshot. Only current
outputs advance the canonical history; candidate outputs never enter later
common snapshots. The original rule used current repetition 1. Before topic 2,
the recorded protocol was amended to use the first quality-accepted current
output among the same two measured repetitions, because repetition 1 contained
an invalid reproducer. All of its consumption stays in the result; no extra
trial or token-based selection was used. This amendment limits the study's
strict preregistration claim. Each completed cell needs question-level quality
review before advancing. Raw input plus output, cached input, all failed
attempts, actual delivery, readiness and deadlines are retained. Seed
acquisition is recorded separately.

Example, after preparing a completed seed and the protocol/questions:

```sh
LEAN_NUM_THREADS=2 lake build semantic_union_hook semantic_union_trial semantic_union_study
.lake/build/bin/semantic_union_study STUDY_ROOT LLVM_SOURCE initial-topic1
```

Official native hook configuration:
[Codex hooks](https://learn.chatgpt.com/docs/hooks).

Offline search ordering and character counts are diagnostic evidence only.
They are not model-token savings or an adoption decision. A candidate that
does not improve total model tokens with maintained quality and completed
hooks remains unadopted.
