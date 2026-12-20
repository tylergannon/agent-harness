# Zig Agent Harness

Run one turn, observe its events and keep the native ID for the next prompt. Requires Zig 0.17.1 and an authenticated `codex` or `claude` on PATH. Tested on Linux with Codex CLI 0.177.3 and Claude Code 2.1.346.

## CLI

From the repository root, build and run the local binary. These commands use live model tokens.

```sh
(cd zig && zig build)
zig/zig-out/bin/agent --provider claude --events --access read-only 'Find the entry point for this project.'
zig/zig-out/bin/agent --provider claude --resume SESSION_ID --access read-only 'Which module does it call first?'
zig/zig-out/bin/agent --provider claude --fork SESSION_ID --access read-only 'Suggest a different entry point.'
```

Replace `SESSION_ID` with the ID from stderr. Use the same provider, account and working directory. A Claude fork starts from the parent conversation and returns a new ID. Use that ID to continue the branch. The harness keeps no separate history.

Codex is the default. Only Codex supports archiving through the harness.

```sh
zig/zig-out/bin/agent --access read-only 'Find the entry point for this project.'
zig/zig-out/bin/agent --resume THREAD_ID --access read-only 'Which module does it call first?'
zig/zig-out/bin/agent --close THREAD_ID
```

- The final answer goes to stdout. Add `--events` for JSONL on stderr. A `text` event is a complete message or content block and can be an interim update. Claude reports tool starts and results, plus completed file changes when Write or Edit returns file metadata. Nested agent messages and unmapped frames pass through as `raw_native`.
- Pass a quoted prompt or `-` for stdin. Use `-C DIR` to choose the working directory.
- `--output-schema PATH` forwards a file to Codex. For Claude the harness reads the file relative to the caller, passes its contents to `--json-schema` and returns the native `structured_output` as JSON. Missing structured output fails the turn.
- `--access` overrides `access` in `~/.agent/config.json` on every turn, including resumes and forks. The fallback is **full**, which bypasses Claude permission prompts. Claude uses native plan mode for `read-only`. Only Codex supports `workspace`.
- `--model` overrides `providers.codex` or `providers.claude`. The CLI resolves alias pins and unversioned catalog families such as `sol` and `sonnet`. Otherwise it passes the native ID through. With neither setting, the provider chooses. Claude accepts `--effort` levels `low`, `medium`, `high`, `xhigh` and `max` subject to model support. The CLI does not resolve roles.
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

[The API](src/root.zig) takes resolved options. Keep model and directory strings alive while using the harness. Reuse the harness for automatic resume. To continue a known Claude session set `.session = .{ .existing = try agent.nativeId(id) }`, or use `.fork` in place of `.existing` to branch. Claude binds the new ID at initialization.

Each call blocks and delivers `Event` values inline to `onEvent`. Event slices last through the callback. Return an error to stop the local child. The harness waits for that child and never automatically resends the prompt. Stopping a local process cannot confirm remote cancellation.

Each successful result owns its answer. Call `result.deinit(gpa)` when finished. For typed answers, use `agent.codec.Codec(T).decode(arena, result.output, null)`. The same codec provides `encode` and `writeSchema`. The caller owns typed decoding and the lifetime of the decoded data.

Claude reports `usage.turn` from its final result, including on resume. Cache reads and writes are separate from uncached input. Reported thinking tokens are separated from output. `usage.session_total` is null.

Codex 0.177.3 reports cumulative usage on resume. `usage.session_total` is that snapshot with cached reads and reasoning separated out. `usage.turn` is the difference between consecutive snapshots when one harness owns the conversation. A new process resuming by ID has no baseline, so its first turn count is null. Never add session totals together.

## Development

Run `just zig-watch` from the repository root for incremental builds and `just zig-check` for Debug and ReleaseSafe. Both build the CLI and chat example without making provider calls. The [archived prototype](../inspiration/index/README.md) remains separate.
