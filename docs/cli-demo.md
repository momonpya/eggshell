# Two chats. Less repeated work.

[Project home](../README.md) · [Try it yourself](try-it.md) · [Evaluation](evaluation.md)

[![Recorded Codex comparison showing the original Clang evidence arriving in a new chat.](assets/demo/two-chats.gif)](assets/demo/two-chats.mp4)

[Download the 18-second MP4](assets/demo/two-chats.mp4).

One Codex chat investigated Clang’s host toolchain selection. Two independent
chats then received the same follow-up. The fresh chat searched the source to
establish the selection order. The Eggshell chat received the earlier ordering
evidence in its first handoff.

The clip re-edits excerpts from one earlier native Codex CLI comparison
with GPT-5.6 Luna at xhigh. It focuses on source lookup and the first handoff.
The timings are edited for readability. The totals below are the recorded
input and output token counts, including cached input.

## The recorded comparison

| Work | Fresh + fresh | Fresh + Eggshell |
| --- | ---: | ---: |
| Shared first investigation | 835,305 | 835,305 |
| Second-chat follow-up | 1,074,497 | 195,368 |
| Both chats | 1,909,802 | 1,030,673 |

The follow-up used **81.8% fewer tokens**, and both chats together used
**46.0% fewer** when the same first investigation was charged to both routes.
Both answers passed five static source review criteria. A single reviewer
checked one recorded pair without blinding or LLVM runtime tests.
[Recorded measurements](https://github.com/momonpya/eggshell/blob/66e884b4/docs/benchmarks/cli-demo.json)

## The follow-up question

The two new chats answered whether an architecture-scoped
`-Xarch_*` flag can change Clang’s already-selected host toolchain
in the way a direct `-target`, `-m32`, or `-m64` flag can. The handoff brought
in the relationship between host toolchain lookup and later argument expansion.
[Fixed LLVM source snapshot](https://github.com/llvm/llvm-project/tree/6dfe1677ab8dffbc6ec13d53a1e0215d75147689)
