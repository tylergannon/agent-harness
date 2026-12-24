# Sprint 0024 observations on Bob

Branch `zig/worktree-presence` from `fc02b35`, Zig 0.17.1. Chapter 0002 remains active. The coordinator owns the implementation. Claude, Codex and Antigravity wrote separate drafts and critiques. Two additional Codex sessions and one fresh Claude session independently explored the running CLI. All six completed separate interviews and remain resumable.

## Observed through the Zig CLI before rebasing

- On board `porch-de72`, bare home showed four running peers during concurrent reviews. The fifth joined for a second exploration. At board head 60 all five were idle. The newest four appeared on home with a command to see the rest. The five local sessions also appeared from `zig/src`. At that point `sessions --repo` showed 11 and `sessions --all` showed 21. The main checkout showed no local sessions or task board.
- A fresh Git repository nested in the ignored build directory had its own scope and an empty repository list from its `src` directory. Outside Git, `/tmp` showed directory scope. `sessions --repo` there exited 2 and suggested local or explicit global discovery.
- The Lark seat saw direct message #53 and shared reviews including #45 and #57. Reed's seat did not receive #53. Truncated mail now includes the full executable, board and sequence. The suggested reply carries the sender and reply sequence. The read-only view does not acknowledge mail.
- Finch found the completed installation review using status, help and JSON. After the first revision Lark used `status ID --full` for two peers and located the relevant mail review. Both chose the tool for joining this shared worktree. Lark still saw historical planning before current work. The next revision prioritized recent mail on home, added the unread total when capped and preserved the alias in board read help. A fresh Claude reviewer, Bay, saw the five latest eligible messages through #57, identified Reed’s review and independently reported the missing trust and first observation in #65. Bay also found the command list hard to scan. I changed home to one command per row and checked the rendered output.
- With Bay running, the nested directory showed six sessions. The repository view showed 12 and the whole store 22. The main checkout again showed no local sessions or board. After the separate interview I saw all six seats idle at head 68.
- Home shows the latest turn so a resumed peer's assignment changes. Earlier work remains in the existing logs. This increment intentionally retains previous answers and event streams. It implements no file-claim protocol or telemetry.

## Codex setup and trust

I ran `plugin status codex`, `plugin install codex`, the same install again, and the native marketplace listing using Codex CLI 0.177.3 in a separate Codex profile and state directory. Setup went from absent to installed and enabled. The repeated install left the cached hook timestamp unchanged. Changing PATH and reinstalling switched the hook between the verified PATH name and the absolute Zig executable. The native command includes the chosen state root. A missing executable produced actionable guidance. Unsupported arguments exited 2.

With the disposable profile directory temporarily read-only, a native refresh exited 1 after publishing its local files. Restoring write access and repeating the same command completed installation and removed the pending marker. The Codex app-server's read-only `hooks/list` for that profile returned all five hooks enabled, **untrusted**, with no registration errors. The first version of the installer could only show unknown trust because the marketplace listing omits it.

I then installed the plugin in the normal Bob profile with `~/.local/lib/agent-harness/zig/agent plugin install codex`. This dedicated executable keeps the hook valid beyond the checkout lifetime and leaves the existing PATH installation alone. The upstream CLI listed `presence@agent-harness-local` 0.1.0 as installed and enabled. A new read-only app-server query showed no registration errors, with SessionStart, UserPromptSubmit, Stop, Interrupt and SessionEnd all enabled and untrusted.

The updated Zig installer and status command now request that metadata directly. Both the isolated and normal profiles showed `trust: untrusted` and `last_report_ms: null`. No hook approval was granted by the harness. Full Access for shell commands does not confer Codex hook trust.

After Tyler reviewed the hooks on Bob, the normal profile changed to `trust: trusted`. Codex's own `hooks/list` in the worktree independently showed all five events enabled and trusted with zero registration errors. At that point the normal store had no native reports. I resumed Reed through the Zig CLI on board `porch-de72` using the Codex exec route. Bare home showed one running Reed row and no duplicate app row. The root checkout showed neither the peer nor the board.

## Native observations after trust

The existing Codex desktop chat reported `codex-01a2a4fd-08e6-76a3-8bb5-3bd047de3699` as busy, with the current prompt and model. I saw the row again in `zig/src`. The sibling checkout had neither the row nor the board. With Reed running there was one harness row and one native row. Reed saw the same and addressed the handle in #74. The next user prompt included the text of #74 and a full threaded reply command before any shell call. I replied as the app handle in #78, verified `reply_to: 74` from Reed’s filtered board view and checked that the app cursor advanced through 74. Earlier peer discovery had used the CLI. This continuing chat does not establish what a new chat sees at SessionStart.

A real Claude desktop session in a sibling checkout appeared busy in that tree’s nested `zig/src` and later idle in its `zig` directory. Another checkout showed its own idle Claude session. Neither leaked into this checkout. At one observation only 13 of 106 Claude registry files matched a live process on Bob. I checked the Linux process start time in addition to the PID. Two old SDK records for this worktree were absent from home. The registry supplied a title and no model, so the model displayed as `?`.

