# Two chats. Less repeated work.

[Project home](../README.md) · [Try it yourself](try-it.md) · [Evaluation](evaluation.md)

[![Watch the same follow-up with an empty database and warmed project memory.](assets/demo/two-chats.webp)](assets/demo/two-chats.mp4)

[Download the 29-second video](assets/demo/two-chats.mp4).

One session reads how the sample project loads configuration and saves the
original tool output. Two independent sessions receive the same follow-up.
One starts with an empty project database. The other reads the saved project
database after `egg warm` prepares its indexes.

The recording uses the actual hook output from a source build of
[Eggshell 401c9fa6](https://github.com/momonpya/eggshell/commit/401c9fa64a36c348d303adb41546582543d6111b).
The inputs are scripted Codex hook events. The terminal excerpts omit unrelated
lines, and the pauses are shortened. No answer model ran.

## The recorded comparison

| First prompt handoff | Empty DB | Warm project DB |
| --- | ---: | ---: |
| Original line 36, the `--attempts` condition | 0 / 1 | 1 / 1 |
| Original line 37, the assignment that takes precedence | 0 / 1 | 1 / 1 |
| **Total required original lines** | **0 / 2** | **2 / 2** |

The two lines in the warm handoff match what was saved. `!egg graph` shows
those same lines with their file provenance. Both lines arrived before any
tool ran in the new chat. The [LLVM study](../README.md#evidence) reports
separate token and answer-quality measurements.

## The follow-up question

```text
Where should RETRY_MAX_ATTEMPTS override settings.json while --attempts still wins?
```

Both sessions use the same question and [public source](../examples/two-chats/retry_plan.py).
The first investigation reads that file with
`nl -ba retry_plan.py | sed -n '15,40p'`. The two lines are available in the
project’s saved observations when the warm session starts.
