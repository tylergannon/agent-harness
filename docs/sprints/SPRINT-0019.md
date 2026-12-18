# Sprint 0019: Zig 0.17.1 Vertical Slice 1 — Core Library, Store, Codex CLI & Single-Process CLI

Chapter: [CHAPTER-0002 · The headless Zig harness](../chapters/CHAPTER-0002-headless-zig-harness.md) · Compiler: Zig `0.17.1` · Platform: Linux `x86_64` on Bob (non-Linux compiles as `error.UnsupportedPlatform` stub) · Starting revision: `9a2ed3b`

## Pyramid Index

- **L0**: Ship the first usable Zig `0.17.1` `agent` library (`@import("agent")`) and single-process `agent` executable running real `codex-exec` sessions end-to-end: typed `Codec(T)` configuration, exclusive durable session storage, leak-free POSIX process supervision, honest turn outcomes, and verified OSC 7501 terminal status.
- **L1 · Build & Codec**: Move landed `Codec(T)` to `zig/src/codec/` keeping `@import("codec")` and all existing `just zig-check`/`zig-fuzz`/`zig-bench` green; add single-block `codec.Map(V)` (`max_map_entries = 256`, encode uniqueness/bounds, UAF-free index diagnostics); fetch/pin `Hejsil/zig-clap` `0.13.0` (`1653611`) in Wave 0 (with a ~120 LOC fallback if `0.17.1` breaks it); defer `lalinsky/dusty` (pure-Zig, zero-libc on Linux).
- **L1 · Config & Store**: Decode `~/.agent/config.json` via `Codec(T)` + 16-family offline catalog (`sol` → `gpt-6.2-sol`, etc.); atomic `0600` `--create-config`; `--explain` JSON; `s`/`m`/`h` `--timeout`; private `~/.agent/sessions/<id>/` (`0700`) with `owner.lock` (`flock`, `O_CLOEXEC`), `statx`/`O_NOFOLLOW` confinement, `.iterate = true` directory `fsync`, shared atomic-write helper, torn `events.jsonl` tail recovery, and non-destructive `closing`/`closed` lifecycle.
- **L1 · Transport, Session & CLI**: In-process Linux `fork + setpgid + prctl(PR_SET_PDEATHSIG) + getppid + collision-safe dup2 + execve + err_pipe` multiplexed in one `poll()` loop with 1-byte wake pipe + `pidfd` + `waitid(WNOWAIT)` (zero 20 ms polling, unconditional abort `SIGKILL` before single reap); single mutable `Session` owner with pure `Fold`, bounded `std.json.Value` parsing, synchronous borrowed `Event` + `dupe()`, steering seam, conservative post-exec uncertainty, and single-process CLI with verified OSC 7501 (`\x1b]7501;state=<state>:app=agent\x1b\\`).
- **L2**: See [Goals & Deferrals](#1-goals-and-deliberate-deferrals), [Layout & Build](#2-package-layout-and-build), [Module Contracts](#3-module-contracts-zig-0171), [Three Promises](#4-three-promises-ownership-and-concurrency), [Failure Modes](#5-edge-cases-and-failure-modes), [Parallel Swarm Plan](#6-parallel-swarm-implementation-plan), and [Verification & Delivery](#7-verification-and-delivery).

---

## 1. Goals and Deliberate Deferrals

### Goals

1. **Codec & build (`zig/src/codec/`, `zig/build.zig`, `zig/build.zig.zon`)**: Relocate the Sprint 0018 codec under `zig/src/codec/`, add minimal `codec.Map(V)` with decode+encode uniqueness/bounds, expose the `agent` library module and `agent` executable, gate `zig-clap 0.13.0` in Wave 0, and keep all existing codec checks, fuzzing, and benchmarks green with zero struct fast-path regression.
2. **Configuration & catalog (`zig/src/catalog.zig`, `zig/src/config.zig`)**: Decode real `~/.agent/config.json` via `Codec(T)` (including Pi `compaction` and router fields), resolve the 16-family offline catalog (`crates/agent-harness/catalog/go-catalog.json`), support atomic `--create-config`, `--explain`, `--timeout`, and pre-launch validation for all five providers.
3. **Private session store (`zig/src/store.zig`)**: One private directory `<state_root>/sessions/<id>/` (`0700`) with exclusive `owner.lock` (`O_CLOEXEC`), atomic `session.json` (`Lifecycle` + `TurnState`), positional `events.jsonl` with torn-tail recovery, `statx`/`O_NOFOLLOW` confinement, stale atomic-temp cleanup, and non-destructive retryable close.
4. **In-process POSIX supervision (`zig/src/transport/proc.zig`)**: Direct Linux `fork` + `setpgid(0, 0)` + `prctl(PR_SET_PDEATHSIG, SIGTERM)` + `getppid()` race check + collision-safe `dup2` + `execve` + `err_pipe` (no second binary), single event-driven `poll()` loop multiplexing `err_pipe`, pipes, 1-byte wake pipe, and `pidfd` + `waitid(WNOWAIT)` (zero 20 ms polling), bounded post-exit drain, and PID-reuse-safe unconditional abort group `SIGKILL` before reap.
5. **Public `Session` API & Codex CLI route (`zig/src/session.zig`, `zig/src/providers/codex_cli.zig`)**: Single mutable `Session` owner (`start`, `resumeSession`, `runTurn`, `closeSession`, `supportsSteering`/`steer`), pure `Fold` state machine over bounded `std.json.Value` parsing, borrowed synchronous `Event` with `dupe()`, full Codex CLI flags (`--sandbox <mode>` + `-c approval_policy=never` on all 3 access modes for both fresh turns and resume turns), `--output-schema`, recursive + cached rollout verification, `codex archive`, and conservative post-exec uncertainty.
6. **Single-process CLI (`zig/src/cli/`)**: `pub fn main(init: std.process.Init) u8` (no `_turn` re-exec), CLI-only signal bridge (all-3 `sa_mask` + all-3 `SIG_DFL` restore), explicit exit-code precedence, opt-in pipe-only `--cancel-on-stdin-eof`, clean stdout/stderr separation, POSIX-quoted continuation/close commands, and verified OSC 7501 status seam.

### Deliberate Deferrals (Zero Quirk Parity)

| Deferred | Seam Left in Sprint 0019 |
| --- | --- |
| `lalinsky/dusty` & HTTP/SSE/WS transports | Deferred until first network route; Sprint 0019 stays pure-Zig, zero-libc on Linux. |
| `steer.sock`, `steer.addr`, `agent steer` | `Session.supportsSteering()` returns `false`; `Session.steer()` returns `error.Unsupported`. |
| `codex-app-server`, `claude`, `agy`, embedded `pi` execution | Config, catalog, selection, and `--explain` validate all 5 providers now; dispatch rejects unbuilt routes with `error.UnsupportedProvider` before creating a session. |
| `--fork`, `workflow.zig` (`Scope`, `fan_out`), compiled sprint planner | Deferred to fork-capable / workflow sprints; `Session` is the clean unit they compose. |
| Full Draft 2020-12 runtime JSON Schema validation (`h0rv/jsonschema.zig`) | Pre-dispatch validates inline schema as single unique-key JSON object; post-turn validates structured answer as single unique-key JSON value (`.invalid_output`, resumable). Typed Zig callers use `Codec(T)` directly. |
| `_turn` re-exec, `pflag` quirks, Go `%q`/HTML-escaped JSON, `--mode`, `--steer-file`, inherited child lock fd, legacy store migration, replacing installed Rust `agent` | Permanently excluded from Zig. |

---

## 2. Package Layout and Build

### Directory Structure

```text
zig/
  .zigversion                     # 0.17.1
  build.zig                       # exports `codec`, `agent` lib, `agent` exe, `fake_codex` helper, test/check/fuzz/bench
  build.zig.zon                   # pins Hejsil/zig-clap 0.13.0 (16536116d63546662a96e7b8d6111334704206dc)
  src/
    codec/                        # relocated Sprint 0018 codec + codec.Map(V)
      root.zig  meta.zig  decode.zig  encode.zig  schema.zig
      cursor.zig  number.zig  layout.zig  workspace.zig  diag.zig
    root.zig                      # public `agent` library entrypoint (imports `codec` only; never `clap`)
    types.zig                     # shared pure value types (Access, Provider, Transport, Usage, Event, Outcomes)
    catalog.zig                   # 16-family offline model catalog (matching go-catalog.json)
    config.zig                    # Codec(UserConfig), --create-config, selection/preflight, --explain, parseTimeout
    store.zig                     # <state_root>/sessions/<id>/ (0700): flock, statx, shared atomic write, events.jsonl
    transport/
      proc.zig                    # Linux fork+prctl+execve, poll()+err_pipe+wake_fd+pidfd, waitid(WNOWAIT) teardown
    providers/
      codex_cli.zig               # argv/env isolation, bounded std.json.Value + pure Fold, rollout check, archive
    session.zig                   # public Store + Session lifecycle, single-owner turn coordinator, steering seam
    cli/
      main.zig                    # pub fn main(init: std.process.Init) u8 — single-process entrypoint
      args.zig                    # zig-clap 0.13.0 declarations (or ~120 LOC fallback), positional & mode validation
      signals.zig                 # CLI-only SIGINT/SIGTERM/SIGHUP -> wake pipe, all-3 sa_mask & SIG_DFL restore
      rex.zig                     # ~40 LOC zero-dep OSC 7501 Program Status emitter
  tests/
    main.zig  compile_fail.zig  fuzz.zig  adversarial.zig   # existing codec suites (`@import("codec")` unchanged)
    codec_map_test.zig            # codec.Map(V) unit, encode-bounds, UAF diagnostic, adversarial & fuzz tests
    catalog_test.zig              # 16-family catalog resolution & go-catalog parity tests
    config_test.zig               # config decode, starter round-trip, concurrent --create-config, selection, timeout
    store_test.zig                # 0700/0600, flock busy, statx/O_NOFOLLOW, real dir fsync, torn tail, crash recovery, close
    proc_test.zig                 # fork/exec errors, closed fds 0..2, PDEATHSIG, waitid+SIGKILL teardown, 1000-spawn FD stability
    codex_provider_test.zig       # argv/env golden tests, Fold transcripts, partial/oversized JSONL, nested rollouts
    session_test.zig              # end-to-end Session API against fake_codex + checkpoint fault injection
    cli_test.zig                  # subprocess CLI matrix, exit-code precedence, signals, --cancel-on-stdin-eof, PTY OSC 7501
    helpers/
      fake_codex.zig              # self-contained Zig fake `codex` binary (nested rollouts + all fixture/fault modes)
```

### Build & Dependency Wiring (`zig/build.zig`, `zig/build.zig.zon`)

- **Relocate codec:** Update all four `b.path("src/root.zig")` references (`build.zig:41, 54, 83, 122`) to `b.path("src/codec/root.zig")`. All existing tests/benchmarks continue importing `@import("codec")`.
- **Wave 0 `zig-clap 0.13.0` gate:** Verified not currently in `~/.cache/zig/p/`. Wave 0 executes:
  ```sh
  cd zig && zig fetch --save=clap https://github.com/Hejsil/zig-clap/archive/16536116d63546662a96e7b8d6111334704206dc.tar.gz
  ```
  Commit the compiler-generated `.hash` in `zig/build.zig.zon`, verify compilation against Zig `0.17.1` in Wave 0, and keep `.paths` covering all top-level sources/tests/benchmarks. All subsequent `just zig-check` runs execute offline. *(Contingency: if `zig-clap 0.13.0` fails to compile on `0.17.1`, Wave 0 drops the `.clap` dependency and Wave 3B uses a clean ~120 LOC long-flag loop in `cli/args.zig` with zero architectural ripple.)*
- **Modules & artifacts:**
  - `codec_mod = b.addModule("codec", .{ .root_source_file = b.path("src/codec/root.zig"), .target = target, .optimize = optimize })`
  - `agent_mod = b.addModule("agent", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize })` importing `"codec"`. Never imports `"clap"`.
  - `agent_exe = b.addExecutable(.{ .name = "agent", ... })` importing `"agent"`, `"codec"`, and `clap.module("clap")`; installed via `b.installArtifact(agent_exe)` plus a `run` step.
  - `fake_codex_exe = b.addExecutable(.{ .name = "fake-codex", ... })` (test helper). Pass `agent_exe.getEmittedBin()` and `fake_codex_exe.getEmittedBin()` via `addOptionPath` to test modules so `zig/` tests have zero external dependency on `../crates/`.
- **Test steps:** Wire all new test suites into both `test` (Debug, used by `just zig-watch`) and `check` (Debug + ReleaseSafe with mode-specific `codec`/`agent`/`clap`/`agent_exe`/`fake_codex_exe`, used by `just zig-check`). Keep `fuzz`, `bench`, and `bench-compare` intact.

---

## 3. Module Contracts (Zig 0.17.1)

All `std.Io`, `std.process`, and `std.os.linux` APIs below were inspected against `/usr/lib/zig/std/` (`0.17.1`); `zig-clap 0.13.0` and Linux raw syscall signatures are compile-gated in Wave 0.

### 3.1 `zig/src/codec/` — Minimal `codec.Map(V)` & UAF-Free Diagnostics

```zig
pub fn Map(comptime V: type) type {
    return struct {
        pub const Entry = struct {
            key: []const u8,
            value: V,
        };
        pub const Value = V;
        pub const max_entries: usize = 256;
        pub const __codec_map_marker = {};

        entries: []const Entry = &.{},

        pub fn get(self: @This(), key: []const u8) ?*const V {
            for (self.entries) |*e| {
                if (e.key.len == key.len and std.mem.eql(u8, e.key, key)) return &e.value;
            }
            return null;
        }
        pub fn len(self: @This()) usize { return self.entries.len; }
    };
}
```

- **Placement & layout:** `meta.zig` recognizes `__codec_map_marker` before ordinary structs, visits `V`, includes `@alignOf(Entry)` in `max_align`, and classifies `Map(V)` as `Bounds.unbounded` (requiring `decodeWithWorkspace` + `ExpandableWorkspace`, preserving existing fixed-shape fast paths). Reuses `layout.zig`'s bucket cursor for `[]Entry` + key text in the single exact result allocation.
- **Validation & duplicate keys (simple, bounded):** Pass 1 parses `{ k: v, ... }`, enforces `n <= max_entries` (`256`, rejecting excess with `error.MaxItemsExceeded`), validates UTF-8/escapes, and measures decoded key lengths + value buckets. Pass 2 decodes each key into the text bucket and checks duplicates against `entries[0..i]` with length-first comparison (catching escaped equivalents like `"reviewer"` vs `"\u0072eviewer"`). With `max_entries = 256`, pairwise checking is inherently bounded with zero extra budget machinery.
- **UAF-free `Diagnostic` fix (P0):** `diag.zig` shallow-copies `Segment` values without copying `.field` bytes, and `root.zig`'s `errdefer` frees the result block on error. Map key/value errors MUST record `.{ .index = entry_index }` plus the exact byte `offset` of the offending key's opening quote in `input` — **never** a slice pointing into the result block or workspace.
- **Encode & schema:** Extend `diag.EncodeError` with `DuplicateKey` and `MaxItemsExceeded`. `encode.zig` validates `entries.len <= max_entries`, validates key UTF-8, checks uniqueness across `entries` (so manually constructed maps cannot emit invalid duplicate-key JSON), and emits `{` + `"key":<val>` in `entries` order. `schema.zig` emits `{"type":"object","additionalProperties":<schema(V)>}`.
- **No `.unknown_keys = .ignore`:** Do NOT add `.unknown_keys = .ignore` or reuse `cursor.skipValue` (whose `probe_remaining` is 0 on Pass 2 and which does not validate JSON). Keep `Codec(T)` strictly closed-object.

### 3.2 `zig/src/types.zig` — Shared Pure Value Types

```zig
pub const Access    = enum { full, workspace, @"read-only" };
pub const Provider  = enum { codex, @"codex-app-server", claude, agy, pi };
pub const Transport = enum { @"codex-exec", @"codex-app-server", claude, agy, pi };
pub const Caller    = enum { shell, claude, codex };
pub const Effort    = enum { none, minimal, low, medium, high, xhigh, max };

pub const SessionId = [40]u8; // "session_" ++ 32 lowercase hex (explicit string conversion in wire DTOs)
pub const NativeId  = [36]u8; // canonical UUID

pub const Capabilities = struct {
    resume_session: bool,
    fork: bool,
    steer: bool,
    output_schema: bool,
};

pub const CacheTokens = struct {
    read: u64 = 0,
    write: u64 = 0,
    pub const json_schema = .{ .require_nullable_fields = false };
};
pub const Tokens = struct {
    input: u64 = 0,
    output: u64 = 0,
    reasoning: u64 = 0,
    cache: CacheTokens = .{},
    pub const json_schema = .{ .require_nullable_fields = false };
};
pub const ModelUsage = struct {
    tokens: Tokens = .{},
    cost_usd: ?f64 = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};
pub const Usage = struct {
    models: codec.Map(ModelUsage) = .{},
    pub const json_schema = .{ .require_nullable_fields = false };
};

/// Borrowed immutable event valid for the duration of a synchronous observer callback.
/// Callers that retain an event past the callback must call `event.dupe(allocator)`.
pub const Event = struct {
    turn: u64,
    seq: u64,
    ts_rfc3339: []const u8, // "YYYY-MM-DDTHH:MM:SSZ" (wire string, never [20]u8 array)
    kind: []const u8,
    data_json: []const u8,

    pub fn dupe(self: Event, gpa: std.mem.Allocator) std.mem.Allocator.Error!Event;
    pub fn deinit(self: Event, gpa: std.mem.Allocator) void;
};
```

- **Unified diagnostic messages:** Validation and failure helpers write optional diagnostic strings directly into the caller's/report's arena (`err_msg: ?*[]const u8 = null`) rather than maintaining a separate fixed 512 B `ErrorDetail` struct.

### 3.3 `zig/src/catalog.zig` & `zig/src/config.zig`

- **Offline catalog (`catalog.zig`):** Comptime table encoding all **16 families** from `crates/agent-harness/catalog/go-catalog.json` (`astra`, `deepseek-flash`, `fable`, `flash`, `glm`, `glm-flash`, `glm-vision`, `gpt`, `haiku`, `luna`, `neon`, `opus`, `pro`, `sol`, `sonnet`, `terra`), with `latest`, versioned members, provider mappings, `historical` markers, and native-prefix inference. Resolves unversioned family (`sol` → `gpt-6.2-sol`), versioned family (`sol-6.1` → `gpt-6.1-sol`), configured single-hop alias pins, and direct native IDs. Rejects historical aliases and ambiguous/conflicting providers.
- **Home config (`config.zig`):**
  - `UserConfig` decoded via `Codec(UserConfig).decodeWithWorkspace` (1 MiB file cap; missing `~/.agent/config.json` yields empty config; missing/empty `HOME` → `error.MissingHome`):
    - `default: ?[]const u8 = null`
    - `providers: ?codec.Map([]const u8) = null`
    - `callers: ?codec.Map([]const u8) = null`
    - `roles: ?codec.Map(RoleConfig) = null` (`model`, `effort: ?Effort`, `access: ?Access`, `tools: ?ToolFilter { allow, deny }`)
    - `aliases: ?codec.Map([]const u8) = null` (single-hop only; alias-to-alias rejected at validation)
    - `router: ?[]const u8 = null`, `routers: ?codec.Map(RouterConfig) = null` (`baseURL`, `apiKeyEnv`, `contextWindow`, `maxTokens`)
    - `access: ?Access = null`
    - `compaction: ?CompactionConfig = null` (`enabled`, `reserveTokens`, `keepRecentTokens`, `modelOverrides: ?codec.Map(CompactionOverride)`)
    - Every optional-field struct declares `pub const json_schema = .{ .require_nullable_fields = false };`.
  - **`createStarterConfig(io, home)`:** Uses the shared atomic-write helper (`store.writeFileAtomic`) inside `~/.agent` (`0700`, opened with `.iterate = true`) with `.replace = false` (`af.link(io)`), encoding a comptime `UserConfig` matching `starter-config.json` (guaranteed to round-trip through `Codec(UserConfig)`). Atomically fails with `error.ExistingConfig` if any file, symlink, or directory exists.
  - **Selection & preflight (`resolveSelection`):** Pure function taking `Caller` (no env sniffing in library). Precedence:
    - Model: explicit `--model` → role `model` → explicit `--provider` default → caller default → global `default`.
    - Access: explicit `--access` → role `access` → config `"access"` → `full` (resolved identically on every fresh and `--resume` invocation; sessions never store or enforce access across turns).
    - Effort: explicit `--effort` (validated against `Effort` enum; explicit empty `""` clears role effort — eliminating TOML injection into `-c model_reasoning_effort="..."`) → role `effort` → native default (`null`).
    - `--harness-args`: quoted token splitter without shell expansion; rejects **all** session-owned Codex options in every form (long, attached short, `=value`, and separate-value): `--`, `resume`, `fork`, `review`, `-C`/`--cd`, `-m`/`--model`, `-s`/`--sandbox`, `-a`/`--ask-for-approval`, `--full-auto`, `--dangerously-bypass-approvals-and-sandbox`, `--json`, `--output-schema`, and `-c`/`--config` (including `--config=...` and `-c...`) overriding `approval_policy`, `sandbox_mode`, or `model_reasoning_effort`.
    - Rejects `tools.allow` + `tools.deny` together, any `tools` filter on Codex, `workspace` on non-Codex, non-`full` on `agy`, non-empty effort on `pi`, invalid router URLs (HTTPS or loopback HTTP only, no credentials/query/fragment), invalid env var names, and non-Codex execution routes (`error.UnsupportedProvider`) **before** any session or process creation.
  - **`--explain`:** Emits declaration-order JSON via `Codec(Explanation).encode` (`{ provider, transport, model, effort, access, workdir, role, sources, capabilities }`) with zero credentials or harness args.
  - **`parseTimeout(raw)`:** Positive decimal integer seconds (`300`) or suffix `s`, `m`, `h` (`300s`, `20m`, `1h`). Default `20m`. Rejects `0`, signs, fractions, spaces, compound durations, unknown suffixes, and `i64` second overflow (converted once at turn entry to an absolute `.awake` deadline).

### 3.4 `zig/src/store.zig` — Single Private Session Directory

```text
<state_root>/sessions/                 (0700)
  session_<32 lowercase hex>/          (0700)
    owner.lock                         (0600, flock LOCK_EX|LOCK_NB, O_CLOEXEC, never unlinked)
    session.json                       (0600, atomic replace + file fsync + dir fsync)
    events.jsonl                       (0600, positional append under lock + milestone fsync)
```

- **State root:** `--state-dir` → `AGENT_STATE_DIR` → `$HOME/.agent` (independent of config, which always loads from `$HOME/.agent/config.json`). Never `chmod` unrelated parent directories.
- **Shared atomic-write helper (`writeFileAtomic`):** One reusable helper used by both `--create-config` (`.replace = false` → `af.link(io)`) and `session.json` (`.replace = true` → `af.replace(io)`): `createFileAtomic(..., .{ .permissions = .fromMode(0o600), .replace = ... })` → **immediate `defer af.deinit(io)`** → write + flush → `af.file.sync(io)` → `link`/`replace` → `fsyncDir(dir)`.
- **Confinement, creation & Linux `O_PATH` fix:**
  - Validate `SessionId` before touching the filesystem. Open every syncable directory (`~/.agent`, `sessions/`, `sessions/<id>/`) with **`.iterate = true`** so Linux does not open an `O_PATH` fd (preventing `EBADF` / `errnoBug` panic on `fsync`).
  - First creation of `owner.lock` / `events.jsonl` uses `dir.createFile(io, name, .{ .exclusive = true, .permissions = .fromMode(0o600), ... })` (since `dirCreateFilePosix` sets only `TRUNC`/`EXCL`, not `O_NOFOLLOW`). Opening existing files uses `dir.openFile(io, name, .{ .follow_symlinks = false, ... })` followed by Linux `statx` (or `fstat`) verification: regular file, `uid == geteuid()`, `nlink == 1`, and `mode & 0o077 == 0`.
  - **Stale atomic temp cleanup:** `createFileAtomic(.replace = true)` can leave 16-hex temp files on `SIGKILL`. On open under exclusive `owner.lock`, ignore/unlink stale temp files (and never let confinement checks reject a session directory because of one).
- **Single-process `O_CLOEXEC` lock contract:** `owner.lock` is opened `O_CLOEXEC` and locked via `lock_file.tryLock(io, .exclusive)` (`false` → `error.Busy`; unsupported fs → `error.LockUnsupported`). Unlike Rust's optional inherited lease fd (`codex_exec.rs:251-253`), children and surviving background services deliberately never inherit `owner.lock`; on hard harness death, Linux `PR_SET_PDEATHSIG(SIGTERM)` signals the direct `codex` leader, and an abandoned `state == .running` session with a free lock recovers conservatively to `state = .uncertain` (`reason = "crashed_owner"`) on next open.
- **Positional append & torn-tail recovery (`events.jsonl`):** On open under `owner.lock`, inspect `stat.size`; if `size > 0` and the final byte is not `'\n'` (torn write from a prior `SIGKILL`), scan back to the last `'\n'` (or `0`) and truncate via `events_file.setLength(io, clean_len)` so future lines never fuse with a partial record. Track offset in memory and append via positional writes (`writePositionalAll`); call `events_file.sync(io)` at checkpoint, identity capture, and outcome settlement.
- **`session.json` schema (`Codec(SessionRecord)`):**
  - `version: u32 = 1`, `id`, `lifecycle: Lifecycle` (`open | closing | closed`), `state: TurnState` (`idle | running | uncertain`), `turn_count: u64`, `provider`, `transport`, `model`, `effort: ?Effort`, `workdir` (canonical), `codex_home` (canonical abs path persisted at start), `native_id: ?[]const u8`, `rollout_relpath: ?[]const u8` (cached relative rollout path after turn 1), `release_confirmed: bool`, `created_at`, `updated_at`, `active_turn: ?ActiveTurn`, `last_outcome: ?LastOutcome`. (No `access` field — sessions never store an access policy.)
- **Failed final checkpoint safety (P0):**
  - During final settlement (`syncEvents` → `writeFileAtomic("session.json")`):
    - If failure occurs **before** `af.replace` runs (write/flush/`file.sync`/`replace` error), `session.json` on disk still holds `state = .running` (which recovers conservatively to `.uncertain`) — safely return `.uncertain` (`resumable = false`).
    - If `af.replace` **succeeded** (publishing `state = .idle`) and only `fsyncDir` failed, attempt one fallback `writeFileAtomic` recording `state = .uncertain`; if that fallback also fails, return `StoreError.CheckpointFailed` so the harness NEVER silently returns `.uncertain` while leaving a resumable `.idle` record on disk.
- **Non-destructive `--close`:** Transitions `open` → `closing`, then:
  - If `native_id == null` (e.g., crash or uncertainty before `thread.started`): skip `codex archive` and persist `lifecycle = .closed`, `release_confirmed = true`.
  - Otherwise run `codex archive` (with neutral cwd fallback) and persist `lifecycle = .closed` with `release_confirmed` + optional `warning`.
  - **Never deletes the session directory or unlinks `owner.lock`.** Re-running `--close` retries archival if `!release_confirmed`, or returns `already_closed = true`.

### 3.5 `zig/src/transport/proc.zig` — In-Process POSIX Process Supervision

- **Single binary, Linux-qualified:** Direct in-process Linux `fork` + `execve` (~180–220 LOC) using raw `std.os.linux.*` syscalls post-fork (no `agent-exec` sidecar binary; avoids Zig `0.17.1` `Threaded.processSpawnPosix`'s exec-error FD/zombie leak bug). Non-Linux platforms compile a minimal stub returning `error.UnsupportedPlatform` (Linux `x86_64` on Bob is the qualified Sprint 0019 target).
- **Verified Zig `0.17.1` Linux syscalls (compile-gated in Wave 0):**
  - `linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOHANG | linux.W.NOWAIT, null)`
  - `linux.wait4(pid, &status_i32, flags, null)` (`status: i32`)
  - `linux.prctl(@intFromEnum(...)` / `@backingInt` — Wave 0 compile-verifies exact `linux.PR.SET_PDEATHSIG` arg type on `0.17.1`)
  - `linux.pidfd_open(pid, 0)`
  - `linux.pipe2(&fds, .{ .CLOEXEC = true })`, `linux.fork()`, `linux.setpgid(0, 0)`, `linux.getppid()`, `linux.chdir`, `linux.execve`, `linux.exit_group(127)`
  - *Exclusive reaping requirement (documented in `proc.zig`):* `WNOWAIT` requires exclusive reaping ownership by `proc.zig`; embedders must not ignore `SIGCHLD`, set `SA_NOCLDWAIT`, or run a competing `waitpid(-1, ...)` reaper. Never signal a PID after `ECHILD`.
- **Complete Linux spawn transaction:**
  1. *Pre-fork (parent):* Reject embedded NULs in `argv`/`envp`/`cwd`; prepare executable candidate paths using parent `PATH` (explicit `/` bypasses `PATH`; never uses child allowlist `PATH`); build `envp` via `Environ.Map.createPosixBlock`; create `stdin`/`stdout`/`stderr` pipes and 8-byte `err_pipe` with `O_CLOEXEC`; capture `parent_pid = linux.getpid()`; mask `SIGINT`/`SIGTERM`/`SIGHUP` across `fork` via `sigprocmask`.
  2. *In child (raw syscalls only — zero alloc/locks/logging):* `setpgid(0, 0)` → `prctl(PR_SET_PDEATHSIG, SIGTERM)` → `if (getppid() != parent_pid) exit_group(127)` → reset `SIGINT`/`SIGTERM`/`SIGHUP`/`SIGPIPE` to `SIG_DFL` and unblock mask → collision-safe `dup2` (relocate any source fd or `err_pipe[1]` on `0..2` to `>= 3` via `F_DUPFD_CLOEXEC` before remapping `0/1/2` so `CLOEXEC` clears on `0..2`) → `chdir(cwd)` → `execve` → on failure write 8-byte `(stage, errno)` to `err_pipe[1]` and `exit_group(127)`.
  3. *Post-fork (parent):* Immediately restore parent signal mask, close child pipe ends, and **install `defer` child cleanup (`terminateGroupAndReap`) before any fallible step (including `pidfd_open`)** so no error path can ever leak a live child or fd!
  4. *Thread-affinity rule:* Linux `PR_SET_PDEATHSIG` is thread-scoped (fires when the spawning OS thread exits) and signals only the direct child leader; spawn, `poll()` loop, and reap execute on the same OS thread.
- **Single event-driven `poll()` loop (zero 20 ms polling, zero spin, cancel-aware `err_pipe`):**
  - Multiplex all fds in one nonblocking `poll()` loop (using `linux.poll` directly rather than `std.posix.poll`'s automatic `EINTR` retry with stale timeout, recomputing the remaining monotonic `.awake` deadline on every iteration and clamping to `std.math.maxInt(i32)` before narrowing):
    1. `err_pipe_fd` (`POLLIN` during startup handshake): stays in the poll set alongside `wake_fd` and `pidfd` until either EOF (`exec_confirmed = true`, fd closed & removed) or 8-byte failure record (`SpawnError`, close pipes, reap child immediately — proves Codex never executed!). Cancel/deadline works even if a child stalls pre-exec.
    2. `stdin_fd` (`POLLOUT`, enabled once `exec_confirmed`): writes prompt bytes nonblockingly, tolerates `EPIPE`, closes & removes on completion. (Zero prompt files on disk.)
    3. `stdout_fd` (`POLLIN`): frames `\n`-terminated lines up to `MAX_EVENT_BYTES` (32 MiB) in one reusable scratch buffer (shrunk back to 64 KiB after lines > 256 KiB), invoking the synchronous provider callback per line.
    4. `stderr_fd` (`POLLIN`): retains bounded `MAX_DIAGNOSTIC_BYTES` (16 KiB) tail while draining.
    5. `wake_fd` (`POLLIN`): 1-byte nonblocking wake pipe written by CLI signal handler or library `CancelHandle.trigger()`; **drain all bytes immediately on wakeup** so it never level-spins.
    6. Optional `stdin_eof_fd` (`POLLIN`/`POLLHUP`): passed only when `--cancel-on-stdin-eof` is active on a verified pipe stdin; **remove from poll set immediately on first fire**.
    7. `pidfd` (`POLLIN`): instant leader-exit notification via `waitid(WNOWAIT)`; **remove `pidfd` from the poll set immediately on first readiness** so the subsequent 5 s post-exit pipe drain never spins 100% CPU!
- **PID-reuse-safe group teardown (`terminateGroupAndReap`, under `io.swapCancelProtection(.blocked)`):**
  - **Abort / cancel / timeout / protocol-error path:** Keep leader unreaped via `WNOWAIT` so `pgid` stays reserved. Send `posix.kill(-pgid, graceful_signal)` (default `SIGTERM`), wait up to `interrupt_grace_ms` (5 s) on `pidfd` (recomputing deadline on `EINTR`), then **unconditionally send `posix.kill(-pgid, .KILL)` even if the leader already exited** (kills any TERM-ignoring grandchild while `pgid` is still pinned!), drain pipes up to `canceled_drain_ms` (100 ms), close pipes, and perform the **single** consuming `linux.wait4(pid, &status, 0, null)` reap.
  - **Normal exit path (`leader exited 0` + `turn.completed`):** Drain remaining stdout/stderr up to `post_exit_drain_ms` (5 s) without killing surviving legitimate background services, close pipes, and perform the single consuming `wait4` reap.

### 3.6 `zig/src/providers/codex_cli.zig` & `zig/src/session.zig`

- **Codex CLI argv (verified against `codex_exec.rs:170-212` and live `codex-cli 0.177.3`):**
  - Base: `codex exec --skip-git-repo-check -C <workdir>`
  - Always pass `--sandbox <mode>` and `-c approval_policy=never` on **both fresh and resume turns**, using that turn's explicitly resolved `Access` (`--access` → `--role` → config `"access"` → `full`; sessions never store or enforce an access policy across turns):
    - `full` → `--sandbox danger-full-access` + `-c approval_policy=never`
    - `workspace` → `--sandbox workspace-write` + `-c approval_policy=never`
    - `read-only` → `--sandbox read-only` + `-c approval_policy=never`
    - *Empirical note (`codex-cli 0.177.3`):* `codex exec ... resume` does not inherit `sandbox_policy` from the rollout JSONL and resets to `read-only` when `--sandbox` is omitted. Always passing each turn's resolved `--sandbox <mode>` + `-c approval_policy=never` explicitly guarantees every invocation runs with the exact permissions resolved for that turn.
  - Always: `--json --model <native_model_id>`
  - Effort (when non-null, validated `Effort` enum): `-c model_reasoning_effort="<effort>"`
  - Schema (when non-null): `--output-schema <session_dir/schema.json>` (0600 temp file unlinked on every exit path)
  - Opening turn: `<harness_args...> -- -`
  - Resume turn: `resume -- <native_id> -` (no opening `harness_args`)
- **Strict allowlisted child env:** Rebuilt from an empty `Environ.Map`: `HOME`, `PATH`, `USER`, `LOGNAME`, `SHELL`, `TMPDIR`, `TERM`, `LANG`, `TZ`, `SSL_CERT_FILE`, `SSL_CERT_DIR`, `HTTP_PROXY`/`http_proxy`, `HTTPS_PROXY`/`https_proxy`, `NO_PROXY`/`no_proxy`, `ALL_PROXY`/`all_proxy`, all `LC_*`, optional `pass_env` (never overriding pinned keys), plus pinned `CODEX_HOME=<canonical_codex_home>` and `AGENT_CALLER=codex`. Same allowlist used for `codex archive`.
- **Unified bounded `std.json.Value` parser & pure protocol `Fold`:**
  - Use one shared bounded `std.json.parseFromSlice(std.json.Value, scratch_arena, slice, .{ .duplicate_field_behavior = .@"error", .allocate = .alloc_if_needed })` helper for inline `--output-schema`, structured-answer validation, and Codex JSONL lines (within a per-line scratch arena reset every line, honoring the 32 MiB line cap). Reject non-UTF-8, partial final line without `\n`, non-object JSONL lines, or missing/empty `"type"`.
  - `Fold` rules (verified against `codex_exec.rs:620-700`):
    1. Exactly one valid UUID `thread.started` (must match retained `native_id` on resume). Triggers immediate durable `session.json` identity checkpoint **before** forwarding the event to observers.
    2. Exactly one `turn.started` after `thread.started` (`accepted = true`).
    3. `item.completed` (`item.type == "agent_message"`, string `item.text`): replaces latest retained answer in dedicated bounded buffer (distinguishing missing answer from empty string).
    4. Exactly one `turn.completed` after `turn.started`: computes `Usage.models[model]` with saturating subtraction `input = input_tokens -| cached_input_tokens`, `cache.read = cached_input_tokens`, `cache.write = cache_write_input_tokens`, `reasoning = reasoning_output_tokens`, `output = output_tokens -| reasoning_output_tokens`, optional `cost_usd`.
    5. `turn.failed` and standalone `error` events: record diagnostic failure message without prematurely aborting — a subsequent `turn.completed` + `exit 0` + rollout still succeeds; if the turn does not complete cleanly, the diagnostic augments the resulting `.uncertain` reason.
    6. Unknown valid JSON event types: preserved verbatim in `events.jsonl` and delivered incrementally to `EventObserver`.
- **Recursive rollout discovery + cached `rollout_relpath` & `codex archive`:**
  - Codex stores rollouts in nested `<codex_home>/sessions/YYYY/MM/DD/rollout-*-<native_id>.jsonl` (`codex_exec.rs:426`).
  - After turn 1 discovers the rollout via recursive walk under `<codex_home>/sessions/`, persist `rollout_relpath` in `session.json`. On resume, check `rollout_relpath` with a single `statx` first, falling back to recursive walk if moved/absent. Snapshot `(size, mtime)` before resume; post-completion requires a new or mutated non-empty rollout (else `.uncertain`).
  - Close runs `codex archive <native_id>` from a neutral safe cwd (`codex_home` fallback if `workdir` was deleted), bounded by timeout; confirms release on exit 0 or if rollout already exists under `<codex_home>/archived_sessions/` (recursive walk).
- **Public `Session` API (`zig/src/session.zig`):**
  ```zig
  pub const TurnOutcome = union(enum) {
      completed: struct { output: []const u8, usage: ?Usage },
      invalid_schema: struct { reason: []const u8 },
      invalid_output: struct { output: []const u8, reason: []const u8, usage: ?Usage },
      failed: struct { reason: []const u8 },
      uncertain: struct { request_id: []const u8, accepted: bool, reason: []const u8 },
  };
  pub const TurnReport = struct {
      arena: std.heap.ArenaAllocator,
      session_id: SessionId,
      native_id: ?NativeId,
      resumable: bool,
      outcome: TurnOutcome,
      pub fn deinit(self: *TurnReport) void;
  };
  pub const CloseReport = struct {
      arena: std.heap.ArenaAllocator,
      session_id: SessionId,
      already_closed: bool,
      release_confirmed: bool,
      warning: ?[]const u8 = null,
      pub fn deinit(self: *CloseReport) void;
  };
  pub const EventObserver = struct {
      context: *anyopaque,
      onEvent: *const fn (ctx: *anyopaque, event: Event) ObserverError!void,
  };
  ```
  - `Store.start`, `Store.resumeSession` (optional `provider`/`model`/`effort`/`workdir` assertions), `Store.closeSession`, `Session.runTurn` (accepts that turn's explicit `access: Access = .full`), `Session.supportsSteering() bool` (`false`), `Session.steer(io, msg) SteerError!void` (`error.Unsupported`), `Session.deinit`.
  - **Settlement invariants (single mutable owner, cancel-protected finalization):**
    1. Pre-dispatch: reject blank prompt (`.failed`); validate inline `output_schema` as single unique-key JSON object (`.invalid_schema`, resumable on resume / closed if fresh); verify rollout exists on resume.
    2. Checkpoint `state = .running` (`fsync` `events.jsonl` + atomic `session.json`) **before** `fork`/`exec`.
    3. Confirmed pre-exec spawn failure (`err_pipe` record before `execve`) → definite `.failed` (returns to `.idle` on resume, `.closed` if fresh).
    4. Once `execve` succeeds:
       - Clean `exit 0` + `thread.started` + `turn.started` + `turn.completed` + answer present + new/mutated non-empty rollout → `.completed` (or `.invalid_output` if `--output-schema` set and answer fails unique-key JSON check), both settling to `state = .idle`, `resumable = true`.
       - **Everything else post-exec** (signal cancel, timeout, `turn.failed`/nonzero exit, truncated stream, missing/unchanged rollout, protocol violation, observer error) → `.uncertain` (`state = .uncertain`, `resumable = false`).
    5. Final checkpoint follows the §3.4 failure contract (never leaves `.idle` on disk while returning `.uncertain`). Clear opening-only `harness_args` after turn completion.

### 3.7 `zig/src/cli/` — Single-Process CLI, Signals & Verified OSC 7501

- **Entrypoint (`cli/main.zig`):** `pub fn main(init: std.process.Init) u8` — single process, no `_turn` re-exec.
- **Flags (`cli/args.zig`):** `zig-clap 0.13.0` (verified in Wave 0; ~120 LOC clean long-flag fallback if `0.17.1` breaks `clap`) with explicit positional count checks.
  - Flags: `--resume <str>`, `--close <str>`, `--output-schema <str>` (inline JSON), `--explain`, `--create-config`, `--timeout <str>`, `-C`/`--workdir <str>`, `--state-dir <str>`, `--provider <Provider>`, `--model <str>`, `--role <str>`, `--effort <str>`, `--access <Access>`, `--router <str>`, `--api-key-env <str>`, `--harness-args <str>`, `--cancel-on-stdin-eof`, `-h`/`--help`, `-v`/`--version`.
  - Mode rules (checked before any I/O, exit `2` on violation): `--create-config` alone; `--explain` with selection flags only (no prompt/resume/close/schema); `--close <id>` with only `--state-dir` and `--timeout`; `--resume <id> <prompt>` accepts `--provider`/`--model`/`--effort`/`--workdir` as assertions and `--access`/`--role` for per-invocation access resolution (identical to fresh: `--access` → `--role` → config `"access"` → `full`, validating role tool filters and access compatibility against the session's transport before dispatch), rejecting fresh-only `--router`/`--api-key-env`/`--harness-args`; fresh mode requires exactly one nonblank prompt.
  - `--cancel-on-stdin-eof`: verifies `stdin.stat(io)` has `kind == .named_pipe` before dispatch (exits `2` if stdin is not a pipe/FIFO so `/dev/null` or regular files never trigger spurious cancellation), then passes `stdin.handle` directly to `proc.zig`'s `poll()` loop.
- **CLI-only signal handler (`cli/signals.zig`):**
  - Opens a nonblocking `O_CLOEXEC` wake pipe. Installs `posix.sigaction` on `SIGINT`, `SIGTERM`, `SIGHUP` with **all three signals masked in `sa_mask`** during handler execution (preventing a concurrent second distinct signal from racing before dispositions are restored), and preserves `Io.Threaded`'s `SIGPIPE` and `SIGIO` handlers.
  - On first signal: stores signal number atomically, writes 1 byte to `wake_fd` (ignoring `EAGAIN`), and restores `SIG_DFL` for **all three** (`SIGINT`, `SIGTERM`, `SIGHUP`) so any second signal — including mixed `SIGINT` → `SIGTERM` — terminates immediately.
  - Uninstalls handlers and closes wake pipe cleanly before exit.
- **Exit codes & precedence:** **`signal (129/130/143) > timeout (124) > outcome`**, where outcomes map to: `0` completed · `1` definite failure · `2` usage/config/preflight/invalid-schema · `3` uncertain · `4` completed invalid output. (An interrupted or timed-out turn settles as `.uncertain` on disk while returning `129`/`130`/`143` or `124`.)
- **Stdout / stderr contract:**
  - Stdout: strictly final answer + `\n` (only if missing), or `--explain` JSON + `\n`, or `--create-config` path + `\n`.
  - Stderr: session ID, state dir, selection summary, diagnostics, and after durable settlement: POSIX shell-quoted continuation command using the actual executable path (`'<exe>' --resume <id> [--access <value>] [--state-dir '<abs>'] '<prompt>'` — echoing `--access <value>` iff `--access` was explicitly passed on that turn, and omitting `--access` when resolved from `--role`, config `"access"`, or built-in `full`) when `resumable`, or close command (`'<exe>' --close <id> [--state-dir '<abs>']`) when `uncertain`. Never repeats user prompt or secrets.
- **Verified OSC 7501 (`cli/rex.zig`, ~40 LOC):**
  - Enabled iff `env.get("REX_BLOCK")` is non-empty AND `std.Io.File.stderr().isTty(io)` returns `true` (probed before turn start; any error treated as disabled without consuming cancellation).
  - Emits exact Superlogical Program Status Protocol v0.4 sequences (best-effort stderr writes; never fails a turn):
    - Dispatch: `\x1b]7501;state=working:app=agent\x1b\\` (sent once; deduplicated)
    - Completed: `\x1b]7501;state=done:app=agent\x1b\\`
    - Failed / uncertain / invalid output / timeout: `\x1b]7501;state=error:app=agent\x1b\\`
    - Signal interruption: `\x1b]7501;state=idle:app=agent\x1b\\`

---

## 4. Three Promises: Ownership and Concurrency

| Promise | Concrete Enforcement |
| --- | --- |
| **1. Allocate by lifetime** | `LoadedConfig`, `Selection`, `Session` metadata, `TurnReport`, and `CloseReport` each own an explicit arena backed by caller `gpa` (never storing self-referential `arena.allocator()` across value moves). Per-line JSONL parsing uses one scratch arena reset every line and one line buffer shrunk back to 64 KiB after any line > 256 KiB. `Codec(T)` result blocks live in the caller's arena; scratch `ExpandableWorkspace` is freed immediately after decode. |
| **2. Communicate by value** | Synchronous `EventObserver` borrows immutable `Event` slices valid only during the callback; `Event.dupe(allocator)` produces an independent value that survives buffer overwrite and turn teardown. `Session` copies `Selection` strings into session-owned storage on `start`; no cross-arena dangling pointers. |
| **3. Join before returning** | Single-threaded `poll()` loop in `transport/proc.zig` eliminates extra I/O worker tasks, thread-cancellation races, and `ConcurrencyUnavailable` half-started cleanup hazards. Child cleanup is armed immediately after `fork`; every spawned child is reaped exactly once under cancel protection before `runTurn` or `archive` returns. Zero leaked fds, zero zombies. |

---

## 5. Edge Cases and Failure Modes

| Hazard | Mitigation |
| --- | --- |
| **Real `~/.agent/config.json` & starter config** | 16-family offline catalog maps `sol` → `gpt-6.2-sol`, `fable` → `claude-fable-5-2`, etc.; `UserConfig` accepts Pi `compaction` and all 5 provider configs without error. |
| **`codec.Map(V)` duplicates, UAF & manual encode** | `max_entries = 256` with length-first check catches `"a"` vs `"\u0061"` on decode AND enforces uniqueness/bounds on encode; diagnostic records `.{ .index = i }` + input byte offset (never freed result-block memory). |
| **Linux `O_PATH` directory `fsync` panic** | All syncable directories opened with `.iterate = true`; shared `writeFileAtomic` always `defer af.deinit(io)`. |
| **Torn `events.jsonl` tail & stale atomic temps** | On open under lock, truncate trailing partial line past last `\n` and ignore/clean stale 16-hex `createFileAtomic` temps. |
| **Failed final checkpoint after `replace(.idle)`** | Pre-`replace` failure leaves `.running` on disk → `.uncertain`; post-`replace` dir-`fsync` failure attempts fallback atomic `.uncertain` or returns `CheckpointFailed`. |
| **Closed std fds (`0..2`) & exec failure leaks** | Relocate colliding pipe/`err_pipe` fds to `>= 3` via `F_DUPFD_CLOEXEC`; multiplex `err_pipe` in `poll()` and arm `defer` child cleanup immediately after `fork` (including `pidfd_open` failure). |
| **`retained-output` / `retained-input` & `poll()` spin** | Drop `pidfd` and `stdin_eof_fd` from poll set immediately on first fire and drain wake byte; bound post-exit pipe drain to 5 s without killing surviving background work on normal exit. |
| **TERM-ignoring grandchild & PID reuse on abort** | `waitid(WNOWAIT)` keeps leader PID/PGID reserved through `SIGTERM` + grace; abort path sends unconditional `kill(-pgid, SIGKILL)` even if leader already exited, then single consuming `wait4` reap. |
| **Nested Codex rollouts & deleted `workdir` at close** | Recursive `<codex_home>/sessions/` walk + cached `rollout_relpath` in `session.json`; `codex archive` falls back to `codex_home` cwd; `native_id == null` closes cleanly with `release_confirmed = true`. |
| **`codex-cli 0.177.3` resume sandbox reset** | `codex exec ... resume` does not inherit `sandbox_policy` from the rollout and resets to `read-only` if `--sandbox` is omitted; every turn (fresh and `--resume`) resolves access per invocation (`--access` → `--role` → config `"access"` → `full`, never stored on sessions) and explicitly passes `--sandbox <mode>` + `-c approval_policy=never`. |
| **Mixed signals & `--effort` / `--harness-args` injection** | `sa_mask` masks all 3 signals during handler before restoring `SIG_DFL` on all 3; `--effort` validated against `Effort` enum; all session-owned Codex flags rejected in long/short/`=` forms. |

---

## 6. Parallel Swarm Implementation Plan

Disjoint-file waves allow parallel swarm workers without merge conflicts. Keep `just zig-watch` running while editing; every wave must pass `just zig-check` before the next wave begins.

```text
Wave 0 (Foundation & Gates)
  ├── Wave 1A (codec.Map) ─────────┬── Wave 2A (config.zig) ───────┐
  ├── Wave 1B (transport/proc.zig) ┼── Wave 2B (store.zig) ────────┼── Wave 3A (session.zig) ── Wave 3B (cli/) ── Wave 3C (Verify & Deliver)
  └── Wave 1C (catalog + fake_codex)┴── Wave 2C (codex_cli.zig) ───┘
```

| Wave / Worker | Disjoint File Ownership | Depends | Exit Gate |
| --- | --- | --- | --- |
| **Wave 0** (`foundation`) | `zig/build.zig`, `zig/build.zig.zon`, move `zig/src/*.zig` → `zig/src/codec/*.zig`, `zig/src/types.zig`, `zig/src/root.zig`, stub `zig/src/cli/main.zig`, stub `zig/tests/helpers/fake_codex.zig` | — | `zig fetch --save=clap` (`16536116`) compiled on `0.17.1` (or fallback documented); `just zig-check`, `just zig-fuzz`, `just zig-bench` green; Wave-0 compile probe verifies `linux.prctl(@backingInt/PR.SET_PDEATHSIG)`, `linux.waitid(.PID, ..., W.NOWAIT, null)`, `linux.pidfd_open`, `linux.statx`. |
| **Wave 1A** (`codec-map`) | `zig/src/codec/{root,meta,decode,encode,schema,layout,diag}.zig`, `zig/tests/codec_map_test.zig`, compile-fail/adversarial/fuzz map cases | Wave 0 | `codec.Map(V)` (`max_entries = 256`) round-trips; duplicate escaped keys rejected on decode; duplicate/over-limit maps rejected on encode; UAF diagnostic poison test passes; `just zig-bench` confirms zero struct fast-path regression. |
| **Wave 1B** (`proc`) | `zig/src/transport/proc.zig`, `zig/tests/proc_test.zig` | Wave 0 | Exec failure returns typed error with 0 zombies/leaks; closed fd `0..2` test passes; `PR_SET_PDEATHSIG` parent-SIGKILL test passes; `TERM`-ignoring grandchild killed by unconditional abort `SIGKILL` within grace + 1 s via `waitid(WNOWAIT)`; 1,000-spawn `/proc/self/fd` stable; wake pipe cancels in `< 50 ms`; `pidfd` drop prevents post-exit CPU spin. |
| **Wave 1C** (`catalog-fixture`) | `zig/src/catalog.zig`, `zig/tests/catalog_test.zig`, `zig/tests/helpers/fake_codex.zig` | Wave 0 | All 16 families verified against `go-catalog.json`; `fake_codex` writes nested `sessions/YYYY/MM/DD/rollout-*-<id>.jsonl` and implements `ok`, `uncertain`, `hang`, `norollout`, `stream`, `retained-output`, `retained-input`, `invalid-answer`, `unchanged-rollout`, `stderr-flood`, `archive-fail`, `partial-line`, `env-probe`. |
| **Wave 2A** (`config`) | `zig/src/config.zig`, `zig/tests/config_test.zig` | Wave 1A, 1C | Decodes `starter-config.json` & real `~/.agent/config.json` shapes; starter round-trips through `Codec(UserConfig)`; 10-way concurrent `--create-config` yields 1 success (`0600` in `0700`); all precedence, `Effort` enum validation, full session-owned `--harness-args` rejections (short/long/`=`), router/tool-filter/access/alias, `--explain`, and `s`/`m`/`h` timeout tests pass. |
| **Wave 2B** (`store`) | `zig/src/store.zig`, `zig/tests/store_test.zig` | Wave 1A | `0700`/`0600` perms, `createFile(.exclusive)` + `openFile(.follow_symlinks = false)` + `statx` UID/`nlink == 1`, real `.iterate = true` dir `fsync` (no `EBADF`), torn `events.jsonl` tail truncation, stale 16-hex atomic-temp cleanup, cross-process `owner.lock` contention & SIGKILL release, final-checkpoint fault tests, `native_id == null` close, non-destructive `closing`/`closed` retry. |
| **Wave 2C** (`codex-provider`) | `zig/src/providers/codex_cli.zig`, `zig/tests/codex_provider_test.zig` | Wave 1A, 1B, 1C | Golden `argv` tests (open/resume × 3 access modes × effort × schema × harness_args); env isolation drops planted secrets; pure `Fold` table tests over bounded `std.json.Value` (valid, standalone `error` + later completion, `turn.failed`, unknown valid/malformed event, duplicate/changed `thread_id`, partial final line, > 32 MiB line, usage floor math); recursive + cached `rollout_relpath` & archive tests. |
| **Wave 3A** (`session`) | `zig/src/session.zig`, `zig/src/root.zig`, `zig/tests/session_test.zig` | Wave 2A, 2B, 2C | Full `Store` + `Session` integration against `fake_codex`: every `TurnOutcome` arm, checkpoint-before-dispatch, identity-before-observation, live `stream` delivery + `Event.dupe` lifetime-after-scratch-reuse check, `retained-input`/`retained-output` bounded exit, `norollout`/`unchanged-rollout` → `uncertain`, failed final checkpoint contract, `supportsSteering() == false` / `steer() == error.Unsupported`, deleted-workdir `close`, 0 leaks. |
| **Wave 3B** (`cli`) | `zig/src/cli/{main,args,signals,rex}.zig`, `zig/tests/cli_test.zig` | Wave 3A | Subprocess CLI tests: byte-exact stdout vs stderr, exit-code precedence (`signal > timeout > outcome`), invalid flag combinations exit 2 with no session dir created, `--explain` creates nothing, inline `--output-schema` (valid/invalid-schema/invalid-output), resume assertions, POSIX-quoted continuation/close commands, `SIGINT`/`SIGTERM`/`SIGHUP` + mixed second-signal fatal test, pipe-only `--cancel-on-stdin-eof`, PTY vs non-PTY OSC 7501 exact bytes. |
| **Wave 3C** (`verify-deliver`) | `README.md` feature grid, `zig/README.md`, `docs/sprints/ledger.yaml`, `docs/chapters/ledger.yaml` | Wave 3B | Full gates + live Codex smoke test recorded (§7), PR opened to `dev` (no Rust rebuild/install). |

---

## 7. Verification and Delivery

### Offline Automated Gates (Required)

1. `just zig-check` — all codec suites + all Sprint 0019 unit, fault-injection, and `fake_codex` integration suites pass in both `Debug` and `ReleaseSafe` with `std.testing.allocator` (0 leaks).
2. `just zig-fuzz` — randomized & adversarial codec suites (including `codec.Map(V)`) pass in `ReleaseSafe`.
3. `just zig-bench` — runs cleanly with no regression on existing struct decode throughput.
4. Descriptor & process hygiene assertions: `/proc/self/fd` stable across 1,000 spawns; zero zombie or orphan processes after `hang`, timeout, and signal tests.

### Opt-In Live Codex Smoke Checklist (Wave 3C, Real `codex` CLI)

1. `agent --explain --provider codex --model sol --access read-only` → prints valid JSON with `gpt-6.2-sol`, `codex-exec`, `read-only`, zero session dirs created.
2. Fresh turn in temp workdir containing a random marker file (`--provider codex --model sol --access read-only`) → stdout contains exact marker; stderr prints `session_...` and valid `--resume` command; `session.json` is `idle` with real UUID `native_id` and cached `rollout_relpath`.
3. Delete marker file, run `--resume <id> --access read-only "Repeat the marker from memory and attempt to write a file"` → verifies retained conversation recall AND confirms resumed `read-only` sandboxing holds.
4. Structured turn with inline `--output-schema` → stdout is valid JSON matching the schema.
5. `agent --close <id>` → exits `0`, `release_confirmed == true`, session directory retained on disk in `closed` state, rollout moved to `archived_sessions/`.

### Delivery Rules (`AGENTS.md`)

- Zig-only changes; do not modify Rust or Go implementations and do not rebuild or replace `~/.local/bin/agent`.
- Update the [README feature grid](../../README.md#implementations-and-features), `zig/README.md`, and sprint ledger status (`done`) on completion.
- Open PR targeting `dev` (`gh pr create --base dev`), stop `just zig-watch`, and remove the task worktree once merged.
