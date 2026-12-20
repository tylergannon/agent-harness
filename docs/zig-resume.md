# Zig CLI decision — session identity and access on resume

Accepted 2026-12-20 for [the headless Zig harness](chapters/CHAPTER-0002-headless-zig-harness.md#configuration-and-cli).

## Contract

**One public session ID.** The retained CLI prints a harness ID and accepts it
through `agent --resume ID "next prompt"`. The provider's conversation ID stays
inside the binding. There is no second `--session` spelling or native UUID
fallback. Run IDs identify individual attempts and cannot resume a conversation.
The [retained CLI](../zig/README.md#cli) requires a new harness session for
conversations started with the previous native-ID interface.

**Resolve access on each invocation.** Fresh, resumed and forked turns use the
first applicable setting in this order.

1. Explicit `--access`
2. The selected role's access, once roles are supported
3. Current `access` in `~/.agent/config.json`
4. Built-in `full`

Always pass the resolved access through the provider's native controls. Reject
unsupported levels before launch. A run may record what the harness requested
and what the provider confirmed separately. Never use those records to authorize
the next turn. Keep access and pending access out of the session checkpoint.

For example, with a configured default of `read-only`, a single explicit
`--access full` permits a writable turn. A subsequent plain resume requests
`read-only`. **With no configured restriction, plain resume requests `full`
even after a read-only turn.** Pass the restriction again or configure it when
it should apply to future turns.

## Why an omitted provider flag is ambiguous

This comparison covers new headless processes continuing saved conversations.
Attaching to a running agent or resuming interactively can behave differently.

| Route checked | What a plain native resume can do |
| --- | --- |
| Codex CLI 0.177.3 | [The guide](https://learn.chatgpt.com/docs/non-interactive-mode#resume-a-non-interactive-session) describes sandbox reuse. The implementation checks whether it can restore the saved profile. A writable session can resume read-only. Full access can also survive a resume. |
| Claude Code 2.1.346 | [Headless resume](https://code.claude.com/docs/en/sessions#permission-mode-on-resume) normally uses the permission mode of a fresh `claude -p` invocation. Restoring plan mode requires an approval tool and other conditions. A previous bypass alone does not renew it. [Bash sandboxing](https://code.claude.com/docs/en/sandboxing#how-permissions-and-sandboxing-work-together) is a separate control. |
| Antigravity CLI 1.5.30 | [Headless runs](https://antigravity.google/docs/cli/headless/) use current settings and invocation flags. Without a configured mode, auto mode applies where available and [enables terminal sandboxing](https://antigravity.google/docs/sandbox/?tab=cli). The docs give no guarantee that a prior bypass follows the conversation. |

## Evidence from Bob

The December 16 Codex runs used real model calls in scratch projects. The table
comes from the archived native JSONL records, reviewed on December 20. Each row
tracks one thread and one workspace. Line numbers identify `turn_context` records.
For that comparison, Claude and Antigravity were checked against CLI help and
official documentation. The [December 20 Zig demonstration](sprints/SPRINT-0020.md#live-results)
also verified the native Claude and Codex permission changes on real resumed turns.

| Local rollout under `~/.codex/archived_sessions/` | Sandbox by turn | Observed result |
| --- | --- | --- |
| `rollout-2026-12-16T20-40-44-01a281df-96d8-72b1-85db-94fb183181b4.jsonl` (10, 52, 84) | `workspace-write` → `read-only` → `workspace-write` | Codex fixed a calculation, reported it could not save the next edit on plain resume, then added the requested function with explicit write access. |
| `rollout-2026-12-16T20-55-40-01a281ed-445a-7131-ba6a-58df3d031dad.jsonl` (10, 46, 79) | `workspace-write` → `workspace-write` → `read-only` | With explicit controls the second edit succeeded. The final shell write failed with a read-only filesystem error. |

Approval stayed `never` throughout both runs. That setting controls approval
requests. It does not grant write access. The [original finding](https://github.com/tylergannon/agent-harness/commit/f499aac31e5407803e7079e8a363ca7718de2e46)
led to always passing a sandbox, then [the per-turn decision](https://github.com/tylergannon/agent-harness/commit/452378cd35cea7e2185c37393c8444cdbc2d499a)
removed the stored access policy. The observed downgrade establishes a possible
outcome. It does not establish that every omitted sandbox resets to read-only.

### Codex 0.177.3 source trace

1. [Exec builds the resume request](https://github.com/openai/codex/blob/rust-v0.177.3/codex-rs/exec/src/lib.rs#L1737-L1850) with separate tests for explicit approval and sandbox overrides.
2. [The server reads saved settings](https://github.com/openai/codex/blob/rust-v0.177.3/codex-rs/app-server/src/request_processors/persisted_resume_settings.rs#L16-L122). [Configuration resolution](https://github.com/openai/codex/blob/rust-v0.177.3/codex-rs/core/src/config/mod.rs#L3619-L3668) excludes unnamed profiles with concrete readable filesystem paths from direct reuse. The first rollout has such paths in its initial settings at line 11.
3. [Project defaults](https://github.com/openai/codex/blob/rust-v0.177.3/codex-rs/core/src/config/permissions.rs#L67-L78) can select read-only. Upstream also covers [restored full access and managed restrictions](https://github.com/openai/codex/blob/rust-v0.177.3/codex-rs/app-server/tests/suite/v2/thread_resume.rs#L2186-L2238). The local records do not reconstruct every historical configuration input.

The [Zig Codex adapter](../zig/src/codex.zig) places `--sandbox` and
`-c approval_policy=never` **before** `resume`. The
[Claude adapter](../zig/src/claude.zig) explicitly selects plan mode or
permission bypass. When rechecking a provider change, compare the requested
flags, reported permissions and actual file effects on the same conversation.
