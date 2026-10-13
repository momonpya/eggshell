# Inquiry-local weighted Union experiment

This is an isolated research candidate. The installed plugin, production
Matcher, handoff prompt, packet budget, README measurements and releases are
unchanged. It is not adopted.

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

`Provider.lean` connects this kernel to MiniLM as a separate executable using
the existing search protocol. Its first experiment uses the best original
query window of each owner in a demanded pool of at most 16 owners. It computes
pair affinities only inside that pool and refines the original owner ranking.
Original query affinity breaks saturated-score ties. The existing renderer
continues to deliver original source ranges and supporting graph context.

This first provider uses window descriptors as its approximate Union operands;
it does **not** replace production Work-completion rules with embedding
equality. The generic kernel supports structured Values, but the live provider
does not yet instantiate an approximation over the full Work/All graph.
That distinction must remain explicit in any research claim.

```sh
LEAN_NUM_THREADS=2 lake build semantic_union_tests semantic_union_provider
.lake/build/bin/semantic_union_tests
lake env lean research/Audit.lean
```

The tests cover bottleneck chains, structured congruence, Exact before/after
separation, duplicate inputs, retraction, input order, and 64 exhaustive
three-node widest-path oracle cases. The axiom audit reports only the ordinary
Lean axioms `propext`, `Quot.sound` and `Classical.choice`.

`Hook.lean`, `Trial.lean` and `Study.lean` are native measurement tools. They
forward and retain exact hook events and delivered output, use GPT-6 Luna with
xhigh reasoning and `--ephemeral`, and do not copy credentials or change the
user's Codex configuration. Hook configuration and Eggshell data are scoped to
each invocation. Unknown model consumption stays unknown, not zero.

The prespecified comparison has two repetitions in each of six cells:
initial topics 1/2/3, then retained-memory topics 1/2/3. Every arm and repetition
starts from a byte-identical common committed/indexed snapshot. Only current
repetition 1 advances the canonical history. Candidate outputs never enter
later common snapshots. Each completed cell needs question-level quality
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
