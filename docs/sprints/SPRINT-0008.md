# Sprint 0008 · Rust release qualification

Chapter: CHAPTER-0001

## Pyramid Index

- L0 · Qualify a working headless Rust Agent Harness.
- L1 · Prove ordinary Rust workflows, safe ownership, and low measured resource use.
- L2 · Freeze the release and record route, reliability, and memory results.

## Release scope

Start from Sprint 0007 at `0ffc066`. Keep existing configuration usable and preserve the implemented transport and session protections. The release supports five routes through the public Rust library and its CLI consumer. Release qualification uses fresh and retained Rust sessions. Exact Go output, cross-version migration and obscure legacy behavior are outside this sprint’s acceptance criteria. The earlier compatibility evidence remains in its sprint records.

## Implementation and verification

1. Run an ordinary authenticated turn, a retained recall, and an owned close on Codex CLI, Codex app-server, Claude Code, Antigravity, and Pi. Verify native identity across the two turns and preserve the selected configuration and authority. Use a disposable workspace. Close the Pi session without its credential.
2. Exercise the public Rust API with small ordered fixtures for a competing session owner, cancellation before dispatch, a stale Claude rejection, a blocked or disconnected observer, Pi steering and uncertain mutation, and app-server recovery after an uncertain send. Keep assertions on actual dispatch and effects. Fix confirmed failures in severity order. Retain the public event stream, steering receipts, and final reports.
3. Measure startup with three samples, one ordinary live turn with foreground and owned-child RSS reported separately, and three retained and closed Pi cycles in one public-library process. Measure file descriptors and threads. Run the platform allocator leak tool on the synthetic Pi workload and keep provider credentials outside it.
4. Run pinned rustfmt, workspace Clippy for all targets and features with warnings as errors, locked workspace tests, and any touched vendored workspace checks. Confirm the dependency graph stays headless and keep `.env` untracked. Record release hash, exact version, observed platform, results, and remaining limitations.

## Definition of done

- Each requested provider can start and continue an ordinary Rust session. Owned close cleans up according to the provider’s capabilities.
- The public library supports headless events and steering. The ordered fixtures show safe ownership and delivery, including refusal to replay unresolved work.
- The exact release passes the workspace quality gates. A concise qualification record includes representative resource samples and the synthetic leak result.

## Verification

- All five routes started an authenticated Rust session, read a disposable fixture, recalled it after the file was removed, preserved the native session identity, and closed. That full route run used Sprint 0007 release `3880c42cd8d4…`. The final Sprint 0008 build `6fed97300dd53370089698b07a760c4481673d6b6b640346b183fabf9c5238e8` rechecked authenticated Pi start, recall, and credential-free close after the Pi changes.
- A router interruption after one confirmed Bash effect now leaves the first Pi session resumable from its settled history. The turn still returns the provider failure. The public API fixture proves one effect, no extra model request, and manual resume without replay. A rejected write does not establish a resumable prefix. A fault in the journal retains the pending-run refusal. The CLI loopback check also verified that a consumed Pi steer names the correct provider.
- Ordered fixtures passed for ownership exclusion, pre-dispatch cancellation, post-dispatch uncertainty with no replay, Claude steering at settlement, a blocked or disconnected observer, and app-server recovery. The Claude fixture requires eventual `Pending`. A separate ordered probe demonstrated that an unrelated fork can briefly carry a close-on-exec descriptor, producing `Busy` before the pending state is observable.
- Formatting, strict workspace Clippy, and 192 workspace tests passed on macOS arm64. Strict Clippy also cross-checked Linux x86_64 and arm64.

### Representative resource baseline

These samples use the all-route build `3880c42cd8d4…` on macOS 27.2.1 arm64. The paired Go revision was `ba037125f8fc0b9edf81c5d40245c9078fce58b8`.

| Measurement | Rust | Go |
| --- | ---: | ---: |
| Startup median peak RSS, three invocations | 3.61 MiB | 16.97 MiB |
| One direct Codex turn, harness peak RSS | 2.61 MiB | 16.17 MiB |
| Same live turn, owned descendant peak RSS | 164.78 MiB | 176.86 MiB |
| Final retained Pi library session RSS, three cycles | 9.45 MiB | 19.78 MiB |

The Rust consumer had one thread and five descriptors after each close. macOS `leaks --noContent --atExit` reported zero leaked bytes on the synthetic Pi consumer. Startup peak RSS uses the OS process accounting. Live-turn peaks come from sampled process RSS, with the native child counted separately.
