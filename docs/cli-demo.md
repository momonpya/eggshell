# Two chats. One project memory.

[![In the first chat, Eggshell saves original source lines. In a separate chat, Eggshell sends the same lines back.](assets/demo/two-chats.webp)](assets/demo/two-chats.mp4)

[Download the 27-second MP4](assets/demo/two-chats.mp4) · [Try the exercise in Codex](try-it.md)

## What the walkthrough shows

1. **Chat 1 observes the source.** A real terminal command reads lines 15–40
   of `retry_plan.py` in the [public example project](../examples/two-chats).
   The original result is saved to the committed project database.
2. **The project DB is warm.** `egg warm` prepares the indexes and `egg doctor`
   reports the database state as `warm`.
3. **Chat 2 asks a follow-up.** It has a separate session ID and asks where
   `RETRY_MAX_ATTEMPTS` should override the settings file while `--attempts` still
   takes precedence. The first prompt hook delivers the saved code, including
   lines 36–37, before chat 2 runs a tool. `!egg graph` shows that same excerpt.

The recording uses scripted Codex hook events against a source build of
[Eggshell 401c9fa6](https://github.com/momonpya/eggshell/commit/401c9fa64a36c348d303adb41546582543d6111b).
The source excerpt and the handoff come from the terminal and actual hook output.
The recording shortens the waits, and the database-status card shows only the
relevant fields from `egg doctor`. No model ran in this walkthrough.
[Token and answer-quality measurements](evaluation.md)
