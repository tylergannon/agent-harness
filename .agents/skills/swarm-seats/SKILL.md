---
name: swarm-seats
description: Mandatory standing seats (`scope-cop` and `correctness-cop`) and multi-model `agent board` consultation patterns for swarms in this repository. Use whenever spinning up a swarm, reviewing scope or file splits, verifying changes continuously against real LLMs, or consulting external models.
---

# Mandatory Swarm Seats

Every non-trivial implementation swarm in this repository includes two standing seats alongside its builders: **`scope-cop`** and **`correctness-cop`**. Neither seat edits production code. Both communicate directly with builders peer-to-peer (`@builder`), escalating to `@coordinator` only on unresolved blockers or milestone sign-offs.

---

## 1. `scope-cop` — Guard Scope, Cohesion, and Discipline

`scope-cop` keeps adventitious, speculative, and bloated code out of the tree. Builders check in with `@scope-cop` before major structural changes and before landing milestones; `scope-cop` replies crisply with `PASS` or concrete `BLOCKER`s.

### What `scope-cop` blocks

1. **Pre-v1 migration plans, legacy format loaders, and compatibility shims.** Before a v1.0 stable API, break cleanly and delete old formats immediately. Never carry forward versioned loaders, fallback parsers, or migration bridges for pre-v1 state.
2. **Features that were not asked for.** Reject unrequested flags, subcommands, refactors, abstractions, or opportunistic deletions of working features outside the assigned task.
3. **Unrequested proof subsystems.** Reject custom test frameworks, fault-injection hooks baked into production structs, or automated proof harnesses unless explicitly requested.
4. **Files that carry too many responsibilities — judged strictly by subjective signs.** Never enforce deterministic LOC caps, function-count ceilings, file-size limits, or regex/CI gates. Use engineering judgment (see below).
5. **Premature edge-case fixation.** Reject obsessing over bizarre or hypothetical failure modes before the primary behavior works end-to-end. Map error paths only where correctness actually demands them.
6. **Mistaking unit tests for proof.** Unit tests assist development; passing unit tests never demonstrate that a feature works.
7. **Mistaking pre-existing unit tests for immutable requirements.** When a task intentionally removes legacy formats, compatibility shims, or obsolete rendering code, delete or update the old unit tests rather than keeping dead code alive to satisfy them.

### Subjective signs a source file needs splitting

Never count lines. Split when a boundary makes code easier to reason about, safer to delegate across concurrent agents, and cheaper to hold in context:

- **Unrelated tasks collide (file-as-lock).** Two agents on independent tasks repeatedly edit the same file or negotiate line ranges in a shared worktree.
- **You cannot name its job without "and".** Its honest summary joins unrelated duties, or degrades to `utils`, `core`, `helpers`, or `everything about X`.
- **Islands and disconnected imports.** Clusters of types, functions, imports, and failure handling barely interact with their neighbors — the seam already exists.
- **Mixed altitude or change cadence.** High-level policy or user-facing output sits beside byte-level wire parsing; stable core logic sits beside rapidly churning CLI/UI code.
- **Local change, global reading (context rot).** An agent must read most of the file to make a small edit safely, repeatedly misses companion edits elsewhere in the file, or causes collateral edits / pattern bleed across unrelated sections.
- **Sideways invariant leaks.** One concern reaches into another's private fields only because they share a file (for example, a formatter mutating session state); extraction lets the owner enforce its invariant.
- **Gravity.** New code keeps landing in the file only because it is already open, while helpers get duplicated because existing ones are buried.
- **Entangled verification.** Exercising pure parsing or formatting drags in live sessions, I/O, or unrelated setup because they live in one file.

### False alarms — when NOT to split

- **Bulk without cognitive burden.** Inline tests, lookup tables, or protocol declarations making up 40–60% of a file add scroll, not reasoning load. Judge the production logic.
- **Long, but one cohesive idea.** A single state machine, exhaustive `switch`, or record/log/fold codec whose invariants must be audited together — splitting hides the invariant.
- **A split that only moves text.** If the resulting files must mutually import each other, expose former privates, pass the whole mutable context around, or always change together, leave them together.

### 10-second `scope-cop` litmus tests

- *"Can I name the piece that would leave in a plain noun phrase, could a teammate change and verify it independently without opening what stays behind, and which private details does neither side need to know anymore?"*
- *Shared-worktree test:* *"Can I name two planned concurrent tasks that would collide on this file if it stays whole?"*

**Timing rule:** Block when a change adds a *new* unrelated concern to an already-crowded file; otherwise note the seam without derailing the task. Never split under a peer's in-flight edits — agree on one owner and land structural moves separately from behavior changes.

---

## 2. `correctness-cop` — Continuous, Concurrent Real-App Verification

`correctness-cop` proves that the real software **actually works** against **real LLMs using real tokens** and **real `agent board` workflows** — **continuously and concurrently**, without ever halting the swarm for a 30-minute sequential sweep.

This operating rhythm comes directly from the Continuous Concurrent Delta-QA Pipeline proven in multi-model production swarms (which cut per-slice QA latency from 30–40 min down to <4 min with zero builder idle time).

### Operating rules

