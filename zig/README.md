# Zig Agent Harness

Start a task and continue it later from another process with its harness ID. Requires Zig 0.17.1 and an authenticated `codex` or `claude` on PATH. Tested on Linux with Codex CLI 0.177.3 and Claude Code 2.1.346.

## CLI

From the repository root, build the local binary and preview a choice before running a task.

```sh
(cd zig && zig build)
zig/zig-out/bin/agent --explain --model astra-6.3 --access read-only
zig/zig-out/bin/agent --model astra-6.3 --events --access read-only 'Find the entry point for this project.'
zig/zig-out/bin/agent --resume SESSION_ID --access read-only 'Which module does it call first?'
zig/zig-out/bin/agent --close SESSION_ID
```

Replace `SESSION_ID` with the `session_…` ID from stderr. This replaces the old CLI's native UUID interface. Start a new session to use the retained CLI. It cannot import native UUIDs, run IDs or other implementations' sessions. The [library](#library) still accepts native continuations.

**Access is chosen again on every turn.** With no restriction configured, plain resume or fork requests **full**, even after a read-only turn. Repeat the flag or set the default in your home configuration. See the [decision and native evidence](../docs/zig-resume.md).

For Claude, start with a catalog family such as `fable`. Use the resulting harness ID to branch. Once Claude binds the child, the parent can take another turn while the child is working. Use the new ID to continue the child.

```sh
zig/zig-out/bin/agent --model fable --access read-only 'Read the main module.'
zig/zig-out/bin/agent --fork SESSION_ID --access read-only 'Suggest another design.'
zig/zig-out/bin/agent --resume CHILD_ID --access read-only 'Expand on that alternative.'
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
4. `callers[NAME]` for a detected Claude or Codex caller
5. The global `default`

An explicit provider without a model or configured provider default reports the missing entry. An empty home config works with explicit models such as `--model fable`. Without a selected model, pass `--model` or create the starter. A role must exist even when a flag overrides its model. Roles can supply just effort or access.

A recognized `AGENT_CALLER` value (`claude`, `codex`, `agy`, `pi`, or `shell`) takes precedence over provider markers. Otherwise, a nonempty `CLAUDECODE` other than `0`, or a nonempty `CLAUDE_CODE_SESSION_ID`, indicates Claude. A nonempty `CODEX_THREAD_ID` indicates Codex. Both or neither use the global default when no earlier setting applies. The CLI sets `AGENT_CALLER` in the child environment. The inherited value identifies the last provider launched by Zig until overridden, even when a process outside the harness intervenes.

The [shared catalog](../catalog/README.md) resolves built-in families such as `fable`, short Claude names such as `claude-fable`, and versions such as `fable-5.2`. A family pin such as `"aliases": {"fable": "claude-fable-5-1"}` applies to `fable` and `claude-fable`. Explicit versions bypass the pin. Pins require a same-provider native ID. To migrate a custom name such as `"solar": "gpt-6.3-astra"`, remove it from `aliases`, add `"solar": {"model": "gpt-6.3-astra"}` under `roles`, and run with `--role solar`.

Known native model IDs such as `gpt-6.3-astra` also select a route. Supply `--provider` for a native ID whose route Zig cannot infer. A recognized shorthand must agree with the explicit provider. The provider decides whether it accepts the native ID and effort.

`--effort` overrides the role and `--effort ""` requests the provider default. Access follows `--access`, the selected role's `access`, the home `access`, then built-in `full`. `--explain` emits one JSON object with the effective provider, transport, model, effort, access, caller, optional role, and the sources of those choices. `effort: null` delegates effort to the provider. A `pin_source` identifies the applied family pin. The preview is limited to selection and skips checks for the working directory, output schema, and provider availability. It creates no session or event log.

Zig launches Claude Code and Codex exec. The shared file can contain app-server, Antigravity, and Pi settings for other implementations. Selecting one of those routes or a role with an allow or deny list, including an empty list, fails before launch.

Codex supports `full`, `workspace` and `read-only`. Claude maps `read-only` to native plan mode, which still permits writing a plan under `$CLAUDE_CONFIG_DIR/plans/` (by default `~/.claude/plans/`). On Claude, `full` bypasses permission prompts.

## Retained state

To resume from another directory, copy the `Resume with` command from stderr once a bound session is ready for another turn. With `--events`, `run_started` includes `resume_command` at admission, and `session_bound` confirms a binding. The command includes the quoted executable path (or `agent` if path lookup fails), the quoted absolute `--state-dir`, and `--resume` with the harness session ID. Append turn options followed by a quoted prompt or `-` for stdin. Omit `-C` to use the saved working directory. If you pass `-C`, it must resolve to that same directory.

Repeat `--access read-only` or `--access workspace` (Codex only) on every turn that needs it, or set a restricted default in `~/.agent/config.json`. A role's access applies when you pass `--role` again. Resume and Claude fork resolve access from current settings and fall back to `full`.

Keep the same provider home and account. If you set `CODEX_HOME` (default `~/.codex`) or `CLAUDE_CONFIG_DIR` (default `~/.claude`), use the same absolute path across directories. The CLI checks the resolved provider home path. Account changes inside that home or through a launcher fall outside that check. Use the original session's state root for `--resume` and `--close`. The CLI chooses the root from `--state-dir DIR`, then `AGENT_STATE_DIR`, then `~/.agent`. Configuration always comes from `~/.agent/config.json`.

Resume and Claude fork keep the saved route, model, and effort. Sessions that delegated model choice still do so. Any provider, model, or effort supplied for continuation, including model or effort from a role after flag overrides, must agree with the saved values. Changing fresh defaults or pins leaves plain continuation on its saved identity. `--close` works independently of configuration validity.

`ProviderLaunchFailed` means the provider could not start. Stderr and `run.json` identify the executable and the launch error. An unbound session closes locally after a launch failure. An already bound session stays resumable. A Codex warning about fallback model metadata can precede `turn.started` and a final refusal. If Codex rejects the request and exits unsuccessfully, the CLI reports `CodexFailed`.

Each session has a private directory under `<root>/zig/sessions/SESSION_ID/`. Keep it private even after close. Prompts, answers, diagnostic messages and tool output can contain sensitive data.

- `owner.lock` excludes competing turns and close operations. Busy operations fail immediately. Calling a provider directly bypasses this protection.
- `session.json` holds the native binding, selection, lifecycle and pending run ID. A pending run blocks further prompts, even if an answer reached disk just before an interruption. Check the printed paths. The harness never resends a prompt automatically. A turn the provider ends itself with an error, such as rejected arguments or a usage limit, is recorded as failed and leaves a bound session resumable.
- `runs/RUN_ID/run.json` records the prompt, requested settings, timestamps in Unix milliseconds, answer or error and [usage by model](#usage). On failure, `diagnostic` holds the harness error name and `diagnostic_details` holds any structured provider errors or launch explanation. A finished answer is saved before delivery to stdout. An interrupted run can retain only the original request.
- `runs/RUN_ID/events.jsonl` streams progress in both output modes, including private native frames. An incomplete log can end mid-line. Only the session checkpoint determines readiness.
- `--close ID` retires the session and keeps the records. It archives a bound Codex thread and closes Claude locally. If Codex cannot be started, retry with explicit close. If Codex runs and refuses, as it does for a thread already archived, the close completes as unconfirmed. A completed close repeats its saved disposition. An unconfirmed release means prior work may still be running.

### Turn options

- The final answer goes to stdout. Plain stderr prints IDs and absolute paths before launch. With `--events`, stderr is JSONL starting with `run_started` on admission. Public `session_bound` identifies the harness session. A `text` event may be an interim update. Native frames stay in the private log.
- Pass a quoted prompt or `-` for stdin. Use `-C DIR` to choose the working directory.
- `--output-schema PATH` forwards a file to Codex. For Claude the harness reads the file relative to the caller, passes its contents to `--json-schema` and returns the native `structured_output` as JSON. Missing structured output fails the turn.
- Claude accepts `--effort` levels `low`, `medium`, `high`, `xhigh` and `max` subject to model support.
- `--idle-timeout` sets the maximum silence while reading stdout and stderr. The default is `10m`. Use whole seconds, minutes or hours. Active turns have no overall time limit.

## Library

[The interactive example](examples/chat.zig) runs a read-only conversation with one `AgentHarness`. Build it with `(cd zig && zig build chat)`, then run `zig/zig-out/bin/chat claude` or `zig/zig-out/bin/chat` for Codex. Enter a prompt per line and a blank line to exit. The example uses the provider's own model default.

```zig
var harness: agent.AgentHarness = .{ .claude = .{} };
const result = try harness.runTurn(io, gpa, .{
    .prompt = "Find the entry point.",
    .access = .@"read-only",
    .idle_timeout = .fromSeconds(600),
}, observer);
defer result.deinit(gpa);
```

[The API](src/root.zig) takes resolved options. Keep model and directory strings alive while using the harness. An optional `environ_map` lets the embedder supply a child environment. Keep it alive for the turn. Reuse the harness for automatic resume. To continue a known Claude session set `.session = .{ .existing = try agent.nativeId(id) }`, or use `.fork` in place of `.existing` to branch. Claude binds the new ID at initialization.

Each call blocks and delivers `Event` values inline to `onEvent`. Event slices last through the callback. Return an error to stop the local child. The harness waits for that child and never automatically resends the prompt. Stopping a local process cannot confirm remote cancellation.

Each successful result owns its answer and model rows. Call `result.deinit(gpa)` when finished. For typed answers, use `agent.codec.Codec(T).decode(arena, result.output, null)`. The same codec provides `encode` and `writeSchema`. The caller owns typed decoding and the lifetime of the decoded data.

### Following a turn

`--events` shows complete actions on stderr. For Claude, watch for `tool_started` with the tool name, file path or description when supplied, then `tool_finished` with the matching ID and success flag. Full arguments, Claude tool output, fragments and child transcripts are available through the callback and private `events.jsonl`. Treat both as sensitive, including file contents and delegated prompts.

For Claude, each `step_started` identifies one assistant message and model.

- Group `part_started` and `part_delta` by `message_id` and `index`. Append deltas for a live preview. The completed `text`, `reasoning` or `tool_started.input_json` replaces that preview. Thinking text can be empty.
- Read `tool_started.input_json` as a JSON string containing the complete arguments before the result. Match the call and result by `id`. For delegated work, `tool_progress.id` is the parent call, `role` is the sender and `child` contains a text block, reasoning, tool call or result. Pair child calls and results by `child.id`.
- `step_streamed` marks the end of the message stream. Tool results can arrive on either side of it. `step_ended` follows both and includes the native `finish_reason` and message `tokens`. Use the returned result or finished `run.json` for the turn totals.

Codex exec emits one step per turn. The callback and log include each original JSON line once in `raw_native.json` alongside Zig progress. Decode that string to match command items by `item.id` and inspect `command`, `status`, `aggregated_output` and numeric `exit_code`. For messages, inspect `item.phase` for `commentary` or `final_answer` when supplied.

When the Codex read-only sandbox rejects a patch, Codex exec can report the rejection on stderr without emitting a tool item. Watch for a `diagnostic` event with the rejection message in `--events`.

### Usage

`result.usage.models` and `run.json`’s `usage.models` contain rows with `model`, `tokens` and optional `cost_usd`. Claude supplies these through `modelUsage`. This breakdown can include delegated work beyond the parent turn. Do not add step, turn and model counts together. Codex exec gives no price and does not identify its own default model. A Codex row requires a model selected by the caller or CLI and a known turn count.

Claude reports `usage.turn` from its final result, including on resume. Cache reads and writes are separate from uncached input. Reported thinking tokens are separated from output. `usage.session_total` is null.

Codex 0.177.3 reports cumulative usage on resume. `usage.session_total` is that snapshot with cached reads and reasoning separated out. `usage.turn` is the difference between consecutive snapshots when one harness owns the conversation. The CLI retains a baseline across processes. An API schema rejection before model work preserves the known baseline, including zero for a fresh session. Other failed turns can leave the next turn's usage unknown. A bare library resume by native ID has no baseline. Missing or regressing counters leave the turn count unknown. Never add session totals together.

## Development

Run `just zig-watch` from the repository root for incremental builds and `just zig-check` for Debug and ReleaseSafe. Both build the CLI and chat example without making provider calls. The [archived prototype](../inspiration/index/README.md) remains separate.
