# Agent Harness

[![CI on main](https://github.com/tylergannon/agent-harness/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/ci.yml)
[![Security checks on main](https://github.com/tylergannon/agent-harness/actions/workflows/security.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/security.yml)
[![CodeQL on main](https://github.com/tylergannon/agent-harness/actions/workflows/codeql.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/codeql.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/tylergannon/agent-harness/badge)](https://scorecard.dev/viewer/?uri=github.com/tylergannon/agent-harness)

Agent Harness is a headless Rust library and command-line tool for running coding agents from a terminal, script, or application. Start an agent in a project directory, collect its answer, and continue the same session in a later invocation. Use `--access` and named config roles to set filesystem authority and optional tool filters, and `--output-schema` when a script needs a structured answer.

`agent` supports Codex CLI, Codex app-server, Claude Code, Google Antigravity, and embedded Pi. The native routes use their installed, authenticated CLIs. Pi runs inside the harness and uses a configured router profile or an endpoint supplied with `--router` and `--api-key-env`.

## Get started

Build from source on macOS or Linux. Rustup selects the toolchain pinned in [rust-toolchain.toml](rust-toolchain.toml).

```sh
cargo build --release --locked -p agent-cli
target/release/agent --create-config
target/release/agent --explain --provider codex
target/release/agent --provider codex --access read-only 'Find the entry point for this project.'
```

`--create-config` writes editable defaults to `~/.agent/config.json`. Use `--explain` to inspect the qualified provider, model, access level, tool filter, and known route limits before starting a session.

Answers go to stdout. Session details and the continuation command go to stderr. Use the same state directory when continuing or closing a session.

```sh
target/release/agent --resume SESSION_ID 'What should I read next?'
target/release/agent --close SESSION_ID
```

## Permissions and roles

A plain `agent 'PROMPT'` defaults to unattended coding with `--access full` (writes may extend beyond `--workdir` with the current account's authority) and inherits the selected harness's configured tools, MCP servers, and integrations.

Set top-level `access` or named `roles` profiles in `~/.agent/config.json` once. A role may omit `model` to travel across providers while inheriting normal model selection, and may optionally narrow model-facing tools with `tools: {"allow": [...]}` or `tools: {"deny": [...]}` (mutually exclusive, using exact native tool spelling):

```json
{
  "default": "sol",
  "access": "workspace",
  "roles": {
    "reviewer": { "access": "read-only" },
    "reader": { "model": "sonnet", "access": "full", "tools": { "allow": ["Read", "Glob", "Grep"] } },
    "no-bash": { "model": "sonnet", "access": "full", "tools": { "deny": ["Bash"] } }
  }
}
```

Precedence for filesystem access is `--access` > `roles[ROLE].access` > top-level `access` > built-in `full`. Retained sessions keep their last confirmed access, role tool filter, and `--harness-args` across `--resume` unless you override `--access`; `--fork` overrides apply only to the child session.

### Route support and limits

| Route (`--provider`) | `--access full` & `read-only` | `--access workspace` | Profile `tools` filter | Fork / `--harness-args` |
|---|---|---|---|---|
| `codex` (`codex-exec`) | Supported; native read-only sandbox constrains local file/command tools while configured MCP/external tools keep their own authority | Supported (macOS); writes stay in `--workdir` and `/tmp`/`$TMPDIR`; Git staging/commit denied at `.git/index.lock` and worktree `index.lock`; network disabled by default | Unsupported for effective filters (empty `deny: []` inherits) | No fork / fresh full-access `--harness-args` |
| `codex-app-server` | Supported; native read-only sandbox, interactive escalations declined, and configured MCP/external tools keep their own authority | Supported (macOS); same write roots, scratch, Git lock, and network limits; interactive escalations declined | Unsupported for effective filters (empty `deny: []` inherits) | Fork supported / no `--harness-args` |
| `claude` | Supported; read-only disables mutating built-ins and hooks and injects fresh isolated Git snapshots, while configured MCP/third-party tools keep their own authority under `bypassPermissions` unless filtered with `tools` | Unsupported until both commands and file tools are confined | `deny` covers exact built-ins & `mcp__*`; `allow` covers exact built-ins & empty `[]` while excluding all MCP tools (rejects exact `mcp__*` in `allow`) | Fork supported / fresh full-access `--harness-args` |
| `agy` | Supported; preserves native inventory and `--json-schema` completion; read-only denies built-in writes/edits/commands and injects fresh isolated Git snapshots while `read_file`, `read_url`, and `mcp(*)` stay allowed (configured MCP tools keep their own authority) | Unsupported until both commands and file tools are confined | Unsupported for effective filters (empty `deny: []` inherits) | No fork / fresh full-access `--harness-args` |
| `pi` | Supported; honors `.pi/settings.json` `defaultTools`; read-only exposes read-only file tools plus isolated `git_status`, `git_diff`, `git_log` (no built-in web search or external MCP runner) | Unsupported (embedded shell runs with host authority) | Full exact-name `allow` & `deny` over registry (empty `allow: []` offers zero tools) | Fork supported / no `--harness-args` |

Read-only permissions govern each harness's built-in file and command tools; third-party integrations such as configured MCP servers act under their own authority unless excluded by a role `tools` filter or disabled in native harness settings. Common `--effort` accepts `low`, `medium`, or `high` where supported (`codex`, `codex-app-server`, `claude`, non-suffixed `agy` models, and reasoning-capable Diffusion `pi` models) and fails closed on models or custom Pi routers that cannot honor it.

### When to use a native harness directly

`agent` is intentionally a thin gateway for unattended runs, portable roles, structured output, and retained session control. `--harness-args` is an escape hatch for light full-access flags on `codex`, `claude`, and `agy` without replacing session identity, routing, workdir, output framing, or an active role filter. For extensive provider-specific configuration, interactive approval loops, or custom MCP/UI workflows, invoke the native `codex`, `claude`, or `agy` CLI directly.

Run `agent --help` for working-directory selection, session forking, live steering, and structured output. For Rust integrations, see the [library](crates/agent-harness) and the [embedding example](consumers/downstream). The public API provides turn events, cancellation, and session ownership.

## Development

Target `dev` for normal PRs and local installs. Once the exact `dev` head is qualified, squash-merge its reviewed promotion PR into `main`. See the [branch policy](AGENTS.md#pull-requests-and-promotions).

```sh
git switch dev
cargo install --locked --path crates/agent-cli --root "$HOME/.local/agent-dev"
AGENT_STATE_DIR="$HOME/.agent-dev" "$HOME/.local/agent-dev/bin/agent" --help
```

Set `AGENT_STATE_DIR` to that same directory for subsequent development runs.

Use `just check` for formatting, strict Clippy, and locked workspace tests. To qualify a release candidate, use a clean checkout of the exact remote `dev` head on the trusted macOS provider host.

```sh
just qualify "$(git rev-parse HEAD)"
```

The host needs the pinned Rust toolchain, Just, Python 3, jq, the macOS allocator tools, an owner-authenticated GitHub CLI, and working logins for all five routes including the configured Pi router. The recipe dispatches the protected workflow on `main` and checks its results against the candidate SHA. Provider credentials stay on the local host. The dispatch workflow must already be installed on the default branch for GitHub to accept the event.

| Promotion check | Required result |
| --- | --- |
| Hosted CI and binaries | Linux x86_64, Linux arm64 and macOS arm64 pass `just check`. A changed vendored Pi workspace passes its own tests. On each target, the optimized executable creates a fresh config, selects the expected transport, starts a fixture session, resumes it and closes it. The job summary records the binary SHA-256. |
| Security | RustSec passes for both lockfiles, Gitleaks passes for the candidate history, and zizmor passes for the workflows. Both CodeQL analyses complete for the exact SHA. New open alerts and all open high or critical security alerts on `dev` require disposition before promotion. OpenSSF Scorecard remains a scheduled review of repository practices. |
| Live behavior | The local release executable reads a random value, recalls it after the file is removed, preserves native session identity, and closes on Codex CLI, Codex app-server, Claude, Antigravity and Pi. An unavailable provider leaves the candidate pending. |
| Resource use | Twelve synthetic Pi start/resume/close cycles share one process. A change in post-close descriptor or thread count, a rise of more than 1 MiB in each successive three-cycle RSS median after warmup, or an allocator leak fails the run. The report records three startup RSS samples and post-close RSS. Review a reproducible jump against the last qualified main measurement from the same host before merging. The [earlier measurements](docs/sprints/SPRINT-0009.md#memory-and-lifetime) provide context for the first run. |

The recipe prints the path to a short report in the repository’s shared Git directory. Include it in the promotion PR. Verify that its SHA is still the PR head before squash-merging. If the head changes, qualify again. After merging, verify that the squash commit has the candidate’s tree and run `just sync-dev` from a clean `dev` checkout. It resets local and remote `dev` with a lease and verifies that both match `main`. If pending work arrived, preserve it on a topic branch and restore it through a PR after the reset.

An owner can dispatch CI and security checks on the new `main` revision. A release requires passing checks and triaged security findings for its exact commit, plus verification of the binaries that will be published.

```sh
gh api repos/tylergannon/agent-harness/dispatches -f event_type=ci
gh api repos/tylergannon/agent-harness/dispatches -f event_type=security
```

## Security

Agent Harness runs code in local workspaces and uses provider credentials, so cybersecurity is part of development and release qualification. Scheduled checks on `main` audit Rust dependencies, scan Git history for secrets, and analyze Rust code and GitHub Actions workflows. CodeQL alerts are triaged separately from the analysis run. The badges link to the public results. See the [security policy](SECURITY.md) for scan coverage and how to report a vulnerability privately.
