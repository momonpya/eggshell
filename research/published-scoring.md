# Native scoring and original delivery on a frozen LLVM publication

This probe opens the same read-only project DB in both arms. It checks the
head digest and the three question digests against the acquisition
manifest. Before replay it resolves every audited evidence owner against
the live publication and checks the original Work identity, body digest,
character count and bound range. The fixed units are 2, 5 and 4 by topic.
The acquisition audit separately identifies required items that the seed
did not record.

The probe uses the actual UserPromptSubmit hook with the original source
workspace and a fresh chat per request. The disclosed body count is a
strict check of the frozen original occurrences. The checker matches a
rendered interval to the identical persisted body bytes, or to its
exactly decoded JSON scalar, under the recorded owner. It checks coverage
using the union of the verified intervals for that owner. It counts
neither a source location by itself nor an answer paraphrase. It runs
outside the retrieval service and supplies no expected range to it.

The measured committed seed contains 25 search owners and 1,729 indexed
windows. The catalogue read took 30 ms and read 151,815 bytes in the
preparation probe. This small owner count contains long original tool
outputs. In the first pass both main and the scoring batch candidate
completed numerical nomination in all six warm-up hooks and sent
incomplete-search notices at about 28.8 s. A 2 s worker sample on topic 1
found 753 active renderer samples, of which 694 were under preparation
of contextual support. The sample identified repeated character scans
and prefix encoding in extraction from decoded original results.

The first pass also started a ten-client comparison. Its first control
wave returned ten incomplete notices. A concurrent build was counted in
the same guard scope during the subsequent wave and the guard stopped
that run. This interrupted wave supplies no valid matched throughput or
memory comparison. Subsequent builds and recorded probes run separately.

## Reproducing the fixed-input test

Use binaries built from the two selected revisions and a local MiniLM
runtime. The source tree used in this probe was clean and at the commit
recorded by the manifest.

```sh
LEAN_NUM_THREADS=2 lake build published_scoring_probe
EGGSHELL_PREFIX="$runtime_root" HF_HUB_OFFLINE=1 .lake/build/bin/published_scoring_probe \
  "$new_scratch" "$seed" "$frozen_manifest" "$source_workspace" \
  "$control_bin" "$candidate_bin" "$models" 3
```

An optional final argument is an already prepared vector cache. The
harness always checks indexing for the frozen source windows and queries.
With an explicit reused cache it starts directly with the paired waves.
