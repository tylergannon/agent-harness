# Sprint 0012 · Native permissions for agent

## Pyramid index

- **L0** One `--access` choice replaces `--mode` and the seven provider permission flags.
- **L1** Access resolves flag, role, global config, then `full`. Roles may omit the model and narrow native tools. Anything a route cannot honor fails before dispatch.
- **L2** The changes, mapping and acceptance below.

## Changes

1. **CLI** (`crates/agent-cli/src/flags.rs`, `main.rs`, `worker.rs`): add `--access full|workspace|read-only`. Remove `--mode` and the `PolicyFlag` flags. Keep `--harness-args`, model, effort and directory.
2. **Config** (`config.rs`, `decode.rs`): add a top-level `access`. `RoleConfig` gains `access`, `allow_tools` and `deny_tools`. An empty role model already falls through to the provider default at `selection.rs:263`.
3. **Selection** (`selection.rs`): resolve access with a source string for `--explain`. Replace `mode` and `Policy` in `configure_fresh` and `check_native`. `read-only` reuses the existing plan lane.
4. **Sessions** (`session.rs`): store access in the retained record. Old `Mode` and `Policy` records still load. Resume keeps saved access.

| Route | full | workspace | read-only | Role tools |
| --- | --- | --- | --- | --- |
| codex-exec, app-server | `danger-full-access` | `workspace-write` | `read-only` | unsupported |
| claude | `bypassPermissions` | owner choice | plan lane (`Read,Glob,Grep`) | `--tools`, `--disallowedTools` |
| pi | `RUN` registry | unsupported | `PLAN` registry | filter `pi/tools.rs` `ALL` |
| agy | skip approval | owner choice | `--mode plan` | unsupported |

Unsupported errors name the setting, its source and the route, for example `roles["review"].allow_tools is not supported for codex-exec`.

## Acceptance

- A plain prompt on codex-exec passes `--sandbox danger-full-access`. `--access workspace` passes `workspace-write`.
- Flag beats role, and role beats global `access`. `--explain` reports the source.
- A role without a model selects the provider default.
- `deny_tools` reaches Claude argv. An unknown Pi tool name and Codex role tools each fail with no fixture call recorded.
- `--mode` and `--codex-sandbox` are rejected as unknown flags.
- Pinned formatting, strict Clippy and locked workspace tests pass.

## Out of scope

Gateway Git, a substitute shell, a sandbox project, a capability framework and proof infrastructure.

## Owner choice

**What should `workspace` mean on Claude and agy?** Neither has a native control that confines writes to the workdir the way Codex does.

- **Unsupported (recommended):** both routes error before dispatch, so `workspace` only ever means a real filesystem boundary.
- **Approximate:** Claude uses `acceptEdits` and agy uses `--sandbox`. More routes accept the setting, but it then promises different things per provider, and I have not verified what agy's `--sandbox` confines.

Pi `workspace` is listed as unsupported because its bash tool is unconfined. I did not check whether its file tools already confine paths.
