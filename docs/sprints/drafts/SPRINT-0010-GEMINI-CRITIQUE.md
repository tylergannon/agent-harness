## Sprint 0010 Peer Critique

Against [issue-6-cli-design.md](../../../ephemeral/issue-6-cli-design.md) and [SPRINT-0010-INTENT.md](SPRINT-0010-INTENT.md).

### Claude Draft ([SPRINT-0010-CLAUDE-DRAFT.md](SPRINT-0010-CLAUDE-DRAFT.md))

**Strongest choices:**
- Single `policy.rs` table drives `--explain`, validation, and adapters.
- Fail-closed posture grounded in current code; refuses unproven cells.
- Granular nine-step order and shell-free Pi `git_read` tool.

**Material holes:**
- **Claude/AGY Git review:** Command allow-rules clash with [claude/mod.rs](../../../crates/agent-harness/src/claude/mod.rs#L254) (`--tools Read,Glob,Grep`) and [agy/mod.rs](../../../crates/agent-harness/src/agy/mod.rs#L240) (`command(*)` denied), risking Git flag/hook escapes and breaking the no-general-shell promise.
- **Live search:** Ignores Claude's `WebSearch` and allows shipping zero search routes if Codex fails.
- **Code/proof gaps:** Keeps `Mode`/`PendingMode` despite zero callers, retains `PLAN_PREFIX`, misses un-denied `edit_file` in [agy/mod.rs](../../../crates/agent-harness/src/agy/mod.rs#L240-L323), and omits non-Git, symlink, and scratch-space checks.

### Codex Draft ([SPRINT-0010-CODEX-DRAFT.md](SPRINT-0010-CODEX-DRAFT.md))

**Strongest choices:**
- Catches real adapter bugs: AGY `edit_file` denial, Pi tool reload, `PLAN_PREFIX` removal, settled-invalid-output promotion, indirect `--harness-args` overrides.
- Safe shell-free Git review via a bounded, config-hardened snapshot for Claude/AGY/Pi.
- Strong proof bar: non-Git, linked-worktree, sibling, and symlink fixtures; requires ≥1 live-search route with tool evidence and URLs (Codex and Claude `WebSearch`).

**Material holes:**
- **Architecture:** Keeps policy rules in [selection.rs](../../../crates/agent-harness/src/selection.rs) without a shared `policy.rs` table, risking fresh/resume/fork/`--explain` drift.
- **Snapshot limits:** Underspecifies `--resume` refresh and truncation bounds; forces static snapshots onto Pi instead of native `git_read`.
- **Sequencing/scope:** Four coarse steps bundle too much, gloss over Claude `--harness-args` checkpointing, and keep legacy checkpoint compatibility despite zero callers.

### Recommended Merge Decision

1. **Core & sequencing:** Take Claude's/Gemini's `policy.rs` table and fine-grained step order; drop `Mode`, `PolicyRecord`, and `PLAN_PREFIX` in [session.rs](../../../crates/agent-harness/src/session.rs#L53-L141). Fold in Codex's catches: explicit-`false`/empty-model decoding, settled-invalid-output confirmation, AGY `edit_file(*)` denial, Pi tool reload, scratch-space `--explain`, and full `--harness-args` guards (plus Claude checkpointing).
2. **Local Git review on all 5 routes (`read-only`, `webSearch: false`):**
   - **Codex exec & app-server:** Native `read-only` sandbox.
   - **Pi:** In-process `git_read` invoking `git` directly (no shell), config-hardened (`core.fsmonitor=false`, `core.hooksPath=/dev/null`, `core.pager=cat`), allowlisting `status`/`diff`/`log`.
   - **Claude & AGY:** Codex's bounded direct-`git` snapshot (truncation header, refreshed per turn, no shell), proving write/edit denial.
3. **Read-only live search (≥1 route):** Gate Sprint 0010 on live-qualifying **Codex exec** (`read-only`, `web_search="live"`, extensions off) and/or **Claude** (`Read,Glob,Grep,WebSearch` unattended + Git snapshot, hooks/MCP off), then **app-server** across recovery. Flip `policy.rs` only after observed search-tool calls, source URLs, and blocked writes; keep AGY/Pi unsupported.
