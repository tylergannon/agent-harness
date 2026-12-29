# Agent Harness

[![Zig CI](https://github.com/tylergannon/agent-harness/actions/workflows/zig-ci.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/zig-ci.yml)
[![Rust CI on main](https://github.com/tylergannon/agent-harness/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/ci.yml)
[![Security checks on main](https://github.com/tylergannon/agent-harness/actions/workflows/security.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/security.yml)
[![CodeQL on main](https://github.com/tylergannon/agent-harness/actions/workflows/codeql.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/codeql.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/tylergannon/agent-harness/badge)](https://scorecard.dev/viewer/?uri=github.com/tylergannon/agent-harness)

Agent Harness is a headless library and CLI for running coding agents from a terminal, script, or application. Start an agent in a project directory, stream its work, collect a structured answer, and continue the same session later.

## Implementations and features

Go and Rust build offline tables from the [shared catalog](catalog/README.md). The Zig CLI embeds the same snapshot for model selection on every route.

| Capability | Go | Rust | Zig |
| --- | --- | --- | --- |
| **Current version** | [v0.6.0](https://pkg.go.dev/github.com/tylergannon/agent-harness/go@v0.6.0) | [0.1.0](Cargo.toml) in development | [0.6.0](zig/build.zig.zon) |
| Headless library and CLI | [Go API](go/harness.go) | [Rust API](crates/agent-harness) | [Zig API and CLI](zig/README.md) |
| Codex CLI and app-server, Claude Code, Antigravity | Yes | Yes | Yes |
| On-demand Codex app-server supervisor | — | [Linux and macOS user services with lifecycle log](crates/agent-cli/services) | — |
| Embedded Pi with configurable model routing | Yes | Yes | [`--router` and `--api-key-env`](zig/README.md#embedded-pi). No `--effort` or compaction |
| Shared home configuration and offline selection preview | Provider and caller defaults, roles, family pins, `--create-config` and `--explain` | Provider and caller defaults, roles, family pins, `--create-config` and `--explain` | Provider and caller defaults, roles, family pins, [`--create-config` and `--explain`](zig/README.md#configuration-and-selection) |
| Stream turn events and cancel a turn | Yes | Yes | [Claude and Pi message steps and tool inputs, Claude delegated work, native Codex exec records, live app-server text, Antigravity `--events=live` text deltas](zig/README.md#following-a-turn). Sink errors stop the local provider child |
| Token counts by model | Yes | Yes | [Claude model counts and reported USD costs](zig/README.md#usage). Pi counts as reported by its router. Codex needs a known model and turn counts. Neither has a reported price |
| Validate answers against JSON Schema | Yes | Yes | Codex, Claude and Antigravity get `--output-schema` natively. Pi sends native `response_format` (`json_schema`) on Diffusion Router alongside prompt instructions, and checks locally with `std.json.validate`. No local schema validator |
| Decode and encode typed JSON answers and emit a schema from a Zig type | — | — | [agent.codec.Json(T)](zig/README.md#library) |
| One document on stdout for a calling agent: session, resume command, then the answer or the failure | — | — | [Every turn](zig/README.md#what-a-turn-prints), plus [`agent status ID`](zig/README.md#discovery) |
| Worktree-local home view | — | — | [Bare `agent`](zig/README.md#discovery) shows unread board messages, sessions, boards and model defaults |
| Resume and close sessions across invocations | Yes | Yes | [Retained CLI sessions](zig/README.md#retained-state). Close archives Codex and retires Claude, Antigravity and Pi locally |
| Local Axolotl invocation logging | — | — | [CLI outcomes and caller attribution](zig/README.md#axolotl-invocation-log) for subprocess routes. Shared Codex app-server and embedded Pi have no per-session provider attribution |
| Fork sessions and steer active turns | Library only ([`Steer` and `Fork`](go/harness.go)), provider dependent. No CLI flags | Provider dependent | `--fork` for Claude, [codex-app-server](zig/README.md#codex-app-server) and Pi. [`--steer`](zig/README.md#steering-and-interrupting) on those three. `--interrupt` on every route, resumable on those three only |
| Control agent access | Run and plan modes | Access levels and role tool filters | Per-turn flag, role, or config. Codex supports full, workspace and read-only. Antigravity (`agy`) supports full and read-only. The shared `codex-app-server` daemon does not receive per-peer `AGENT_*` environment variables. Claude supports full and read-only with read tools only. Pi supports all three, but does not sandbox `bash`. [Role tool filters](zig/README.md#role-tool-filters) on Claude and Pi. [`--harness-args`](zig/README.md#extra-provider-arguments) on new `codex exec` and `agy` sessions with full access |
| Native session presence | — | — | [Agent Harness plugin](zig/README.md#native-presence) for Codex, Claude Code and Antigravity. Codex desktop context and board mail observed. Claude live discovery on Linux. Installed collab delivery verified on all three, with Antigravity requiring membership from the first turn |
| Run a playbook with a team of models | — | — | [`agent collab`](zig/README.md#collab-run-a-playbook-with-a-team): workers, watchers and a model or user gate per step, members on Claude Code, Codex exec and Antigravity, a teammate's message delivered to a member while it works, by the Agent Harness plugin. One run per directory, no recovery of a dead host |
| Swarm boards | — | — | [Multi-provider peers, explicit fan-out and copies, `post --await`, threaded waits, paged history (`read --history`), interactive MCP, runner budgets and council check-ins, worktrees, claims, guarded archive (`close`/`reopen`)](zig/README.md#boards-and-named-peers) |
| Board skills for other agents | — | — | [`agent skill install` for Claude Code, Codex and Antigravity: a peer card and a coordinator playbook](zig/README.md#skills-for-other-agents) |
| Sequential workflows | — | [`Scope`](crates/agent-harness/src/workflow.rs) | — |
| Offline workflow rehearsal | — | — | — |
| Cancellable parallel workflow branches | — | [`Scope::fan_out`](crates/agent-harness/src/workflow/fan_out.rs) | — |

The grid describes the versions above. A dash means no implementation is listed. Each language can ship on its own schedule, omit a feature, or offer it through a different API. See [how we choose features](AGENTS.md#feature-decisions).

## Go

The [Go implementation](go/README.md) provides the `github.com/tylergannon/agent-harness/go` library and the `agent` CLI.

## Zig

The [Zig harness](zig/README.md) selects Codex exec, the Codex app-server, Claude Code, Antigravity or embedded Pi from a model, a role, or `~/.agent/config.json`. Build with Zig 0.17.1. Previews run offline. Live turns use the chosen authenticated CLI on your path, or for Pi a router and its API key.

```sh
(cd zig && zig build)
zig/zig-out/bin/agent --explain --model fable --access read-only
zig/zig-out/bin/agent --model fable --access read-only 'Find the entry point for this project.'
```

Each turn prints its `session_…` ID, a `resume:` line to copy, and the answer on stdout. Use the ID with `--resume`, `--close` or `agent status`. Zig resolves access afresh on every turn, including forks. Repeat `--access read-only` or set it in `~/.agent/config.json` to keep that restriction. The fallback is **full**.

The [prototype index](inspiration/index/README.md) covers the separate snapshot at `4450374`.

## Rust

`agent` supports Codex CLI, Codex app-server, Claude Code, Google Antigravity, and embedded Pi. The native routes use their installed, authenticated CLIs. Pi runs inside the harness and uses a configured router profile or an endpoint supplied with `--router` and `--api-key-env`.

### Get started

Build from source on macOS or Linux. Rustup selects the toolchain pinned in [rust-toolchain.toml](rust-toolchain.toml).

```sh
cargo build --release --locked -p agent-cli
target/release/agent --create-config
target/release/agent --explain --provider codex
target/release/agent --provider codex --access read-only 'Find the entry point for this project.'
```

`--create-config` writes editable defaults to `~/.agent/config.json`. Use `--explain` to inspect the provider, model, access, and any role tool filter before starting a session.

New sessions run with `full` access and the harness's configured tools. `--access workspace` confines writes to the working directory on the Codex routes, and `--access read-only` prevents edits. Access comes from `--access`, then the role, then `access` in the config file. A role may omit its model and may narrow tools with one `allow` or `deny` list of native tool names:

```json
{
  "access": "workspace",
  "roles": {
    "reviewer": { "access": "read-only" },
    "reader": { "model": "sonnet", "access": "full", "tools": { "allow": ["Read", "Grep"] } }
  }
}
```

`agent --role reviewer 'Review my changes'` then uses whatever the harness offers under read-only access. A route that cannot honor the requested access or filter names the route and setting before starting a session. The role filter and `--harness-args` apply when the native session starts. On `--resume` or `--fork`, an explicit `--access` applies natively to that invocation only and is not saved; without it, the wrapper sends no permission override and loads no default, so the provider keeps whatever its own session holds. A resumed Pi session uses the tools its transcript declares unless `--access` is given, which selects that turn's tools from the configured registry. Antigravity has no headless fork, and Codex exec forks are not supported.

| Route | Access | Role tool filter |
| --- | --- | --- |
| Codex exec, Codex app server | full, workspace, read-only (native sandbox) | not supported |
| Claude | full, read-only (plan mode) | exact built-in names; an `allow` list drops MCP servers, so it cannot name MCP tools |
| Pi | full, read-only (keeps `read`, `grep`, `find` and `ls`) | exact names over the configured `defaultTools`, or Pi's default tools |
| Antigravity | full | not supported |

Filters only narrow what the route already offers; they never turn tools on. Claude sessions load the user's configured tools and settings unless an embedder turns `user_configuration` off.

Answers go to stdout. Session details and the continuation command go to stderr. Use the same state directory when continuing or closing a session.

```sh
target/release/agent --resume SESSION_ID 'What should I read next?'
target/release/agent --close SESSION_ID
```

Run `agent --help` for working-directory selection, session forking, live steering, and structured output. For Rust integrations, see the [library](crates/agent-harness) and the [embedding example](consumers/downstream). The public API provides turn events, cancellation, and session ownership.

## Development

Zig is the default development CLI. Start from the [branch policy](AGENTS.md#pull-requests-and-releases). Run `just install-hooks` once, then `just worktree-new`, `just pr-open` and `just pr-merge` for ordinary changes. The PR workflow checks the exact head on disposable GitHub hosts. Request checks for an existing PR with `just pr-check NUMBER`.

```sh
# In the clean root main checkout
just install-dev
agent --version
just check
just dist-smoke
```

`just install-dev` fast-forwards to origin/main and atomically installs the pinned Zig Debug build in `~/.local/bin/agent` with its Git revision. `just zig-install` installs a clean topic checkout. Neither changes provider trust, session data or the Rust supervisor. Use `just sync-main` for changes outside Zig and the shared catalog.

`just check` checks formatting and runs Debug and ReleaseSafe tests. `just dist-smoke` builds a native ReleaseSafe archive and exercises its extracted CLI in a disposable home. See [Zig distribution and live qualification](zig/release/README.md) and the [changelog](zig/CHANGELOG.md) for migration and release details.

Rust retains `just rust-check`, `just rust-dist-smoke`, `just rust-smoke live`, `just rust-resources`, and `just qualify SHA rust` on its trusted Mac. `just rust-install-dev` explicitly switches PATH back to the Rust CLI and matching supervisor. [Go](go/README.md) has its own build and release.

## Security

Agent Harness runs code in local workspaces and uses provider credentials, so cybersecurity is part of development and release qualification. Scheduled checks on `main` audit Rust dependencies, scan Git history for secrets, and analyze Rust code and GitHub Actions workflows. CodeQL alerts are triaged separately from the analysis run. The badges link to the public results. See the [security policy](SECURITY.md) for scan coverage and how to report a vulnerability privately.
