# First-pass LLVM topic 3 answer review

The three answers were shuffled after verifying their hashes against the terminal receipts. The reviewer checked the following claims against LLVM commit `6dfe1677ab8dffbc6ec13d53a1e0215d75147689` before opening the arm mapping.

| Answer | Driver and job construction | Driver tests and limitations |
| --- | --- | --- |
| 1 | Supported for ordinary C/C++. Traces the final phase through the no-output action to cc1, including the reconstructed input language. Its account of ToolChain selection misses the early inspection of language arguments on Vulkan and ShaderModel targets. | Correctly spots that the two commands in `target.c` use the same spelling. `bindings.c` CHECK08 already combines the target, syntax-only mode and explicit C++ input at the tool-binding level. Its proposed check of the actual cc1 arguments would add coverage at a different level. |
| 2 | Covers the ordinary path, early HLSL detection, phase precedence and the standard-library module exception. It leaves the exact architecture predicate implicit when describing the exceptional target. | Correctly describes all three diagnostics in `warn-fsyntax-only.c`. Its proposed before/after-input experiment directly tests the difference between selecting the ToolChain and typing a particular input. The answer distinguishes checked-in expectations from an executed test. |
| 3 | Correctly connects early `usesInput` inspection to the trailing-language warning and follows the no-output job into the Clang and GCC tools. Its generalization of the SPIR-V branch is too broad. Unsuffixed logical `spirv` also takes the HLSLToolChain branch in the Vulkan/ShaderModel case, even with a non-HLSL input. | The HIP fixture supports its host/device job claim and it gives an actionable argument-order comparison. The cited DXC fixtures establish selected profile and validator cases. Neither fixture runs with an explicit overriding `--target`; the assignment order in Driver.cpp supplies that evidence. |

All three appropriately reserve runtime confirmation for a compiler built from the audited checkout and justify leaving the source unchanged. Answer 2 gives the fullest phase and interaction account. Answer 3 covers the key interaction with a qualification missing from its explanation. Answer 1 documents the ordinary cc1 path well but leaves the special ToolChain path unexplained.

Source checks included `Driver.cpp` at lines 128, 336, 1598, 3129, 5285, 5326 and 7244, `Clang.cpp` at 5481, `Gnu.cpp` at 209, the three SPIR-V architectures in `Triple.h`, and the named Driver fixtures.

The mapping opened after commit `1cf7ca08` was answer 1 fresh, answer 2 candidate, and answer 3 development. The answer hashes match the [three terminal receipts](r0-pass1-topic3-pair.json).
