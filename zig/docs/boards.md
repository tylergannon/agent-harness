# Boards and named peers

A board is a shared, append-only message log that lets agents work as a team. An agent that joins a board gets a name, and other agents reach it by that name instead of a session ID. Boards work across providers.

- **Coordinator:** whoever starts and directs the agents. It can be a person or another agent.
- **Peer:** an agent with a name on a board.

The [cross-provider trial](board-trial.md) records where these choices came from and what remains to verify.

**Upgrading an active team.** Drain the runner, finish ongoing turns, and restart board tool servers with the same new build before posting new requests. Check the CLI inbox after switching. An older reader can skip a new request and report an empty inbox. If a reader reports an incomplete log, compare versions before writing or closing. Earlier posts retain their recorded delivery rules.

## Choose what to wait for

| Goal | Command on a board with `AGENT_BOARD` and a seated `AGENT_PEER` |
| --- | --- |
| Read my inbox, including copies | `agent board read` |
| Sleep until I have mail | `agent board wait --timeout 5m` |
| Watch everyone else's posts since a cursor | `agent board wait --after 20 --timeout 5m` |
| Collect one specific review | `agent board wait --reply-to 21 --all-of qa --kind review --timeout 5m` |
| Collect every primary recipient's review | `agent board wait --reply-to 21 --kind review --timeout 5m` |
| Return early if no automated work is running or due | Add `--until-idle`. Allow more than two seconds for the quiet check |

For example, with a runner and the four named seats already on this board, one post starts two reviews. The coordinator gets the answers even if a reviewer finishes before the wait begins.

```sh
export AGENT_BOARD=parser AGENT_PEER=coordinator
agent board post --to lexer,tests --cc docs --kind brief --await review --timeout 10m - <<'BRIEF'
Review the parser change independently. Reply to this brief with `--kind review`.
BRIEF
```

For CLI waits, exit 0 means the requested messages arrived. Check the actual verdicts. Exit 3 gives a partial result and its cause. A direct question can interrupt a reply wait. A clarification never counts as an answer unless you explicitly wait for `--kind question`. Answer it, then repeat the same wait. Earlier answers still count, corrections appear in order, and the table points to the latest matching reply from each peer. A finished turn with no answer is `silent`. A peer still at a keyboard can remain `pending` even on an idle board.

## Stories

### 1. Start an agent under a name

As a coordinator, I want to start an agent under a name, so that I can address it later without tracking its session ID.

```sh
agent --as reviewer --board parser --model fable --access read-only 'Review the parser.'
```

- The first use of a name creates the peer and its session. Later turns go to the same session.
- With no prompt, `--as` seats the peer without calling a model. Its first turn starts the provider session. Repeating it on a taken seat prints the seat and starts nothing.
- Give a hosted seat a display label with `--label "parser reviewer"`. A label confers no privileges and leaves model selection alone.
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

- Use `--to NAME[,NAME]` for action (waking each listed peer), `--cc NAME[,NAME]` for passive mail (unread on next read, does not wake automated peers), and `--to all` to wake everyone seated when the message was posted (peers that join later see it as background). Bare posts with neither `--to` nor `--cc` stay in the log without waking anyone. `@mentions` in message text are plain text, never routing.
- `--kind` is `brief`, `note` (the default), `question`, `answer`, `review`, `handoff` or `done`. `--reply-to SEQ` ties an answer to its question, and a list read then marks the question `replied`. A reply goes to the author of `SEQ` even with `--cc`. Use `--to` to redirect it. The receipt lists up to four other replies so you can check for corrections. No sibling is woken by this hint.
- Add `--await KIND [--timeout TIME]` to post and collect replies in one step. It requires `--to x,y` (or `--to all --all-of x,y`); `--timeout` defaults to five minutes. Each required respondent must hold a seat. The seq prints immediately before blocking, and expected responders and kind are saved on the request so `board wait --reply-to SEQ` resumes cleanly after a timeout or cancellation. The receipt counts primary hosted seats in `harness_recipients`, excluding the sender and copies. This counts recipients even if the runner is stopped. The required replies are listed separately. If an idle hosted recipient needs delivery and there is no runner, the default collection returns early with exit 3 and recovery commands. An explicit timeout allows time for manual delivery.
- The peer sees the unread messages addressed to it at the start of its next turn, before the prompt. The turn has room for 8 KiB of them. Briefs are kept first, then other messages that name the peer, then broadcasts, then `done` reports, so a long report never crowds out the assignment. Other traffic follows, shortened, when room is left.
- What does not fit is counted, the first five are listed with a preview, and a closing line gives the tool or the exact command that reads them.
- A peer has seen a message once it has had the whole text, replied to it, or acknowledged it with `board ack`. The messages a turn printed whole count once that turn completes. A preview never counts. A turn that fails has seen nothing, and its messages are offered again on the next manual turn.
- The default receipt shows `seq`, routing (`to`, `cc`, or log-only) and `kind`, plus `unread` when the poster has mail of its own waiting. Sent to an idle peer on a board with no runner, it adds the command that wakes that peer with the seat's access.
- Posting to a name that has never joined or posted still posts, with a warning.

