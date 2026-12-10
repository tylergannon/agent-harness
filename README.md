# Agent Harness

[![Security checks on main](https://github.com/tylergannon/agent-harness/actions/workflows/security.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/security.yml)
[![CodeQL analysis on main](https://github.com/tylergannon/agent-harness/actions/workflows/codeql.yml/badge.svg?branch=main)](https://github.com/tylergannon/agent-harness/actions/workflows/codeql.yml)
[![OpenSSF Scorecard](https://api.scorecard.dev/projects/github.com/tylergannon/agent-harness/badge)](https://scorecard.dev/viewer/?uri=github.com/tylergannon/agent-harness)

Agent Harness is a headless Rust library and the `agent` command. It starts, resumes, and closes sessions with Antigravity, Claude Code, Codex CLI, Codex app-server, and the embedded Pi runtime. The public Rust API exposes turn events, steering on supported routes, cancellation, and session ownership.

## Quick start

Build the CLI from this workspace and use it with your existing `~/.agent/config.json`. If you are starting without a config file, `--create-config` writes an editable starter.

```sh
cargo build --release --locked -p agent-cli
target/release/agent --explain --provider codex --model gpt-6.2-sol
target/release/agent --provider codex --model gpt-6.2-sol --mode plan 'Summarize the project'
```

After a turn, stderr prints a continuation command containing the session ID. Use the same state directory to resume or close that session.

```sh
target/release/agent --resume SESSION_ID 'What should I read first?'
target/release/agent --close SESSION_ID
```

The native routes use their installed, authenticated CLIs. Select `codex` for direct execution or `codex-app-server` for the shared daemon. Pi runs inside the harness and uses a configured router profile or a `--router` endpoint with a named `--api-key-env` variable. Run `target/release/agent --help` for execution modes, structured output, native arguments, fork, and steering.

In a Pi workspace, `.pi/SYSTEM.md` supplies the base prompt and `.pi/APPEND_SYSTEM.md` adds instructions. When the read tool is available, Pi lists local `.pi/skills/<name>/SKILL.md` files by their YAML frontmatter description. Skill bodies load on demand through the read tool. A resumed session uses the initial system message it recorded.

The workspace includes the `agent-harness` library in `crates/agent-harness`. The `agent-cli` package uses its public API, and `consumers/downstream` demonstrates embedding. The runtime is Unix-only. See the [release qualification](docs/sprints/SPRINT-0009.md) for platform coverage.

## Development

`rust-toolchain.toml` pins Rust 1.99.0 with rustfmt and Clippy. Run the same checks as CI.

```sh
cargo fmt --all --check
cargo clippy --workspace --all-targets --all-features --locked -- -D warnings
cargo test --workspace --locked
```

Install the formatting and lint hooks with `prek install --scope worktree` or `prek install --scope repo`. [prek](https://github.com/j178/prek)

The CLI conformance table, `crates/agent-cli/tests/conformance/cases.json`, records the Go command's output for each row and needs no Go toolchain. To also check a Go `agent` binary built from the pinned commit, set `AGENT_GO_ORACLE`; adding `AGENT_CONFORMANCE_RECORD=1` rewrites the table from that binary. Go runs only rows that end before a session would start, in an isolated home with an empty `PATH`.

```sh
AGENT_GO_ORACLE=/path/to/agent cargo test -p agent-cli --locked
```

The model catalog is exported from the Go `modelcatalog` package with `tools/catalog-export/export.sh GO_SOURCE_DIR COMMIT > crates/agent-harness/catalog/go-catalog.json`.

## Security

The badges link to public run histories and the OpenSSF repository practices report. See [scan coverage and vulnerability reporting](SECURITY.md).
