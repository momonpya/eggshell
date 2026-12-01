# File provenance and the handoff budget

On LLVM publication 115 the reference handed over 0/7 complete topic 2 excerpts. This candidate handed over 6/7 in 17.791 seconds, with the same question, publication, nominations, ordered 321 recommendations and available canonical source index. Both ran the normal shared-source renderer. The four lines for `dumpmachine-reports-toolchain-triple` are still missing. The candidate is unadopted. [Native hook comparison](topic2.json)

A file frame lists the distinct original reads behind its selected rows. The reference charged the first selected row for every admitted read of that file, even when its rows were never chosen. This made a row more expensive as other people read different parts of the same file. The candidate charges a file header, a line and each selected read as shared cost nodes. Multiple lines sharing the same read pay its encoded size once per file. The emitted provenance format and the final whole-packet budget check are identical.

The native cost test compares the planner to the actual serializer on all 16 subsets of four observations. It covers two independent reads of the same line, two lines from one read, a second file, UTF-8 and a quoted identifier. Run `lake env lean --run tests/SelectedSourceCosts.lean`. No answering-model trial has been run for this candidate.
