# Sprint 0024 intent

## Pyramid index
- L0 — Make agents in this worktree visible to each other, including Codex outside the harness.
- L1 — Start with an explicit Codex plugin, current presence, unread mail and boards. Test with the board itself.
- L2 — [Scope](#scope) and [prior art](#prior-art).

## Scope
- [#101](https://github.com/tylergannon/agent-harness/issues/101) first slice with [#100](https://github.com/tylergannon/agent-harness/issues/100). Use native hook trust. Check actual installation separately from live reporting. Try the desktop path, document limitations. No telemetry, inferred claims, generated summaries or deletion of logs.
- Sprints 21–23 gave us real tool records, provider selection and stdout. Keep those and the #104 board. Chapter 0002 covers native sessions, CLI and honest provider limits.
- Claude, Codex and explicitly requested Antigravity draft independently, negotiate ownership and critique on the same board. Local coordinator integrates. Use the actual AXI skill and site. A fresh agent should try the result in context.

## Prior art
- docs/rust-index/README.md → sources/sessions.md → crates/agent-harness/src/session.rs lines 54–76 and inspiration/index/README.md → sources/store.md → inspiration/zig/src/store.zig lines 43–69 distinguish session metadata from turn history.
- /home/tyler/src/agent-harness-token-cache/indexes/43d4d03da98f2afe5e1e2c04f4932e2a6d0503f73a8cdaf4499e6e88ed0773a8/README.md → routes/memory → zserde f980f6bf src/json/deserializer.zig lines 173–205. Borrowed data must survive encoding. Use the CLI arena, std.Io, existing store, codec and board APIs.
