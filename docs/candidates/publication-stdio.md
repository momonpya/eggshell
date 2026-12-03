# Detach background services from foreground pipes

The matched topic 2 answering turn emitted its terminal usage, then the study's `egg keep` call stopped returning. The foreground child had exited. The detached publisher's fd 2 still held the write end of the pipe that the Lean caller was draining. A process sample showed the caller blocked in `IO.Process.output` → `Handle.readToEnd`. Graceful shutdown of that publisher released the pipe. The original attempt retained its terminal usage and the same study continued.

The numerical service also inherited stderr at startup. Its launcher exited while the live daemon held the output pipe open. The hook manager, publisher and numerical service now use one Lean launcher with all three standard descriptors detached. Service readiness and publication acknowledgements continue over their sockets.

`lake build service_stdio_tests` builds the regression. Run the executable with `EGGSHELL_DATA_ROOT` set to a new private test directory. It cold-starts the publisher and numerical service in turn, verifies that stdout and stderr reach EOF after the launcher exits, pings each still-live service and checks shutdown. The test does not load an encoder.

The publisher regression failed on its original parent. With the publisher correction applied, the expanded regression still failed on the numerical service with the open-pipe diagnosis. With the shared launcher both services passed. The targeted output-extent test on the same candidate also passed. A complete capture allowed reuse across chats. An explicitly clipped capture kept the original excerpt and let the new chat perform the read. The Lean contract audit passed. The candidate is separate from the pinned answering runtime.

The lifecycle suite now launches its stalled search through the keyed provider protocol used by the native hook. The old fixture stopped before the provider ran. Fixture teardown also shuts down the publisher before removing its private directory.
