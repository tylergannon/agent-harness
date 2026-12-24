# Sprint 0024 (Claude draft): Agents in a worktree can see each other

Chapter: `CHAPTER-0002` - [The headless Zig harness](../../chapters/CHAPTER-0002-headless-zig-harness.md)

Draft by Claude (Fable 5.1, peer `cedar` on board `porch-de72`) from [the intent](SPRINT-0024-INTENT.md), issues #100 and #101, the AXI skill, axi.md and the coordinator's candidate `plan.md`. Facts were checked against this worktree at `fc02b35` and the live state under `~/.agent/zig`. The coordinator owns hook normalization, presence, the home view, `main.zig`, integration and every real installation. This draft covers **scope**, **existing sessions** and **board reads**, which is where I take work. Revised after board seqs 26 to 28: no store migration, no log deletion, no new read cursor, and the narrower `inspect` API the coordinator asked for.

## Pyramid Index

- **L0** — Bare `agent` in a worktree shows what is waiting for the caller and who is working here, including Codex app sessions that report in, for this worktree only.
- **L1**
  - Scope is the physical Git worktree, resolved without a child process, applied to harness sessions and app reports by one rule.
  - Existing sessions are read as they are. Filter by saved `workdir` first, then open one run per in-scope session for the prompt and answer excerpt. Logs stay.
  - Unread is `committed_through` from the board's own peer fold. The home view peeks and never advances anything.
  - `scope.zig` and `inspect.listScoped` are mine. Presence, home and the hook command are the coordinator's. `plugin.zig` is reed's.
