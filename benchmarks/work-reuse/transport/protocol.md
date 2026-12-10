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

## Observations from the first two natural seeds

All nine distinct required source ranges were stored before qualification. The table counts a range once per wording. There were eight paired first hooks, all with a completed semantic search. Both arms used the same closed publication in each pair.

| Project and task | Full, original | Control, original | Full, paraphrase | Control, paraphrase |
| --- | ---: | ---: | ---: | ---: |
| CPython, callback | 0/1 | 1/1 | 0/1 | 1/1 |
| CPython, exception during cleanup | 0/3 | 3/3 | 0/3 | 3/3 |
| zlib, direct lookup | 1/1 | 1/1 | 0/1 | 1/1 |
| zlib, cross-file diagnosis | 4/4 | 4/4 | 4/4 | 4/4 |

The full arm delivered nine of 18 range observations and the control delivered 18. The five losing full packets contained zero bytes. The CPython shared index recorded 265 consumption facts and no support facts. zlib recorded 89 consumption facts and 15 support facts. None of the latter directly overlapped the required intervals on the same recorded subject. This small sample cannot estimate the value of other edge types or how often an empty first hook occurs in normal use.

The registered CPython answer comparison ran once. Fresh consumed 64,998 tokens and issued three shell commands. Full consumed 51,886 and issued two. The control consumed 24,345 and issued none. The initial control packet contained all three source ranges. A masked review scored 2/3, 3/3 and 2/3 checks respectively, with no material errors. Only the full answer mentioned how the original exception remained in the context. A single answer per arm and one reviewer are insufficient to rank answer quality or attribute a token difference to the mechanism. Collecting the two seeds cost 295,311 tokens, and collecting their common history extensions cost 650,953 more. These costs are separate from the three answers.

### Reproduced in the distributed macOS binary

The GitHub release archive for Apple Silicon was checked against its SHA-256 manifest. Its declared source commit `34366c04` has the same full Git tree as GitHub `main` at `2949224b`. The four CPython first hooks were replayed with this executable. Each had a fresh session, all 333 source windows prepared, six ranked owners, 265 proposed bundles and a completed semantic search. In each replay the renderer produced zero characters. The hook reported `no-new-memory` in 3.999–4.154 seconds. The same cross-file question on a writable project also returned zero characters in 4.215 seconds. The writer advanced the head after the request. Both the search receipt and its numerical partition identify the original frozen revision 7, which was used for scoring.

This is an empty first delivery with relevant source available. The experiment isolates an interaction between adding transport candidates and constructing the packet. The trace does not identify the first internal fit or rejection predicate. Keep these cases as regression inputs once used for debugging and use independent cases for new claims about retrieval quality.

[Machine-readable results, artifact digests, release replay traces and answer accounting](results.json)
