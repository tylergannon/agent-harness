# Sprint 0001 GEMINI critique

## Claude Draft

**Strengths**
- **Sequencing:** Runs Phase 0 spikes before merging, then layers shared plumbing, a Codex exec vertical slice (M1), and remaining adapters.
- **Compatibility:** Defines `Contract: 2`, explicit `Transport`, additive Go constructors, golden `v0.2.1` legacy tests, and cleanly drops PR #5’s `ExecutionPolicy`/`--sandbox`/`--tools`.
- **Verification rubric:** Distinguishes `pass`, `fail`, `inconclusive`, and `blocked`, preventing absent-canary false passes and handling Pi capacity honestly.
- **Native-arg mapping:** Concretely covers all five transports, including Claude’s SDK map, RPC config keys, and Pi’s seven-tool allowlist.

**Consequential Issues**
- **Architecture (`--harness-args`):** Denylist forwarding plus a "Posture" class (accepting sandbox/permission flags in `run` and dropping them with a stderr note in `plan`) is fragile. New flags, aliases, or `-c` overrides can bypass a denylist and weaken `plan`; silently dropping user flags on mode switch violates least surprise.
- **Feasibility (Codex CLI):** Assumes `exec resume` lacks `-s` and `-C`, relying only on `-c sandbox_mode="read-only"`. Per the Mac check, `--sandbox` and `-C` are documented before `resume` (and `--output-schema` is in `resume --help`); spikes must test top-level flag placement and effective same-thread enforcement.
- **Scope and ordering:** Bundles breaking default changes (`v0.3.0`) across all adapters in one sprint, and orders Phase 5 (docs and default flip) before Phase 6 (live matrix) despite gating the flip on Phase 6 denial proof.
- **Definition of done:** Misses explicit existing-file edits, conversation-only nonce continuity across transitions, and controlled hook/MCP/delegation canaries.

## Codex Draft

**Strengths**
- **Sprint boundary:** Focuses Sprint 0001 on qualifying direct Codex and backward compatibility before flipping defaults or advertising unverified providers.
- **Native-arg safety:** Enforces a strict allowlist with explicit arity and bans config/policy escape hatches, protecting lifecycle and plan guarantees.
- **Definition of done:** Tests existing-file modification, outside canaries, hostile config overrides, hook/MCP/delegation canaries, conversation-only nonces, and crash-point replay boundaries.
- **Transition staging:** Cleanly separates pre-dispatch validation, pending run markers, and post-confirmation mode commits.

**Consequential Issues**
- **Feasibility (Codex 0.174.0 error):** Claims `resume` help omits `--output-schema` and proposes a prompt-plus-validation fallback. Actually, `v0.174.0 codex exec resume --help` includes `--output-schema`, and official docs place `--sandbox` and `-C` before `resume`; both need native proof, not an unnecessary schema fallback.
- **Overbroad plan claim:** Promises to disable or contain "network mutation," which cannot be enforced or proved uniformly across providers.
- **Scope and architecture:** Blurs whether Step 4 (other providers) belongs in Sprint 0001 or later. Adding a new top-level `codexexec/` package instead of sharing private internals in `codex/` risks unnecessary public API surface.
- **`--harness-args` utility:** Restricting the initial allowlist to trivial options (e.g., color) while rejecting nonempty args on RPC/Pi leaves callers without a practical escape hatch as legacy flags deprecate.

## Material Release & Policy Decisions

1. **Release boundary:** Ship a Codex-exec preview and compatibility release first (holding the default flip), or ship multi-provider `--mode run|plan` as `v0.3.0` while excluding providers (likely Antigravity) that fail the plan gate?
2. **`--harness-args` policy:** Use a strict allowlist or broader forwarding, and should run-mode sandbox/permission overrides be allowed via `--harness-args` (and rejected vs dropped in `plan`)?
3. **Plan scope:** Confirm `plan` disables hooks, MCP, and delegation uniformly and explicitly excludes network guarantees.
4. **Close and migration:** Accept local-only close for `codex exec` if daemon archival is unproven, and set the deprecation window for legacy flags alongside the breaking `run` default change.
