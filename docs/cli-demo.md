# Two chats. Less repeated work.

[Project home](../README.md) · [Try it yourself](try-it.md) · [Evaluation](evaluation.md)

[![A new chat receives three original source ranges for a core-dump investigation.](assets/demo/two-chats.gif)](assets/demo/two-chats.mp4)

[Download the 16-second MP4](assets/demo/two-chats.mp4).

The current Eggshell build reuses source from an earlier pyelftools survey.
A new chat asks how ELF core-dump notes are routed and decoded. The native
first-prompt hook sends the program-header dispatch, note iterator bounds,
and the condition for using the CORE note namespace.

The video replays excerpts from the actual hook output. The on-screen question
is shortened and the timing edited for readability. The gauge fills as each
verified original appears in the replay.

## The recorded delivery

| Check | Observed result |
| --- | --- |
| Project memory | Warm before the new chat |
| Required original ranges in the first handoff | 3 / 3 |
| Semantic search | Completed |
| First prompt hook | 1.917 s |

The pyelftools case comes from the [held-out source trial](evaluation.md#evidence-delivery-on-held-out-source-tasks).
The trial used scripted hook events and did not run an answer model.
[Source revision](https://github.com/eliben/pyelftools/tree/22fc17c7635b761b1a36940b7ae3cd82ef9484b3/elftools/elf)
