# Sprint 0010 · Config-first permissions for `agent`

## Overview

Ship unattended coding, workspace-confined edits and tests, and read-only review with optional live research. Resolve policy in the Rust library so the CLI and downstream consumers get the same enforcement. Qualify Codex exec first through the built `agent` binary.

## Use Cases

- Run `agent 'Fix the failing test'` with the configured model and unattended defaults.
- Set `access: workspace` to write plans or edit and test inside the selected directory, including outside Git.
- Use a model-free reviewer role for Git inspection and cited research. Resume with `--web-search=false` to make subsequent turns local. Fork with different settings where the route supports branching.

## Architecture

Resolve access and search independently in `selection.rs` from flag → role → config → built-in `full` and `false`. Carry typed values and sources into `Store`. Share route validation between execution and fresh `--explain`. Explain reports search requirement and availability separately, plus known or unknown staging, commit, network, installation and scratch-space limits.

| Route | Behavior to qualify | Unsupported or awaiting proof |
|---|---|---|
| Codex exec | Native full, workspace and read-only sandboxes. Git review through confined commands. First live-search target. | Fork. Live search requires observed native invocation and source URLs. |
| Codex app-server | Same access targets through thread configuration and turn sandbox. Independent native fork. | Native argv. Search currently disabled. Qualify live configuration across attach and recovery before enabling it. |
| Claude | Full coding and restricted Read/Glob/Grep review with Git context. Native fork. | Workspace until file and command confinement pass. Qualify built-in WebSearch under the restricted profile. |
| AGY | Full coding and local review with Git context. Reapply deny rules to the retained inventory and preserve `finish`. | Workspace, required search and headless fork. |
| Pi | Full coding and local review with Git context. Rebuild the retained tool loadout and preserve independent forks. | Workspace, required search and native argv. |

## Implementation Plan

1. **Public contract.** Update `decode.rs`, `config.rs`, `selection.rs` and CLI `flags.rs`/`main.rs`. Leave starter policy unset. Treat omitted or empty role models as unpinned and reject explicit empty `--model`. Preserve provider conflict errors for pinned roles and existing model, effort and workdir semantics. Remove `--mode` and the seven permission switches. Test explicit false, precedence, source errors and matching explain/run rejection before dispatch.
2. **Retention and first slice.** Wire `worker.rs`, `session.rs` and `codex_exec.rs`. Replace the plan prompt prefix for new sessions. Reuse the ownership lock and pending-run record. Validate overrides before dispatch and journal the attempted pair before native execution. Promote both on confirmed continuation, including settled invalid output. Leave confirmed settings intact on rejection. Preserve uncertain policy with the run and block new prompts until resolved. Apply fork overrides only to the child. Keep old checkpoint authority and transport readable without inferring broader access. Prove Codex workspace edits and offline tests, local review, live search, and sticky overrides on the same native ID.
3. **Remaining adapters.** Apply app-server policy on start, resume, fork and recovery in `app_server/{mod,thread,turn}.rs`. Use a bounded, read-only Git snapshot of diff, status and recent log for Claude, AGY and Pi. Prevent repository configuration from launching helpers or causing writes. Keep remote tools disabled for local review. In `claude/mod.rs`, `agy/{mod,run}.rs` and `pi/{mod,tools,checkpoint}.rs`, qualify the actual retained tool restrictions, including AGY edit denial and Pi history reload.
4. **Native argv.** Reuse the literal tokenizer for one fresh `--harness-args` value on exec, Claude and AGY, gated on resolved full access with search optional. Reserve session identity, workdir, prompt and framing controls, including aliases and indirect overrides. Persist accepted argv, replay it unchanged and reject incompatible continuation before dispatch.

## Files Summary

Update the CLI, library selection and session code, and adapters above. Extend `agent-cli/tests`, `consumers/downstream/tests` and app-server fixtures. Update `README.md` and CLI help with qualified workflows and limits.

## Definition of Done

- Exercise every advertised combination fresh and retained. Reuse disposable fixtures for non-Git, linked-worktree, sibling and symlink checks. Verify real edits, offline tests, Git results and unchanged denied canaries. Require live tool evidence and source URLs on at least one route.
- Fixtures prove pending-turn ownership, rejected overrides, sticky false, fork independence, argv replay, stderr diagnostics and answer-only stdout. Record native versions and outcomes separately from fixture evidence. Pass workspace fmt, Clippy and locked tests.

## Risks

Native profiles can grant extra writable roots or retain tools across turns. Check file and command effects and withhold combinations that fail. Report a live backend outage separately from an unsupported route.

## Dependencies

Installed authenticated native adapters, a Pi router or loopback fixture, Git, and the pinned Rust toolchain.

## Open Questions

Should Claude or app-server live review be a release requirement beyond the first qualified route? How much Git context should a large diff receive before the snapshot reports truncation?
