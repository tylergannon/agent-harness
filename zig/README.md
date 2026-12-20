# Zig Agent Harness

Run one Codex CLI turn, observe its events, and keep the thread for the next prompt. Requires Zig 0.17.1 and an authenticated `codex` on PATH. Tested on Linux with Codex CLI 0.177.3.

## CLI

From the repository root, build and run the local binary. These commands use live model tokens.

```sh
(cd zig && zig build)
zig/zig-out/bin/agent --access read-only 'Find the entry point for this project.'
zig/zig-out/bin/agent --resume THREAD_ID --access read-only 'Which module does it call first?'
zig/zig-out/bin/agent --close THREAD_ID
```

Replace `THREAD_ID` with the ID from stderr. Closing archives the native conversation. The harness keeps no separate history. Use the same Codex account and working directory on resume.

- The final answer goes to stdout. Add `--events` for JSONL on stderr, including tool output, file changes and token counts. Each `text` event is a complete message, which can be an interim update.
- Pass a quoted prompt or `-` for stdin. Use `-C DIR` to choose the working directory. `--output-schema PATH` forwards a file to Codex. The CLI returns the answer as received.
- `--access` overrides `access` in `~/.agent/config.json` on every turn, including resumes. The fallback is **full**. Use `workspace` to limit writes or `read-only` for inspection.
- `--model` overrides `providers.codex`. The CLI resolves alias pins and unversioned family names such as `sol` from the shared catalog. Otherwise it passes the native ID through. With neither setting, Codex chooses. `--effort` selects reasoning effort. The CLI does not resolve roles or route between providers.
- `--idle-timeout` sets the maximum silence while reading stdout and stderr. The default is `10m`. Use whole seconds, minutes or hours. Active turns have no overall time limit.

## Library

[The interactive example](examples/chat.zig) runs a read-only conversation with one `AgentHarness`. Build it with `(cd zig && zig build chat)`, then run `zig/zig-out/bin/chat`. Enter a prompt per line and a blank line to exit. The example uses Codex's own model default.

[The API](src/root.zig) takes resolved options. Keep model and directory strings alive while using the harness. Each call blocks and delivers `Event` values inline to `onEvent`. Event slices last through the callback. Return an error to stop the local child. The harness waits for that child and never automatically resends the prompt. Stopping a local process cannot confirm remote cancellation.

Each successful result owns its answer. Call `result.deinit(gpa)` when finished. For typed answers, use `agent.codec.Codec(T).decode(arena, result.output, null)`. The same codec provides `encode` and `writeSchema`. The caller owns typed decoding and the lifetime of the decoded data.

Codex 0.177.3 reports cumulative usage on resume. `usage.session_total` is that snapshot with cached reads and reasoning separated out. `usage.turn` is the difference between consecutive snapshots when one harness owns the conversation. A new process resuming by ID has no baseline, so its first turn count is null. Never add session totals together.

## Development

Run `just zig-watch` from the repository root for incremental builds and `just zig-check` for Debug and ReleaseSafe. Both build the CLI and chat example without making provider calls. The [archived prototype](../inspiration/index/README.md) remains separate.
