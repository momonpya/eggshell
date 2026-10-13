# Initial LLVM comparison

The candidate remains **unadopted**. These results concern the first window-
descriptor prototype, not embedding substitution of the entire production
Work/All graph.

GPT-6 Luna, xhigh, native macOS CLI `0.162.0-alpha.17.2`, independent
`--ephemeral` runs. Both arms/repetitions started from the same newly acquired,
fully committed/indexed seed snapshot and used the same source, question,
renderer and packet limits. Only the provider differed. Seed acquisition cost
was **812,439 input-plus-output tokens**, recorded separately.

| Initial topic 1 | Current total tokens | Candidate total tokens | Change |
|---|---:|---:|---:|
| Repetition 1, current then candidate | 274,048 | 217,511 | 20.6% fewer |
| Repetition 2, candidate then current | 541,670 | 502,275 | 7.3% fewer |
| Mean | 407,859 | 359,893 | 11.8% fewer |

Totals include cached input and output reasoning. This is a comparison against
the current implementation, **not a fresh-relative reduction percentage**.
It is two matched repetitions in one cell, not a stable or statistically
established overall improvement. Within-arm variation is substantial.

All four completed their hooks and publication/index queues. Exact hook
timings, original model outputs and delivery are retained in the local study
records. Packet size alone was not treated as an outcome.

Quality prevented advancement: candidate repetition 2 proposed a language
comparison using `spirv-unknown-vulkan-compute`. The relevant non-HLSL
`SPIRVToolChain` branch requires `spirv32` or `spirv64`; generic `spirv` is a
distinct architecture. The central source observation was correct, but that
proposed reproducer does not demonstrate it. No LLVM runtime pass was claimed.

The bitness guards were present in the actual initial handoff in all four
runs. Both repetitions of each arm received the same initial packet hash.
Thus the mistaken command is not explained by missing guard text, and these
samples do not isolate an algorithm-caused error from model variation or
presentation effects. No benchmark-specific repair or prompt rewrite was
introduced to make the sample pass.

The remaining five cells were not run after this quality gate. The planned
full matrix therefore remains incomplete. Production code, public README
measurements, default installation and release binaries are unchanged.

The older standalone CLI rejected `gpt-6-luna` before a model completion or
usage receipt; its local setup-failure records are retained with consumption
marked unknown. The app-bundled CLI supported the requested model. No model
substitution or credential copying was used.

See [machine-readable result](llvm-topic1-result.json) and [method](README.md).
