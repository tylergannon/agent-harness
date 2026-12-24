# Sprint 0024 — CODEX independent draft

Make a native Codex session visible in its worktree through an explicitly installed, natively trusted plugin. Installation success and evidence that hooks actually report are separate facts. This is a planning proposal, not a claim that the integration works.

## Evidence and scope

Read `zig/zig-out/field/AXI.md`, the principles in `axi-site.txt`, `issues.md`, and `SPRINT-0024-INTENT.md`. Apply AXI's opt-in ambient context, minimal useful state, actionable errors, and idempotent setup. The intent narrows #100/#101 to Codex presence, unread mail, boards and a small home view; retain logs and defer other adapters, generated summaries, telemetry and inferred claims.

Read-only local observations on 2026-12-23:

- `codex --version`: `codex-cli 0.177.3`.
- `codex plugin marketplace add --help`: local marketplace paths are supported; `--json` is available.
- `codex plugin add --help`: accepts `PLUGIN@MARKETPLACE` and `--json`.
- `codex plugin list --help`: exposes JSON listing; its actual result schema and offline behavior remain unverified.
- `codex features list`: hooks/plugins stable and enabled; native message-board features remain under development and disabled.
- `zig/src/codex_app_server.zig` deliberately disables hooks and plugins in `CodingConfig`. Preserve that harness isolation.

No installation, trust modification, native agent launch or desktop qualification was performed for this draft.

## Proposed work

1. **Confirm native packaging before implementing setup.** Coordinator verifies the installed Codex marketplace/plugin manifest, hook inputs/outputs, and native trust-review surface. Agree with the coordinator's private marketplace proposal under `~/.agent/zig`, registered and installed through supported native commands. Do not manufacture a successful install by writing Codex's private cache or trust records. Treat the AXI example of a direct hooks-file installation as guidance about ambient context, not a replacement for #101's native plugin requirement.
2. **Explicit install and read-only status.** Propose `agent plugin install codex` and `agent plugin status codex`. Reject invalid arguments before invoking Codex. Use native installation JSON and an upstream installation query to report registration/installation; distinguish absent, installed, and unknown when evidence is unavailable. Report trust only if Codex exposes it; otherwise say unknown and give the verified native review step. Include last observed report and its age separately. An old report proves a hook ran then, not that the current package is trusted or reporting now. Repeated identical setup is a no-op; explicit repair handles moved executables. Ordinary home/status commands never install or change trust.
3. **Executable identity and trust.** The experiment uses `./zig/zig-out/bin/oscar-grouch`. A hook must resolve the intended executable independent of its cwd: use a PATH name only when verified to resolve to that binary, otherwise a shell-quoted absolute path. A linked-worktree path is temporary; report that limitation and require explicit repair after relocation. Do not silently substitute the installed `agent`. Native review remains necessary whenever Codex requires it after package or command changes. Noninteractive setup may finish with installation present and review still required; never label that operational readiness.
4. **Thin hook adapter and shared presence.** Feed typed native lifecycle input into the coordinator's provider-neutral reporting contract; wrap home context in Codex's verified native response format. Use actual cwd, native session/turn identity and available model metadata. Unknown metadata remains unknown. Join native reports to existing harness records by provider plus native session ID, with explicit harness association when available; never deduplicate by prompt, model or cwd. Keep app sessions marked as reported observations, not harness-owned live locks. Reported busy/idle state and observation time do not establish that a process is still alive.
5. **Messages and scope.** Resolve the event cwd to the same worktree identity used by home. A nested directory must include its worktree; a sibling must not inherit it. Board participation is explicit; a deterministic `codex-<UUID>` handle names a session without enrolling it. Deliver mail only for local active seats. Agree with the hook owner on receipt/cursor semantics before consuming unread messages: a failed injection must not silently acknowledge mail. Next-prompt hook delivery is the initial slice; no queue or automatic execution of board text as a prompt.

## Zig design and contribution

Use the existing CLI arena through parsing, native command execution, encoding and writing; borrowed JSON strings must remain alive until output completes. Use typed structs/closed unions, existing codec/store/board APIs, `std.Io` and `std.process`, and argv arrays for native subprocesses. Inspect the pinned stdlib on Bob before implementation; the local `std.process.Init` source already exposes the arena and I/O ownership model. No new daemon, generic provider framework, per-event arena machinery or blanket agent-turn deadline is needed.

Following board discussion, I accept proposed future ownership of `zig/src/plugin.zig` for installation/status, subject to sprint authorization. The coordinator retains hook normalization, presence, home, integration, implementation choices and all actual installations; Cedar proposes scoped discovery; Iris examines subsequent adapters. Iris and I agree on harness isolation, native-ID correlation, explicit path repair and separate installed/reporting evidence. I recommend explicit board joining and observed state/time over inferred peer identity or speculative PID machinery. Board discussion is design evidence, never authorization to expand edits.

Agreed proposed hook command: `<absolute exe> plugin hook codex`, with native event name read from stdin and dispatch to the coordinator's normalizer.

## Demonstration required after implementation

Coordinator directly observes the explicit installer and native review, then repeats installation and checks its result. In a real Codex desktop session, ask what other agents are working here without supplying discovery commands; observe the injected answer, busy-to-idle reporting, nested-directory inclusion, sibling isolation and one board message/reply. Separately run a real harness Codex task and observe one logical session without enabling integrations. Record installed versions, actual native hook behavior, and desktop/queue limitations. Native CLI success alone does not qualify desktop support.

A fresh agent should explore the running tool against a realistic coordination goal and compare it candidly with its usual workflow. Preserve that interaction and findings. Tests support development but cannot replace these directly observed, real-model demonstrations. Update the README grid only to capabilities actually demonstrated.
