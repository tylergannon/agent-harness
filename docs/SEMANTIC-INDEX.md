# Semantic index configuration

## Rust application

For a feature inventory or a design comparison, start with the [Rust feature list](rust-index/topics.md). Follow the evidence links and open the cited lines in the checkout. The [index entrypoint](rust-index/README.md) records the indexed revision and how to check for changes.

| Setting | Value on Bob |
| --- | --- |
| Token cache | The local `dev` checkout at `/home/tyler/src/agent-harness` |
| Remote source | [tylergannon/agent-harness](https://github.com/tylergannon/agent-harness) (Git) |
| Initial sync | `git clone --branch dev https://github.com/tylergannon/agent-harness.git /home/tyler/src/agent-harness` |
| Scope | Rust application, library, workflow example, consumers, fixtures, release tooling and the embedded Pi integration |
| Semantic index | Available at `/home/tyler/src/agent-harness/docs/rust-index/README.md` |

On another machine use the repository root as the source and `docs/rust-index/` beneath it as the index. The Rust references in the separate Mission Control cache include other projects. Use this checkout for claims about this application's features.

## Archived Zig prototype

Use the [Zig index](../inspiration/index/README.md) to look up prior work from `4450374`. Choose a task in the [topic map](../inspiration/index/topics.md), open the relevant notes and read the cited lines under `inspiration/zig/`. Design notes describe proposals as well as implemented features.

| Setting | Value on Bob |
| --- | --- |
| Token cache | `/home/tyler/src/agent-harness/inspiration/zig/` including source, tests, example, build and design notes |
| Remote source | [tylergannon/agent-harness](https://github.com/tylergannon/agent-harness) (Git) |
| Initial sync | Use the same `dev` clone as the Rust application above |
| Semantic index | Available at `/home/tyler/src/agent-harness/inspiration/index/` |
| Entrypoint | `/home/tyler/src/agent-harness/inspiration/index/README.md` |

## Mission Control token cache

- **Remote source**: local materialization managed through Mission Control.
- **Remote type**: `local`.
- **Local path**: `/Users/tyler/Projects/agent-harness-token-cache`.
- **Token cache scope**: pinned Agent Harness Go, upstream Pi, and Python HarnessRouter, plus Rust references for getlatentic/agent-harness, Pi Rust, async-openai, and clap. Go is the compatibility authority.
- **Sync command**: use Mission Control’s Sources interface to restore a missing indexed revision.

## Mission Control semantic index

- **Status**: Available
- **Local path**: `/Users/tyler/Projects/agent-harness-token-cache/semantic-index`
- **Entrypoint**: `/Users/tyler/Projects/agent-harness-token-cache/semantic-index/README.md`
- **Access**: follow task and source routes, then read the cited lines under the cache root. If a workstation uses another path, use `.agents/token-cache.local.json` in the worktree or main checkout.
- **Implementation comparisons**: use `routes/compare/topics.md` for Go/Rust/Pi contracts and reuse decisions. Use the individual source leaves to locate the implementation and its tests.
