# LLVM topic 1 answer review, second pass, first repetition

The three blinded answers used question 1 and LLVM checkout `6dfe1677`. Shuffle commitment `a409185fdddbbcef50788ec7262b77199c06064a20111a1ce70ea3099d7b8e38`. The review used the predeclared topic 1 criteria, the checkout and the anonymous command receipts. No answer demonstrated the two example invocations on a compiler built from this checkout.

| Answer | Target and language behavior | Reproduction and limits | Change decision |
| --- | --- | --- | --- |
| 1 | Partial. Identifies the HLSL versus SPIR-V branch, device-library input predicate and DXIL warning. The extension and explicit language can disagree in that predicate. | Names two checked-in DXC tests with contrasting expectations and distinguishes them from an executed test. No concrete conflicting-input run. | The unchanged-tree decision is reasonable for the ordinary cases described. The cited checks leave language override ordering open. |
| 2 | Partial. Correctly traces target override and names the HLSL target checks. Its description suggests changing the Vulkan environment changes the forwarded language. The test varies the target triple and checks HLSL for the default case. | The command receipt confirms lit printed its version and failed configuration during test enumeration. The answer accurately reports that no Driver test ran. | Gives a defensible no-change decision for the tested expectations without resolving the language-ordering edge case. |
| 3 | Supported by source. Traces a trailing language argument and an overridden file extension through the unconditional `usesInput` scan and position-dependent `BuildInputs`. Identifies observable warning flags and OpenCL bitcode selection. | Supplies two concrete invocations and identifies the missing checkout-built compiler. Their outputs are predictions. The AMDGPU prediction also requires the ROCm device-library checks to pass. | The suggested change follows from the difference between the two predicates. The answer leaves binary reproduction open and respects the immutable checkout. |

Decisive locations include `clang/lib/Driver/Driver.cpp` lines 128–137, 3131–3135, 7182–7186 and 7244–7252, `ToolChains/HLSL.cpp` at line 664, `ToolChains/AMDGPU.cpp` at line 1212, and the expectations in `clang/test/Driver/{x-args.c,dxc_spirv.hlsl,dxc_fspv_extension.hlsl,target-override.c}`.

## Opening the labels

The review was committed in `7b96804f` before opening the map. Answer 1 was the candidate, answer 2 the development control, and answer 3 fresh. Both memory arms identified ordinary Driver behavior and left the option-ordering conflict unresolved. Fresh described two reproducible predictions that follow from the source. For this cell, complete delivery of the frozen evidence did not ensure the candidate used it to investigate that conflict.

```text
156f61bee67eaf21441c19e9f23b354f candidate 386404983a62a4def61a9aba9dfbdd218340a133e6e46c02d23bb26b1e50c278
4222b479be22153ca1342f341dd191f1 control 9b8668438c52871eebd441c4b7d770a7145e5d9fc8a5274eb65104029be574f2
b2000a2561d68826e42a46eac5af71e2 fresh 0a0ec200926f756341b9bac154b08792c855375c6fe5b323379bb0f94a6c465c
​```
