# LLVM topic 2 answer review, first pass and repetition

The reviewer checked three shuffled answers against LLVM `6dfe1677ab8dffbc6ec13d53a1e0215d75147689` using the criteria in `d07e11c3`. The shuffle commitment was `ca862872e527d73e5d7d6b27e9e11e67a49742485660faf985d5b56456c5fd2e`.

| Answer | Interface and downstream trace | Compatibility and rollout | Smallest discriminating test |
| --- | --- | --- | --- |
| 1 | Supported for the DXC example. Follows mode, target profile, SPIR-V triple and validator. Distinguishes the AMD offload path and identifies concrete existing driver tests. | Partial. Identifies observable compiler and linker behavior and callers such as wrappers, but gives little guidance on how to deploy a change or detect a regression. | Contradicted. The proposed explicit DXC invocation duplicates the existing test. Lit already defines `%clang_dxc` as the configured compiler with `--driver-mode=dxc`. The original answer correctly says lit was not run. |
| 2 | Partial. The mode and target path to the HLSL validator is grounded. The answer lists `getToolChain` and `getOffloadToolChain` as public C++ APIs. Both are private in the pinned `Driver.h`. `BuildCompilation` and `ParseArgStrings` are public. | Supported for DXC. Identifies the option's visibility, supported environments, target precedence, help and configuration rollout implications. | Partial. Testing leakage into normal clang is a different condition from testing valid inputs in DXC mode. The proposed CHECK omits the colon in the ordinary unknown-argument diagnostic and would need to match the actual diagnostic selected. |
| 3 | Supported. Identifies in-tree Tooling and CompilationDatabase calls, traces config and target handling to actual linker behavior, and identifies matching user and implementation documentation. The answer blurs initial CLI parsing with the later order in which arguments are merged. | Supported. Separates executable-name/config lookup from target selection and describes a concrete staged comparison with default config disabled. | Supported in intent. The existing MSVC test supplies the target on the CLI. Moving it into the configuration and checking both the cc1 triple and the translated linker argument distinguishes a different path. The proposed fixture needs its temporary directory to exist. |

Answers 2 and 3 have stronger rollout guidance than answer 1. Answer 3 has the clearest caller and regression-test evidence. None of the three explicitly discusses `-dumpmachine`. Its omission from one hook body alone does not explain these quality differences.

Source checks include `llvm/utils/lit/lit/llvm/config.py` lines 783–788, `clang/include/clang/Driver/Driver.h` lines 735–798, `clang/include/clang/Basic/DiagnosticDriverKinds.td` line 335, `clang/test/Driver/dxc_spirv.hlsl`, `clang/test/Driver/config-file.c` lines 91–107, and calls to `BuildCompilation` in `clang/lib/Tooling/Tooling.cpp` and `CompilationDatabase.cpp`. The tests proposed in the answers were assessed from source.

## Opening the labels

The review was committed in `c235bf46` before disclosure. Answer 1 was the development control, answer 2 the candidate, and answer 3 fresh. The candidate added a distinct mode-boundary test idea but misclassified two private functions as public. Fresh gave the best supported account of callers and rollout for this question.

```text
082289c56c41ee128fc6d443d94f99fb control d0c74f03bcdd7d314f84b0970e54ece8a6dc7ea1b0943d2a73f0ecfab309583a
23210552c50e47fe78472c7df3c5f4f9 candidate df69180f910ff1ab8761769d3be9a2dbb3560b3e1e7fc8f7b59fae32fc2d0591
45a1f060ce0accc0e8bce1c04a2f20d1 fresh 93cfd92b09ec40c6f5cade1f8a57fda19a147d17d8dc8872c88e6713b5bb46ae
```
