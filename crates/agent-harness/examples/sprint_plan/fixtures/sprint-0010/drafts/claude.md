# Sprint 0010 · Config-first permissions for the agent CLI (Claude draft)

## Overview

Replace `--mode` and the seven provider flags with `--access full|workspace|read-only` and `--web-search[=bool]`. Both resolve per field from flag, then role, then user config, then built-in (`full`, `false`). Roles become model-optional.

One capability table in the library decides, per route, whether a combination is supported. Explain, pre-dispatch validation and the adapters all read it. The session store's existing `Mode`/`PendingMode` confirmation path is generalized to carry the policy pair; no parallel mechanism is added.

Honest starting point (from code, not live qualification):

| Route | full | workspace | read-only | Git review today | search |
|---|---|---|---|---|---|
| codex-exec | `danger-full-access` | native sandbox; verified by hand on macOS | native sandbox | yes (design-circle check) | `web_search="disabled"` in plan; enabling unproven |
| app-server | yes | `Sandbox::WorkspaceWrite` exists in legacy path | yes | expected, unproven | hard-coded `"disabled"` in `thread.rs` |
| claude | bypass | none wired | `--tools Read,Glob,Grep` | **no** | none wired |
| agy | skip-permissions | none wired | denies `command(*)`, `read_url(*)` | **no** | none wired |
| pi | `RUN` tools | no confinement | `PLAN` = read/grep/find/ls | **no** | no tool in inventory |

## Use Cases

Must ship positive on every route:
1. `agent 'Fix the test'` with `full`, search false, including resume and fork.
2. `agent --role reviewer …` with `read-only`, search false: read files plus Git diff, status and log, with no writes.

Must ship positive on both Codex routes:
3. `workspace` edit, build and test, with a sibling write denied.
4. `--web-search` returning a source URL, **only if** the T6 probe proves it on the installed Codex. Otherwise it ships unsupported.

Ships as an explicit unsupported error, identical in explain and execution: `workspace` on Claude, AGY and Pi; required search on Claude, AGY and Pi; `--harness-args` with non-full access or required search, or on app-server and Pi.

## Architecture

- **`policy.rs` (new, library).** `Access`, `Resolved { access, web_search, access_source, search_source }`, `resolve(flags, role, config)`, and `capability(transport, access, search) -> Supported { limits } | Unsupported { setting, source, route, reason, changeable }`. Limits (staging, commit, network, install) are `yes|no|unknown`. This is the only place a route is named against a policy.
- **Adapters** take `Resolved` instead of a mode string plus legacy policy. Each maps it to native settings and never decides support itself.
- **Git reader.** For Claude, AGY and Pi the harness provides fixed Git inspection (`status`, `diff`, `log -n`, no arbitrary args) rather than a shell: a Pi tool in `pi/tools/`, and for Claude/AGY the narrowest verified native allow-rule. If a route cannot be verified, its read-only row becomes unsupported; the table is never widened to match hope.
- **Session.** `SessionRecord` gains `Access`, `WebSearch` and pending twins beside `Mode`/`PendingMode`. `RunRecord` records the requested pair. Confirmation, rejection and uncertainty reuse `run_turn_with_schema`'s existing transitions. `mode_for_turn` becomes `policy_for_turn`.

## Implementation Plan

