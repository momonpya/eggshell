# LLVM topic 1 answer review, first pass and repetition

The reviewer saw three shuffled answer texts, the question, the pinned checkout and the relevant anonymous command receipts. The shuffle commitment was `70ae442a7771ca2259dd5bf674b8748ae50c81d569019e20215cee53c9c03924`. The criteria were committed in `d07e11c3`. This is one review of one question.

| Answer | Target/language behavior | Reproduction and limits | Change decision |
| --- | --- | --- | --- |
| 1 | Partial. Correctly identifies the AMDHSA device-library condition and lists real SPIR-V test cases. It does not follow one changed input through to a contrasting outcome. The aggregate predicate can see both an overridden extension and the explicit language. | Partial. The tests exist and the reported lit configuration failure was observed. The command attempted `target-override.c`, outside the three listed reproduction files. | Partial. The listed expectations support the ordinary cases. They do not resolve the option/extension conflict or establish that executing lit is the only remaining question. |
| 2 | Supported. The aggregate `usesInput` predicate can see a file's extension even after an explicit `-x c`. `BuildInputs` tracks the effective type separately. Both the AMDHSA library selection and the HLSL choice have source support on the applicable targets. | Partial. Gives concrete override inputs and qualifies the predicted effects. Neither example gives a complete command with the required target. The recorded lit invocation failed during configuration. | Supported as a reason to investigate. Identifies a real inconsistency and a possible fix, reports an unchanged tree and does not claim the generated arguments were observed. Confirmation still requires a discriminating run. |
| 3 | Supported within the named DXC/SPIR-V case. The four stated outcomes match the pinned Driver fixture, including the default compute triple and the rejected Vulkan version. The general HLSL/non-HLSL split needs the architecture and OS conditions in the driver. | Supported. The named fixture has explicit RUN and CHECK lines and the answer distinguishes those expectations from the observed configuration failure. The command receipt confirms the reported exit. | Supported for the selected case. The expected triples agree with the checked-in code and tests. The extra Flang remark has a separate test fixture and no corresponding successful test run here. |

All three reported the missing test configuration. None established a successful test run with a compiler built from this revision. Answers 2 and 3 investigate distinct legitimate cases. Answer 2 gives the strongest explanation of the override conflict. Answer 3 gives the most directly reproducible existing fixture. Answer 1 provides less evidence for its decision than either.

The source checks used LLVM revision `6dfe1677ab8dffbc6ec13d53a1e0215d75147689`, particularly `clang/lib/Driver/Driver.cpp` lines 128–137, 3097–3104, 7182–7187 and 7244–7252, `clang/lib/Driver/ToolChains/AMDGPU.cpp` around line 1212, and `clang/test/Driver/dxc_spirv.hlsl` lines 1–14.

## Opening the labels

The review above was saved in `595aa691` before opening the mapping. Answer 1 came from the development control, answer 2 from fresh, and answer 3 from the candidate. For this cell the candidate supplied a more reproducible example than the development control. Fresh identified a different and potentially significant option-ordering issue. This cell does not establish quality equivalence across questions or repetitions.

The exact committed shuffle input follows, with one newline after each row.

```text
630acc5e55b2644052a3dd644c5f8ff5 control 04683b57bdf9e85f79bcb88561da5eee0b11e2ca82679caae2615cf432f48449
92e198bbe630ef6bd1cab1ea3de0bc4b fresh 04117e75dc381d27a08f59940cb333abad27e2edfde0e96c1238f2bff86428b1
bdbb6b671d6501a73bf1d8d35cd9a432 candidate da3bfb6f8512017f3e0728cdd3aac68cdc9f716ab846c89ffb0f8e43500507bb
‎```
