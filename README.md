# Agent Harness

[![CI on main](https://github.com/tylergannon/agent-harness/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/ci.yml)
[![Security checks on main](https://github.com/tylergannon/agent-harness/actions/workflows/security.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/security.yml)
[![CodeQL on main](https://github.com/tylergannon/agent-harness/actions/workflows/codeql.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/codeql.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/tylergannon/agent-harness/badge)](https://scorecard.dev/viewer/?uri=github.com/tylergannon/agent-harness)

Agent Harness is a headless Rust library and command-line tool for running coding agents from a terminal, script, or application. Start an agent in a project directory, collect its answer, and continue the same session in a later invocation. Use plan mode for read-only work and JSON Schema when a script needs a structured answer.

`agent` supports Codex CLI, Codex app-server, Claude Code, Google Antigravity, and embedded Pi. The native routes use their installed, authenticated CLIs. Pi runs inside the harness and uses a configured router profile or an endpoint supplied with `--router` and `--api-key-env`.

## Get started

Build from source on macOS or Linux. Rustup selects the toolchain pinned in [rust-toolchain.toml](rust-toolchain.toml).

```sh
cargo build --release --locked -p agent-cli
target/release/agent --create-config
target/release/agent --explain --provider codex
target/release/agent --provider codex --mode plan 'Find the entry point for this project.'
```

`--create-config` writes editable defaults to `~/.agent/config.json`. Use `--explain` to inspect the provider, model, and execution settings before starting a session.

Answers go to stdout. Session details and the continuation command go to stderr. Use the same state directory when continuing or closing a session.

```sh
target/release/agent --resume SESSION_ID 'What should I read next?'
target/release/agent --close SESSION_ID
```

Run `agent --help` for working-directory selection, session forking, live steering, and structured output. For Rust integrations, see the [library](crates/agent-harness) and the [embedding example](consumers/downstream). The public API provides turn events, cancellation, and session ownership.

## Development

Use `dev` for day-to-day work and local installs. Squash-merge a reviewed promotion from `dev` into `main` when it is ready for qualification.

```sh
git switch dev
cargo install --locked --path crates/agent-cli --root "$HOME/.local/agent-dev"
AGENT_STATE_DIR="$HOME/.agent-dev" "$HOME/.local/agent-dev/bin/agent" --help
```

Set `AGENT_STATE_DIR` to that same directory for subsequent development runs.

Before promotion, run the repository checks.

```sh
cargo fmt --all --check
cargo clippy --workspace --all-targets --all-features --locked -- -D warnings
cargo test --workspace --locked
```

After `main` moves, run [`tools/sync-dev.sh`](tools/sync-dev.sh) from a clean `dev` worktree. It advances local and remote `dev` when the change is a fast-forward or both tips have identical trees.

If development continued during a squash promotion, record the current remote `dev` SHA, then rebase just the pending commits with `git rebase --onto origin/main PROMOTED_DEV_SHA dev`, using the reviewed PR head as `PROMOTED_DEV_SHA`. Push the result with `git push --force-with-lease=refs/heads/dev:PRE_REBASE_DEV_SHA origin dev` using the recorded remote SHA. For a separate PR to `main`, merge its changes into active development work.

An owner can dispatch CI and security checks on the new `main` revision. A release requires passing checks and triaged security findings for its exact commit, plus verification of the binaries that will be published.

```sh
gh api repos/tylergannon/agent-harness/dispatches -f event_type=ci
gh api repos/tylergannon/agent-harness/dispatches -f event_type=security
```

## Security

Agent Harness runs code in local workspaces and uses provider credentials, so cybersecurity is part of development and release qualification. Scheduled checks on `main` audit Rust dependencies, scan Git history for secrets, and analyze Rust code and GitHub Actions workflows. CodeQL alerts are triaged separately from the analysis run. The badges link to the public results. See the [security policy](SECURITY.md) for scan coverage and how to report a vulnerability privately.
