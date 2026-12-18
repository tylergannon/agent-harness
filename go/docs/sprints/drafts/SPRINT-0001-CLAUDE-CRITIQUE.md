# Sprint 0001 CLAUDE critique

## Codex draft

**Strengths**
- Right ordering: transport qualification (start, resume, schema, cancel, no replay) precedes mode work, and the default flips only after the direct gate passes.
- Best checkpoint design: explicit format/transport field, legacy `codex` → RPC including close, and no permission widening for legacy sessions.
- Staged mode transitions (attempted vs. committed mode, pending marker) correctly handle uncertain delivery.
- Mutation proof is rigorous: denial evidence or dispatch rejection per path, existing-file and outside canaries, hooks/MCP/delegation covered.
- States plainly that plan has no prompt fallback.

**Consequential issues**
- **Stale premise.** It says resume help omits `--output-schema`; the installed v0.174.0 resume help includes it. The schema-instruction fallback should be dropped. `--sandbox`/`-C` before `resume` are documented, so the open risk is narrower: effective enforcement and same-thread continuation, not flag acceptance.
- **Scope contradiction.** Step 4 and the Files Summary schedule Claude/Pi/agy/RPC work as "follow-on" inside the sprint, while the Sprint Gate covers only direct Codex. The intent's "same flags when only provider and model change" criterion is neither met nor explicitly deferred. Pick one.
- **Surface visibility is undecided.** "Private or explicitly opt-in" plus "internal test selector or preview name" leaves no concrete name; legacy fresh flags vs. new flags is likewise an unresolved migration path.
- **`--harness-args` is nearly vacuous.** An allowlist of perhaps one color option, rejected on RPC and Pi, barely satisfies "one string for native options." Rejecting it on resume is defensible but needs explicit sign-off.
- **Milestone 1 is large**: schema, resume, close, busy, authenticated cancel, and replay tests. Close semantics are still an open question yet sit in the milestone.
- "Supported target platforms and native versions" is unenumerated, so the cutover gate is unbounded.

## Gemini draft

**Strengths**
- Concise, with a clear cutover stance (opt-in `codex-exec`, RPC stays default) and a correct omission of `--sandbox`/`--tools`.
- "Never trust retained native state; reapply per turn" is the right principle from the PR #5 findings.
- Names the honest fallback: reject cross-mode resume on agy rather than fake safety.
- Already aligned with the correction: tests pre-`resume` sandbox/cwd placement empirically.

**Consequential issues**
- **Ordering inverts risk.** Three-provider enforcement (1B) lands before the Codex transport (1C), the item the intent singles out for qualification. There is no small first acceptance milestone; 1A is plumbing with no behavioral proof.
- **Infeasible release gate.** DoD requires live `plan → run → plan → close` on all four providers, though Pi capacity is a known blocker and agy resume may be unenforceable. The sprint cannot close on its own terms, and the gate omits fresh run, cross-process persistence evidence, and the conversation-identity proof.
- **Compatibility is underspecified.** No legacy checkpoint fixtures, no rule for mode/args overrides on old sessions, no transition atomicity, no busy-session or pending-turn design.
- **Transport placement.** Putting exec inside `codex/` risks coupling to the RPC adapter and its Go constructors; a separate package is safer.
- **`--harness-args` lacks a reserved list**, resume behavior, and persistence rules. "Shell-tokenize" must explicitly mean no expansion.
- **Thin proof.** "Zero file creation" misses modification of existing files, outside-worktree targets, hooks, MCP, and delegation. Cancellation and structured-output qualification have no acceptance criteria. `agy/policy.go` is cited as existing without verification.
- Pins exactly 0.174.0 with no version policy.

## Decisions for the human

1. **Sprint boundary:** direct-Codex slice plus compatibility only (my recommendation), or all four providers behind one gate?
2. **Cutover:** flip `codex` to exec this sprint once gates pass, or ship an opt-in name first? What name, and which Codex versions and platforms are supported?
3. **Plan guarantee:** may plan disable hooks, MCP, delegation, and network tools outright? Is shell allowed under a read-only sandbox, or removed?
4. **Unenforceable providers:** hard-fail mode switches (agy) and hold or mark experimental (Pi capacity)?
5. **`--harness-args`:** narrow allowlist vs. denylist of reserved flags; rejected on resume; rejected for RPC and Pi?
6. **Direct close:** acceptable to release harness access while native history remains?
7. **Legacy flags:** keep the PR #5-era fresh flags for one migration release, or remove now?
