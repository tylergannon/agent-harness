# Sprint 0010: Config-First Permissions and Tool Defaults

## Overview

Implement issue #6 across `agent-harness` and `agent-cli`. Replace `--mode`, the seven legacy provider flags, and `PLAN_PREFIX` with `--access` (`full`, `workspace`, `read-only`), `--web-search[=true|false]`, model-optional roles, one route-capability engine, sticky session policy, and bounded effect-based proof across all five routes (`codex`, `codex-app-server`, `claude`, `agy`, `pi`). With zero callers, remove retired surfaces cleanly.

## Use Cases

1. **Unattended coding (`full`, `webSearch: false`)**: Plain `agent 'PROMPT'` runs on all five routes.
2. **Workspace coding (`workspace`, `webSearch: false`)**: Edit, build, and offline-test inside `--workdir` (non-Git and linked worktrees) while blocking sibling and symlink-escape writes on `codex` and `codex-app-server`.
3. **Local review (`read-only`, `webSearch: false`)**: A model-free `reviewer` role inspects files and Git `status`/`diff`/`log` with writes and remote search disabled on `codex`, `codex-app-server`, and `pi`.
4. **Live search (`webSearch: true`)**: Enabled only on live-qualified routes; unsupported combinations fail pre-dispatch with source-attributed errors.
5. **Sticky sessions & forks**: `--resume` inherits confirmed `(access, webSearch)` unless overridden; `--fork` scopes overrides to the child; rejected changes keep saved state intact.
6. **Native escape hatch**: Fresh `--harness-args '…'` (literal argv, no shell expansion) runs on `codex`, `claude`, and `agy` only with resolved `full` + `webSearch: false`.

## Architecture

- **Single policy engine (`crates/agent-harness/src/policy.rs`)**: Owns `Access`, `TurnPolicy { access, web_search }`, provenance, `Capabilities`, `qualify(transport, policy, sources, harness_args)`, and reserved-arg guards. Shared by `selection.rs`, `session.rs`, and all adapters so `--explain` and dispatch never diverge.
- **Config, roles & precedence (`config.rs`, `decode.rs`, `selection.rs`)**: Add optional `access` and `webSearch` (`Option<bool>` via `OptionalBoolKind` separating explicit `false` from omitted/`null`) to `UserConfig` and `RoleConfig`; keep `STARTER_JSON` neutral. Allow omitted/empty `RoleConfig.model` to fall through `--model` → `--provider` → `callers` → `default`; incompatible explicit pins stay selection errors unless `--model` overrides. Resolve per-field: CLI → role → config → built-in (`full`, `false`). `flags.rs` (`Kind::Bool` + `is_set("web-search")`) ensures `--web-search=false` overrides configured `true`. Invalid settings report their source (e.g. `roles["reviewer"].access`).
- **Route capability matrix** (first positive slice vs. unsupported; `*` advertised only if live qualification proves real source URLs—never cached search or provider switching):

|Route|`full`|`workspace`|`read-only` (+Git)|`webSearch: true`|`--harness-args`|
|---|---|---|---|---|---|
|`codex` (`codex-exec`)|Supported|Supported|Supported (sandbox)|Candidate (`web_search="live"`)*|Fresh `full`, no search|
|`codex-app-server`|Supported|Supported|Supported (sandbox)|Candidate (`web_search="live"`)*|Unsupported (RPC)|
|`claude`|Supported|Unsupported|Unsupported (no Git reader)|Candidate (`WebSearch`, `full`)*|Fresh `full`, no search|
|`agy`|Supported|Unsupported|Unsupported (no Git reader)|Unsupported (no search tool)|Fresh `full`, no search|
|`pi`|Supported|Unsupported|Supported (read + `git_read`)|Unsupported (no search tool)|Unsupported (in-process)|

- **Explain & I/O**: Unsupported requests fail identically in `--explain` and dispatch, naming setting, source, route, and changeable field. `--explain` JSON reports `access`, `accessSource`, `webSearch`, `webSearchSource`, and `capabilities` (`webSearchAvailable`, `staging`, `commits`, `network`, `dependencyInstall`, `writableRoots`, `scratchSpace`, using `"unknown"` where undetermined). `webSearch: false` disables remote search under `read-only` while leaving coding shells optional. `worker.rs` logs effective `Access`/`Web search` on stderr for fresh/resumed/forked turns; stdout carries only the answer.
- **Sessions & uncertainty (`session.rs`)**: Reuse `session.json`, `run.json`, and `owner.lock`. Replace `PolicyRecord`, `mode`/`pending_mode`, and `PLAN_PREFIX` with confirmed `policy: Option<TurnPolicy>` and `pending_policy: Option<TurnPolicy>` on `SessionRecord`, plus `policy: TurnPolicy` on `RunRecord`. Validate `ResumeRequest` overrides and retained `harness_args` before mutating or dispatching; retained `harness_args` carry over and reject non-`full` or `webSearch: true`. Confirm `pending_policy` only on completion (or Pi settled prefix); uncertain turns keep `pending_run` + `pending_policy` until `--close` so retries never drift. `fork` isolates overrides to the child.

## Implementation Plan

