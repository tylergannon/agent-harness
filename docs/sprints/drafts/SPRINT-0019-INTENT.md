# Sprint 0019 Intent · Zig 0.17.1 Vertical Slice 1 (Core Library, Store, Codex CLI & Single-Process CLI)

Chapter: [CHAPTER-0002 · The headless Zig harness](../../chapters/CHAPTER-0002-headless-zig-harness.md) · Compiler: Zig `0.17.1`

## Pyramid Index

- **L0**: Ship the first end-to-end usable Zig 0.17.1 `agent` library and single-process CLI running real `codex-exec` sessions with durable local state, clean process-group supervision, and typed `Codec(T)` configuration.
- **L1 · Build & Codec**: Relocate the landed `Codec(T)` under `zig/src/codec/`, add minimal `codec.Map(V)` support for typed JSON maps, expose `agent` lib + `agent` exe, and pin `Hejsil/zig-clap` `0.13.0` (`1653611`).
- **L1 · Config & Store**: Decode `~/.agent/config.json` via `Codec(T)`, support `--create-config` (`0600`, no overwrite), `--explain`, simple `--timeout`, and one private session directory `~/.agent/sessions/<id>/` (`0700`) with `flock`, atomic `session.json`, and linear `events.jsonl`.
- **L1 · Execution & CLI**: Build `transport/proc.zig` (`pgid=0`, Linux `PR_SET_PDEATHSIG(SIGTERM)`, cooperative signal/deadline cancellation), public `Session` API + `providers/codex_cli.zig`, and the single-process `zig-clap` CLI with a zero-dependency OSC 7501 `REX_BLOCK` seam.
- **L2**: See [Scope](#target-scope), [Constraints](#constraints), [Non-Goals](#non-goals), [Success Criteria](#success-criteria), and [Open Questions](#open-questions).

## Context

Sprints 0014–0018 delivered our comptime shape-specialized `Codec(T)` foundation in `zig/src/`. Sprint 0019 is **Vertical Slice 1** of CHAPTER-0002: connecting `Codec(T)` to real configuration, private session storage, POSIX process supervision, the public `Session` API, our first native provider route (`codex-exec`), and the `agent` executable.

The Rust feature inventory (`docs/rust-index/sources/{configuration,sessions,cli,codex-exec}.md`) documents product contracts and the Codex CLI wire protocol. Per `AGENTS.md` and `zig/docs/architecture-and-libraries.md`, Zig targets nuanced product parity with **zero quirk-for-quirk Go/Rust mimicry**.

## Target Scope

1. **Package layout & pinned deps (`zig/build.zig`, `zig/build.zig.zon`, `zig/src/codec/`)**:
   - Move existing codec files into `zig/src/codec/`, keeping `@import("codec")` and all existing `just zig-check`, `just zig-fuzz`, and `just zig-bench` recipes green.
   - Add `codec.Map(V)` to `Codec(T)` so dynamic-key maps in `~/.agent/config.json` (`providers`, `callers`, `roles`, `aliases`, `routers`) and `Usage.models` decode/encode cleanly in a single aligned block.
   - Add the public `agent` library module and `agent` CLI executable in `zig/build.zig`.
   - Pin `Hejsil/zig-clap` `0.13.0` (`1653611`, pure Zig — NOT `main`) in `zig/build.zig.zon`.
   - Defer `lalinsky/dusty` (`ac5e6c0`) until the first HTTP/WS route so Sprint 0019 stays pure-Zig / zero-libc on Linux.
2. **Configuration & selection (`zig/src/config.zig`, `zig/src/catalog.zig`)**:
   - Decode real `~/.agent/config.json` via `Codec(T)` (`default`, `providers`, `callers`, `roles`, `aliases`, `access`, `router`, `routers`, plus optional Pi `compaction` settings).
   - Support `--create-config` (`0600` file in `0700` dir, race-free no-overwrite), model/provider/role/effort/access/tool-filter/harness-args resolution and pre-launch rejection, `--explain` JSON output, and simple `--timeout` (`300`, `300s`, `20m`, `1h`).
3. **Private session store (`zig/src/store.zig`)**:
   - Single private directory `<state_dir>/sessions/<id>/` (`0700`) containing exclusive `owner.lock` (`flock`), atomic `session.json` (`Codec(T)` with turn-level `idle | running | uncertain` header and native identity), and linear `events.jsonl`.
   - Enforce checkpoint-before-dispatch, identity-before-observation, and outcome-before-continuation. Never replay an unresolved assignment.
4. **Process supervision (`zig/src/transport/proc.zig`)**:
   - Zig `0.17.1` `std.Io` child process management with `pgid = 0`, Linux `PR_SET_PDEATHSIG(SIGTERM)`, cancel-protected `SIGTERM` → grace → `SIGKILL` + guaranteed reap, `SIGINT`/`SIGTERM`/`SIGHUP` cooperative cancellation (second signal restores default fatal action), and opt-in `--cancel-on-stdin-eof` (pipe stdin only).
5. **Public `Session` API & Codex CLI route (`zig/src/session.zig`, `zig/src/providers/codex_cli.zig`)**:
   - Public `Store` and `Session` API supporting `start`, `resume`, `runTurn` (incremental events copied by value, deadlines/cancellation, typed outcomes separating invalid schema, invalid output, definite failure, and honest uncertainty, plus usage/native ID), and `close` (separate `release_confirmed`).
   - Design `Session` with a clean steering capability seam (`supportsSteering` / `steer`) so `steer.sock` and steerable routes plug in without API breakage.
   - Implement Codex CLI JSONL route: `full`/`workspace`/`read-only` access, `--output-schema`, strict allowlisted child env (`CODEX_HOME`, `AGENT_CALLER=codex`, no credential leaks), thread identity capture, rollout presence/mutation verification, and `codex archive` on close.
6. **Single-process CLI (`zig/src/cli/`)**:
   - Built on `zig-clap` `0.13.0` and `std.process.Init` (`init.io`) — no `_turn` self-re-exec.
   - Stdout for answer / `--explain` JSON / `--create-config`; stderr for diagnostics, session ID, selection summary, and POSIX-quoted continuation command (or close-and-restart advice when uncertain).
   - Flags: `--resume`, `--close`, `--output-schema`, `--explain`, `--create-config`, `--timeout`, `--workdir`, `--state-dir`, `--provider`, `--model`, `--role`, `--effort`, `--access`, `--router`, `--api-key-env`, `--harness-args`, `--cancel-on-stdin-eof`, `-h/--help`, `-v/--version`.
   - Zero-dependency OSC 7501 `REX_BLOCK` status seam (~35–50 LOC) when `REX_BLOCK` is set and stderr is a TTY.

## Constraints

- **Zig 0.17.1 only**: Do not modify Rust or Go implementations. Verify every `std.Io` / `std.process` / `zig-clap` API against Zig `0.17.1`.
- **Three Promises (`zig/README.md#three-promises`)**: Allocate by lifetime, communicate by value (events/results own their bytes across producer buffer reuse), and join all concurrent tasks before returning on every exit path.
- **Simple, local designs (`AGENTS.md`)**: No speculative abstractions, no multi-tree `sessions/`+`runs/` sprawl, no 20ms pipe-polling loops where `std.Io` cancellation handles blocking reads cleanly.
- **Zero quirk-for-quirk parity**: No `_turn` re-exec, no `pflag` lexer mimicry, no Go `%q` / HTML-escaped JSON / fractional-duration parsing, no legacy `--mode`, no `--steer-file`.
- **Zero memory/fd leaks**: All library and fixture tests must pass under `std.testing.allocator` + `std.testing.io` in both `Debug` and `ReleaseSafe`.

## Non-Goals

- `steer.sock`, `steer.addr`, and `agent steer` subcommand (deferred to the first steerable route).
- `lalinsky/dusty` dependency and HTTP/SSE/WS transports (deferred to the first network route).
- `codex-app-server`, `claude`, `agy`, and embedded `pi` execution routes (their config/selection/`--explain` validation lands now; dispatch returns `UnsupportedProvider` until their sprints).
- `--fork` (Codex CLI does not support fork; deferred to fork-capable routes).
- `workflow.zig` (`Scope`, `fan_out`) and the compiled sprint planner example.
- Full runtime JSON Schema Draft 2020-12 validation of arbitrary CLI `--output-schema` strings (`h0rv/jsonschema.zig` stays deferred; CLI validates JSON syntax + unique keys while Codex enforces schema natively and Zig callers use `Codec(T)`).
- Migration of existing Go or Rust session stores, and replacing the installed Rust `agent` binary.

## Success Criteria

1. `just zig-check` runs all relocated codec suites plus new unit and fake-Codex fixture tests in `Debug` and `ReleaseSafe` with 0 leaks; `just zig-fuzz` and `just zig-bench` remain green.
2. Fixture suite using the scripted fake `codex` CLI (`crates/agent-cli/tests/fixtures/codex` or Zig-hosted equivalent) verifies: start → resume → close lifecycle, rollout verification & archive, `full`/`workspace`/`read-only` argv, `--output-schema`, `stream` incremental delivery before exit, `uncertain` & `norollout` honest uncertainty, `hang` group `SIGTERM`→`SIGKILL` cleanup, `retained-input` & `retained-output` bounded exit, credential isolation (zero leaks), `owner.lock` busy contention, and signal cancellation.
3. Opt-in live smoke test against real `codex` CLI completes start → retained recall on resume → close with confirmed release, printing answer on stdout and valid continuation command on stderr.

## Open Questions

1. **OSC 7501 exact payload format**: Confirm whether Rex expects `\x1b]7501;program_status=<state>\x07` or a JSON/key-value variant (`working` / `done` / `error`).
2. **`--output-schema` local answer check**: Sprint 0019 checks that the schema input is a valid JSON object before dispatch and that the completed answer is valid single-value JSON with unique keys (marking malformed answers `.invalid_output` while keeping the session resumable). Confirm we keep full Draft 2020-12 runtime validation (`h0rv/jsonschema.zig`) deferred.
3. **Codex interrupt signal**: Confirm `transport/proc.zig` defaults to `SIGTERM` (`kill(-pgid, SIGTERM)` → 5s grace → `SIGKILL`) for all routes including `codex-exec` (matching `CHAPTER-0002` and `fixtures/codex`, which traps both `INT` and `TERM`), with an optional signal override on `SpawnOptions`.
