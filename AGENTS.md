# Agent Harness -- a unified tool for calling out to several supported agent harnesses.

## Rules of Engagement

1. ALL work must be driven by actual verification of the software actually working, *ACTUALLY WORKING*.  DO NOT propose merging software that has not been demonstrated to work.  Unit tests passing DOES NOT constitute working software.  Only DEMONSTRATED SOFTWARE, meaning *WORKING SOFTWARE*, is valid.  You *MAY* write unit tests as needed to assist development.  You *MAY NOT* use working unit tests as the demonstration that a feature works.  The feature must actually be demonstrated to work, using a REAL version of the ACTUAL software, against a REAL LLM, using REAL TOKENS, doing REAL TASKS.  Only upon actual demonstration of the definition of done, may the work be considered complete.
2. DO NOT automate the proof of work.  The proof MUST BE COMPLETED by actually running the software and directly observing it.  I can't stress this hard enough.  You must actually directly see the software actually manifesting the feature.
3. Build actual features before obsessing about edge cases.  You are not allowed to obsess about what will happen if the filesystem fails, before filling in the details of what happens when *nothing fails* and the software actually works.  There will be cases where you actually can't get a correct solution without mapping out error paths.  That's real.  But I don't want to see endless speculation about all the million things can go wrong, on software that doesn't demonstrate that it works yet.


## Current task: Zig implementation

Zig is the default CLI for development and qualification. Demonstrate each capability on its actual provider.

Our current task is to develop the behavior in Zig.  Seek inspiration from the Go and Rust versions,
which each have correct behavior in many respects.  No cargo-culting: quirks and idiosyncrasies and
language-specific idioms and incidental behavior are not to be ported.  Everything must be re-evaluated
for how to do it correctly in Zig.

There was a failed Zig implementation that has been moved to an archived location
under [inspiration/zig](inspiration/zig/). Use the [index](inspiration/index/README.md) to find examples.

## Feature decisions

