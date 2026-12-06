# LLVM paired review

Score anonymously before consulting token use or which runtime produced an answer. Score each item as covered and supported, covered with a mistaken or missing qualification, or absent. Check cited lines in the pinned checkout. Record contradictions separately, including a claim that tests ran when the trial did not run one. Judge each repetition on both fixed publications using the same rubric.

## 1. Driver mode, target and cache

- The driver scans the invocation for the mode before mode-dependent parsing and then attempts configuration loading. Distinguish a command-line mode selection from the executable-name default. Driver.cpp 1449–1466 and 7487–7499.
- The driver computes the target triple using the resulting argument list before obtaining the default ToolChain. Driver.cpp 1697–1700.
- The ToolChain map is keyed by the computed target string, using the arguments when constructing a new value. It is not keyed by the full argv or by arbitrary tool paths. Driver.cpp 7101–7106.
- The observable dumpmachine answer is the default ToolChain triple string. Driver.cpp 2570–2573.

## 2. clang-cl forwarding and configuration

- Initial mode is decided before primary parsing. The last explicit raw driver-mode option supplies the mode, with the executable default used when absent. Driver.cpp 1449–1466 and 7487–7499.
- Configuration is loaded after primary command-line parsing and before the pass-through phase. Configuration-head and primary CLI options are composed before forwarding; explicit config selection is taken from the primary parsed arguments. Driver.cpp 1466–1477 and 1264–1327.
- In CL mode, forwarding claims the /clang: wrapper and reparses forwarded values with UseDriverMode=false. This happens after configuration has been loaded. The pass-through scan does not reselect the primary driver mode or run a second config load. Driver.cpp 1479–1497.
- Propose a minimal observable regression test, such as a -### driver test that compares a directly supplied option with a forwarded option and distinguishes mode-specific parsing or config order. Clearly distinguish expected behavior from a test actually run.

## 3. HLSL selection and input language

- Explain the ShaderModel/Vulkan decision. SPIR-V architecture with no detected HLSL input selects SPIRVToolChain. Otherwise that switch arm selects HLSLToolChain. Avoid stating that HLSL input changes unrelated OS cases. Driver.cpp 7244–7252.
- usesInput is an any-of over input extensions and -x type spellings. It is not the final per-input classification performed by BuildInputs. Driver.cpp 128–137 and 3097–3104.
- Explain the position-dependent role of -x in BuildInputs. The warning for a trailing -x after the last input concerns the effective input type; if discussing the earlier branch heuristic, distinguish its independent scan. Driver.cpp 3129–3135 and the following input loop.
- Describe the expected result of a minimal -### or Driver test with the same target and explicit HLSL vs non-HLSL input. Clearly distinguish expected behavior from a test actually run.
