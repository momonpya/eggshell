# Separate publisher startup from foreground pipes

The matched topic 2 answering turn emitted its terminal usage, then the study's `egg keep` call stopped returning. The foreground child had exited. The detached publisher's fd 2 still held the write end of the pipe that the Lean caller was draining. A process sample showed the caller blocked in `IO.Process.output` → `Handle.readToEnd`. Graceful shutdown of that publisher released the pipe. The original attempt retained its terminal usage and the same study continued.

The candidate starts the publication service with all three standard descriptors detached, as the hook daemon already does. The startup lease, service readiness RPC, source durability, publication acknowledgements and shutdown protocol are unchanged.

`lake build publication_stdio_tests` builds the regression. Run the executable with `EGGSHELL_DATA_ROOT` set to a new private test directory. It starts a cold publisher under a subprocess with piped stderr and checks that the caller exits and stderr reaches EOF while the ready publisher still responds. The test asks the publisher to shut down in either outcome. This separates a completed foreground command from the lifetime of the shared service.

The native check failed on the parent with the expected open-stderr diagnosis. With the candidate it observed EOF and a successful readiness request while the publisher was live. Both test services acknowledged shutdown and released their endpoints. Peak process-family RSS was 117,120 KiB on the parent and 77,648 KiB on the candidate. Neither check invoked a model. This candidate is separate from the pinned answering runtime and remains unmerged.
