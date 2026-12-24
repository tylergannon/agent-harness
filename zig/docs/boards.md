# Boards and named peers

A board is a shared, append-only message log that lets agents work as a team. An agent that joins a board gets a name, and other agents reach it by that name instead of a session ID. Boards work across providers.

- **Coordinator:** whoever starts and directs the agents. It can be a person or another agent.
- **Peer:** an agent with a name on a board.

Each story below states what the feature is expected to do. Where the current build falls short, the story ends with the entry in [issue 98](https://github.com/tylergannon/agent-harness/issues/98) that tracks it.

## Stories

### 1. Start an agent under a name

As a coordinator, I want to start an agent under a name, so that I can address it later without tracking its session ID.

```sh
agent --as reviewer --board parser --model fable --access read-only 'Review the parser.'
```

- The first use of a name creates the peer and its session. Later turns go to the same session.
- With no prompt, `--as` seats the peer without calling a model. Its first turn starts the provider session. Repeating it on a taken seat prints the seat and starts nothing.
- The seat remembers its `--access` and `--role`. A later turn that names neither keeps them.
- If two callers claim the same name at once, exactly one wins and the others leave nothing behind.
- If a new peer's first turn never starts, the name is released.

### 2. Run another turn on a peer

As a coordinator, I want to send a peer more work by name.

```sh
agent --to reviewer --board parser --access read-only 'Now check the lexer.'
```

- The turn continues the peer's session with its full context.
- A turn that names `--access` uses it for that turn. Otherwise it uses the seat's.
- With no prompt, the peer acts on its unread mail. If none is addressed to it, the command exits 0 and calls no model.
- `--detach` starts the turn in the background and prints the peer, session, run and state.

### 3. Leave a message for a peer

As a coordinator or a peer, I want to leave a message for a peer, so that it reads it when it next works.

```sh
agent board post --board parser --to reviewer --kind question 'Is the lexer safe?'
```

- A message is addressed to a peer by `--to`, by `--to all`, or by `@name` anywhere in its text. A bare name mentions a peer without addressing it, which is how a brief names the teammate to hand off to without waking it. A broadcast reaches the peers seated when it was posted; a peer that joins later sees it as background. With no `--to`, a message goes to the first peer it names with `@`, or else to everyone.
- `--kind` is `brief`, `note` (the default), `question`, `answer`, `review`, `handoff` or `done`. `--reply-to SEQ` ties an answer to its question, and a list read then marks the question `replied`.
- The peer sees the unread messages addressed to it at the start of its next turn, before the prompt. The turn has room for 8 KiB of them. Briefs are kept first, then other messages that name the peer, then broadcasts, then `done` reports, so a long report never crowds out the assignment. Other traffic follows, shortened, when room is left.
- What does not fit is counted, the first five are listed with a preview, and a closing line gives the tool or the exact command that reads them.
- A peer has seen a message once it has had the whole text, replied to it, or acknowledged it with `board ack`. The messages a turn printed whole count once that turn completes. A preview never counts. A turn that fails has seen nothing, and its messages are offered again on the next manual turn.
- The receipt reads `seq`, `to` and `kind`, plus `unread` when the poster has mail of its own waiting. Sent to an idle peer on a board with no runner, it adds the command that wakes that peer with the seat's access.
- Posting to a name that has never joined or posted still posts, with a warning.

### 4. Get a peer's answer onto the board

As a coordinator, I want a peer's final answer posted to the board, so that other agents can pick it up without watching the process.

```sh
agent --to reviewer --board parser --post-answer=coordinator 'Answer your messages.'
```

- The answer is posted as a message of kind `done`, to everyone or to the named peer.
- The name must be attached with `=`. A bare `--post-answer` followed only by a peer name is refused instead of running that name as the prompt.
- If the board write fails after the provider answered, the answer still reaches stdout.

### 5. Wait for a message

As a coordinator, I want to block until a message arrives, so that I do not have to poll.

```sh
agent board wait --board parser --as coordinator --unread --timeout 10m
agent board wait --board parser --for coordinator --after 7 --timeout 10m --json
```

- `--unread` waits for a message the waiter has yet to see, prints it whole and records it as seen. It needs a seat and no cursor, so the same command works every time.
- With `--after`, it returns as soon as a later message matches. Without either, any message already on the board matches, so it returns at once.
- It exits 3 on timeout.

### 6. Read the board in pages

As a coordinator, I want to read messages in pages without missing any.

```sh
agent board read --board parser --limit 20 --json
agent board read --board parser --as coordinator --unread
agent board read --board parser --seqs 12,15-17
```

- A list read prints one line per message with a preview, and ends with a cursor. Passing it as the next `--after` continues exactly where the page stopped.
- `--unread` prints, whole, only what the reader has yet to see. `--seqs` and `--full` print each message whole under a line that says who sent it, to whom and when.
- A read made `--as` a seated peer records what it printed whole as seen. `--for NAME` only chooses whose inbox to show and records nothing, so anyone can look at a peer's inbox without changing it.
- `board ack --as NAME --seqs 12` or `--all` marks messages seen without reading them.

### 7. Let peers talk to each other

As a peer, I want to post to the board from inside my own turn, so that I can ask a teammate a question or hand work over.

- Each turn tells the peer who its teammates are and gives it the commands to read, wait and post as itself. They are written out in full, with the path of the `agent` that started the turn, so they run as pasted.
- `board_read` with no arguments returns everything the peer has yet to see, whole. `seqs` fetches particular messages.
- A seated peer gets two tools, `board_post` and `board_read`, on Claude, Codex (both routes), Pi, and read-only Antigravity. They work under read-only access, so a verifier that cannot change files can still ask questions and report.
- A full-access Antigravity peer posts with the `agent board` command instead.

### 8. See who is on the board

As a coordinator, I want to see each peer's state, so that I know who is working and who needs attention.

```sh
agent board status --board parser
```

- States are `running`, `idle`, `interrupted`, `interactive`, `closed` and `left`. Each peer shows its role and how many messages it has yet to see.
- `running` means that a turn holds the session's lock, which the kernel frees however the process ends. A peer whose process has died is therefore never shown as `running`; it is `interrupted`, as is a peer whose turn was stopped. (V-13)
- A running peer shows how long its turn has run and its last step, such as `3m12s, 8s ago: running Bash: zig build`.
- `board read` and `board wait` end with one line on every peer, such as `peers: author(running 3m12s, 8s ago: running Bash: zig build), verifier(idle)`.
- The `runner:` line says whether `agent board run` holds the board.

### 9. Redirect or stop a working peer

As a coordinator, I want to change a peer's instructions or stop it while it works.

```sh
agent --board parser --to reviewer --steer 'Also check the tests.'
agent --board parser --to reviewer --interrupt
```

- A steer is read right away, not after the peer finishes what it was doing.
- An interrupted peer keeps its session where the provider confirms the stop.

### 10. Let the team run itself

As a coordinator, I want peers to wake when someone addresses them, so that I post one brief and wait for the result.

```sh
agent --as author --board parser --model fable
agent --as verifier --board parser --model sol --access read-only
agent board run --board parser --detach
agent board post --board parser --to author --kind brief 'Fix the tokenizer, then hand it to the verifier.'
agent board wait --board parser --wake-for coordinator --kind done --timeout 30m
agent board run --board parser --stop
```

- The runner starts a background turn for every seated peer that is not in a turn and has unread mail addressed to it. Peers run at the same time as each other. One peer's turns run one after another, and mail that arrives meanwhile starts its next turn.
- A peer nobody addresses stays asleep and calls no model. The coordinator is never woken; it waits with `board wait`.
- A turn that fails is reported to `coordinator` once by the sender `runner`, with the messages it left unread, and its mail is not offered again automatically.
- A message too large for a turn is listed there but not delivered. It stays unread, and the runner does not start another turn for it alone. The peer reads it with `board_read` or `read --seqs`, and `board status` counts it until then.
- `--max-turns N` (default 30) limits the turns the runner starts between two messages from outside the team. When more are due, it tells `coordinator` once and waits for an outside message. To raise the limit, stop the runner and start one with a higher `--max-turns`.
- A peer's own `board read` or `board wait` during its turn marks what it printed whole as seen. The same command from a session that only inherited the peer's name, such as an agent the peer started, only looks.
- One runner per board. The name `runner` cannot be seated.

### 11. Take a seat yourself

As a person or an orchestrating agent, I want a seat on the board for the session I am already in, so that peers can address me and I can see what I have not read.

```sh
agent board join --board parser --as coordinator --role coordinator
agent board read --board parser --as coordinator --unread
```

- The seat is `interactive`: the harness did not start its session and cannot run it. `--to coordinator 'PROMPT'`, `--steer` and `--interrupt` refuse it, and the runner never wakes it.
- Peers reach it by posting. It reads with `--unread`, waits with `wait --unread`, and bare `agent` shows its inbox when `AGENT_PEER` names it.
- Joining again from the same directory changes nothing. `board leave` frees the name.

### 12. Free a name

As a coordinator, I want to release a name, so that it can be used again.

```sh
agent board leave --board parser --as reviewer --close
```

- `--close` retires the peer's session first. If the session is busy, the peer keeps its seat.

### 13. Let two authors edit the same files at once

As a coordinator, I want each author to work in its own copy of the repository, so that two of them can change the same file, build and commit at the same time.

```sh
agent --as author-a --board parser --worktree --model fable 'Add the tokenizer cache.'
agent --as author-b --board parser --worktree --model sol 'Add the error recovery.'
agent board status --board parser
git merge board/parser/author-a board/parser/author-b
agent board leave --board parser --as author-a --close
```

- Each author gets a linked Git worktree on its own branch, cut from my current commit. Later turns with `--to` run there.
- `board status` shows each author's branch, path, unmerged commits and uncommitted paths, so I know what to merge and from where.
- `leave --close` removes the worktree and branch. It refuses while they hold work I have not merged, and tells me how to keep or discard it.

### 14. Say who owns which files


As a coordinator or a peer, I want to declare which files someone is working on, so that others can see it and stay clear.

```sh
agent board claim --board parser --as author-a src/tokenizer/
agent board claim --board parser --as author-b src/tokenizer/cache.zig
agent board unclaim --board parser --as author-b
```

- A claim is only ever what somebody declared. Nothing guesses one, and nothing enforces one.
- A claim that overlaps another peer's is recorded, and the output names that peer and the path it holds.
- Claims show in `board status` and in every peer's preamble, and end when the holder leaves.

### 15. Collect a round of reviews

With both reviewers seated and the runner active, I can request and collect two reviews in one call.

```sh
agent board post --board parser --to all --kind brief --await review --from lex,syntax --timeout 5m 'Review the parser diff. Cite a test for each finding.'
```

Each reviewer sees the requested kind and the parent sequence in its preamble. If the request was #17, a reviewer can answer with `board_post(to:"coordinator", kind:"review", reply_to:17, text:"…")`. A `done` or a review of #16 leaves #17 outstanding.

If one peer times out, I can read the other review and resume with `agent board wait --board parser --as coordinator --reply-to 17 --timeout 5m`. A paused runner may need a larger `--max-turns`. A finished turn with an `unlinked` candidate needs inspection. A new revision gets a fresh request.

### 16. Leave evidence and finish the board

```sh
agent board post --board parser --share --kind handoff 'Revision 2 fixes the lexer. See #17 and #21. Escaped strings still need review.'
agent board close --board parser
agent board read --board parser --shared
agent board read --board parser --seqs 17,21
```

The handoff stays discoverable without starting another turn. The default directory and home omit the closed board. `board list --all` finds it again. I can reopen it and give a fresh reviewer a seat. The reviewer can browse older pages with `board_read(shared:true,before:17)` and inspect messages and events with `board_read(seqs:[17,21])`. Only recorded triggers identify which post started a turn.

For a disposable board, `agent board prune --board parser` permanently deletes its archive. Copy any evidence worth keeping first.

## Where it lives

`<state-dir>/zig/boards/NAME/log.jsonl`. The first post or join creates the board. `agent board --help` lists every option.
