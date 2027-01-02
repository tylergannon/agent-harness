# Zig Agent Harness

Start a task and continue it later from another process with its harness ID. Requires Zig 0.17.1 and either an authenticated `codex`, `claude` or Antigravity `agy` on PATH, or an API key for a [Pi router](#embedded-pi). Tested on Linux with Codex CLI 0.177.3 and Claude Code 2.1.346.

## CLI

From the repository root, build the local binary and preview a choice before running a task.

```sh
(cd zig && zig build)
zig/zig-out/bin/agent --explain --model astra-6.3 --access read-only
zig/zig-out/bin/agent --model astra-6.3 --events --access read-only 'Find the entry point for this project.'
zig/zig-out/bin/agent --resume SESSION_ID --access read-only 'Which module does it call first?'
zig/zig-out/bin/agent --close SESSION_ID
```

Replace `SESSION_ID` with the `session_…` ID on the first line of output, or copy the `resume:` line. This replaces the old CLI's native UUID interface. Start a new session to use the retained CLI. It cannot import native UUIDs, run IDs or other implementations' sessions. The [library](#library) still accepts native continuations.

**Access is chosen again on every turn.** With no restriction configured, a resume or fork you write yourself requests **full**, even after a read-only turn. The printed `resume:` line and every JSON `resume_command` always include `--access LEVEL`, and the `access:` line states the level before launch. See the [decision and native evidence](../docs/zig-resume.md).

For Claude, start with a catalog family such as `fable`. Use the resulting harness ID to branch. Once Claude binds the child, the parent can take another turn while the child is working. Use the new ID to continue the child.

```sh
zig/zig-out/bin/agent --model fable --access read-only 'Read the main module.'
zig/zig-out/bin/agent --fork SESSION_ID --access read-only 'Suggest another design.'
zig/zig-out/bin/agent --resume CHILD_ID --access read-only 'Expand on that alternative.'
```

### Axolotl invocation log

The Zig CLI uses [Axolotl](https://github.com/tylergannon/axolotl) to record local invocation attempts and exit status. Axolotl determines the caller from the incoming environment, even when the invocation targets a different provider. For Claude Code, Codex exec, and Antigravity, the provider child gets `AXOLOTL_CALLER` set to `claude`, `codex`, or `antigravity` and `AXOLOTL_SESSION` set to the opaque harness session ID. Resume reuses the ID, and a supported fork gets its own ID.

A nested CLI receives these diagnostic labels only if the provider permits the call and passes its environment through. Native read-only Claude Code has no Bash tool, and native read-only Antigravity denies terminal commands. Provider tool policies can restrict the child's environment, and a sandbox can deny access to the ledger. The shared Codex app-server runs tools in a daemon with its own environment and receives no per-turn Axolotl labels. Embedded Pi has no provider subprocess to label.

The local ledger records raw command-line arguments, including positional prompts, any secrets passed as arguments, and prompt-file paths. It does not read stdin or prompt-file contents. Use stdin (`agent … - < prompt.txt`) or `--prompt-file` for foreground qualification. For detached turns, use `--prompt-file` because `--detach` rejects stdin prompts. Antigravity still receives the prompt in its own `--print` argument. Set `AXOLOTL_LOG=0` for an invocation to disable logging.

The ledger is shared with other Axolotl CLIs at `$XDG_STATE_HOME/axolotl/invocations.log`, with the default fallback at `$HOME/.local/state/axolotl/invocations.log`. Writes are best effort. Commands retain their native status if Axolotl cannot write, for example when its state directory is inaccessible. A detached launcher's result records its submission status after the receipt is flushed. The background admission worker uses that same invocation, and each subsequent runner wake records its own submission. Harness-managed board MCP servers skip the ledger. Manual `agent board mcp` invocations follow the ordinary logging rules. Axolotl retries the shared ledger lock for up to 50 ms per write. Contention can skip an invocation or leave an attempt without a result. File I/O and scheduling can add wall time. Set `AXOLOTL_LOG=0` to skip logging.

The build fetches [Axolotl v0.1.1](https://github.com/tylergannon/axolotl/tree/v0.1.1) using the commit and package hash pinned in [build.zig.zon](build.zig.zon).

### What a turn prints

A turn blocks until it ends. Everything the caller needs is on stdout, and stderr is empty.

```
$ agent --model astra 'Write fib.py that prints the first 15 Fibonacci numbers, run it, report the last one.'
session: session_3c7f…
access: full
resume: agent --resume session_3c7f… --access full 'PROMPT'
answer:
The last number is 377.
```

The first two lines (`session:` and `access:`) print before the provider starts. When the turn ends, `resume:` prints before `answer:` only if the session can take another turn. Copy the `resume:` line and replace `PROMPT` to continue. It names `agent` by its full path if you ran it by path, and adds `--state-dir` when the state root is not `~/.agent`. The answer is last, byte for byte as the model wrote it, with no newline added. On a board turn `posted: SEQ` and `warning: …` come just before `resume:` and `answer:` when they apply.

A failure prints why in the same place. If the session exists, its two opening lines (`session:` and `access:`) come first, followed by `resume:` only when the session can still take another turn.

```
$ agent --model nosuch 'hi'
error: Unknown model 'nosuch'. Run agent models.
status: not_found
```

| `status` | Meaning |
| --- | --- |
| `usage` | The command is wrong as written |
| `not_found` | No such session, model, role, peer or file |
| `busy` | Another process or client is using the session |
| `closed` | The session is retired |
| `idle` | Nothing is running to steer or interrupt |
| `timeout` | The provider was silent for the whole `--idle-timeout` |
| `interrupted` | The turn was stopped, or an earlier one was and left the session unresolved |
| `failed` | Anything else, such as an error from the provider |

`error:` is present exactly when the exit status is not 0. The exit status is 1 for a failure and 2 for a mistake in the command (`usage`). `--json` prints one object with `error` and `status` instead, plus `session_id`, `access` and, when the session is resumable, `resume_command`.

Values are encoded as TOON: one that contains a colon, for example, is in double quotes. The `resume:` line is always plain text. Board and config commands keep their own output, with errors on stderr or as their help describes.

### Codex app-server

`--provider codex-app-server` runs the turn on the shared Codex daemon instead of a `codex exec` process. It adds text and reasoning deltas to `--events=live`, and `--fork`. Models, effort and access work as for `codex`, and a session keeps the route it started with.

```sh
zig/zig-out/bin/agent --provider codex-app-server --model sol --events=live --access read-only 'Read the main module.'
zig/zig-out/bin/agent --fork SESSION_ID --access read-only 'Suggest another design.'
```

A turn starts the daemon if needed. The harness never stops or restarts it, because other clients share it. If the connection drops during a turn, the harness reconnects and finds the turn again without resending the prompt.

| Error | Meaning |
| --- | --- |
| `ThreadBusy` | Another client has a turn running in this thread. Nothing was sent or interrupted. Retry once it finishes |
| `ThreadArchived` | The thread is archived, so the prompt was not sent. Start a new session |
| `DaemonNotRunning` | `--close` found the daemon stopped, and does not start it. Run `codex app-server daemon start` and retry |
| `ProviderTerminated` | The outcome is unknown. The daemon stayed unreachable, or the thread was archived during the turn |

### Embedded Pi

`--provider pi` runs the agent loop inside the harness, against any router that speaks streaming Chat Completions with tool calls. It needs no provider CLI. Catalog families such as `deepseek-flash` select it too.

```sh
export DIFFUSION_API_KEY=...
zig/zig-out/bin/agent --model deepseek-flash --access read-only 'Read the main module.'
zig/zig-out/bin/agent --router http://localhost:8000/v1 --api-key-env LOCAL_KEY --model my-model 'Fix the failing test.'
```

- `--router` takes a name under `routers` in `~/.agent/config.json`, or a base URL. URLs need HTTPS, or HTTP on localhost. Without it, Pi uses the configured `router`, then the built-in `diffusion`.
- Credentials come from the router's environment variable (`--api-key-env VAR` or router `apiKeyEnv`). A custom router requires `--api-key-env VAR` (or `apiKeyEnv` in config) and is refused without one. Only Diffusion's own URL, `https://router.diffusion.io/v1`, defaults to `DIFFUSION_API_KEY`. The key itself is never saved to config or session files.
- `bash` gets your environment without the router's key variable and `DIFFUSION_API_KEY`, so a nested Pi turn that needs either cannot find it. This prevents accidental exposure and is not a sandbox: a command can still read files or process state that hold a key.
- `--router` and `--api-key-env` each select Pi. A session keeps its router, so neither works with `--resume` or `--fork`. `--explain` shows the router and needs no key.
- The tools are `read`, `grep`, `find`, `ls`, `bash`, `edit` and `write`. `read-only` leaves the first four. `workspace` confines `edit` and `write` to the working directory, but `bash` is not sandboxed.
- Pi has no `--effort` and takes no `--harness-args`. A turn stops after 64 steps. When targeting Diffusion Router, Pi strips the local `diffusion/` prefix on the wire, applies the catalog's `context_window` automatically when unconfigured, retries transient pre-stream transport and HTTP 429/502/503/504 errors, and defers binding a fresh session until HTTP 2xx so immediate failures never leave a broken resumable session.
- `--output-schema` puts the schema in the instructions and, on Diffusion Router, also sends native `response_format` (`json_schema`). The harness checks locally that the answer is valid JSON.
- The transcript is `pi/history.jsonl` in the session directory. A fork copies it. Resuming a session requires its `history.jsonl`. Without it the turn fails with `MissingHistory` and nothing is sent. An interrupted turn drops a tool batch it had not finished, though files the tools changed stay changed.

### Steering and interrupting

From another process, target a running turn by session ID or by peer name. `--board` defaults to `AGENT_BOARD`, and both forms take the session's `--state-dir`.

```sh
agent=zig/zig-out/bin/agent
$agent --resume SESSION_ID --steer 'Also check the tests.'
$agent --board parser --to reviewer --steer --json - <notes.txt
$agent --resume SESSION_ID --interrupt
```

`--steer` takes a prompt, `-` or `--prompt-file`. `--interrupt` takes none. Neither accepts turn or selection options. Stdout gets the receipt, a `status` with an optional `detail`, as one line of text or, with `--json`, one JSON object. `steered` means the provider was handed the text, and not that the model has read it.

| Route | `--steer` | `--interrupt` |
| --- | --- | --- |
| Claude, codex-app-server, Pi | Sends text to the running turn. Pi reads it at its next step | Once confirmed, the turn fails with `TurnInterrupted` and a bound session stays resumable. On Claude and codex-app-server the command it was running stops too |
| Codex exec, Antigravity | `unsupported` | Cancels the turn. Its outcome is unknown, so retire the session with `--close` |

| Exit status | Meaning |
| --- | --- |
| 0 | `steered` or `interrupted`. Elsewhere, success, including a `board wait` that woke |
| 1 | `idle`, `unsupported`, `uncertain` or any other failure, with `error:` and `status:` on stdout |
| 2 | A mistake in the command |
| 3 | Incomplete wait (timeout, clarification, unanswered or idle), or a timed-out drain |

`idle` means no turn is running. Start one with `--resume` or `--to`.

`uncertain` means the outcome of the command is unknown. You can also get it just after a turn starts, before its control socket is ready.

### Discovery

Run bare `agent` to see the current worktree's running and resumable sessions,
closed session count, and boards, alongside model aliases, default access and
commands for the visible state. Set `AGENT_PEER` to see that peer's unread
messages on boards where it has a seat. `AGENT_BOARD` selects one inbox. Bare
`agent` also accepts `--state-dir` and `--json`. Outside Git it shows the exact
directory scope.

Home also lists [native app sessions](#native-presence) reported here. The
`access` field is the default for new harness turns. Use `status ID --json`
for a specific turn's access. The inbox previews the latest five matching
messages per selected board and includes a continuation command on overflow.
A seat's inbox is exactly what `board read --as NAME --unread` would print, and
the commands it shows carry `--as NAME`. Home itself never marks anything seen:
reading a message whole with one of those commands does.


These commands read saved state without waiting for a session's lock, so they work while a turn is running. Each accepts `--state-dir` and `--json`, before or after the command, and rejects turn options.

```sh
zig/zig-out/bin/agent sessions
zig/zig-out/bin/agent sessions --repo
zig/zig-out/bin/agent sessions --all
zig/zig-out/bin/agent status SESSION_ID
zig/zig-out/bin/agent models
zig/zig-out/bin/agent roles
```

`sessions` lists the sessions started in the current Git worktree, from any directory inside it, and names that scope on its first line. A worktree is identified by its top-level directory and a repository by its shared Git directory, so two worktrees on one branch stay apart. `--repo` lists every worktree of the repository, and `--all` every session under the state root. Outside Git the scope is the exact current directory, and `--repo` is an error.

`sessions`, `models` and `roles` each print one TOON table. `status` prints a session as its turn did, with the state and the start of the prompt, and the whole answer last. Use `status SESSION_ID --full` for the complete first prompt. A failed turn's `error:` takes the answer's place.

| `status` | Meaning |
| --- | --- |
| `running` | A turn holds the session's lock. The kernel frees it however the process ends |
| `idle` | No turn is running |
| `interrupted` | The latest turn was stopped, or its process died |
| `closed` | The session is retired |

`resume:` is left out when the session cannot take another turn.

To send one of these words, or `board`, `plugin` or `skill`, as a prompt, put `--` before it, as in `agent -- models`. `-h` or `--help` prints help. `-v` or `--version` prints the version.

### Collab: run a playbook with a team

Run `agent collab --help` for the workflow and `agent collab start --help` for a complete playbook and provider setup.

`agent collab` runs a playbook with a team of real models. A playbook is one JSON file: a goal, roles, and ordered steps. Each step has workers, sometimes watchers, and one gate that decides when the step is done.

```json
{
  "goal": "A small command-line length converter, convert.py, that passes its own tests.",
  "roles": [
    { "name": "designer", "model": "sonnet", "charter": "Decide names once and tell the people who depend on them." },
    { "name": "builder", "model": "luna", "charter": "Build exactly what the design says." },
    { "name": "tester", "model": "neon", "charter": "Run it before you believe it." }
  ],
  "steps": [
    {
      "name": "build",
      "workers": [
        { "role": "designer", "task": "Decide the function names and the unit table, write them to DESIGN.md, and tell the team." },
        { "role": "builder", "task": "Write convert.py to the design the designer announces." },
        { "role": "tester", "task": "Write test_convert.py against the design and run it. Tell builder alone what fails." }
      ],
      "gate": { "judge": "sonnet", "done": "python3 test_convert.py exits 0 and convert.py uses the names in DESIGN.md." }
    },
    {
      "name": "accept",
      "gate": { "judge": "user", "done": "The person who asked has read convert.py and accepts it." }
    }
  ]
}
```

Start it from the session you are in. The run goes on in the background, and the answer shows where it stands and what to do next:

```console
$ agent collab start convert.json
started: convert
collab: convert
goal: "A small command-line length converter, convert.py, that passes its own tests."
step: build (1 of 2)
round: 1
done_means: python3 test_convert.py exits 0 and convert.py uses the names in DESIGN.md.
team[4]{name,role,state,doing}:
  designer,worker,working 0s,starting
  builder,worker,working 0s,starting
  tester,worker,working 0s,starting
  gate,gate,"waiting for designer, builder and tester",""
events: nothing has happened yet
help[4]:
  agent collab wait returns when a step waits on you or the run ends. Run it in the background and do not poll
  agent collab say MESSAGE tells designer, builder and tester
  agent collab stop ends the run
  Everything so far is in ~/.agent/zig/collabs/convert/stream.log
```

| Command | What it does |
| --- | --- |
| `agent collab` | Shows the run of this directory, or says there is none |
| `agent collab start FILE` | Starts a run and returns at once. A playbook with mistakes is refused before any model is called, with every mistake named |
| `agent collab wait` | Returns when a step waits on you or the run ends |
| `agent collab say [--to NAME] MESSAGE` | Sends the members of the current step, or one of them, a message |
| `agent collab done ['TEXT']`, `agent collab not-yet 'REASON'` | Answer a step that waits on you |
| `agent collab stop` | Stops scheduling and asks active turns to exit. A failed stop identifies turns whose cleanup could not be confirmed |

`agent collab start --help` holds the playbook rules, the model names and a whole playbook to copy. Every answer is on stdout. Exit status is 0 for success, 1 for a failure and 2 for a mistake in the command.

How a step moves:

- Workers and watchers start together. Each one's first prompt is the picture above with its own role, charter and task, so nobody runs a command to learn its job.
- A member with nothing to do stops. A worker's last message is its report. A message sent to a stopped member wakes it.
- A watcher is woken when a worker stops and when someone speaks to it. When every worker has stopped, each watcher gets one last look, and then the gate rules.
- A model gate reads the work itself and each worker's report in full, and answers done or not yet with a reason. Not yet goes back to the same workers in the same sessions as the next round. Done starts the next step. A role keeps its session from step to step.
- The session that starts a run is the run's user: it is who the team works for. A step waits on the user when its gate is `user`, and when a model gate has said not yet three rounds running. The user answers with `done` or `not-yet`, or gives the workers what they are missing with `say`.
- A message that wakes a member while a gate is deciding sets its ruling aside, and the gate looks again when that member stops. No step passes while a member woken with a message is still working.
- A member's turn that fails or goes silent past the [idle timeout](#turn-options) fails the run.

A member's first prompt opens by telling it to expect messages from its team: to let a teammate put it back on task or point out what is broken or missing, and not to be talked into work its task does not need. A teammate's message reaches it as `Your teammate @tester says: …`. The user's reads `The user says: …` and changes its instructions.

Inside a run a member's plain `agent` shows the same picture, and `agent say [--to NAME] MESSAGE` is the one command a member types on purpose. The host picks who hears from the speaker's role: a worker speaks to the rest of its step, a watcher to the workers while any is working and always to the gate. A working member is handed the message after its current command, and the speaker is told what happened:

```console
$ agent say --to coder 'test_calc.py: 1 of 13 fails. A leading space exits 2.'
heard[1]{name,state,gets_it}:
  coder,stopped,woken now
```

The user is told when a step waits on it and when the run ends. In an open Claude Code or Antigravity session it leaves `agent collab wait` in the background, and that command's exit wakes it. An open Codex session is not woken by a command, so the run sends it a message with `codex queue`. A shell, or a session that ends with its turn, stays in `agent collab wait`. A session that was not woken is told once at its next prompt by the Agent Harness plugin.

Members run on Claude Code, Codex exec and Antigravity. A member is handed its team's messages while it works by the [Agent Harness plugin](#native-presence) of its app, so `start` refuses a playbook with members on an app where the plugin is missing, disabled or, on Codex, unapproved, and prints the fix. A gate needs no plugin.

Everything that happens is one plain line in `stream.log` under `<root>/zig/collabs/NAME/`, which `tail -f` follows. Directed messages record their routing in the shared stream. Each member's prompts, events and last report are beside it under `members/NAME/`.

Limits: one run per directory at a time. A run whose host process dies is not recovered; it shows as failed, and `agent sessions` lists the members' sessions. There is no worktree per member, no retry, and no limit on rounds beyond the hand-off to the user.

### Native presence

Install the Agent Harness plugin in each provider you want to connect. It replaces the earlier presence plugin. Use a Zig binary at a path you plan to keep.

```sh
zig/zig-out/bin/agent plugin install codex
zig/zig-out/bin/agent plugin status codex
zig/zig-out/bin/agent plugin install claude
zig/zig-out/bin/agent plugin status claude
zig/zig-out/bin/agent plugin install agy
zig/zig-out/bin/agent plugin status agy
```

Installation uses the provider CLI and pins the selected state directory, including any `AGENT_STATE_DIR` override. Rerun install after moving the binary. Codex keeps the approved bundle and hook commands stable while install updates the launcher outside the bundle. A repeat install preserves a disabled plugin.

Check status in the target worktree. It exits 1 with a fix when the plugin is missing, disabled, or needs Codex hook approval. `last_report_ms` is the most recent hook observation for this provider in this worktree, in Unix milliseconds. A null value means no report here. An old timestamp can outlive a plugin or session. On home, `hook_seen` distinguishes a session with a hook report from one discovered through the Claude Code registry alone. It cannot guarantee delivery.

| Provider | Setup and limits |
| --- | --- |
| Codex | Installs `agent-harness@agent-harness-local` through a local marketplace. In interactive Codex, open `/hooks` and press `t` on each of the six Agent Harness hooks that needs approval. [Codex hook trust](https://learn.chatgpt.com/docs/hooks) is independent of shell permissions. Install and status query `hooks/list` in a temporary local app-server connection. They never start a conversation or grant trust. |
| Claude Code | On Linux, home reads the selected Claude profile’s `sessions/` registry, excludes SDK entries and checks the process start time before showing a title and busy or idle state. This works before setup. The local marketplace plugin adds [session context and mail](https://code.claude.com/docs/en/hooks). Review it in Claude Code and start a new session. Other platforms rely on hook observations. |
| Antigravity | Installs `agent-harness` via `agy plugin install`. Native presence records the first model call of a turn and the fully idle stop reason. The reporting hook supplies no final answer or session end, so rows can become stale. |

The original Collab draft recorded messages delivered during real Claude Code, Codex exec, and Antigravity turns in isolated profiles on Bob. Antigravity retains the customization inheritance chosen on the first turn for the life of the conversation. New collab conversations inherit customizations, and new ordinary conversations start sealed.

The hooks use the directory reported by the provider and keep a private snapshot under `zig/presence` in the state root, with bounded prompt and answer excerpts when available, model, state and time. Harness children skip presence reporting. A collab member can still receive messages through the same hook. Home also matches native IDs to avoid duplicates.

Address a linked app using the handle on home, for example `agent board post --board parser --to codex-UUID 'Review the grammar?'`. Substitute the full handle. An app can receive direct messages and copies on boards created in its worktree. Broadcasts require an explicitly selected `AGENT_BOARD` in the hook environment. A hook offers at most five messages across all its boards, oldest first per board. Its cursor records what it emitted. If the handle also holds a seat (`board join --as codex-UUID`), the hook skips what that seat has already seen. The log now carries receipts an older binary cannot read, so reinstall hooks that were installed from an earlier build.
 A reply uses `agent board post --board parser --as codex-UUID --to reviewer --reply-to 42 'TEXT'`. Board text grants no authority and never queues a new turn.

### Boards and named peers

A board is an append-only message log that agents share, stored at `<root>/zig/boards/NAME/log.jsonl`. The first post or join creates it.
The first post or join also records its worktree or directory in `scope.json` for
bare `agent` discovery. Existing boards use their first seat's workdir when it
can still be resolved. Explicit board commands continue to address boards by name.

```sh
agent=zig/zig-out/bin/agent
$agent --as reviewer --board parser --model fable --access read-only --post-answer 'Review the parser.'
$agent board post --board parser --to reviewer --kind question 'Is the lexer safe?'
$agent --to reviewer --board parser --access read-only --post-answer=coordinator 'Answer your messages.'
$agent board wait --board parser --for coordinator --after 7 --timeout 10m --json
```

| Command | Purpose |
| --- | --- |
| `board list` | List active boards across worktrees. Add `--all` for inactive and archived boards, or `--recent 5` to narrow by time |
| `board post TEXT` or `board post -` | Post one message. Use `--to a,b` for action, `--cc c,d` for passive copies, `--print-seq` to capture its number, or `--await KIND [--timeout 5m]` (with `--to a,b` or `--to all --all-of a,b`) to post and collect replies in one step |
| `board read` | Seated readers get unread mail in full. Use `--history [--before N] [--limit N]` for non-consuming paged history across all messages, `--seqs` for specific messages or events, and `--all-events` to inspect numbering gaps |
| `board wait` | Wait for mail, observe activity with `--after`, or collect `--reply-to SEQ` replies (recovering saved responders and kind from `--await` requests, with `unlinked` candidate hints and clarification interrupts). Narrow by `--kind`, override senders with `--all-of a,b`, or add `--until-idle` to return when automation goes quiet |
| `board mcp` | Serve `board_post` and `board_read` (including `history: true`) on stdio. Interactive seats also get `board_status` and `board_wait` |
| `board ack` | Mark messages as seen by a peer without reading them, by `--seqs` or `--all` |
| `board join` | Take a seat from a session the harness did not start, with an optional `--role` |
| `board status` | Show each peer as `running`, `idle`, `interrupted`, `interactive`, `closed` or `left`, with its role and unread count, what a running peer is doing, whether a runner holds the board, plus peers' worktrees and current claims |
| `board claim PATH...` | Declare that a peer is working on files or directories. Names any other holder whose claim overlaps |
| `board unclaim [PATH...]` | Release those claims, or every claim the holder has |
| `board run` | Schedule primary recipients. Use `--detach`, `--max-turns N`, `--notify lead` and optional `--check-in 5m --council lead,qa`. Stop with `--stop`, adding `--drain` to wait for workers before closing |
| `board close` | After `board run --stop --drain`, check all seats, close sessions, remove clean merged peer worktrees, and archive the board (locked against new posts, history intact) |
| `board reopen` | Reopen an archived board for new work with history intact and without replaying old mail |
| `board leave` | Give up a seat so that its name can be used again. `--close` closes its session first |

`agent board --help` lists every option. `post`, `join`, `ack`, `claim`, `unclaim` and `leave` take the board's append lock, as does a `read` or `wait` that records what its reader saw. Closing a seat also takes its session lock. With `--json`, `read` and `wait` print one record per line and end with `{"type":"cursor","seq":N}`. Pass that `seq` as the next `--after`. Collective waits also emit a `wait` result before the cursor. A `--seqs` read ends with `{"type":"head","seq":N}`. A peer is `running` only while its turn holds the session's lock. `interrupted` means that the turn was stopped or its process is gone. Plain `read` and `wait` end with a `peers:` line that gives each peer's state.

- `--as NAME` joins the board with a new session, or continues the session NAME already holds. `--to NAME` requires an active peer. Both take `--board`, which defaults to `AGENT_BOARD`, and neither combines with `--resume`, `--fork` or `--close`. A seat remembers the `--access` and `--role` it joined with, and a later turn that names neither keeps them.
- With no prompt, `--as NAME` seats a peer without calling a model, and `--to NAME` has the peer act on the unread mail addressed to it, or exit 0 when there is none. `--detach` starts a board turn in the background and prints `peer`, `session`, `run` and `state` (`running`, `idle`, `busy` or `failed`).
- A bare post stays in history. Names in prose never route new messages. Use `--to all` for a broadcast. Replies default to the parent author, even with `--cc`. Only `--to` redirects a reply. Old log entries retain their earlier addressing. Upgrade the runner and reconnect older MCP clients before mixing versions.
- [Board recipes](docs/boards.md) cover parallel reviews, operator permissions and council check-ins. Read the [resource guide](docs/board-resources.md) before leaving a job running across turns.
- `--kind` is `brief`, `note`, `question`, `answer`, `review`, `handoff` or `done`.
- A peer has seen a message once it has had the complete text, replied to it with `--reply-to`, or acknowledged it with `board ack`. A turn's preamble counts for the messages it printed whole, once that turn completes. A `read` or `wait` made `--as` a seated peer counts for every message it printed whole; a preview does not. `AGENT_PEER` stands in for `--as` only in that peer's own turn, or for an interactive seat outside any harness turn. `--for NAME` only chooses whose inbox to show, so looking at another peer's inbox marks nothing. What a peer has seen is a receipt in the log with no sequence number, so it never appears in a read and leaves no gap. `board status --json` still gives `committed_through`: the seq below the peer's oldest unread message.
- Each turn's preamble has room for 8 KiB. It keeps the peer's unseen messages in this order of preference: briefs, other messages sent to it or naming it, broadcasts, `done` reports, then previews of other peers' traffic. What does not fit is counted and the first five are listed, with the tool or command that fetches them. A message listed that way stays unread until the peer reads it, and the runner starts no further turn for it alone.
- `board join` seats a session that the harness cannot run, such as the one a person or an orchestrating agent is typing in. Peers reach it by posting. `--to NAME 'PROMPT'`, `--steer` and `--interrupt` refuse it, and the runner never wakes it.
- `agent board run --board B` wakes idle hosted seats with actionable mail. See [the stories](docs/boards.md#10-let-the-team-run-itself).
- A seated peer gets `board_post` and `board_read` tools from `agent board mcp`, which the harness starts for its provider. They work under read-only access on Claude, both Codex routes, Antigravity and Pi. A full-access Antigravity peer uses the CLI. An interactive seat can connect explicitly to the same stdio server.
- The provider receives a preamble with its teammates and unread messages, followed by your prompt. The session records your prompt without the preamble. The messages it printed whole count as seen once that turn completes. A failed turn offers them again on the next manual turn.
- `--post-answer` posts the answer, up to 16 KiB, to the whole board as a message of kind `done`, so wait for it with `--kind done` or no `--kind`. `--post-answer=PEER` addresses one peer. Attach the name with `=`. A shortened answer names the `agent status` command that prints it whole, and `run_finished` carries its `posted_seq`.
- If the first turn of a new peer never starts, or the provider refuses it before binding a session, the peer leaves the board automatically. If a peer's session is closed, run `board leave` before reusing the name.
- `board leave --close` retires the session as `--close ID` does, then gives up the seat. If the session is busy or the close can be retried, the peer keeps its seat. A session that is missing or already closed does not stop it from leaving.
- `--as NAME --worktree` seats a new peer in its own linked Git worktree at `<root>/zig/boards/BOARD/worktrees/NAME`, on branch `board/BOARD/NAME` cut from the commit the caller has checked out (`-C` picks another checkout). Every later `--to NAME` turn runs there, in the same subdirectory the caller stood in. Without `--worktree` a peer shares the caller's directory. The turn prints `worktree:` and `branch:`, and `board status` lists each worktree with the commits it is `ahead` of the caller's checkout and its count of `dirty` paths. Merge the branch from the caller's checkout with `git merge`.
- A peer with a worktree leaves only with `board leave --close`, which removes the worktree and its branch. It refuses, changing nothing, while the worktree has uncommitted or untracked paths, has HEAD off its branch, cannot be read by Git as the peer's checkout, or has commits the caller's checkout does not contain; the refusal names what is left and the commands to keep or discard it. `--force` removes it regardless, and is also needed after a cherry-pick or squash merge, which Git cannot show as merged.
- Codex at `--access workspace` cannot commit from a linked worktree, because Git writes to the main repository's `.git`. Such a turn is refused. Use `full`, or `read-only` for a peer that only reads.
- A claim is declared by a command and never inferred. It is advice: nothing stops another peer from editing a claimed path. Paths are stored relative to the repository, so a claim means the same file in every worktree, and two claims overlap when one path equals or contains the other. Any name can claim, seated or not; `--as` defaults to `AGENT_PEER`, then `coordinator`. A holder's claims end when it leaves the board. Peers see other peers' claims in their preamble. Bare `agent` lists, for the boards of the current worktree, a `worktrees` table of peers seated from this repository with their branch and path, and a `claims` table of this repository's claims.
- `resume:` and `resume_command` name the peer on a board turn, as in `--board parser --to reviewer`. Other turns use `--resume`.
- After the provider has answered, a failed board write is a `warning:` line before the answer.

A peer's first turn also carries the board conventions. A peer that posts with the board tools, or has read-only access, is told to cite `#SEQ` instead of pasting. A peer that runs `agent board` itself, such as a full-access Antigravity peer, is also told how to look a message up, to carry the printed `cursor` forward, and to address only whoever must act next. Later turns leave them out.

### Skills for other agents

`agent skill install` adds orchestration discovery and board guidance to Claude Code, Codex and Antigravity. It writes two skills into `~/.claude/skills`, `~/.codex/skills` and `~/.gemini/config/skills`.

| Skill | For |
|---|---|
| `agent-boards-peer` | A session that was started in an app, not seated with `--as`, and is asked to work on a board |
| `agent-orchestrator` | A session asked to coordinate agents. Points to the CLI help for workflow discovery and includes an explicit board walkthrough. |

```sh
$agent skill                         # each skill in each app: missing, current or stale
$agent skill install --target codex  # claude, codex, agy or all (default)
$agent skill show agent-orchestrator
```

Install leaves a current copy untouched and rewrites a stale one. When every copy is already current it prints nothing and exits with 0. Installed commands name the executable by its full path unless `agent` on `PATH` already is that executable, and a copy is `stale` once the path no longer matches. A mistake prints `error:` and `help:` and exits with 2. A peer seated with `--as` needs no skill.

There is no MCP or plugin tool bridge for a coordinator in Antigravity. Fresh Antigravity sessions given only the playbook seated Claude and Codex workers, started the runner, waited on the board, and landed verified work through their ordinary shell tool without opening `--help`. The playbook's commands are the ones in [the runner story](docs/boards.md#10-let-the-team-run-itself).

The skill text lives in [src/skill.zig](src/skill.zig) with every command as argv. `zig build check` fails when a copy under [skills/](skills/) differs from what the CLI generates, or when a command in a skill no longer parses. After changing a board command, update the skills and run `just zig-skills`.

Board turns set `AGENT_BOARD`, `AGENT_BOARD_DIR`, `AGENT_PEER`, `AGENT_SESSION_ID`, `AGENT_STATE_DIR` and `AGENT_BIN` in the provider's environment, so an agent can run `$AGENT_BIN board post TEXT` as itself. Every turn sets `AGENT_CALLER` in the environment of the provider process it starts. On `codex-app-server` tools run inside the shared daemon, so neither it nor the board variables reach them; board peers there get literal commands in their preamble. Other turns and `--close` remove the first four, so a nested agent does not inherit its parent's seat.

For Antigravity, use a catalog family such as `helium`, `hydrogen`, `carbon` or `neon`, or pass `--provider agy`. Resume works as above. There is no `--fork`.

```sh
zig/zig-out/bin/agent --model helium --access read-only 'Read the main module.'
```

## Configuration and selection

`--create-config` publishes an editable starter at `~/.agent/config.json` with mode 0600. A newly created `~/.agent` directory has mode 0700. Running setup again reports the existing destination and preserves your edits. The starter is shared with Go and Rust and includes provider and caller defaults, two sprint planner roles, and Pi router entries.

```sh
zig/zig-out/bin/agent --create-config
zig/zig-out/bin/agent --explain --role df-sprint-plan/claude
zig/zig-out/bin/agent --explain --role df-sprint-plan/codex --model astra-6.3 --access workspace
```

For a fresh turn, the first available model wins.

1. `--model`
2. The selected role's `model`
3. `providers[NAME]` when you pass `--provider NAME`
4. `callers[NAME]` for a detected Claude, Codex or Antigravity (`agy`) caller
5. The global `default`

An explicit provider without a model or configured provider default reports the missing entry. An empty home config works with explicit models such as `--model fable`. Without a selected model, pass `--model` or create the starter. A role must exist even when a flag overrides its model. Roles can supply just effort or access.

A recognized `AGENT_CALLER` value (`claude`, `codex`, `agy`, `pi`, or `shell`) takes precedence over provider markers. Otherwise, a nonempty `CLAUDECODE` other than `0`, or a nonempty `CLAUDE_CODE_SESSION_ID`, indicates Claude. A nonempty `CODEX_THREAD_ID` indicates Codex. A nonempty `ANTIGRAVITY_AGENT` other than `0` indicates Antigravity. Conflicting markers or none use the global default when no earlier setting applies. The CLI sets `AGENT_CALLER` in the environment of the provider it launches (the shared `codex-app-server` daemon excepted). The inherited value identifies the last provider launched by Zig until overridden, even when a process outside the harness intervenes.

The [shared catalog](../catalog/README.md) resolves built-in families such as `fable`, `opus` and `sonnet` (5.6 is the newest of both), `sol`, and agy's `helium`, `hydrogen`, `carbon` and `neon`, short Claude names such as `claude-fable`, and versions such as `fable-5.2`. A family pin such as `"aliases": {"fable": "claude-fable-5-1"}` applies to `fable` and `claude-fable`. Explicit versions bypass the pin. Pins require a same-provider native ID. To migrate a custom name such as `"solar": "gpt-6.3-astra"`, remove it from `aliases`, add `"solar": {"model": "gpt-6.3-astra"}` under `roles`, and run with `--role solar`.

Known native model IDs such as `gpt-6.3-astra` also select a route. Supply `--provider` for a native ID whose route Zig cannot infer. A recognized shorthand must agree with the explicit provider. The provider decides whether it accepts the native ID and effort.

`--effort` overrides the role and `--effort ""` requests the provider default. Access follows `--access`, the selected role's `access`, the home `access`, then built-in `full`. `--explain` emits one JSON object with the effective provider, transport, model, effort, access, caller, optional role, and the sources of those choices. `effort: null` delegates effort to the provider. A `pin_source` identifies the applied family pin. The preview is limited to selection and skips checks for the working directory, output schema, and provider availability. It creates no session or event log.

Zig runs Claude Code, Codex exec, the Codex app-server, Antigravity (`agy`) and embedded Pi. It accepts the shared file's `compaction` settings but does not use them.

Codex supports `full`, `workspace` and `read-only`. Claude `read-only` runs with `--permission-mode dontAsk --tools Read,Glob,Grep` and no MCP servers from your configuration, so it has no shell, edit or plan-writing tools. On Claude, `full` bypasses permission prompts.

Antigravity supports `full` and `read-only`. `full` skips permission prompts. `read-only` allows file reads and denies writes, commands, MCP and URL access through agy's permission settings. A read-only board peer is allowed one MCP server, its own board tools. `agy` takes the prompt as a command argument, so a prompt over 120 KiB, including a board preamble, fails with `PromptTooLarge`. Name a file path in the prompt instead.

### Role tool filters

On Claude and Pi, a role can narrow the built-in tools with `tools.allow` or `tools.deny`, but not both.

```json
{ "roles": { "reader": { "model": "sonnet", "tools": { "allow": ["Read", "Grep"] } } } }
```

- On Pi, use [its tool names](#embedded-pi). An unknown name, or a writing tool allowed under `read-only`, fails before launch. The next four points are about Claude.
- Use Claude's exact tool names. An `allow` name Claude does not list, or a `deny` name that Claude still lists, stops the turn with `UnsupportedToolFilter`. A `deny` name that matches no tool is not detected. The prompt has been sent by then. A bound session stays resumable.
- An `allow` list also drops your MCP servers, and an empty one allows no tools. MCP tool names are refused in either list.
- With `--output-schema`, `StructuredOutput` is added to an `allow` list.
- Under `read-only`, `allow` can name only `Read`, `Glob` and `Grep`.
- The filter applies to the invocation that passes `--role` and is not saved. Repeat `--role` on `--resume` and `--fork` to keep it.
- On other routes, a role with either list fails before launch.

### Extra provider arguments

`--harness-args` passes extra flags to `codex exec` or `agy`. Attach the value with `=`. It is split like shell words, without expansion.

```sh
zig/zig-out/bin/agent --model sol --harness-args='--color never' 'Find the entry point.'
```

It needs a new session with `--access full`. The arguments are saved and reused on every resume, which then requires `full` too. Passing `--harness-args` with `--resume` or `--to` is an error. It cannot contain `--` or set what the harness controls, such as the model, effort, access, output format or session.

## Retained state

To resume from another directory, copy the `resume:` line once the turn has ended. With `--events`, `run_started` includes `resume_command` at admission, and `run_finished` repeats it only when the session is resumable. A JSON `resume_command` includes the quoted executable path (or `agent` if path lookup fails), the quoted absolute `--state-dir`, `--resume` with the harness session ID (or `--board` and `--to` on a board turn), and `--access LEVEL`. Append turn options followed by a quoted prompt or `-` for stdin. Omit `-C` to use the saved working directory. If you pass `-C`, it must resolve to that same directory.

When writing the command yourself, repeat `--access` on every turn that needs a specific level (including `--access full` to override a restricted default in `~/.agent/config.json`). A role's access applies when you pass `--role` again. Resume and fork resolve access from current settings and fall back to `full`.

Keep the same provider home and account. If you set `CODEX_HOME` (default `~/.codex`), `CLAUDE_CONFIG_DIR` (default `~/.claude`) or `ANTIGRAVITY_HOME` (default `~/.gemini/antigravity`), use the same absolute path across directories. The CLI checks the resolved provider home path. Account changes inside that home or through a launcher fall outside that check. Use the original session's state root for `--resume` and `--close`. The CLI chooses the root from `--state-dir DIR`, then `AGENT_STATE_DIR`, then `~/.agent`. Configuration always comes from `~/.agent/config.json`.

Resume and fork keep the saved route, model, and effort. Sessions that delegated model choice still do so. Any provider, model, or effort supplied for continuation, including model or effort from a role after flag overrides, must agree with the saved values. Changing fresh defaults or pins leaves plain continuation on its saved identity. `--close` works independently of configuration validity.

`ProviderLaunchFailed` means the provider could not start. The `error:` line identifies the executable and the launch error. An unbound session closes locally after a launch failure. An already bound session stays resumable. A Codex warning about fallback model metadata can precede `turn.started` and a final refusal. If Codex rejects the request and exits unsuccessfully, the CLI prints its reason with `status: failed`.

Each session has a private directory under `<root>/zig/sessions/SESSION_ID/`. Keep it private even after close. Prompts, answers and diagnostic messages can contain sensitive data. The provider keeps the transcript of each turn. The harness does not copy it.

- `owner.lock` excludes competing turns and close operations. Busy operations fail immediately. Calling a provider directly bypasses this protection.
- `session.json` holds the native binding, the selection, the worktree, the first prompt, the lifecycle and one record per finished turn: its outcome, start and end in Unix milliseconds, access, and on failure the harness error name and the provider's own message. A pending turn blocks further prompts, even if an answer reached disk just before an interruption. Read it with `agent status ID`. The harness never resends a prompt automatically. A turn the provider ends itself with an error, such as rejected arguments or a usage limit, is recorded as failed and leaves a bound session resumable.
- `answer` holds the latest answer in full, which `agent status ID` prints. It is saved before delivery to stdout and replaced by the next answer. Earlier answers are not kept.
- `schema.json` holds an inline `--output-schema` with mode 0600.
- `pi/history.jsonl` holds a Pi session's conversation, because Pi has no other store.
- A session saved by an earlier release has a `runs/` directory with a `run.json` and an `events.jsonl` per turn. It reads as before. The next turn or close rewrites it in this layout and deletes `runs/`.
- `--close ID` retires the session and keeps the records. It archives a bound Codex thread and closes Claude, agy and Pi locally, without a network or key. If Codex cannot be started, retry with explicit close. If Codex exec runs and refuses, as it does for a thread already archived, the close completes as unconfirmed. An app-server thread that is already archived closes as archived. A completed close repeats its saved disposition. An unconfirmed release means prior work may still be running.

### Turn options

- Stdout carries [the whole result](#what-a-turn-prints). With `--events`, stderr is [JSONL](#following-a-turn).
- `--json` prints one JSON object on stdout with the session and run IDs, selection, access, `output`, usage, `resumable` and, when resumable, `resume_command`. `output` is always a string, so decode it again for a structured answer. A failure prints an object with `error` and `status`.
- `--result-file PATH` also writes the answer to PATH, or the JSON object with `--json`, replacing the file atomically before `run_finished`. If that fails, `run_finished` has `ok: false`, the answer still goes to stdout, and the exit status is 1.
- Pass a quoted prompt, `-` for stdin, or `--prompt-file PATH`. Put `--` before a prompt that starts with a hyphen. Use `-C DIR` or `--workdir DIR` to choose the working directory.
- `--output-schema PATH|JSON` prints only the answer on stdout, so it can be piped to a JSON reader. The other lines, and any failure, go to stderr. It takes a file relative to the caller, or inline JSON starting with `{`. Malformed JSON fails before a session is created. Codex receives the file path. Claude receives the contents through `--json-schema`, and the harness returns its native `structured_output` as JSON. Pi receives them as instructions. Missing structured output fails the turn.
- Every value option also accepts `--flag=VALUE`. Use that form for a value that starts with a hyphen.
- Codex accepts `--effort` levels `none`, `minimal`, `low`, `medium`, `high`, `xhigh` and `max`. Claude accepts `low` through `max`. Antigravity accepts `low`, `medium`, `high` and `xhigh`; a model ID ending in `-low` through `-xhigh` fixes its effort, and a different `--effort` fails with `EffortConflict`. Pi accepts none. Model support varies.
- `--idle-timeout` sets the maximum silence while reading stdout and stderr. Time inside an open tool call does not count toward `--idle-timeout` on Claude and Codex exec; `agy` is unchanged. The default is `10m`. Use whole seconds, minutes or hours. Active turns have no overall time limit.
- SIGINT, SIGTERM and SIGHUP stop the turn, the provider and the command it was running within a second. The turn is recorded as interrupted, `status` is `interrupted` and the exit status is 1. The session cannot be continued afterwards. To stop a turn and keep its session, use `--interrupt` on a route where it [stays resumable](#steering-and-interrupting).

## Library

[The interactive example](examples/chat.zig) runs a read-only conversation with one `AgentHarness`. Build it with `(cd zig && zig build chat)`, then run `zig/zig-out/bin/chat claude`, `zig/zig-out/bin/chat agy`, `zig/zig-out/bin/chat codex-app-server`, `zig/zig-out/bin/chat pi [MODEL]`, or `zig/zig-out/bin/chat` for Codex exec. Enter a prompt per line and a blank line to exit. The example uses the provider's own model default. For Pi, that is `AGENT_PI_MODEL` or `diffusion/deepseek-4.1-flash`.

To use the library from another package, add this directory as a path dependency and import its `agent` module.

```zig
// build.zig.zon
.dependencies = .{
    .agent_harness = .{ .path = "../agent-harness/zig" },
},
```

```zig
// build.zig
const agent = b.dependency("agent_harness", .{
    .target = target,
    .optimize = optimize,
}).module("agent");
exe.root_module.addImport("agent", agent);
```

```zig
var harness: agent.AgentHarness = .{ .claude = .{} };
const result = try harness.runTurn(io, gpa, .{
    .prompt = "Find the entry point.",
    .access = .@"read-only",
    .idle_timeout = .fromSeconds(600),
}, observer);
defer result.deinit(gpa);
```

[The API](src/agent/root.zig) takes resolved options. Keep model and directory strings alive while using the harness. An optional `environ_map` lets the embedder supply a child environment; Pi reads its API key from `environ_map`. Keep `environ_map` alive for the turn. Reuse the harness for automatic resume. To continue a known Claude or app-server session set `.session = .{ .existing = try agent.nativeId(id) }`, or use `.fork` in place of `.existing` to branch. Both bind the new ID before the turn runs. Pi keeps its conversation in `history_path`, and starts afresh every turn without one. To continue a Pi session, set the same path, which must still exist, and call `setSessionId`. To branch, set `fork_from` to the parent's path and `history_path` to a new one.

Each call blocks and delivers `Event` values inline to `onEvent`. Event slices last through the callback. Pi calls `onEvent` from worker threads, one call at a time. Return an error to stop the local child. The harness waits for that child and never automatically resends the prompt. Stopping a local process cannot confirm remote cancellation.

Each successful result owns its answer and model rows. Call `result.deinit(gpa)` when finished. For typed answers, use `agent.codec.Json(T).decode(arena, result.output, null)`. The same codec provides `encode` and `writeSchema`. The caller owns typed decoding and the lifetime of the decoded data.

### Following a turn

Stderr and provider callbacks share one unified `agent.Event` union serialized directly by `agent.codec.Json(agent.Event)`. Each line is an object with `type` first.

| Mode | Stderr |
| --- | --- |
| no `--events` | Nothing, except the lines around the answer with `--output-schema` |
| `--events` or `--events=action` | `run_started`, `session_bound`, `step_started`, `text`, `reasoning`, `tool_started`, `tool_finished`, `file_change`, `diagnostic`, `step_ended`, `run_finished`, `session_closed` |
| `--events=live` | The same, plus `part_started`, `part_delta` and `step_streamed` |

Attach the mode with `=`. A separate word is the prompt. An admitted run ends with `run_finished`, which carries `ok`, `diagnostic` on failure, usage, access, `resumable` and, after `--post-answer`, `posted_seq`. A later `diagnostic` can only report a delivery failure, such as a closed stdout.

`tool_finished` has the same fields for Claude and Codex: `id`, `ok`, `output`, `output_bytes`, `truncated`, and `exit_code` or `parent` when known. Stderr keeps at most the last 2 KiB of `output`, cut on a UTF-8 boundary, and `output_bytes` gives the full size. The provider's own transcript keeps the full output. Empty `reasoning` is left out of stderr.

Treat stderr events as sensitive too. They include tool arguments, output excerpts and delegated work.

For Claude, each `step_started` identifies one assistant message and model.

- Append each `part_delta` by `step` and `index` for a live preview. The completed `text`, `reasoning` or `tool_started.input_json` replaces that preview. Thinking text can be empty.
- `tool_started.input_json` is a JSON string containing the complete arguments. Match the call and result by `id`. Delegated work uses the same events with `parent` set to the ID of the call that started it.
- `step_streamed` marks the end of the message stream. Tool results can arrive on either side of it. `step_ended` follows both and includes the native `finish_reason` and message `tokens`. Use `run_finished` or the returned result for the turn totals.

Codex exec emits one step per turn. The callback includes each original JSON line once in `raw_native.json` alongside Zig progress. Decode that string to match command items by `item.id` and inspect `command`, `status`, `aggregated_output` and numeric `exit_code`. For messages, inspect `item.phase` for `commentary` or `final_answer` when supplied.

When the Codex read-only sandbox rejects a patch, Codex exec can report the rejection on stderr without emitting a tool item. Watch for a `diagnostic` event with the rejection message in `--events`.

### Usage

Pi adds up what the router reports for each step into `usage.turn`.

Claude reports `usage.turn` from its final result, including on resume. Cache reads and writes are separate from uncached input. Reported thinking tokens are separated from output. `usage.session_total` is null.

Codex 0.177.3 reports cumulative usage on resume. `usage.session_total` is that snapshot with cached reads and reasoning separated out. `usage.turn` is the difference between consecutive snapshots when one harness owns the conversation. The CLI retains a baseline across processes. An API schema rejection before model work preserves the known baseline, including zero for a fresh session. Other failed turns can leave the next turn's usage unknown. A bare library resume by native ID has no baseline. Missing or regressing counters leave the turn count unknown. Never add session totals together.

The app-server reports a running total for the thread. The harness subtracts the total from before the turn. A fork, or a resume after a failed turn, can lack that starting point, and then `usage.turn` is null.

## Development

Run `just zig-watch` from the repository root for incremental builds and `just zig-check` for Debug and ReleaseSafe. Both build the CLI and chat example without making provider calls. The [archived prototype](../inspiration/index/README.md) remains separate.
