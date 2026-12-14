# Repository instructions

## One product, three implementations

This repository will absorb [agent-harness-go](https://github.com/tylergannon/agent-harness-go) and add Zig alongside Rust. Keep product decisions, provider behavior, protocols, research, and reusable fixtures in one place. Keep language-specific architecture, dependencies, tests, and build instructions with their implementation. Any language may lead on a feature.

## Feature decisions

- **Never automatically implement a feature in all three languages.** A request for one implementation authorizes work in that language only. A feature landing elsewhere is a reason to consider it, never an instruction to port it.
- Keep the [README feature grid](README.md#implementations-and-features) current when capabilities or versions change. Distinguish released versions from development versions and unstarted ports. Record provider limits and deliberate omissions accurately. The grid describes availability and carries no promise of parity.
- During scheduled feature reviews, have Dot surface new capabilities and ask the owner separately for each other language whether to commission a design, defer, or explicitly omit the feature. Record the decision and its rationale with the feature. Leave unanswered decisions open. A design request alone does not authorize implementation.
- **Design every feature explicitly for its target language. Never cargo-cult another implementation.** Before coding, consider how that language's idioms, libraries, and existing architecture should shape the design. Explain the choices that matter for ownership and lifetimes, error handling, concurrency, cancellation, or public APIs. Use other implementations to understand behavior and edge cases. Do not mechanically translate their types, control flow, abstractions, or tests.

Do Zig development on Bob with the [pinned compiler](zig/.zigversion). Before designing each new Zig feature, [look for a worked example](zig/README.md#before-each-feature) in Agent Harness’s Mission Control token cache. Read the cited code and explain briefly what fits or what you couldn’t find. Keep the [three ownership and concurrency promises](zig/README.md#three-promises) intact when optimizing storage or removing copies.

## Independent versions and releases

- Go, Rust, and Zig each own their version, changelog, checks, qualification, artifacts, installation, and release schedule. Versions may diverge. Use language-prefixed tags for monorepo releases, for example `go/v0.6.0`, `rust/v0.1.0`, and `zig/v0.1.0`. Leave existing release tags intact.
- Scope CI to affected implementations. For shared changes, check each affected consumer. Keep release paths separate so each language can qualify and publish independently.
- **Never hold a release because another implementation lacks a feature.** An undecided, deferred, omitted, or unfinished port elsewhere cannot block shipping. Qualify the releasing implementation against its own requirements.

## Agent access

Agents should only be read-only when the orchestration program makes them read-only. Honor the caller’s resolved `Selection` unchanged. New sessions use explicit access, then role access, then configured access, then `full`. Never infer access restrictions from the task, including planning, review, or structured output.

## Task worktrees

- **Zig.** Keep `just zig-watch` running in the background while editing. Check its output after changes and run `just zig-check` before delivery.
- **Start the build immediately.** When starting a task that will compile or test Rust, launch `cargo build --workspace --locked` in the background from the task worktree as your first command there. Read the code and plan the change while Cargo compiles dependencies. Keep the build output and exit status available, then run the checks required for your finished changes. Use Cargo’s default worktree-local `target/`.
- **Remove the task worktree before reporting the task complete.** Once its PR merges, or the task ends without a PR, stop any builds, watchers, and other processes you started there. Preserve work that still needs to be kept. From the root checkout, run `git worktree remove <task-worktree-path>`. This removes the checkout and its local `target/`, reclaiming the build space.
- Verify that the directory is gone and that `git worktree list` no longer lists it. If Git refuses removal, inspect the remaining changes and preserve them before retrying. Keep the root checkout on `dev`.

## Pull requests and promotions

Use the shared PR process below. The current `agent` install and exact-commit qualification commands apply to Rust. Go and Zig must have their own release paths as they join the repository.

1. Start normal work from `dev`. Open and merge feature, fix, planning, and documentation PRs into `dev`. Set the PR base explicitly, for example with `gh pr create --base dev`. Ordinary work is “done” or “landed” when its PR has merged into `dev` and the change is present there.
2. **Rebuild and install `agent` only when a PR changes the Rust software.** After merging into `dev`, update the root checkout before reporting completion. For changes to Rust code, dependencies, build inputs or shared files that affect the Rust software, run [`just install-dev`](Justfile). It fast-forwards `dev`, installs `agent` into `~/.local/bin` and verifies it. Otherwise, run `git fetch origin dev` and `git merge --ff-only origin/dev` to update `dev` without rebuilding.
3. Reserve `main` for qualified promotions. Qualify the exact `dev` commit with [`just qualify <sha>`](README.md#development), open a promotion PR from `dev` to `main`, and **squash-merge** the qualified head. If the PR head changes, qualify the new head before merging.
4. **After every squash promotion, reset local and remote `dev` to the new `main` commit.** From a clean `dev` worktree, run [`just sync-dev`](Justfile). Verify that `HEAD`, `origin/dev`, and `origin/main` resolve to the same SHA before resuming normal merges. If later work reached `dev` during promotion, preserve those commits on a topic branch and bring them back through a normal PR to `dev`.