1. **Policy & config (`crates/agent-harness/src/{policy.rs,config.rs,decode.rs,lib.rs}`)**: Implement `policy.rs` (`Access`, `TurnPolicy`, `Capabilities`, `qualify`, reserved-arg guards for `codex-exec`/`claude`/`agy` covering identity, prompt transport, workdir, framing); decode `access`/`webSearch` and optional `RoleConfig.model`. *Proof*: unit tests for `false` vs `null`/omitted, invalid sources, neutral starter, model-free roles.
2. **Selection & CLI (`crates/agent-harness/src/selection.rs`, `crates/agent-cli/src/{flags.rs,main.rs,worker.rs,help.txt}`)**: Remove `--mode`, seven legacy flags, `Policy`, `PolicyFlag`; add `--access` and `--web-search`; wire precedence, `policy::qualify`, `explanation_json`, `help.txt`, stderr diagnostics. *Proof*: `cli_contract.rs`, `config_files.rs`, `consumers/downstream/tests/public_api.rs` covering retired flags, precedence, explicit `false`, `--explain`/dispatch parity, stdout/stderr split.
3. **Sessions (`crates/agent-harness/src/session.rs`)**: Persist confirmed/pending `TurnPolicy`, pre-dispatch validation, retained `harness_args` checks, fork isolation, uncertain-turn pending policy; remove `PLAN_PREFIX`. *Proof*: `agent-cli/tests/sessions.rs`, `consumers/downstream/tests/sessions.rs`.
4. **Adapters & Pi Git reader (`codex_exec.rs`, `app_server/{mod,thread,turn}.rs`, `claude/mod.rs`, `agy/mod.rs`, `pi/{mod,tools,checkpoint}.rs`, `pi/tools/git.rs`)**: Enforce `TurnPolicy` in `codex_exec` (`danger-full-access`/`workspace-write`/`read-only` + `web_search`), `app_server` (turn `sandboxPolicy` + `coding_config` on start/resume/resubscribe), `claude`/`agy` (`full` + `--harness-args`), and `pi` (`full`/`read-only`), permitting valid policy transitions in checkpoint validation. Add in-process `pi/tools/git.rs` (`git_read`) invoking `git --no-pager -c core.fsmonitor=false -c core.pager=cat` directly (no shell) for allowlisted `status`/`diff`/`log`, blocking write/`-c`/`--output`/`--ext-diff` flags. Update `fake-app-server` and adapter tests. *Proof*: fixture tests for argv/RPC payloads, transitions, `git_read` confinement.
5. **Bounded effect & live qualification**: In disposable Git repos (ordinary, linked worktree, sibling, symlink escape) and an offline Rust crate, verify Codex `workspace` edits/builds/tests while blocking sibling/symlink writes and `git add`; verify Codex + Pi `read-only` return `status`/`diff`/`log` and block writes; verify Pi rejects `webSearch: true` pre-dispatch. Run bounded live-search checks on Codex and Claude (`full`), locking `qualify` to observed passing routes. Run workspace lint/test gates.

## Files Summary

|Area|Files|Ownership|
|---|---|---|
|Policy & Selection|`crates/agent-harness/src/{policy.rs,config.rs,decode.rs,selection.rs,lib.rs}`|Capability engine, config/roles, `--explain`|
|Sessions|`crates/agent-harness/src/session.rs`|Confirmed/pending `TurnPolicy`, forks, uncertainty|
|Adapters|`crates/agent-harness/src/{codex_exec.rs,app_server/*,claude/mod.rs,agy/mod.rs,pi/*}`|Route enforcement, Claude `--harness-args`, Pi `git_read`|
|CLI|`crates/agent-cli/src/{flags.rs,main.rs,worker.rs,help.txt}`|Flags, help, stderr diagnostics|
|Tests|`crates/agent-cli/tests/*`, `crates/fake-app-server/src/lib.rs`, `consumers/downstream/tests/*`|Contract, session, adapter, effect proofs|

## Definition of Done

- `--mode`, seven legacy flags, and `PLAN_PREFIX` removed; `--access`, `--web-search`, and `--harness-args` match issue #6.
- Every advertised `(route, access, webSearch)` passes fresh and retained effect checks; unsupported combinations fail identically in `--explain` and dispatch.
- `cargo fmt --all --check`, `cargo clippy --workspace --all-targets --all-features --locked -- -D warnings`, and `cargo test --workspace` pass.

## Risks

- **Live search outage or cached fallback**: Gate `webSearch: true` on live source-URL proof; separate static capability from runtime service errors.
- **Native arg bypass**: Maintain per-route deny-lists in `policy.rs` protecting identity, prompt transport, workdir, and output framing.
- **Git flag abuse (`pi/tools/git.rs`)**: Invoke `git` directly (no shell) with strict subcommand and option allowlists.

## Dependencies and Open Questions

- **Dependencies**: Authenticated `codex` (≥0.175.0) and `claude` CLIs for live-search qualification; macOS Codex sandbox behavior already observed.
- **Open Questions**:
  1. Keep `claude`/`agy` explicitly unsupported for `read-only` in Sprint 0010, or build a dedicated read-only Git helper for them now?
  2. Enable `webSearch: true` on `codex`/`claude` in Sprint 0010 if live checks pass, or defer to a follow-up sprint?
  3. Confirm `session.json` can replace `Mode`/`Policy` without legacy migration given zero callers.
