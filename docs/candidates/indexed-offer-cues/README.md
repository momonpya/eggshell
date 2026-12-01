# Exact family lookups for evidence offers

For each excerpt considered by SharedCoverage, the parent scanned the full list of cue pieces to find base-weight credit. The native candidate groups positive base-weight pieces by family once per planning call. Each lookup then checks the actual ranges of only that family's pieces. It keeps the original global indices and their order, including duplicates and empty lookups. This index lives for one call and needs no invalidation on publication.

`baseCueTable_exact` proves for every list and family that the table returns the original filtered sequence. `indexedOfferCues_exact` proves equality after testing an excerpt's ranges. The compiler rule `problem_using_indexed_cues_compiled` proves equality of the entire optional planning problem, including failures, costs, weights, offers and ordering. The family-only bound applies to base-weight coverage. Shared-row graph bonuses still have a separate scan.

The native C emitted from 7183397c was checked at the caller and callee. In `fitHoisted` the planner calls `problemUsingIndexedCues`. That function builds `baseCueTable` once, captures it in the lookup closure and passes it to `problemWithOfferCues`. In `indexedOfferCues` the list filter consumes the hash lookup's result for the current family.

The six first-hook comparisons use the two pinned warmed LLVM publications, original questions, 120,000-character limit and no answer-model calls. Each record includes the candidate's actual stdout body digest, the parent digest and the time of each run. A single timing in each cell cannot establish tail latency or an improvement in total tokens.
