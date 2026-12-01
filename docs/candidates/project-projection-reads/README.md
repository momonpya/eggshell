# Reading warmed projections across projects

A reader of a shared project can have newer numerical rows in its private cache while the shared matrix still has valid rows from an earlier publication. At `dfce55c1`, opening that shared matrix was sufficient for the scorer to commit to it for the entire DB. A missing row could consequently make semantic discovery fail for every DB in the request. The candidate looks up each window in the shared matrix and consults the same owner's private matrix on an absent key. Each frame pins the layers it uses. Row decoding, chunk validation and committed-prefix checks still run. No query is embedded into a shared DB.

## Experiment

The fixture records actual reads of Clang's trailing-language diagnostic and LLD's option push/pop handling from LLVM commit `6dfe1677ab8dffbc6ec13d53a1e0215d75147689`. Each project gets its own DB. Both projects publish and warm a file header, then publish the later operation. The publisher warms the new Clang revision. A separate reader warms the new LLD revision privately. The LLD shared matrix has 4 rows and the private matrix has 9. An independent read of each committed graph checks the expected source strings before any hook runs. The fixture contains two original code ranges with eight checked strings in total.

The control and candidate use the same source, DB snapshots, pristine reader cache, MiniLM assets, configuration, executable path and session identifiers. Each arm starts a separate chat per question. The two-DB question is also asked with reversed DB order. Each result checks the returned JSON against the publication receipt and its SHA-256. Single-project questions check that the other project's lines and path stay out of the body. Hashes of all 58 shared DB files agree before and after every run.

| Read selection | Source strings in control | Source strings in candidate | Candidate hook in two repetitions |
| --- | --- | --- | --- |
| Clang | 3/3 | 3/3 | 1.857 s, 1.616 s |
| LLD | 0/5 | 5/5 | 0.740 s, 0.731 s |
| Clang, LLD | 0/8 | 8/8 | 0.772 s, 0.765 s |
| LLD, Clang | 0/8 | 8/8 | 0.747 s, 0.749 s |

The control completed semantic search only on Clang. The candidate completed on all eight prompts with zero warm requests. A separate run removed filesystem write permission from both DB trees for both executables. All four coverage results repeated, with candidate times of 1.604 s, 0.735 s, 0.775 s and 0.743 s. The small corpus measures one read-path regression. The two repetitions are independent reader resets, not successive rounds of the README benchmark. Answer-model token savings, answer quality and concurrent team throughput remain unmeasured.

## Reproduction

Build `eggshell` at the control revision, retain that executable and build `eggshell project_read_trial` at the candidate revision with Lake. Put the control executable at a stable absolute path. The prefix needs the installed CPU MiniLM runtime and the pinned model files. With the specified LLVM checkout and a new temporary fixture directory, run the native harness as follows.

```sh
export EGGSHELL_DATA_ROOT="$fixture/private" EGGSHELL_PREFIX="$prefix"
export HF_HUB_OFFLINE=1 OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 VECLIB_MAXIMUM_THREADS=1
project_read_trial seed "$fixture" "$exe" "$prefix" "$llvm"
cp -R "$fixture/reader" "$pristine"
project_read_trial control "$fixture" "$exe" "$prefix" "$llvm"
mv "$fixture/reader" "$control_receipts"
cp -R "$pristine" "$fixture/reader"
cp "$candidate" "$exe"
project_read_trial candidate "$fixture" "$exe" "$prefix" "$llvm"
```

Use separate reader and publisher data roots as in the harness. A shared data root can retain a previously registered writable index target, whose background repair can mask the missing-row condition. The [results](results.json) identify both binaries, the two source heads, all 24 hook receipts, elapsed times and unique [delivered bodies](bodies).
