# Semantic index configuration

## Token Cache

- **Remote source**: local materialization managed through Mission Control.
- **Remote type**: `local`.
- **Local path**: `/Users/tyler/Projects/agent-harness-token-cache`.
- **Token cache scope**: pinned Agent Harness Go, upstream Pi, and Python HarnessRouter, plus Rust references for getlatentic/agent-harness, Pi Rust, async-openai, and clap. Go is the compatibility authority.
- **Sync command**: use Mission Control’s Sources interface to restore a missing indexed revision.

## Semantic Index

- **Status**: Available
- **Local path**: `/Users/tyler/Projects/agent-harness-token-cache/semantic-index`
- **Entrypoint**: `/Users/tyler/Projects/agent-harness-token-cache/semantic-index/README.md`
- **Access**: follow task and source routes, then read the cited lines under the cache root. If a workstation uses another path, use `.agents/token-cache.local.json` in the worktree or main checkout.
- **Implementation comparisons**: use `routes/compare/topics.md` for Go/Rust/Pi contracts and reuse decisions. Use the individual source leaves to locate the implementation and its tests.