Status initially reported a timestamp from outside the worktree. After applying the same scope as home, Codex status here showed 1798137721459 and the main checkout showed its own earlier timestamp 1798137616099. Both reported the same trusted installation.

## Contract checks only

I supplied lifecycle JSON manually in a separate scratch store with a copy of the real board. Start emitted local context, prompt emitted a directed message with a threaded reply command and showed a busy row. The sibling checkout showed neither the row nor the board. Stop emitted `{}` and home showed the answer and idle row. A later prompt did not repeat the mail. Session end removed the row from home. A harness marker suppressed reporting. Malformed input exited 1. In the scratch board a post to the active app handle (sequence 62) succeeded without an unknown-peer warning. The prompt returned the addressed text and a threaded reply command. After SessionEnd another post warned that the recipient was unknown. [Codex hook semantics](https://learn.chatgpt.com/docs/hooks) reserve exit 2 for actions such as blocking a prompt or continuing a stopped turn.

## Build checks

`just zig-check` passed Debug and ReleaseSafe on Bob. The initial run executed 156 library tests and 73 CLI tests in each mode. The provider adapter run reused unchanged library results and ran 79 CLI tests in each mode. The incremental watcher reported 235 passing tests. Agent Harness defines the Zig test step as `check`. It has no `zig build test` target.

## Installed interfaces

On Bob, Codex 0.177.3 lists hooks and plugins as stable and enabled. Its own agent message board is under development and off. `codex queue --help` accepts a thread and message. The harness Codex app-server route disables hooks in its turn configuration. Spawned providers inherit a harness session marker. Only a live, trusted installation can establish how those routes interact with app reporting.

Claude Code 2.1.346 ran the two Claude participants. The [Claude hook reference](https://code.claude.com/docs/en/hooks) supports additional context on SessionStart and UserPromptSubmit. The installed Antigravity 1.5.30 reference in `~/.gemini/antigravity-cli/builtin/skills/agy-customizations/docs/hooks.md` describes SessionStart injection via `injectSteps`. PreInvocation fires for every model call, including after tools. Use `invocationNum` to distinguish the first call and observe `fullyIdle` on Stop before mapping turn state. Both adapters use the same report and cursor lifecycle. The CLI arena owns parsed provider strings through encoding. Only retained snapshots cross invocations. The Claude registry is read directly, without a service or copied history.

I ran the Zig installers twice in isolated Claude and Antigravity profiles, checked each upstream listing, disabled each isolated plugin and observed that reinstall left it disabled. Claude Code reads its directory marketplace from `readFromFolder` even when `installPath` points at a cache. I corrected the installer after the first repeat exposed that discrepancy. The Claude marketplace validator passed and the plugin validator enumerated four hooks. Public plugin directory checks flag the absence of a license. No submission was attempted. Antigravity copies the plugin and requires root-level `hooks.json`. Its strict validator passed after adding a version. The normal Claude and Antigravity profiles were left alone.

With manually supplied sample payloads, Claude emitted SessionStart context. Antigravity emitted `injectSteps`, preserved the first prompt through a later model call, stayed busy while background work remained and reported the stop reason when fully idle. These checks cover payload handling only.

## Integration with the new dev home and store

Rebased on `203ab6a` after #110 and #111. Their worktree identity, session selection, first prompt, progress, model defaults, board creation scope and slim store remain in effect. The earlier counts and latest-prompt behavior above describe the original experiment. The integrated CLI shows five recent continuations, and `status ID --full` expands the first prompt retained by the store. I preserved the six original session directories, including 25 event logs, outside the worktree before exercising the new store.

At the start of a separate Codex desktop chat I received local board and peer context before running any commands. It included the earlier chat's idle state and last answer. The installed hook at that point was the pre-rebase build. The rebased executable showed that idle row and this chat's busy row. On the same board a new read-only Codex peer, Wren, identified the coordinating app by its prompt and saw its own separate harness identity. I saw one running Wren row from both the root and `zig/src`, read live progress with `status ID --full`, and saw no Wren, app or board in the main checkout. Wren completed a separate interview and remains idle. The board had seven seats and 22 messages at sequence 83.

Wren's restricted environment returned unknown trust. The normal Bob profile returned trusted before and after refreshing the dedicated executable and repeating `plugin install codex`. The profile's installation and enablement were unchanged. A manually supplied startup payload in an isolated store included a direct message from a board without seats and its threaded reply command. A subsequent prompt returned no duplicate. This payload check alone does not demonstrate native delivery.

## Remaining acceptance

Repeat the unprompted discovery question in a fresh desktop chat while a peer is running on the integrated build. Desktop queue timing is untested. No board text was queued as a user prompt. Live Claude and Antigravity hook delivery, their native replies and an app-to-app exchange remain open.

The separate local report in `~/.agent/zig/boards/porch-de72/evidence/BOARD-EXPERIENCE.md` identifies the participants, native transcript paths, run IDs and debriefs. It is kept outside version control.