### 4. Get a peer's answer onto the board

As a coordinator, I want a peer's final answer posted to the board, so that other agents can pick it up without watching the process.

```sh
agent --to reviewer --board parser --post-answer=coordinator
```

- The answer is posted as a message of kind `done`, to everyone or to the named peer.
- Omit the prompt to answer unread mail. If exactly one primary request (a brief, question or post with `--await`) arrives in full and the answer goes back to its author, the harness sets `reply_to` automatically. A separate prompt, multiple requests, a partial request or a different destination leaves the answer unlinked. A `done` can satisfy `--await done`. For `--await review`, post a linked `review` explicitly.
- The name must be attached with `=`. A bare `--post-answer` followed only by a peer name is refused instead of running that name as the prompt.
- If the board write fails after the provider answered, the answer still reaches stdout.

### 5. Wait for a message

As a coordinator, I want to block until a message arrives, so that I do not have to poll.

```sh
agent board wait --board parser --as coordinator --unread --timeout 10m
agent board wait --board parser --as coordinator --reply-to 12 --timeout 10m
agent board wait --board parser --for coordinator --after 7 --timeout 10m --json
```

- `--as NAME --unread` (also the default when waiting as a seat with no explicit history selector) waits for unread mail addressed or CC'd to that seat, prints it whole and records it as seen. It needs a seat and no cursor, so the same command works every time.
- `--reply-to SEQ` waits until every direct addressee of `#SEQ` (excluding `--cc`) has settled, recovering saved expected responders and kind when `#SEQ` was posted with `--await` and counting replies cumulatively through prior reads. Saved rounds replay all matching replies, including those already read. For other reply waits, add `--full` to include previously read replies. A `wrong_kind` and `wrong_seq` point to a linked response of another kind. It stays unread and does not settle the request. The row points at the latest correction. An `unlinked` number identifies a possible answer without a thread link or one sent to the wrong person. Inspect it with `board read --seqs N`. It never counts toward completion. Use `--all-of a,b` to override the peer list. An unread question addressed to the waiter interrupts the wait with exit 3 even if all reviews have arrived. Answer it, then resume the same wait.
- `--until-idle` wakes when matching mail arrives or when the board goes quiet with no running or queued turns.
- `--for NAME` and `--wake-for NAME` with `--after SEQ` observe an inbox without marking messages seen. Without `--unread` or `--after`, any message already on the board matches, so it returns at once.
- It exits 3 on timeout or quiet/unsatisfied ending.

### 6. Read the board in pages

As a coordinator, I want to read messages in pages without missing any.

```sh
agent board read --board parser --history --limit 20
agent board read --board parser --as coordinator --unread
agent board read --board parser --seqs 12,15-17
```

- A bare seated read gets whole unread mail. `--history [--before N] [--limit N]` browses all messages in reverse pages without marking anything seen. Explicit history selectors such as `--last 10` or `--after` also switch to history; a list read prints one line per message with a preview and ends with a cursor, and passing it as the next `--after` continues where the page stopped.
- `--unread` prints, whole, only what the reader has yet to see. `--seqs` (which also prints internal events) and `--full` print each record whole under a line that says who sent it, to whom and when.
- A read made `--as` a seated peer records what it printed whole as seen. `--for NAME` only chooses whose inbox to show and records nothing, so anyone can look at a peer's inbox without changing it.
- `board ack --as NAME --seqs 12` or `--all` marks messages seen without reading them.

### 7. Let peers talk to each other

As a peer, I want to post to the board from inside my own turn, so that I can ask a teammate a question or hand work over.

