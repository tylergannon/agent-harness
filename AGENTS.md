# Repository instructions

## One product, three implementations


The previous Zig implementation is archived for reference under [inspiration/zig](inspiration/zig/). Use the [index](inspiration/index/README.md) to find examples. The next Zig 0.17.1 implementation will become the distributed `agent` CLI once it reaches best-in-class capability, qualification, and memory characteristics. Go and Rust remain supported. Keep product decisions, provider behavior, protocols, research, and reusable fixtures in one place. Keep language-specific architecture, dependencies, tests, and build instructions with their implementation. Any language may lead on a feature and there is no immediate requirement to implement it on the other languages.

## Keep designs simple

Prefer simple, local decisions throughout the project. **If you find yourself proposing graph algorithms, fixed-point calculations, dependency resolution machinery or combinatorial analysis, stop and reconsider the problem itself.** Look for a way to make the difficult question unnecessary. When a conservative answer or a simple fallback preserves the caller's guarantees, use it.

## Feature decisions

- **Never automatically implement a feature in all three languages.** A request for one implementation authorizes work in that language only. A feature landing elsewhere is a reason to consider it, never an instruction to port it.
- Keep the [README feature grid](README.md#implementations-and-features) current when capabilities or versions change. Record provider limits and deliberate omissions accurately. The grid describes availability and carries no promise of parity.
- **Design every feature explicitly for its target language. Never cargo-cult another implementation.** Before coding, consider how that language's idioms, libraries, and existing architecture should shape the design. Explain the choices that matter for ownership and lifetimes, error handling, concurrency, cancellation, or public APIs. Use other implementations to understand behavior and edge cases. Do not mechanically translate their types, control flow, abstractions, or tests.
- **Nuanced product parity, zero quirk-for-quirk parity.** For Zig, match the union of Go and Rust product capabilities, `~/.agent/config.json`, provider wire protocols, and clean JSON contracts (discriminator first, remaining fields in declaration order — provided by [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig)). Do **not** mimic Go/Rust quirks (`pflag` parsing, Go `%q` formatting, legacy `--mode` flags, or internal Rust/Go transcript or diff quirks). Typed Zig structs are validated directly by `Codec(T)` from [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) (re-exported via `agent.codec` in [inspiration/zig/src/root.zig](inspiration/zig/src/root.zig)), not a third-party JSON Schema validator.
- **Prefer closed tagged unions and simple comptime over VTable frameworks in Zig.** Avoid hand-rolled `*anyopaque` + vtable frameworks, enforced by code review judgment (never mechanical `rg` gates). Use closed tagged unions + `switch` or simple comptime generics wherever they keep the API cleanest.
- **Use `std.Io` by default in Zig, with clean comptime abstractions for genuine OS calls.** Use Zig `0.17.1` `std.Io` / `std.process` natively first. When a real kernel guarantee genuinely requires direct OS calls, put it behind a clean comptime platform abstraction that shares common POSIX logic instead of duplicating per-OS implementations, and never leak raw OS descriptors into public APIs.
  - Never add a default blanket wall-clock timeout on agent turns; use an inactivity/idle timeout (`--idle-timeout`, default `10m`) instead.
- **Use engineering judgment in reviews — no fake gates or defensive theater.** Assume polite consumers (do not build stalled-consumer backpressure machinery). Handle programmer misuse with compile-time constraints or always-on `@panic`/assertions — never recoverable error variants. Never bake test-only `FaultHooks` into public production structs. Never convert findings, working design notes, or "no bloat" into arbitrary LOC caps or deterministic regex gates. Code reviewers must treat unnecessary defensive machinery, invented requirements, and fake-rule contortions as P0/P1 defects.

Do Zig development on Bob with the [pinned compiler](inspiration/zig/.zigversion). Check pinned Zig `0.17.1` stdlib source (`/usr/lib/zig/std/`) directly first when designing features, and use the [worked-example method](inspiration/zig/README.md#before-each-feature) in Agent Harness’s Mission Control token cache for external references. Treat [inspiration/zig/docs/architecture-and-libraries.md](inspiration/zig/docs/architecture-and-libraries.md) and [inspiration/zig/docs/workflow-and-rex.md](inspiration/zig/docs/workflow-and-rex.md) as historical design notes rather than immutable law, and keep the [three ownership and concurrency promises](inspiration/zig/README.md#three-promises) grounded in real lifetimes rather than defensive copying or per-event arena overhead.

## Independent versions and releases

- Go, Rust, and Zig each own their version, changelog, checks, qualification, artifacts, installation, and release schedule. Versions may diverge. Use language-prefixed tags for monorepo releases, for example `go/v0.6.0`, `rust/v0.1.0`, and `zig/v0.1.0`. Leave existing release tags intact.
- Scope CI to affected implementations. For shared changes, check each affected consumer. Keep release paths separate so each language can qualify and publish independently.
- **Never hold a release because another implementation lacks a feature.** An undecided, deferred, omitted, or unfinished port elsewhere cannot block shipping. Qualify the releasing implementation against its own requirements.

## Agent access

Assume read-write access on agent tasks unless specified read-only.  For example "planning tasks" that need to write a plan file MUST NOT be run using the harness's read-only 
"plan" mode.

## Task worktrees

- **Check in-flight work first.** Before starting any task (code, sprint plan, chapter, or docs), run `git fetch origin dev` and `gh pr list --state open --base dev` so parallel work does not collide.
- **Branch from `origin/dev` in a fresh worktree.** Create every task branch with [`just worktree-new <branch> [path]`](Justfile) (which branches from `origin/dev` with `--no-track`). Never work directly in the root `dev` checkout, and keep one scoped PR per branch.
- **Zig.** Keep `just zig-watch` running in the background while editing. Check its output after changes and run `just zig-check` before delivery.
- **Start the build immediately.** When starting a task that will compile or test Rust, launch `cargo build --workspace --locked` in the background from the task worktree as your first command there. Read the code and plan the change while Cargo compiles dependencies. Keep the build output and exit status available, then run the checks required for your finished changes. Use Cargo’s default worktree-local `target/`.
- **Remove the task worktree before reporting the task complete.** Once its PR merges, or the human notifies you the session is done, stop any builds, watchers, and other processes you started there, then remove the worktree and delete the merged local branch.

## Pull requests and promotions

Use the shared PR process below. Run [`just install-hooks`](Justfile) once per checkout to activate the tracked `.githooks/` guards across the root checkout and all linked worktrees. The current `agent` install and exact-commit qualification commands apply to Rust today; Zig will take over as the distributed `agent` CLI once it has its own qualified release path, and Go keeps its independent release path.

**Forbidden on `dev` and `main`:** Never run `git commit`, `git merge`, `git cherry-pick`, or `git rebase` on `dev` or `main`. Never `git push` directly to `dev` or `main`. Never pass `--no-verify` to bypass `.githooks/`. Never alter GitHub repository settings, branch protections, or rulesets.

1. **Open and squash-merge every PR into `dev`.** Start normal work from `origin/dev` in a task worktree (`just worktree-new`). Open feature, fix, planning, and documentation PRs targeting `dev` with [`just pr-open "<title>" [body-file]`](Justfile) (or `gh pr create --base dev`). Every PR into `dev` MUST be **squash-merged** on GitHub via [`just pr-merge [pr]`](Justfile) (or, if run manually from a worktree, `gh pr merge <pr> --squash --match-head-commit <sha>` — never `--merge`, `--rebase`, or `--delete-branch` inside a linked worktree).
2. **Only call work "merged" or "landed" after verifying `origin/dev`.** Work is NOT merged until `gh pr view <pr>` shows `state: MERGED` against `dev` AND `git fetch origin dev` confirms the single-parent squash commit SHA is on `origin/dev` (`just pr-merge` checks both). Whenever you report work as merged or landed, include the PR link and the verified squash SHA on `origin/dev`. Never report local commits, pushed branches, or open PRs as merged.
3. **Update the root `dev` checkout and clean up.** After merging into `dev`, update the clean root checkout before reporting completion:
   - If the PR changed Rust code, dependencies, build inputs, or shared Rust files (`crates/`, `consumers/`, `third_party/pi-rust/`, `Cargo.toml`, `Cargo.lock`, `rust-toolchain.toml`, `catalog/`), run [`just install-dev`](Justfile). It fast-forwards `dev`, installs `agent` into `~/.local/bin`, and verifies it.
   - Otherwise, run [`just sync-dev-ff`](Justfile) to fast-forward `dev` without rebuilding.
   - Remove the finished task worktree and local topic branch (`git worktree remove <path> && git branch -D <branch>`).
4. **Reserve `main` for qualified promotions.** Qualify the exact `dev` commit with [`just qualify <sha>`](README.md#development), open a promotion PR from `dev` to `main`, and **squash-merge** the qualified head. If the PR head changes, qualify the new head before merging.
5. **After every squash promotion, realign `dev` to `main`.** From a clean `dev` worktree, run [`just sync-dev`](Justfile). It dispatches the protected `sync-dev.yml` workflow on `main` (which verifies `dev` and `main` have identical trees before updating `refs/heads/dev`), resets local `dev`, and verifies that `HEAD`, `origin/dev`, and `origin/main` resolve to the same SHA before resuming normal merges. If later work reached `dev` during promotion, preserve those commits on a topic branch and bring them back through a normal PR to `dev`.