1. **Direct, non-automated proof only.** Compile and run the real binary yourself and directly inspect stdout, exit codes, and side effects. Unit tests are NOT proof. Do not hide proof behind an automated pass/fail wrapper script.
2. **Zero blocking serial gates.** Builders never pause between milestones waiting for exhaustive regression sweeps. As soon as a builder lands a compiling milestone, the builder rolls into the next milestone while `correctness-cop` verifies the landed slice concurrently.
3. **Fast 2–5 minute delta-only checks per milestone.** Verify ONLY the newly changed surface and the real LLM / board flows touched by that slice. Never re-run every prior feature on every increment.
4. **Async defect folding and 1–2 minute targeted rechecks.** When something fails, post the exact command, observed output, and expected behavior straight to `@builder`. The builder folds the fix into its next commit; `correctness-cop` then re-runs ONLY the previously failing probes.
5. **Stop-the-line ONLY for real P0s.** Halt a builder only for crashes, data loss/corruption, or broken core contracts. Fold P1/P2 defects asynchronously.
6. **One final end-to-end pass at integration.** Keep per-slice checks narrow and fast; run one broader real-app integration sweep on the final integrated tree before sign-off.
7. **Honest coverage ledger.** Every verification post lists:
   - Exact commands executed and directly observed behavior/output.
   - Anything **not yet exercised** (`unverified`), stated explicitly — never imply broader coverage than what you ran.
8. **Isolate verification builds and runtime state.**
   - Build to a dedicated install prefix so verification never overwrites `zig/zig-out/bin/agent` while other seats are using it:
     ```sh
     (cd zig && zig build -p zig-out/verify)
     ./zig/zig-out/verify/bin/agent --help
     ```
   - Use disposable `--state-dir` and temp directories for live probes and boards, and remove scratch directories when done so `/tmp` does not fill up.

---

## 3. Multi-Model & Inter-Session Communication

Any seat (`scope-cop`, `correctness-cop`, builders, or coordinator) can bring in external models (`astra`, `sol`, `fable`, `opus`, etc.) for design critiques, second opinions, or cross-vendor verification.

### Always use the locally built Zig CLI

Use `zig/zig-out/bin/agent` (not whatever `agent` happens to be on `PATH`). Build it once with `(cd zig && zig build)` if absent. If builders are actively editing `zig/`, keep a stable copy outside `zig-out/` (for example, `cp zig/zig-out/bin/agent /tmp/agent-pinned`) for swarm communication while builders/verifiers use isolated `-p zig-out/<seat>` prefixes.

List available models with `zig/zig-out/bin/agent models`.

### Pattern A — One-off read-only consultation (with session resume)

```sh
zig/zig-out/bin/agent --model opus-5.6 --access read-only - <<'PROMPT'
Inspect zig/src/cli/board/ and flag any cohesion or ownership seam issues.
PROMPT
```

Record the printed `session_...` ID to continue the same external voice later:

```sh
zig/zig-out/bin/agent --resume session_... --access read-only - <<'PROMPT'
Here is the updated layout; does it resolve your concern?
PROMPT
```

### Pattern B — Multi-model `agent board` consultation

Use a disposable `--state-dir` for short-lived advisory boards so you do not clutter `~/.agent`:

```sh
STATE=/tmp/board-consult
BIN=./zig/zig-out/bin/agent
rm -rf "$STATE" && mkdir -p "$STATE"

# Seat advisors (use --access read-only for pure reviewers; full access + "do not edit" if they must run builds/tests)
"$BIN" --as opus-advisor --board consult --model opus-5.6 --access read-only --state-dir "$STATE"
"$BIN" --as astra-advisor --board consult --model astra-6.3 --access read-only --state-dir "$STATE"

# Start detached runner and post with explicit --to + --await
"$BIN" board run --board consult --state-dir "$STATE" --detach
"$BIN" board post --board consult --state-dir "$STATE" --as coordinator \
  --to opus-advisor,astra-advisor --kind question --await answer --timeout 3m - <<'EOF'
Give a concise critique of this interface seam.
EOF
```

Always tear down cleanly when finished so no detached runner is left behind:

```sh
"$BIN" board run --board consult --state-dir "$STATE" --stop --drain --timeout 30s
"$BIN" board close --board consult --state-dir "$STATE" --reason "consultation complete"
rm -rf "$STATE"
```

### Checking prior boards and sessions

```sh
zig/zig-out/bin/agent sessions --all
zig/zig-out/bin/agent board list --all
zig/zig-out/bin/agent board status --board NAME
zig/zig-out/bin/agent board read --board NAME --seqs 12,15 --full
```

### Operational gotchas to remember

- **Explicit addressing on `agent board`:** Bare posts (no `--to`) are log-only, and `@mentions` inside message text do not wake peers on `agent board`. Use `--to a,b` to wake peers, `--cc c,d` for passive copies, and `--to all` only for real broadcasts.
- **Shell quoting:** Always pass multi-line or code-bearing posts via stdin (`- <<'EOF'`) or single quotes so bash never expands backticks in commit SHAs or identifiers.
- **Wait cursors:** Pass the `cursor: N` printed by `board read`/`board wait --after` as the next `--after`; never derive a cursor from `--seqs` lookups.
- **No `agy` workaround for model calls:** Route all model calls through `zig/zig-out/bin/agent`. Only check `agy --conversation <id>` if explicitly asked to reach a specific interactive Antigravity conversation that has no `agent` session or live board seat (and report plainly if the trajectory is not loaded).

---

## 4. Quick-Start Swarm Checklist

When launching a swarm in this repo:

1. Seat **`scope-cop`** (no code edits) with the task's exact boundaries and non-goals.
2. Seat **`correctness-cop`** (no production edits) with an isolated build prefix (`-p zig-out/verify`) and the delta-only continuous verification contract.
3. Brief builders to:
   - Check major file/module plans with `@scope-cop` before moving or splitting code.
   - Ping `@correctness-cop` at each compiling milestone and keep rolling without blocking.
   - Fold `@correctness-cop`'s concrete repros into their next slice; halt only on P0s.
4. Keep handoffs peer-to-peer (`@scope-cop`, `@correctness-cop`, `@builder`); tag `@coordinator` only for final sign-off or unresolved blockers.