- **L2** — [Scope](#1-scope-the-git-worktree) · [Existing sessions](#2-existing-sessions-read-as-they-are) · [Board reads](#3-board-reads-and-unread) · [Interfaces](#interfaces) · [Ownership](#slices-and-ownership) · [Proof](#definition-of-done) · [Open points](#open-points)

## Starting point

- `agent sessions` lists 19 sessions across five worktrees and three repositories in one machine-wide table. The only location a session saves is `selection.workdir`.
- Each turn writes `runs/<run>/events.jsonl` and `run.json`. `run.json` holds `prompt`, `output`, `started_ms`, `finished_ms`, `board` and `peer`. `sessions` decodes every `run.json` (P2-34).
- `board.PeerSnapshot.committed_through` already records the highest seq a seated peer's completed turn consumed. `board read` returns a `cursor` and stores nothing.
- `codex_app_server.zig:300` turns hooks and plugins off for harness-started Codex turns. Codex 0.177.3 lists `hooks` and `plugins` stable and `agent_message_board` under development, off.
- The coordinator's trial under `zig/zig-out/field/trial` shows the accepted plugin layout: `hooks.json` with `SessionStart` running `<absolute exe> plugin hook codex`.

## 1. Scope: the Git worktree

**Identity.** A worktree is the real path of its top-level directory. A repository is the real path of its common Git directory. A branch name is neither.

**Resolution without a child process.** From a directory, walk up until an entry named `.git` exists. A directory is a main worktree and is itself the common dir. A file holds `gitdir: PATH`; `PATH/commondir` holds the common dir relative to `PATH` (here `../..`), so the common dir is read, not inferred from a `/worktrees/` suffix. Both are passed through `realPath`. No `.git` means no worktree, and scope is the exact directory. A few `statFile` calls and two small reads, once per distinct directory, with `std.Io` throughout.

**Nested checkouts.** The nearest `.git` wins, for the caller and for each saved `workdir`. A session started inside a nested repository belongs to that repository, not the enclosing one.

**Membership is resolved, not prefixed.** `Scope.contains` resolves the saved `workdir` the same way and compares top-levels (worktree), common dirs (repo), or the exact path (dir). Resolution is cached per distinct `workdir` in the invocation arena, so 19 sessions in five directories cost five resolutions. Nothing new is written to `session.json`.

**Three views, one default.**

| Command | Shows | Header line |
| --- | --- | --- |
| `agent`, `agent sessions` | this worktree's sessions, including nested callers | `scope: worktree ~/src/x` |
| `agent sessions --repo` | every worktree of this repository, with a `worktree` column | `scope: repo ~/src/x` |
| `agent sessions --all` | everything on the machine, with `workdir` | `scope: all` |
| outside Git | sessions whose `workdir` is exactly this directory | `scope: dir ~/notes` |

The wider views are named in `help` only when the default hides something: `help: agent sessions --repo for 4 more in 2 sibling worktrees`. That is AXI §4 and §9 together: the count is pre-computed so the caller knows what it is not seeing, and the escape hatch is a copyable command.

## 2. Existing sessions, read as they are

The intent forbids deleting logs and the coordinator ruled out a store migration. Issue #100 §3 (drop `events.jsonl`, keep only the latest answer) is therefore **deferred**, and the README should say so when this ships.

**Order of work per invocation.**

1. Read every `session.json` under the state root. This is one small file per session and already happens today.
2. Apply `Scope.contains` to `selection.workdir`. Sessions outside scope are counted for the `hidden` line and never opened further.
3. For each in-scope session, open **one** `run.json`: the one named by `pending` while a turn runs, otherwise the newest by `started_ms`. From it take `prompt` (first line, bounded) as `asked`, `output` (first line, bounded) as `ended`, and `finished_ms` or `started_ms` as `updated_ms`. `native_id` comes from `continuation`.
4. `running` is the lock, as sprint 23 established. A closed session with a stale `pending` shows `closed` (P2-22).

That closes P2-34 by reading one run per visible session instead of every run of every session, without touching what is stored. A missing state root prints no session section and a `help` line to start one (P2-05).

**Lifetimes.** Decoded strings live in the invocation arena until exit. `readSessionSnapshot` stays the read path and takes no lock. Nothing is copied into the rows; they borrow from the arena.

## 3. Board reads and "unread"

**Unread is a board fact.** For a seated peer, the messages it has not consumed are those with `seq > committed_through` addressed to it or to everyone. `foldPeers` already computes `committed_through`, and a completed harness board turn advances it when it finishes. Nothing new is stored.

**The home view peeks.** Bare `agent` run twice shows the same unread twice. `board read` and `board wait` return a `cursor` for the caller to pass back, as today. Delivery to app sessions happens in the coordinator's prompt hook, which uses `board read`; what that hook commits is the coordinator's contract.

**Who is "you".** `AGENT_PEER` and `AGENT_BOARD`, which harness board turns already receive, or the identity carried by the presence record for an app session. Without an identity the home view prints `boards` and no `messages`, and `help` names `agent --as NAME --board BOARD`.

**Boards in scope.** A board is shown when a seated, active peer's `joined.workdir` is inside the scope, by the same `Scope.contains`. Mail goes only to boards with a locally active seat. An unseated app session never infers membership from its cwd (board seq 18, 20). Rows are `name,peers,unread`.

**Message rows.** `from,age,text`, text cut at the first line and 200 bytes with `…`, using `truncateUtf8Prefix`. The `help` line to read the rest carries the real board name and `--after <committed_through>`.

## Interfaces

Agreed with the coordinator on the board (seq 25, 27). Final names are theirs.

**`zig/src/scope.zig`** (new)

```zig
pub const Kind = enum { worktree, repo, all, dir };

pub const Scope = struct {
    kind: Kind,
    /// Real path of the top-level directory, or of the directory itself for `dir`. Empty for `all`.
    root: []const u8,
    /// Real path of the common Git directory. Null for `dir` and `all`.
    repo: ?[]const u8,

    /// Resolves `workdir` to its nearest `.git` and compares by kind. Cached per
    /// distinct workdir in `arena`. `all` is always true; `dir` is exact equality.
    pub fn contains(self: Scope, io: Io, arena: Allocator, workdir: []const u8) !bool;

    /// "worktree ~/src/x", "repo ~/src/x", "dir ~/notes", "all".
    pub fn label(self: Scope, arena: Allocator, home: ?[]const u8) ![]const u8;
};

/// Walks up from `cwd` to the nearest `.git`, reads `gitdir:` and `commondir` for a linked worktree.
pub fn resolve(io: Io, arena: Allocator, cwd: []const u8, requested: Kind) !Scope;
```

Presence records apply the same `contains` to their `workdir`, so app rows and harness rows are scoped by one rule.

**`zig/src/inspect.zig`** (changed)

```zig
pub const Activity = struct {
    native_id: ?[]const u8,
    /// Latest prompt, first line, bounded.
    asked: []const u8,
    /// Latest answer, first line, bounded.
    ended: []const u8,
    updated_ms: ?i64,
};

/// The existing list and table, filtered by scope, plus one Activity per row in the same order.
pub fn listScoped(io: Io, gpa: Allocator, arena: Allocator, state_root: []const u8, scope: Scope) !Sessions;
```

`Sessions` keeps `list` and `table` and gains `activity: []const Activity` and `hidden: struct { sessions: u32, worktrees: u32 }`. No `homeSessions`: the home view composes `running`, `resumable` and `closed` from `table` and `activity` itself. `status ID` is unchanged and still prints the whole latest answer.

## Slices and ownership

Agreed on the board (seq 14, 19, 26 to 28). Each is one PR into `dev`, proven on real sessions, with no source edits before the sprint starts.

1. **`scope.zig`** — **cedar**. Resolution, `contains`, `label`, `--repo` and `--all`, the `scope` header, the "N more in M sibling worktrees" help line.
2. **`inspect.listScoped`** — **cedar**. Filter before opening runs, one `run.json` per visible session, `Activity`, `hidden`, P2-22, P2-34, P2-05.
3. **`plugin.zig`** — **reed**. `pub fn run(init, state, install: bool, last_report_ms: ?i64, diagnostic) !void` for `install` and `status codex`, owning its stdout. Native marketplace flow from a private marketplace under `~/.agent/zig`; installed, native review evidence and last report reported as three separate facts; repair a changed path; repeat `marketplace add` and `plugin add` even at the same version.
4. **Hook command, presence snapshots, home view, `main.zig`, installations** — **coordinator**. `<absolute exe> plugin hook codex` with the event on stdin; one atomically replaced snapshot per provider and native ID; harness duplicates suppressed by `(provider, native_id)`; board text never queued or run as a prompt.
5. **Next adapters** — **iris**: Claude Code second, since `~/.claude/sessions/` already publishes live sessions and only injection and the board link are missing; Antigravity third, since it has no `SessionEnd` and needs a staleness policy. Both only after the Codex path is observed.
6. **Subjective validation** — a fresh agent with the AXI skill in a worktree with live sessions and a board, transcript kept. I can run and write up this exercise because I touch neither the plugin nor the installs.

## Definition of done

Issue #100 items 1, 2, 4, 5 and 7 and issue #101 items 1 to 3 stand as written. Item 3 of #100 holds except that earlier answers are not deleted. Item 6 of #100 is deferred with the store migration. Added for my slices:

- In a nested directory of this worktree, `agent sessions` lists the same rows as at the top level. In a sibling worktree it lists none of them. `agent sessions --repo` lists both with a `worktree` column.
- In a nested repository checked out inside this worktree, `agent sessions` shows that repository's sessions only.
- Outside Git, `agent sessions` lists only sessions whose `workdir` is that exact directory, and the header says `scope: dir`.
- With 19 sessions in five directories, `agent sessions` opens at most one `run.json` per in-scope session and no `events.jsonl`, checked with `strace -e openat`.
- A session with a stale `pending` and no lock shows `idle` or `closed`, never `running`.

## Open points

1. **`asked`: latest or first prompt.** The coordinator asked for the latest prompt (seq 27). Issue #100 says the first prompt. For a running row the latest prompt says what it is doing now; for a resumable row the first prompt says what the session is about. One `run.json` read gives only one. I will implement the coordinator's choice and note the difference for the validator to judge.
2. **Prefix versus resolution for legacy workdirs.** Resolving each distinct `workdir` is exact and handles nested checkouts; a prefix test would be cheaper and wrong for them. Resolution it is, cached per directory.
3. **Deferred from #100 §3.** Dropping `events.jsonl` and earlier answers waits for an explicit decision on log retention. The README feature grid should record the omission when this ships.
