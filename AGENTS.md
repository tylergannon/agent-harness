# Repository instructions

## One product, three implementations


Zig, Go, and Rust. **Zig 0.17.1 is the leading ("tip") implementation** across this repository and sister projects (such as `z-kit`), and will become the distributed `agent` CLI once it reaches best-in-class capability, qualification, and memory characteristics. Go and Rust remain supported. Keep product decisions, provider behavior, protocols, research, and reusable fixtures in one place. Keep language-specific architecture, dependencies, tests, and build instructions with their implementation. Any language may lead on a feature and there is no immediate requirement to implement it on the other languages.

## Keep designs simple

Prefer simple, local decisions throughout the project. **If you find yourself proposing graph algorithms, fixed-point calculations, dependency resolution machinery or combinatorial analysis, stop and reconsider the problem itself.** Look for a way to make the difficult question unnecessary. When a conservative answer or a simple fallback preserves the caller's guarantees, use it.

## Feature decisions

- **Never automatically implement a feature in all three languages.** A request for one implementation authorizes work in that language only. A feature landing elsewhere is a reason to consider it, never an instruction to port it.
- Keep the [README feature grid](README.md#implementations-and-features) current when capabilities or versions change. Record provider limits and deliberate omissions accurately. The grid describes availability and carries no promise of parity.
- **Design every feature explicitly for its target language. Never cargo-cult another implementation.** Before coding, consider how that language's idioms, libraries, and existing architecture should shape the design. Explain the choices that matter for ownership and lifetimes, error handling, concurrency, cancellation, or public APIs. Use other implementations to understand behavior and edge cases. Do not mechanically translate their types, control flow, abstractions, or tests.
- **Nuanced product parity, zero quirk-for-quirk parity.** For Zig, match the union of Go and Rust product capabilities, `~/.agent/config.json`, provider wire protocols, and clean JSON contracts (discriminator first, remaining fields in declaration order — provided by [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig)). Do **not** mimic Go/Rust quirks (`pflag` parsing, Go `%q` formatting, legacy `--mode` flags, or internal Rust/Go transcript or diff quirks). Typed Zig structs are validated directly by `Codec(T)` from [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) (re-exported via `agent.codec` in [zig/src/root.zig](zig/src/root.zig)), not a third-party JSON Schema validator.

Do Zig development on Bob with the [pinned compiler](zig/.zigversion). Follow the verified Zig dependency stack and `z-kit` alignment in [zig/docs/architecture-and-libraries.md](zig/docs/architecture-and-libraries.md). Before designing each new Zig feature, [look for a worked example](zig/README.md#before-each-feature) in Agent Harness’s Mission Control token cache. Read the cited code and explain briefly what fits or what you couldn’t find. Keep the [three ownership and concurrency promises](zig/README.md#three-promises) intact when optimizing storage or removing copies.

## Independent versions and releases

- Go, Rust, and Zig each own their version, changelog, checks, qualification, artifacts, installation, and release schedule. Versions may diverge. Use language-prefixed tags for monorepo releases, for example `go/v0.6.0`, `rust/v0.1.0`, and `zig/v0.1.0`. Leave existing release tags intact.
- Scope CI to affected implementations. For shared changes, check each affected consumer. Keep release paths separate so each language can qualify and publish independently.
- **Never hold a release because another implementation lacks a feature.** An undecided, deferred, omitted, or unfinished port elsewhere cannot block shipping. Qualify the releasing implementation against its own requirements.

## Agent access

Assume read-write access on agent tasks unless specified read-only.  For example "planning tasks" that need to write a plan file MUST NOT be run using the harness's read-only 
"plan" mode.

## Task worktrees

- **Zig.** Keep `just zig-watch` running in the background while editing. Check its output after changes and run `just zig-check` before delivery.
- **Start the build immediately.** When starting a task that will compile or test Rust, launch `cargo build --workspace --locked` in the background from the task worktree as your first command there. Read the code and plan the change while Cargo compiles dependencies. Keep the build output and exit status available, then run the checks required for your finished changes. Use Cargo’s default worktree-local `target/`.
- **Remove the task worktree before reporting the task complete.** Once its PR merges, or the human notifies you the session is done, stop any builds, watchers, and other processes you started there.

## Pull requests and promotions

Use the shared PR process below. The current `agent` install and exact-commit qualification commands apply to Rust today; Zig will take over as the distributed `agent` CLI once it has its own qualified release path, and Go keeps its independent release path.

1. Start normal work from `dev`. Open and merge feature, fix, planning, and documentation PRs into `dev`. Set the PR base explicitly, for example with `gh pr create --base dev`. Ordinary work is “done” or “landed” when its PR has merged into `dev` and the change is present there.
2. **Rebuild and install `agent` only when a PR changes the Rust software.** After merging into `dev`, update the root checkout before reporting completion. For changes to Rust code, dependencies, build inputs or shared files that affect the Rust software, run [`just install-dev`](Justfile). It fast-forwards `dev`, installs `agent` into `~/.local/bin` and verifies it. Otherwise, run `git fetch origin dev` and `git merge --ff-only origin/dev` to update `dev` without rebuilding.
3. Reserve `main` for qualified promotions. Qualify the exact `dev` commit with [`just qualify <sha>`](README.md#development), open a promotion PR from `dev` to `main`, and **squash-merge** the qualified head. If the PR head changes, qualify the new head before merging.
4. **After every squash promotion, reset local and remote `dev` to the new `main` commit.** From a clean `dev` worktree, run [`just sync-dev`](Justfile). Verify that `HEAD`, `origin/dev`, and `origin/main` resolve to the same SHA before resuming normal merges. If later work reached `dev` during promotion, preserve those commits on a topic branch and bring them back through a normal PR to `dev`.
