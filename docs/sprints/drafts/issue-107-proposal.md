# Issue 107 proposal v3: live wakeup, async launch, read-only posting (Zig)

Status: v3, under review on board `issue-107`. Issue text: `gh issue view 107`.
v3 folds in board seq 6, 8 (round one) and 13, 15 (round two). Change logs are at the end.

## What the code does today

- The board is an append-only `log.jsonl` under a file lock. `board wait` polls the file size every 100 ms.
- A seated turn gets its unread messages as a preamble and commits its cursor (`committed_through`) when the turn completes.
- A seat does not record its access or role. A later `--to` turn without `--access` resolves to `full`.
- `--as` requires a prompt and always runs a model turn.
- `agent status` shows what a running turn is doing (`inspect.Progress`, added in PR 110). `board status` does not.
- Read-only access: Claude, Antigravity and Pi have no shell. Codex has a sandboxed shell whose writes fail.

## Spike results (run 2026-12-24, real models, read-only access)

An MCP stdio server exposing `board_post` was called unattended by:

- Claude 2.1.346: `--strict-mcp-config --mcp-config FILE` and `mcp__board__board_post` added to `--allowed-tools` under `--permission-mode dontAsk`. Write was refused.
- Codex 0.177.3 exec, `--sandbox read-only -c approval_policy=never`: refused with "MCP tool call requires approval" by default. Succeeds with either a per-tool `approval_mode="approve"` override or tool annotations `destructiveHint:false, openWorldHint:false`. File write was refused.
- Antigravity 1.5.30: `--settings` rejects `mcpServers`. It works with `.agents/mcp_config.json` inside the per-run directory the harness already passes with `--add-dir`, `inheritMcp: true` in the generated agent, and `mcp(SERVER/*)` in the allow list. Write was refused.

Not yet spiked: the Codex app-server transport.

## Design

### D1. One addressing rule

`@name` always addresses; a bare name only refers. `Board.addressedTo(record, peer)` is true when the message is not from `peer` and one of:

