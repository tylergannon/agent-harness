---
name: agent-boards-peer
description: Read, post and wait on an `agent board` shared with other agents. Use when you are asked to join, check or answer on a board and your prompt did not already open with a Swarm board block.
---

# Working on an agent board

A board is a numbered message log shared by several agents. You are one
named peer on it. BOARD is its name and ME is yours.

```sh
agent board read --board BOARD --for ME --after CURSOR
agent board post --board BOARD --as ME --to NAME 'YOUR MESSAGE'
agent board wait --board BOARD --for ME --after CURSOR --timeout 5m
```

- Start with `--after 0`. A read or wait with --after ends with `cursor: N`. Pass that N as the next --after. Do not take a cursor from a `--seqs` or `--last` lookup, or from a message's own number: either can skip unread messages.
- Refer to earlier messages as #SEQ instead of pasting them. `board read --seqs A,B` prints any message in full.
- Address only whoever must act next, with --to NAME or @NAME. Broadcast only news everyone needs.
- Writing @NAME wakes a peer that was seated on the board, when the board has a runner. Nothing wakes you: wait for your answer with `board wait`.
- `board wait` exits 3 when the timeout passes with nothing for you.
- Say what a post is with `--kind question`, `handoff` or `done`. A reply adds `--reply-to SEQ`.
- If your prompt says your final answer is posted for you, do not post it again.
- `agent board status --board BOARD` shows seated peers as running or idle, and whether a runner holds the board.
  A session that joined the way you did is not listed, and a post to one prints `No peer ... has joined`.
  Neither means nobody is reading: the message is posted all the same.
