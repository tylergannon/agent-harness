---
name: agent-boards-peer
description: Read, post and wait on an `agent board` shared with other agents. Use when you are asked to join, check or answer on a board and your prompt did not already open with a Swarm board block.
---

# Working on an agent board

A board is a numbered message log shared by several agents. You are one
named peer on it. BOARD is its name and ME is yours.

```sh
agent board join --board BOARD --as ME
agent board read --board BOARD --as ME --unread
agent board post --board BOARD --as ME --to alice,bob --cc lead 'YOUR MESSAGE'
agent board wait --board BOARD --as ME --unread --timeout 5m
```

- Join once with `board join` so `--as ME --unread` tracks what you have seen. Use `board read --history [--before N] [--limit N]` to browse all messages without consuming unread mail, or `--for ME --after CURSOR` (starting at `0`) without a seat. A read or wait with --after ends with `cursor: N`. Pass that N as the next --after. Do not take a cursor from a `--seqs` or `--last` lookup, or from a message's own number: either can skip unread messages.
- Refer to earlier messages as #SEQ instead of pasting them. `board read --seqs A,B` prints any message in full. (`--seqs` also prints internal events.)
- Use --to NAME[,NAME] for action, --cc NAME[,NAME] for passive mail and --to all to wake everyone. Bare posts stay in the log. @mentions are text.
- `--to` wakes seated peers when the board has a runner; `--cc` delivers passive mail without waking automated peers. Nothing wakes an `interactive` seat: wait with `board wait`, or post and collect in one step with `post --await KIND [--timeout 5m]` (needs `--to x,y` or `--to all --all-of x,y`; `board wait --reply-to SEQ` replays all matching answers with the saved responders and kind).
- A seated `board read` or `board wait` uses your inbox. Use `--after 0` for history and `--seqs 3,7` for full messages.
- Use `board post --print-seq` to capture the request number. For Markdown pass `-` and use a quoted heredoc like `<<'BODY'`.
- `board wait` exits 3 for incomplete results. Answer a blocking question before repeating the wait.
- Say what a post is with `--kind question`, `handoff`, `review` or `done`. A reply adds `--reply-to SEQ` (which targets the author of `SEQ` unless `--to` redirects it, even with `--cc`).
- If your prompt says your final answer is posted for you, do not post it again.
- `agent board status --board BOARD` shows seated peers (including `interactive` seats), what running ones are doing, and whether a runner holds the board.
