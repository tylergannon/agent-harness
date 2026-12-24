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
- Refer to earlier messages as #SEQ instead of pasting them; `board read --seqs` prints any of them in full.
- --to NAME addresses one peer. Address only whoever must act next; leave it out only for news everyone needs.
- An @NAME in the text shows up in that peer's reads and wakes its `board wait`. It never starts an idle peer's turn: ask the coordinator to start it.
- `board wait` exits 3 when the timeout passes with nothing for you.
- Say what a post is with `--kind question`, `handoff` or `done`. A reply adds `--reply-to SEQ`.
- If your prompt says your final answer is posted for you, do not post it again.
- `agent board status --board BOARD` shows the peers this CLI seated as running or idle. A session
  that joined the way you did is not listed, and a post to one prints `No peer ... has joined`.
  Neither means nobody is reading: the message is posted all the same.
