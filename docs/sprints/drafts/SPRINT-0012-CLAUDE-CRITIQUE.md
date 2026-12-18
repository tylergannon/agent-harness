**Critique of the Codex draft**

**Needed, but stated too vaguely**
- Name the edits: remove `PolicyFlag` and `--mode` (`flags.rs`, `selection.rs:377`), add `access` and tool lists to `RoleConfig` (`config.rs:78`, `decode.rs`), and add an access field to the session record.
- Claude filters should name the native flags, `--tools` and `--disallowedTools` (`claude/mod.rs:249`).
- Step 2 rejects every restricted request outside Codex. The checkout already has native read-only paths: Pi's `PLAN` registry (`pi/tools.rs:20`) and agy `--mode plan`. Use them for `read-only`, and reject only `workspace`.

**Invented work**
- `--harness-args` on Claude. Today only codex-exec and agy accept it (`selection.rs:410`), and `session.rs:407` rejects Claude records that carry it.
- Conflict detection between native arguments and permissions or filters. The existing check covers session-owned arguments only.
- Fork persistence and the "after a config edit" continuation test. The intent says to keep existing session behavior.

**Owner decision**
It is a real choice, and nothing in it emulates a missing tool.
