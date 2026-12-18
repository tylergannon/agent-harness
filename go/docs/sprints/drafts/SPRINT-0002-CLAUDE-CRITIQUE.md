# Sprint 0002 CLAUDE critique

## Codex draft

Checked against `45e6c6c`, Gimbal `76d20277`, the installed `df-sprint-plan` skill, and live `agy models`.

**Strengths**

- **Pi seam is right and simpler than mine.** `adapter.open` and `LoadSession` both pass `Model:` to `session.Create`. Building that model from the profile skips `ParseRouterCatalog`, which rejects plain OpenAI lists. No gateway `/models` is needed.
- **Continuity is well specified.** Resume and close never read config, Pi close needs no key, and old Pi and Codex records keep their routes. The DoD tests malformed config on resume, a rotated key, and a second endpoint.
- **Fixed bare default** (`sol` on direct Codex, never a fallback after failure) fits the intent's "repeatable" better than my first-installed-route order.
- Gateway hardening (HTTPS, no cross-origin credential forwarding) and a single Gimbal cutover that deletes its generator.

**Consequential issues**

- **Roles have two owners and no proof.** `--role` reads only `~/.agent/config.json`, an unknown role is an error, and project overrides stay in YAML. A skill shipping `--role df-sprint-plan/claude` therefore fails on every machine until the user edits config. The rehearsal bypasses roles: it feeds `resolve_models.py` output to `--provider … --model claude-fable-5-2`, which v0.3.0 already accepts. The hand-bumped native IDs in the user YAML, the staleness this sprint exists to remove, survive.
- **Diffusion key can reach a custom gateway.** `resolveClientAPIKey` (`internal/pi/providers/openai/helpers.go:146`) substitutes `DIFFUSION_API_KEY` for an empty key, and `LoadSession` has no empty-key check. The draft promises a pre-dispatch error but omits this file, the `Provider: diffusion` stamp (`pi/adapter.go:226`), and a canary asserting the Diffusion key is never sent elsewhere.
- **Ports dead pointers.** Gimbal's `flash` and `pro` resolve to `gemini-3.8-flash-medium` and `gemini-3.1-pro-high`. `agy models` lists only `gemini-4-{neon,carbon,hydrogen}-*`.
- **Caller defaults miss nested runs.** This session has `CODEX_THREAD_ID`, `CLAUDECODE`, and `CLAUDE_CODE_SESSION_ID` all set. The draft's both-markers rule yields shell defaults, and `agent` never exports `AGENT_CALLER`, so the planner's own lanes never get a caller default.
- **Bare words become full-access runs.** Direct Codex run mode uses `--sandbox danger-full-access` (`internal/codexexec/turn.go:20`). `agent help` or `agent models` would start one in the current directory. No guard is planned.
- **Pointers move unreviewed.** The daily job pushes generated data straight to `main`. Adding aliases lets the bare default advance to a model the installed Codex CLI may not serve. Config has no family pin, while Gimbal keeps `modelAliases`, so the two tools can resolve `sonnet` differently.
- **Phasing and proof.** Phase 1 carries catalog, config, resolver, roles, `--resolve`, and five routes. There is no Harness-side parity test against Gimbal's table. The DoD requires a live gateway that Open Questions leaves unchosen.

**Decisions for the user**

1. **Who owns roles?** Either Harness does (project overlay, a skill-shipped fallback, and the rehearsal run through `--role`), or YAML does and `--role` is cut from this sprint. I recommend Harness.
2. **Bare default.** Fixed `sol` on Codex with an actionable error, or first installed route? I now lean fixed.
3. **Bare-word safety.** Add a reserved-word guard, or accept that any word is a full-access prompt?
4. **Pointer movement.** Automatic on `main`, or reviewed at release with a user `aliases` pin shared with Gimbal?
5. **Gemini pointers.** Replace `flash` and `pro` with current `agy` families or drop them. Do not port them.
6. **Gateway.** Name the live target before phase 2, or let the DoD record "blocked".
