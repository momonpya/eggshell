# Two chats. Less repeated work.

[Project home](../README.md) · [Try it yourself](try-it.md) · [Evaluation](evaluation.md)

[![Animated demo of original source delivery in a new chat, the matched token comparison, and shared project memory.](assets/demo/two-chats.gif)](assets/demo/two-chats.mp4)

[Watch or download the 31-second MP4](assets/demo/two-chats.mp4).

The animated chats show what happens when the same question about ELF notes
is asked in a new chat. The code excerpts come from a recorded pyelftools
handoff and show the dispatch to `NoteSegment`, the call to `iter_notes`, and
the condition for using the `CORE` note namespace.

## The recorded pyelftools delivery

| Check | Observed result |
| --- | --- |
| Project memory | Warm before the new chat |
| Required original ranges in the first handoff | 3 / 3 |
| Semantic search | Completed |
| First prompt hook | 1.917 s |

The pyelftools case comes from the [held-out source trial](evaluation.md#evidence-delivery-on-held-out-source-tasks).
The trial used scripted hook events and did not run an answer model.
[Source revision](https://github.com/eliben/pyelftools/tree/22fc17c7635b761b1a36940b7ae3cd82ef9484b3/elftools/elf)

## Measurements shown in the video

- **Token use.** Eggshell used 70.1% fewer total tokens across 36 matched pairs.
  The masked review passed 93/108 fixed checks with Eggshell and 92/108 in fresh
  chats, with material errors in 7/36 and 4/36 answers, respectively.
  [Matched trial and answer quality](evaluation.md#matched-repetitions-and-tool-trace-audit)
- **Shared project memory.** Two automated clients on one Mac received
  496/496 required original items across nine project databases in two hours.
  The audit detected zero cross-project deliveries or writes.
  [Shared trial setup and results](evaluation.md#two-hour-shared-project-trial)