- Keep the [README feature grid](README.md#implementations-and-features) current when capabilities or versions change. Record provider limits and deliberate omissions accurately. The grid describes availability and carries no promise of parity.
- **Design every feature explicitly for its target language. Never cargo-cult another implementation.** Before coding, consider how that language's idioms, libraries, and existing architecture should shape the design. Explain the choices that matter for ownership and lifetimes, error handling, concurrency, cancellation, or public APIs. Use other implementations to understand behavior and edge cases. Do not mechanically translate their types, control flow, abstractions, or tests.
- **Nuanced product parity, zero quirk-for-quirk parity.** For Zig, match the union of Go and Rust product capabilities, `~/.agent/config.json`, provider wire protocols, and clean JSON contracts (discriminator first, remaining fields in declaration order — provided by [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig)). Do **not** mimic Go/Rust quirks (`pflag` parsing, Go `%q` formatting, legacy `--mode` flags, or internal Rust/Go transcript or diff quirks). Typed Zig structs are validated directly by `Json(T)` from [`tylergannon/json.zig`](https://github.com/tylergannon/json.zig) (re-exported via `agent.codec` in [inspiration/zig/src/root.zig](inspiration/zig/src/root.zig)), not a third-party JSON Schema validator.
- **Prefer closed tagged unions and simple comptime over VTable frameworks in Zig.** Avoid hand-rolled `*anyopaque` + vtable frameworks, enforced by code review judgment (never mechanical `rg` gates). Use closed tagged unions + `switch` or simple comptime generics wherever they keep the API cleanest.
- **Use `std.Io` by default in Zig, with clean comptime abstractions for genuine OS calls.** Use Zig `0.17.1` `std.Io` / `std.process` natively first. When a real kernel guarantee genuinely requires direct OS calls, put it behind a clean comptime platform abstraction that shares common POSIX logic instead of duplicating per-OS implementations, and never leak raw OS descriptors into public APIs.
  - Never add a default blanket wall-clock timeout on agent turns; use an inactivity/idle timeout (`--idle-timeout`, default `10m`) instead.
- **Use engineering judgment in reviews — no fake gates or defensive theater.** Assume polite consumers (do not build stalled-consumer backpressure machinery). Handle programmer misuse with compile-time constraints or always-on `@panic`/assertions — never recoverable error variants. Never bake test-only `FaultHooks` into public production structs. Never convert findings, working design notes, or "no bloat" into arbitrary LOC caps or deterministic regex gates. Code reviewers must treat unnecessary defensive machinery, invented requirements, and fake-rule contortions as P0/P1 defects.

Do Zig development on Bob with the [pinned compiler](inspiration/zig/.zigversion). Check pinned Zig `0.17.1` stdlib source (`/usr/lib/zig/std/`) directly first when designing features, and use the [worked-example method](inspiration/zig/README.md#before-each-feature) in Agent Harness’s Mission Control token cache for external references. Treat [inspiration/zig/docs/architecture-and-libraries.md](inspiration/zig/docs/architecture-and-libraries.md) and [inspiration/zig/docs/workflow-and-rex.md](inspiration/zig/docs/workflow-and-rex.md) as historical design notes rather than immutable law, and keep the [three ownership and concurrency promises](inspiration/zig/README.md#three-promises) grounded in real lifetimes rather than defensive copying or per-event arena overhead.

## Independent versions and releases

- Go, Rust, and Zig each own their version, changelog, checks, qualification, artifacts, installation, and release schedule. Versions may diverge. Use language-prefixed tags for monorepo releases, for example `go/v0.6.0`, `rust/v0.1.0`, and `zig/v0.1.0`. Leave existing release tags intact.
- Scope CI to affected implementations. For shared changes, check each affected consumer. Keep release paths separate so each language can qualify and publish independently.
- **Never hold a release because another implementation lacks a feature.**

## Agent access

Use the locally built Zig `zig/zig-out/bin/agent` for **all communication with other agents**, including preflight, planning, critiques, implementation, reviews and follow-ups. This applies even when a skill gives direct provider commands. Build it with `(cd zig && zig build)` if needed. Use the explicit binary path because the installed `agent` can be a different implementation. Pass the requested provider and model through the Zig CLI. If the Zig build cannot make a call, report the problem instead of switching to a native CLI or a built-in subagent.

Assume read-write access on agent tasks unless specified read-only.  For example "planning tasks" that need to write a plan file MUST NOT be run using the harness's read-only 
"plan" mode.

## Task worktrees

- **Zig.** Keep `just zig-watch` running in the background while editing. Check its output after changes and run `just zig-check` before delivery.
- **Remove the task worktree.** Once its PR merges, or the human notifies you the work is completed, clean up all resources and delete the work tree and its local branch.

## Pull requests and releases

The `dev` branch has been retired. Base work on `origin/main` and target every PR at protected `main`. The recipe `install-dev` installs a development build from `main`.

Run `just install-hooks` once per checkout. Create short-lived branches with `just worktree-new NAME` from `origin/main`. Use `just pr-open "Title" [body-file]` for every change. It requests checks for the exact PR head using the trusted workflow on main. Use `just pr-check NUMBER` for a PR opened outside the recipe or to recheck a new head. Keep PR code on disposable GitHub-hosted workers with read-only access.

Use `just pr-merge NUMBER` to squash after checking the exact head. Never delete a branch from inside a linked worktree. Only report a merge after GitHub confirms the PR was merged to main and a fetch verifies the single-parent squash on origin/main. Include its URL and SHA. Fast-forward the clean root checkout with `just install-dev` after Zig or catalog changes and `just sync-main` otherwise. Remove the finished task worktree and local topic branch.

[Qualify](zig/release/README.md) an explicit commit reachable from main with `just qualify SHA`. Later merges do not change the candidate. A user's explicit request to build and distribute a version authorizes publication of that version after the normal review, signing, CI, qualification, and live checks pass. Keep generic code-change requests scoped to source work. Tag only the exact qualified commit. Never reset a shared branch or rebuild a qualified artifact for publication.