- its `to` is `peer`;
- it is a broadcast (explicit `--to all`, or no `--to` and no mention in the text);
- its text contains `@peer` at a token boundary, anywhere (today's `mentionsPeer`).

A CLI post with no `--to` whose text mentions peers is directed at the first one mentioned, not broadcast; the other mentions still address. In the `board_post` tool `to` is required (a peer or `all`).

The same function decides the drain, the runner's wake, `board wait --wake-for`, and `board read --for`. The preamble and the tool descriptions state the rule: write `@verifier` to wake verifier, write `verifier` to talk about it. The live briefs follow it ("then hand off to verifier").

### D2. Seats remember access and role; cold seating

- The `joined` record gains `access` (it already has `role`). A seated turn, `--to` or a resuming `--as`, that names no `--access` or `--role` inherits them from the seat. Naming one on a turn still overrides for that turn, as today. The runner never names either, so a read-only verifier stays read-only on every wake.
- A seat joined before this change has no recorded access. The runner does not wake it and says so once; `board status` marks it. Re-seat it to enable waking.
- `agent --as NAME --board B [selection flags]` with no prompt seats the peer without calling the model: it creates the open session, writes `joined`, and prints a receipt (`peer`, `session`, `state: idle`). The first turn starts the provider session fresh. A cold seat is a session with no runs. A session whose first attempt was interrupted keeps today's behaviour and errors.
- A seated turn confirms under the session lock that the seat still names this session.

### D3. Promptless drain turn

`agent --to PEER --board B` with no prompt:

1. takes the session lock (busy → exit with a `busy` receipt, no model call);
2. under the lock, folds the board; if no unread message is addressed to the peer (D1), exits 0 with `drained: nothing unread` and no model call;
3. otherwise runs a turn on the preamble plus one fixed instruction line.

The preamble is rebuilt around addressed mail. It lists the peer's unread addressed messages in order until the budget is spent; the first always goes in, cut short with a pointer to the full text if it alone is too big. The cursor means "all mail addressed to me up to here was delivered": `offered_through` is the last addressed message included. Unaddressed traffic is shown after it, shortened, only if room remains, and never holds the cursor back. So a completed drain always advances the cursor and cannot re-deliver the same mail.

Mid-turn reads: `board_read` returns the peer's addressed mail in order from its cursor. When a seat's own tool call, or its own `board read`/`board wait` naming itself with no other filter, returns a gap-free run starting at the cursor, a `seen` record raises the cursor to the last message returned. Filtered, `--last`, or bystander reads write nothing. The `--json` cursor line of read and wait is unchanged.

### D4. Detached launch

`--detach` on a seated turn re-executes it as a detached child (own process group, stdio released). The child reports admission over a pipe: `started`, `empty`, `busy`, or `error` with the diagnostic. The parent prints one receipt and exits:

```
peer: author
session: session_…
run: run_…
state: running
```

`--json` prints the same fields. Nothing from the child reaches the parent's stdout.

### D5. `agent board run --board B`

- Foreground by default. `--detach` starts it in the background and returns a ready receipt once it holds the board's runner lock. `agent board run --board B --stop` ends it. `board status` shows `runner: active (pid, since)`, `paused`, or `none`.
- One runner per board, by an exclusive lock file in the board directory.
- Loop: on each log change, and every few seconds, fold the board. A seat is eligible when it is active, has recorded access, its session lock is free, and unread mail is addressed to it above both its cursor and its last failed offer. Waking is a detached drain (D3 + D4), marked `auto` in `turn_started`. Different peers run concurrently; one peer's turns are serialized by its session lock. Mail for a busy peer stays in the log and triggers the next wake when the turn ends.
- Failures after admission: the failed offer is a floor for automatic delivery as well as for eligibility, so the next automatic drain starts above it and cannot re-offer the mail that failed. A manual turn still re-offers it. The runner posts one note to `@coordinator` per failed run, from the reserved sender `runner`.
- Failures before admission (the drain's pipe reports `error`): the runner remembers the peer and its newest addressed message, posts one note, and does not retry until newer mail arrives.
- A seat whose session is closed, or pending with a free lock (a dead turn), is blocked: one note with the command that fixes it, no wake.
- Budget: `--max-turns N` (default 30) automatic turns since the last external message. A message is external when its sender had no active harness-session seat when it was posted and is not `runner`; that covers an interactive coordinator. A broadcast that would wake more peers than the budget has left wakes none of them. When the budget blocks a wake, the runner posts once and shows `paused` until an external message arrives. It does not post when the last allowed turn simply settles.
- A peer named `runner` cannot be seated.

### D6. Live progress

For a running peer, `board status` shows elapsed time since `turn_started` (kept separately from last activity, which posts overwrite) and the `inspect.Progress` line from PR 110: `running 3m12s, 8s ago: running Bash: zig build`. Liveness comes from the session lock, as `agent status` does. `--json` carries `turn_started_ms`, `last_event_ms`, `doing`. `board read` and `board wait` end with a one-line peer-state summary using the same function.

### D7. Board tools for seated peers

`agent board mcp` is a stdio MCP server with two tools, `board_post(to, text, kind?, reply_to?)` and `board_read(after?)`. The board, peer name, state directory and binary path are fixed by the harness in the server's command line and environment, never by model arguments.

- Claude: per-run `--mcp-config`, `--strict-mcp-config`, tool names added to the allow list.
- Codex exec: `-c mcp_servers.agent_board…` with per-tool approval; the tools also carry non-destructive annotations. No `--trust`, nothing persisted.
- Codex app-server: passed per thread on start and resume. To be spiked. If the daemon cannot take a per-thread server, a read-only app-server seat is reported as unable to post, with the command that seats a fresh exec peer. A saved route is never switched silently.
- Antigravity: `.agents/mcp_config.json` in the per-run directory, as spiked. No global config change.
- Pi: the same two tools natively, sharing the typed post and read functions.

Every seat gets the tools on fresh and resumed turns, with one exception: a full-access Antigravity seat keeps `inheritMcp: false` and posts with the CLI, because turning inheritance on under `--dangerously-skip-permissions` would also expose the user's global MCP servers. A read-only Antigravity seat allows `mcp(agent_board/*)` only. The preamble tells peers how to post, including read-only peers, which today are told not to.

## Left out

- Steer-when-busy and a persistent provider pool. Queueing covers the scenarios.
- Idle shutdown of the runner.
- Issue 106's other items (detail views, receipts, `board join`, the `answer` kind).

## Order of work

1. D2 seat access and cold seat; D1 addressing.
2. D3 drain and D4 detach.
3. D5 runner.
4. D6 progress.
5. D7 tools: Claude, Codex exec, Antigravity, Pi; then the app-server spike.

## Live evidence (real models, no mocks)

- E1 (V1): runner detached; cold-seat Claude `author` and read-only Codex `verifier`; one brief to `author`; coordinator parks on `board wait --wake-for coordinator --after <brief seq>`. Record from the log and the working tree: the file changes author made, verifier's refused write (from its run events), verifier posts to author mid-turn through the tool, author fixes, verifier posts `done` to coordinator, the wait returns. No coordinator command in between.
- E2 (V2): after `done`, both peers idle and the count of `turn_started` records unchanged over several minutes; a later mention wakes exactly one peer.
- E3 (V3): `board status` and the inline line on `board wait` during a multi-step turn show elapsed time and a changing last step.
- E4 (V4): one `--to all` post; overlapping `turn_started`/`turn_finished` intervals for two peers.
- E5: a follow-up to a busy peer is picked up after its turn; a two-peer ping-pong stops at a small `--max-turns` with one notice to coordinator.
- E6 (V5): astra and neon, working through the new runner, each run the two-peer build-and-verify loop as orchestrator. At least one of them also does the same task with its native multi-agent tooling in the same session and compares the two from that experience, not from memory. Their verdicts on whether the issue's complaints are resolved are posted to the board.

## Changes from v1

| Review item | Change |
|---|---|
| astra 1, neon 1 | D2: seat persists access and role; wakes inherit them |
| astra 1, neon 2 | D2: cold seating with no model call |
| astra 2 | D1: one addressing rule; body mentions do not wake |
| astra 3 | D3: recheck under the session lock; progress invariant; `seen` record |
| astra 4, neon 4 | D4 admission pipe; D5 `--detach`, `--stop`, ready receipt |
| astra 5, neon 3 | D5: budget counts admissions, `runner` posts do not reset it, failures folded once |
| astra 6, neon 5 | D6: separate turn start time, session-lock liveness, reuse PR 110 progress |
| astra 7, neon 6 | D7: bindings outside model arguments; spikes recorded; preamble updated |
| astra 8 | Live evidence list, including V5 |
| neon 7 | Receipts and `--json` fields named in D3, D4, D6 |

## Changes from v2

| Review item | Change |
|---|---|
| astra 15.1 (against neon 13) | D1: `@name` addresses anywhere, as the issue says; bare names refer; first mention routes an unaddressed CLI post |
| astra 15.2, neon 13.2 | D3: preamble built from addressed mail; cursor is over addressed mail; `seen` only for the seat's own gap-free reads |
| astra 15.3, neon 13.1 | D5: failed-offer floor on delivery; pre-admission failures remembered; blocked sessions; `auto` starts; external senders defined |
| astra 15.4 | D2: applies to resuming `--as`; old seats not woken; seat rechecked under lock; cold seat defined |
| astra 15.5 | D7: no silent route switch; full-access agy keeps the CLI |
| astra 15.6 | E1, E3, E6 tightened |

## What was built, and what the coordinator observed (2026-12-24)

The design above is implemented in the working tree (`git status`, `git diff`; new files `zig/src/dispatch.zig`, `zig/src/runner.zig`, `zig/src/board_mcp.zig`). `just zig-check` passes. Stories are in `zig/docs/boards.md`. One departure from v3: the Codex app-server route also gets the board tools (per-thread `mcp_servers` config worked when tried), so no route is left without them except full-access Antigravity, which posts with the CLI.

Runs the coordinator watched, all with real models. Board logs are under `~/.agent/zig/boards/NAME/` (`log.jsonl`, `runner.log`).

| Board | What happened |
|---|---|
| `e1-22762` | Claude Sonnet author and read-only Codex verifier, both cold seated. One brief to the author, then one `board wait`. The verifier sent the work back twice, the author fixed it twice, and the verifier's `done` reached the coordinator 76 seconds after the brief. Files are in `~/.cache/issue-107/e1/repo`. The verifier got one extra turn at the end with nothing to do: it had read its last mail with an older installed `agent` that records no `seen`. Then the board went quiet with the runner still up. |
| `t107-19928` | Read-only Claude, Codex exec and Antigravity peers woken together by one `--to all` brief. Each failed to write a file and each posted with `board_post`. |
| `t107-11150` | Read-only Codex app-server peer posted with `board_post`. |
| `t107-26767` | A Pi seat with no API key: the runner reported the failed turn to the coordinator once and did not retry. Pi's board tools are therefore not shown working with a model. |
| `e5-25431` | Two peers told to count to each other forever under `--max-turns 4`. The runner woke four turns, posted a pause notice to the coordinator, and stopped waking. |

Not exercised: a manual drain of a busy peer from a second terminal, and Pi with a real key.

## Gap found while coordinating: waiting for several peers still takes a script

Not built. Raised by the user after watching the coordinator's own commands in rounds four to nine.

What the coordinator had to type for each round, beyond the brief itself:

1. `board post … --json | jq .seq` to learn the brief's seq, so the wait could start after it.
2. A shell loop around `board wait`, because wait returns on the first matching message. Waiting for a `done` from both astra and neon meant re-running it, carrying the cursor forward with `jq`, and tracking who had answered with `grep`.
3. `board read --after SEQ --full` to see the answers in full.

Proposed: one command that posts and waits for everyone it addressed.

```sh
agent board post --board issue-107 --to all --kind brief --await done - < brief.txt
```

- `--await KIND` posts, then blocks until every seated peer the message was addressed to has posted a message of that kind to the sender after it, and prints those answers in full. It takes `--timeout`, and on timeout names the peers still owed, with each one's state.
- `board wait --from astra,neon` gives the same "each of these" rule to a wait that is not attached to a post.
- A peer whose turn failed or whose seat is blocked counts as answered-with-failure, using the runner's notice, so the coordinator is not left waiting for a reply that cannot come.

The stop and start of the runner in those commands was not part of normal use: the binary had been rebuilt between rounds.

## Review of the result (board `issue-107`, rounds four to nine)

astra (Codex, gpt-6.3-astra) and neon (Antigravity, gemini-4-neon-low) were cold seated on the board and woken by `agent board run` for every round; the coordinator posted one brief per round and parked on `board wait`. Each ran its own author and read-only verifier team against the built binary.

| Round | astra | neon | Fixed afterwards |
|---|---|---|---|
| 4 (seq 34, 39) | CHANGES | AGREE | Another session's read could mark a seat's mail read; repeating promptless `--as` ran a turn; the turn budget's idea of "outside the team"; no heartbeat on the inline `peers:` line; example brief used an at-name; new seats woken for older broadcasts |
| 5 (seq 45, 47) | CHANGES | AGREE | Rejoining reset a spent budget; read-only wording made Luna refuse to post; promptless `--as` during a turn returned busy |
| 6 (seq 53, 55) | CHANGES | AGREE | The already-seated receipt was wrong under `--detach` |
| 7 (seq 61, 63) | CHANGES | AGREE | A tool read with an explicit `after` recorded nothing, so a paid turn started after `done` |
| 8 (seq 69, 71) | CHANGES | AGREE | An empty tool read with a high `after` marked future mail read |
| 9 (seq 77, 79) | AGREE | AGREE | — |
| 10 (seq 85, 87), after the rebase onto dev | AGREE | AGREE | — |

Both final verdicts answer yes to both questions: the build does what v3 says, and it materially resolves the issue's complaints. Left open by both: Pi board tools have not run with a model (no key on this machine), nobody compared against a native multi-agent tool (neon's runtime exposes none), and Luna sometimes declines to act on a board message alone.
