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
agent board read --board BOARD --shared
agent board post --board BOARD --as ME --share FYI
agent board post --board BOARD --as ME --to NAME 'YOUR MESSAGE'
agent board wait --board BOARD --as ME --unread --timeout 5m
```

- Join once from an app. Your interactive seat gets mail without automatic turns. Timeout exits 3.
- Shared previews include directed messages. Browsing leaves your inbox alone.
- Refer to earlier messages as #SEQ instead of pasting them. `board read --seqs A,B` prints any message in full.
- Use --share for FYIs. Mail to all can wake everyone. Use --to NAME for action and bare names in prose because @NAME in mail also addresses that peer.
- Reply with the requested kind and `--reply-to SEQ`. Skip duplicate posts when the harness posts your answer.
- `agent board status --board BOARD` shows peers and runner. Leave your seat when finished.
