# Does following recorded dependencies change first-hook evidence?

This supplementary experiment uses the pinned CPython and zlib exports and the unchanged survey prompts in the [parent study](../protocol.md). Keep its results separate from the 72 planned answer blocks. Go was used to develop the method and is excluded here.

Before acquisition, freeze the [CPython](python.json) and [zlib](zlib.json) questions, required ranges, wordings and answer checks. Question 1 is a direct lookup and question 2 requires following a behavior across two source files. A dependency in the source does not establish that a corresponding edge was captured during a chat.

1. Use the first scheduled natural seed for each project. Admit the model to the same isolated source workspace as the parent study. Freeze the initial publication and the publication after the common history survey before evaluating any of the four questions. For this experiment score only the initial snapshot. No seeding with evaluation prompts, files, commands or line numbers. Keep unavailable ranges and failed acquisitions in the report.
2. On private read-only copies compare the full product with the frozen control that supplies an empty array to the synaptic transport builder. The control preserves the rest of the graph. Run both wordings, reverse arm order on the paraphrase and retain published/acknowledged first packets, their digests, deadline and route. Per acquired seed this gives four paired queries. Use the parent study's source-grounded scorer. Separate each frozen unit into shared, full only, control only, missing in both, or absent from the snapshot. A failed hook is unscored and reported separately. Do not impute a miss or a tie. Publish the per-wording counts; paraphrases are repeats of the same required units.
3. For the first cross-file wording on CPython only, run fresh, full and without-transport once in that order regardless of the model-free outcome. Match source, prompt, model (GPT-5.6 Luna, xhigh) and head. Verify the actual first packet against the preflight. Count subsequent shell reads and inclusive tokens, then review the three shuffled answers against the frozen checks. One reviewer is preliminary. Keep acquisition costs separate. This three-answer sample cannot establish an average speedup or quality equivalence.
4. Distinguish a missing recording, a stored observation with no incoming support, and a transport or selection miss. Report only the stages that can be verified. Unverified paths remain unknown. Do not tune against these results.

## Reproduction

Create a separate grading directory for this experiment and copy the initial closed DB to `GRADE/work.egg`. Run `source_holdout freeze-natural SOURCE GRADE PROJECT_SPEC` using the JSON for the relevant project in this directory. The parent study's questions remain unchanged. For each arm, set up a private read-only client, copy the same DB to `CLIENT/work.egg`, and record the installed plugin root printed by its setup.

From the repository root, with the MiniLM CPU runtime installed, run the following. The pair runner checks the hashes of the two binaries, reconciles packets with hook receipts, verifies their DB head against the freeze, and records failed qualifications separately. The flush timing in each qualification is measured inside the hook. Live answer timings come from the client.

```sh
b="$PWD/.lake/build/bin"
benchmarks/work-reuse/transport/run-pairs.sh "$b/source_holdout" "$SOURCE" "$GRADE" \
  "$FULL_CLIENT" "$FULL_PLUGIN" "$CONTROL_CLIENT" "$CONTROL_PLUGIN" "$NEW_OUTPUT"
EGGSHELL_DATA_ROOT="$FULL_CLIENT/private" EGGSHELL_CONFIG="$FULL_CLIENT/config.toml" \
  EGGSHELL_PREFIX="$FULL_CLIENT/prefix" "$b/source_holdout" audit-transport-support \
  "$FULL_CLIENT/work.egg" "$GRADE/freeze.json"
```

The support audit reads the compatible shared index. It counts support intervals and producer rows on consumed edges that overlap a frozen alternative on the same immutable subject. It also checks whether the union of support intervals covers an entire alternative. A positive count does not prove the ranker traversed that edge. Zero counts leave other paths, coordinates and private usage edges unresolved.