1. **Policy core** — `policy.rs`, `lib.rs`. Proof: table-driven unit tests over 5 routes × 3 access × 2 search, and precedence including explicit `false`.
2. **Config and roles** — `config.rs`: top-level and per-role `access`/`webSearch`, `RoleConfig.model` optional, starter config unchanged. `selection.rs`: a model-free role falls through to normal selection; an incompatible pin stays a selection error; invalid values name their source. Proof: `config_files.rs`, selection unit tests.
3. **Parser** — `flags.rs`: add the two flags, delete `mode` and the seven legacy specs, `PolicyFlag` and `Policy`. Retired flags get pflag's unknown-flag error. Proof: `cli_contract.rs` fixture update.
4. **Explain and diagnostics** — `selection.rs`, `main.rs`: JSON gains access, search required/available, sources, limits or the unsupported reason. Execution runs the same check before the prompt is sent. Effective settings go to stderr. Proof: for each unsupported cell, the explain text equals the execution error and stdout is empty.
5. **Session authority** — `session.rs`: resume rewrites retained values after confirmation, fork changes only the branch, a rejected combination leaves the record intact, an uncertain turn keeps the pending pair with the run and blocks continuation as today. Proof: `tests/sessions.rs` with the fake app-server and stub binaries; downstream `sessions.rs`.
6. **Codex routes** — `codex_exec.rs`, `app_server/{mod,thread}.rs`: three sandboxes. Probe live search first, timeboxed to half a day; wire it only on a positive probe. Proof: argv and RPC-param unit tests; live effect checks in a disposable checkout (file created, sibling write denied, `git diff` returned, URL cited).
7. **Claude, AGY, Pi read-only review** — `claude/mod.rs`, `agy/mod.rs`, `pi/tools.rs` plus new `pi/tools/git.rs`. Proof: live fixture with a seeded uncommitted change; the answer names the changed file and a write attempt leaves the tree unchanged.
8. **Harness args** — `selection.rs::check_native`: single literal tokenization, reserved options, full/no-search gate from any source, reuse on continuation. Proof: unit tests plus one stub-argv test per child-process route.
9. **Bounded live matrix and docs** — one ignored-by-default live test per route for use cases 1–2, Codex-only for 3–4; README table copied from the capability table. Run the repository lint and test gates.

## Files Summary

| File | Change |
|---|---|
| `crates/agent-harness/src/policy.rs` | new: types, resolve, capability |
| `…/config.rs`, `selection.rs` | fields, optional role model, explain, native-arg gate |
| `…/session.rs` | retained and pending policy, fork and resume rules |
| `…/codex_exec.rs`, `app_server/{mod,thread}.rs` | sandbox and search mapping |
| `…/claude/mod.rs`, `agy/mod.rs`, `pi/{mod,tools}.rs`, `pi/tools/git.rs` | read-only review surface |
| `crates/agent-cli/src/{flags,main,worker}.rs` | flags, diagnostics |
| `crates/agent-cli/tests/*`, `consumers/downstream/tests/*` | contract and session proofs |
| `README.md` | per-route table |

## Definition of Done

- Use cases 1–2 pass live on all five routes and use case 3 on both Codex routes. Use case 4 is either live-proven or reported unsupported.
- Every unsupported cell fails before dispatch with setting, source and route, and matches explain.
- Retired flags are rejected, and no route-versus-policy branching exists outside `policy.rs`.
- Sticky, fork, rejection and uncertain-turn tests pass. Stdout carries only the answer.
- Workspace lint and tests are green.

## Risks

- Claude or AGY may have no verifiable Git-only allow-rule. Mitigation: mark read-only review unsupported on that route and escalate (see Open Questions).
- Codex live search may be unavailable or account-dependent, in which case no route supports required search this sprint.
- Workspace confinement is verified only on macOS.
- Removing `Policy` touches Go-parity session JSON. Old records must still load or fail clearly.

## Dependencies

Installed Codex 0.175.0, Claude, AGY and Pi router credentials for live checks; the fake app-server crate; sprints 0007–0009 session machinery.

## Open Questions

1. If read-only Git review cannot be verified on Claude or AGY, ship that route as unsupported, or hold the sprint?
2. Is shipping with zero routes supporting required search acceptable if the Codex probe fails?
3. Should records carrying legacy `Policy` be resumable as `full`, or refused with "start a new session"? There are no existing callers, so I recommend refusing.
4. Is a Pi live-search tool explicitly out of scope? I assume yes.