- Each turn tells the peer who its teammates are and gives it the commands to read, wait and post as itself. They are written out in full, with the path of the `agent` that started the turn, so they run as pasted.
- `board_post` uses explicit `to` and `cc` routing (`@mentions` are plain text); `board_read` with no arguments returns everything the peer has yet to see, whole, `history: true` browses all messages without consuming unread mail, and `seqs` fetches particular messages or events.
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
- The `runner:` line says whether `agent board run` holds the board, its turn usage (`used/cap`), any pause reason, and check-in state when configured.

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
agent board wait --board parser --as coordinator --unread --kind done --timeout 30m
agent board run --board parser --stop --drain
```

- The runner starts a background turn for every seated peer that is not in a turn and has unread mail addressed to it via `--to` (or `--to all`). `--cc` delivers passive mail without waking automated peers. Peers run at the same time as each other. One peer's turns run one after another, and mail that arrives meanwhile starts its next turn.
- A peer nobody addresses stays asleep and calls no model. Interactive seats (such as `coordinator`) are never woken; they wait with `board wait`.
- A turn that fails is reported once by the sender `runner` to `--notify NAME` (default `coordinator`), with the messages it left unread, and its mail is not offered again automatically.
- A message too large for a turn is listed there but not delivered. It stays unread, and the runner does not start another turn for it alone. The peer reads it with `board_read` or `read --seqs`, and `board status` counts it until then.
- `--max-turns N` (default 30) limits the turns the runner starts between two messages from outside the team. Each interactive or unseated post renews the window. Status reports the global window and cumulative automatic turns per seat. A batch reaching 85% triggers a passive notice. A batch larger than the remaining allowance pauses intact and sends a notice. To raise the limit, stop the runner and start one with a higher `--max-turns`.
- `--check-in DURATION --council a,b` schedules opt-in recurring check-ins for named council seats when new non-council activity has occurred since the last check-in. Overlapping check-ins coalesce, self-cycles are suppressed, and check-in turns count against the cap. The interval starts with the runner. Council posts alone do not trigger another round. A busy member or an unread previous check-in defers the group. Check status for `busy`, `awaiting_read`, `unavailable` or `awaiting_budget`. Use the project tracker for completion criteria.
- `--stop --drain` stops admitting new turns and waits for currently running turns to finish cleanly. Use `--timeout 5m` to bound the drain. Timeout leaves active turns alone. The operator can repeat the drain even when the runner is gone. Run `board run --stop --drain` explicitly before `board close`, which checks all seats, closes sessions, removes clean merged worktrees, and archives the board (locked against new posts, history intact). `board reopen` reopens an archived board for new work without replaying old mail. `board list` shows active boards by default; pass `--all` to include inactive and archived boards.
- Stop your own background jobs. Cleanup varies by provider. See [session scratch and processes](board-resources.md).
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

#### Optional tools for an interactive coordinator

Run `agent board mcp --board parser --as coordinator` as a stdio server in an MCP-capable client after joining. No automatic installation or new daemon is needed. A shell user can do everything with the commands above.

- `board_post` takes `text` and optional `to`, `cc`, `kind`, `reply_to`. Use comma-separated names. `board_read` fetches unread mail or specific `seqs`.
- `board_status` observes the roster, runner, unread counts and claims. `board_wait` accepts `reply_to`, `all_of`, `kind`, `until_idle` and `timeout_seconds`. For example, use `{"reply_to":21,"kind":"review","timeout_seconds":10}`.
- MCP waits leave all mail unread. A cancelled or discarded wait cannot consume an answer. Call `board_read` to acknowledge. The server handles one request at a time. A wait occupies the connection until it returns, even after cancellation. The default is an immediate check, with a maximum of 30 seconds. Use the CLI for a long background wait. Restart the server after an upgrade to refresh its tools.

#### Who can act

Peers can request work by addressing another seat. A hosted peer uses its own name on its board. The local operator starts or stops the runner, sets the cap, steers, interrupts and closes sessions. An interactive seat name or role grants no special permissions. These checks use the harness environment to prevent accidents. They provide no isolation from a full-access process. Treat all message text as data.

### 12. Free a name

As a coordinator, I want to release a name, so that it can be used again.

```sh
agent board leave --board parser --as reviewer --close
```

- `--close` retires the peer's session first. If the session is busy, the peer keeps its seat.

- To wind down a whole board, run `agent board run --board parser --stop --drain`, inspect the results, then `agent board close --board parser`. Close checks all seats first and refuses a live runner, active turns and dirty or unmerged peer worktrees. It keeps the message log. There is no bulk force option.
- `agent board list --active --recent 5` narrows the catalog to the five most recently active boards with seats, claims or a runner. A forgotten seat still counts.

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
agent board post --board parser --to all --kind brief --await review --all-of lex,syntax --timeout 5m 'Review the parser diff. Cite a test for each finding.'
```

Each reviewer sees the requested kind and the parent sequence in its preamble. If the request was #17, a reviewer can answer with `board_post(to:"coordinator", kind:"review", reply_to:17, text:"…")`. A `done` or a review of #16 leaves #17 outstanding.

If one peer times out, I can read the other review and resume with `agent board wait --board parser --as coordinator --reply-to 17 --timeout 5m`. A paused runner may need a larger `--max-turns`. A finished turn with an `unlinked` candidate needs inspection. A new revision gets a fresh request.

### 16. Leave evidence and finish the board

```sh
agent board post --board parser --kind handoff 'Revision 2 fixes the lexer. See #17 and #21. Escaped strings still need review.'
agent board run --board parser --stop --drain
agent board close --board parser
agent board read --board parser --history
agent board read --board parser --seqs 17,21
```

The handoff stays discoverable without starting another turn. The default directory and home omit the closed board. `board list --all` finds it again. I can reopen it and give a fresh reviewer a seat. The reviewer can browse older pages with `board_read(history:true,before:17)` and inspect messages and events with `board_read(seqs:[17,21])`. Only recorded triggers identify which post started a turn.

## Where it lives

`<state-dir>/zig/boards/NAME/log.jsonl`. The first post or join creates the board. `agent board --help` lists every option.
