# Sprint 0019 Plan · Gemini Draft (Zig 0.17.1 Vertical Slice 1)

Chapter: [CHAPTER-0002](../../chapters/CHAPTER-0002-headless-zig-harness.md) · Architecture: [zig/docs/architecture-and-libraries.md](../../../inspiration/zig/docs/architecture-and-libraries.md) · Intent: [SPRINT-0019-INTENT.md](SPRINT-0019-INTENT.md)

---

## 1. Verified Zig 0.17.1 & Token-Cache Evidence

Per `zig/README.md#before-each-feature`, we checked the Mission Control token cache (`.agents/token-cache.local.json` → `/home/tyler/src/agent-harness-token-cache`) and verified every runtime API against the pinned Zig `0.17.1` stdlib (`/usr/lib/zig/std/`).

### Token-Cache Worked Examples Checked

| Source | Revision / Path / Lines | What Fits / What Changed for Zig 0.17.1 |
| --- | --- | --- |
| `zig-clap` (`5f5d75deb00d1d8275172533`) | `dd42665b94763d5b50c0e59fd7818a31ee365b7c` · `clap.zig:L69-L109,L630-L692,L743-L850` | `parseParamsComptime`, `clap.parse(clap.Help, &params, parsers, init.minimal.args, .{ .allocator = gpa, .diagnostic = &diag })`, and `res.deinit()` arena ownership fit directly. **Pin `0.13.0` (`1653611`) in `build.zig.zon`** — `main` (`dd42665`) fails on `0.17.1` due to `0.18.0-dev` `b.package`. |
| Zig I/O cancellation examples (`4f63ac2c3095e70f54ab558c`) | `eba231f6a6dd2709f0ea74c2832d0901a0e9836c` · `demo.zig:L9-L87` | Illustrates task cancellation structure, but predates Zig `0.17.1` naming (`io.asyncConcurrent`, `io.cancelRequested()`). In `0.17.1`, use `io.concurrent(...)`, `io.checkCancel()`, `io.swapCancelProtection(.blocked)`, and `future.cancel(io)` / `group.cancel(io)`. |
| Zig I/O queue & select examples (`2772fbd6331506837594ad41`) | `cd3aefdd0acf0613cfc1d5c1cb6ef8ceeb92395a` · `example.zig:L34-L119` | Illustrates `Io.Queue` producer/consumer and timeout racing. In `0.17.1`, `io.select(.{...})` became typed `Io.Select(Union).init(io, &buf)` with `sel.concurrent(.field, fn, args)`, `sel.await()`, and `sel.cancel()` / `sel.cancelDiscard()`. |
| `vercel-labs/fx`, `joelreymont/pz`, `lalinsky/dusty` | Searched current semantic index `README.md` | **Not yet indexed** in the current token-cache snapshot (which covers Sprints 0014–0018 JSON codec research). Not a blocker for Sprint 0019 (`dusty` is deferred; POSIX `fork`/`prctl`/`flock`/`atomic` patterns are verified directly against Zig `0.17.1` stdlib below). |

### Pinned Zig `0.17.1` Stdlib Verification (`/usr/lib/zig/std/`)

1. **`std.process.Init` (`std/process.zig:L31-L58`)**: `pub fn main(init: std.process.Init) !u8` provides `init.io`, `init.gpa`, `init.arena`, `init.environ_map`, and `init.minimal.args` directly.
2. **`std.process.spawn` & `pgid` (`std/process.zig:L383-L464`, `std/Io/Threaded.zig:L15490-L15555,L17650-L17659`)**:
   - `SpawnOptions.pgid = 0` calls `setpgid(0, 0)` on Linux and `POSIX_SPAWN_SETPGROUP` on Darwin.
   - **Critical gap verified**: `Threaded.zig:L15535-L15554` does **NOT** call `prctl(PR_SET_PDEATHSIG, SIGTERM)` on Linux! Therefore `transport/proc.zig` implements a small, zero-alloc-after-fork Linux spawn path (`fork` → `prctl(.SET_PDEATHSIG, @intFromEnum(SIG.TERM))` → `getppid() != parent_pid` race guard → `setpgid(0, 0)` → signal reset → `chdir`/`dup2` → `execve` with `O_CLOEXEC` error pipe), while macOS uses `std.process.spawn(io, .{ .pgid = 0, ... })`.
3. **Cancelable blocking pipe reads & waits (`std/Io/Threaded.zig:L10009-L10064,L15770-L15836`)**:
   - `File.readStreaming` (`readv`) and `Child.wait` (`wait4`) both wrap syscalls in `Syscall.start()`, catch `EINTR`, check cancellation, and return `error.Canceled`.
   - **Design payoff**: No 20ms nonblocking `poll()` loops needed! Stdin writer, stdout JSONL reader, stderr drainer, and process waiter run as concurrent `std.Io` tasks whose blocking syscalls wake immediately on `cancel(io)`.
4. **Cancel protection (`std/Io.zig:L1451-L1487`)**: `const prev = io.swapCancelProtection(.blocked); defer _ = io.swapCancelProtection(prev);` protects child teardown, `session.json` flushing, and lock release from mid-cleanup cancellation.
5. **`Io.Group` & `Io.Select(U)` (`std/Io.zig:L1338-L1432,L1496-L1660`)**:
   - `Select(U)` requires `buffer.len >= num_spawned_tasks` to prevent deadlock during `cancel()` (`Io.zig:L1622-L1624`).
   - `Select.cancel()` returns queued completed results one by one until `null` (Andrew Kelley Example 7 pattern built into stdlib) so allocated results are never leaked on cancellation.
6. **File locking (`std/Io/File.zig:L637-L654`, `std/Io/Threaded.zig:L9640-L9715`)**: `file.tryLock(io, .exclusive)` invokes `flock(fd, LOCK_EX | LOCK_NB)` directly, returning `false` on contention.
7. **Atomic files (`std/Io/Dir.zig:L1877-L1939`, `std/Io/File/Atomic.zig:L1-L86`)**:
   - `--create-config`: `dir.createFileAtomic(io, "config.json", .{ .permissions = .fromMode(0o600), .replace = false })` → write → `af.file.sync(io)` → `af.link(io)` (fails with `error.PathAlreadyExists` if any file/link/dir exists, race-free!).
   - `session.json`: `dir.createFileAtomic(io, "session.json", .{ .permissions = .fromMode(0o600), .replace = true })` → write → `af.file.sync(io)` → `af.replace(io)` + parent dir `fsync`.
8. **POSIX signals & `prctl` (`std/posix.zig:L384,L948,L1296`, `std/os/linux.zig:L3265,L9903`)**: `posix.sigaction`, `posix.kill(-pgid, sig)`, `posix.prctl(.SET_PDEATHSIG, .{@intFromEnum(posix.SIG.TERM)})`, and `linux.fsync(dir.handle)` (or `std.c.fsync` on Darwin) are all available directly without `link_libc = true` on Linux.
9. **Codec capability check (`zig/src/meta.zig:L288-L345`, `zig/src/encode.zig:L64-L115`)**:
   - Current `Codec(T)` supports closed structs, tagged unions, enums, optionals, arrays, slices, and scalars — it does **not** yet have a dynamic-key JSON object map type.
   - Adding a minimal `codec.Map(V)` type to `zig/src/codec/` (~140 LOC across `meta.zig`, `decode.zig`, `encode.zig`, `schema.zig`, `root.zig`) lets `UserConfig` and `Usage.models` decode/encode strictly via `Codec(T)` in a single aligned block with duplicate-key rejection and `Diagnostic` path reporting.

---

## 2. Package Layout & Build Plan

### Directory Layout

```text
zig/
  build.zig                # Exports `codec`, `agent` lib, `agent` exe, `test`, `check`, `fuzz`, `bench`, `bench-compare`
  build.zig.zon            # Pins Hejsil/zig-clap 0.13.0 (1653611); dusty deferred
  src/
    codec/                 # Relocated Sprint 0014-0018 codec + additive `codec.Map(V)`
      root.zig
      meta.zig
      decode.zig
      encode.zig
      schema.zig
      cursor.zig
      number.zig
      layout.zig
      workspace.zig
      diag.zig
    root.zig               # Public `agent` library entrypoint (re-exports types, config, catalog, store, session, proc, codex_cli)
    types.zig              # Shared pure value types (Access, Provider, Transport, Usage, Event, TurnOutcome, SteerResult)
    catalog.zig            # Comptime model catalog (15 families, versions, latest, historical, prefix inference)
    config.zig             # ~/.agent/config.json Codec(UserConfig), --create-config, selection/access/router validation, --explain, parseTimeout
    store.zig              # <state_dir>/sessions/<id>/ (0700): owner.lock (flock), atomic session.json, linear events.jsonl
    transport/
      proc.zig             # pgid=0 + Linux PR_SET_PDEATHSIG(SIGTERM), SIGTERM->grace->SIGKILL+reap, SignalTrap, StdinEofWatcher
    providers/
      codex_cli.zig        # Codex CLI JSONL route: argv/env isolation, streaming JSONL parser, rollout check, archive
    session.zig            # Public Store + Session API (start, resumeSession, runTurn, closeSession, steering seam)
    cli/
      main.zig             # Single-process entrypoint (std.process.Init), signal/deadline/stdin-eof wiring, stdout/stderr formatting
      args.zig             # zig-clap 0.13.0 parameter spec, flag combination validation, help/version text
      rex_osc.zig          # ~40 LOC zero-dep OSC 7501 REX_BLOCK status emitter (throttled, stderr TTY gated)
  tests/
    main.zig               # Existing codec unit/contract tests (unchanged import `@import("codec")`)
    compile_fail.zig       # Existing codec compile-fail tests (updated `codec_root` -> `src/codec/root.zig`)
    fuzz.zig               # Existing codec fuzz tests
    adversarial.zig        # Existing codec adversarial tests
    codec_map_test.zig     # Dedicated unit + adversarial tests for `codec.Map(V)`
    config_test.zig        # Config decoding, --create-config, catalog, selection, --explain, timeout tests
    store_test.zig         # Lock contention, atomic session.json, events.jsonl, symlink/traversal rejection tests
    proc_test.zig          # pgid=0 teardown, PR_SET_PDEATHSIG, signal trap, retained pipe tests
    codex_fixture_test.zig # End-to-end Session + CLI tests against scripted fake codex CLI (all 7 modes)
```

### `zig/build.zig` & `zig/build.zig.zon` Changes

- **`zig/build.zig.zon`**: Add `.clap` dependency pinned to `Hejsil/zig-clap` tag `0.13.0` (`1653611`) via `zig fetch --save`. Keep `.paths` covering `src`, `tests`, `experiments`, `bench.zig`, `bench_compare.zig`. No `dusty`, no `link_libc = true`.
- **`zig/build.zig`**:
  - Update the 4 codec root references (`L41`, `L54`, `L83`, `L122`) from `b.path("src/root.zig")` to `b.path("src/codec/root.zig")`.
  - Expose `agent_mod = b.addModule("agent", .{ .root_source_file = b.path("src/root.zig"), .target = target, .optimize = optimize })` with `agent_mod.addImport("codec", codec_mod)`.
  - Build `agent_exe = b.addExecutable(.{ .name = "agent", .root_module = cli_mod })` where `cli_mod` imports `"agent"`, `"codec"`, and `b.dependency("clap", .{ .target = target, .optimize = optimize }).module("clap")`. Install via `b.installArtifact(agent_exe)` and add a `run` step (`zig build run -- ...`).
  - Add new harness test suites (`test-config`, `test-store`, `test-proc`, `test-codex-fixture`, `test-codec-map`) wired into both `test` (Debug, used by `just zig-watch`) and `check` (Debug + ReleaseSafe, used by `just zig-check`).
  - Pass `build_options` to `codex_fixture_test.zig` containing `agent_exe` path (from `agent_exe.getEmittedBin()`) and `fixture_codex_path` (`../crates/agent-cli/tests/fixtures/codex`) so fixture tests exercise both the public Zig library AND the compiled `agent` executable!

---

## 3. Module Boundaries & Public Zig 0.17.1 Signatures

### 3.1 `zig/src/codec/` Addition: `codec.Map(V)`

```zig
/// Ordered key-value map decoded from a JSON object into Codec(T)'s single aligned block.
/// Rejects duplicate keys (WireError.DuplicateKey) and non-UTF-8 keys.
/// Always requires ExpandableWorkspace (bounds.cells = null).
pub fn Map(comptime V: type) type {
    return struct {
        pub const Entry = struct {
            key: []const u8,
            value: V,
        };
        pub const Value = V;
        pub const __codec_map_marker = {};

        entries: []const Entry = &.{},

        pub fn get(self: @This(), key: []const u8) ?V {
            for (self.entries) |e| if (std.mem.eql(u8, e.key, key)) return e.value;
            return null;
        }

        pub fn len(self: @This()) usize {
            return self.entries.len;
        }
    };
}
```

- **Meta (`meta.zig`)**: Detect `@hasDecl(T, "__codec_map_marker")`; visit `T.Value`; `bounds` is `Bounds.unbounded` (requires `ExpandableWorkspace`, matching unbounded slices); `max_align` includes `@alignOf(T.Entry)`.
- **Pass 1 (`decode.zig`)**: Parse `{ k: v, ... }`, count `n` entries, record `n` in facts, measure key UTF-8 unescaped byte lengths + `n * @sizeOf(Entry)` + each value's buckets.
- **Pass 2 (`decode.zig`)**: Allocate `entries: []Entry` from the bucket cursor, decode each key + value into the single block, check duplicate key against `entries[0..i]` (returning `error.DuplicateKey` with `.{ .field = key }` diagnostic segment). Keep a `max_map_entries` guard or `probe_budget` accounting so adversarial inputs cannot cause quadratic blowup.
- **Encode (`encode.zig`)**: Emit `{` then `"key":<val>` in `entries` slice order then `}`.
- **Schema (`schema.zig`)**: Emit `{"type":"object","additionalProperties":<schema(V)>}`.

### 3.2 `zig/src/types.zig` (Shared Pure Value Types)

```zig
pub const Access = enum {
    full,
    workspace,
    @"read-only",

    pub fn parse(s: []const u8) ?Access;
    pub fn asStr(self: Access) []const u8;
};

pub const Provider = enum {
    codex,
    @"codex-app-server",
    claude,
    agy,
    pi,

    pub fn parse(s: []const u8) ?Provider;
    pub fn asStr(self: Provider) []const u8;
};

pub const Transport = enum {
    @"codex-exec",
    @"codex-app-server",
    claude,
    agy,
    pi,

    pub fn asStr(self: Transport) []const u8;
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

/// Value-owned incremental event delivered to callers (Promise #2).
/// Receiver owns `kind` and `data_json` and frees via `deinit(allocator)`.
pub const Event = struct {
    turn: u64,
    seq: u64,
    ts_rfc3339: [20]u8, // "YYYY-MM-DDTHH:MM:SSZ" fixed inline — zero alloc
    kind: []const u8,
    data_json: []const u8,

    pub fn clone(self: Event, gpa: std.mem.Allocator) std.mem.Allocator.Error!Event;
    pub fn deinit(self: Event, gpa: std.mem.Allocator) void;
};

/// Steering seam reserved for steerable routes (Pi, Claude, Codex app-server, agy).
pub const SteerResult = enum {
    accepted,
    not_ready,
    busy,
    unsupported,
    closed,
    rejected,
};
```

### 3.3 `zig/src/catalog.zig` & `zig/src/config.zig`

```zig
// --- catalog.zig ---
pub const CatalogMember = struct {
    version: []const u8,
    provider: Provider,
    id: []const u8,
    historical: bool = false,
};

pub const CatalogFamily = struct {
    name: []const u8,
    latest: []const u8,
    members: []const CatalogMember,
};

pub const catalog_families: []const CatalogFamily = ...; // Comptime table mirroring crates/agent-harness/catalog/go-catalog.json (15 families)

pub const ResolvedModel = struct {
    provider: Provider,
    native_id: []const u8,
};

pub fn resolveModel(
    name: []const u8,
    explicit_provider: ?Provider,
    aliases: ?codec.Map([]const u8),
) CatalogError!ResolvedModel;
pub fn inferNativeProvider(id: []const u8) ?Provider;
pub fn findFamily(name: []const u8) ?CatalogFamily;

// --- config.zig ---
pub const ToolFilter = struct {
    allow: ?[]const []const u8 = null,
    deny: ?[]const []const u8 = null,
    pub const json_schema = .{ .require_nullable_fields = false };

    pub fn isEmpty(self: ToolFilter) bool;
};

pub const RoleConfig = struct {
    model: ?[]const u8 = null,
    effort: ?[]const u8 = null,
    access: ?[]const u8 = null,
    tools: ?ToolFilter = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const RouterConfig = struct {
    baseURL: ?[]const u8 = null,
    apiKeyEnv: ?[]const u8 = null,
    contextWindow: ?i64 = null,
    maxTokens: ?i64 = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const CompactionConfig = struct {
    enabled: ?bool = null,
    reserveTokens: ?u64 = null,
    keepRecentTokens: ?u64 = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const UserConfig = struct {
    default: ?[]const u8 = null,
    providers: ?codec.Map([]const u8) = null,
    callers: ?codec.Map([]const u8) = null,
    roles: ?codec.Map(RoleConfig) = null,
    aliases: ?codec.Map([]const u8) = null,
    access: ?[]const u8 = null,
    router: ?[]const u8 = null,
    routers: ?codec.Map(RouterConfig) = null,
    compaction: ?CompactionConfig = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const LoadedConfig = struct {
    arena: std.heap.ArenaAllocator,
    value: UserConfig,
    pub fn deinit(self: *LoadedConfig) void;
};

pub const CreateConfigResult = union(enum) {
    created: []const u8,  // caller-owned path
    existing: []const u8, // caller-owned path
};

pub const SelectionRequest = struct {
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    role: ?[]const u8 = null,
    router: ?[]const u8 = null,
    api_key_env: ?[]const u8 = null,
    effort: ?[]const u8 = null,      // present empty "" clears role effort
    access: ?[]const u8 = null,
    harness_args: ?[]const u8 = null,
};

pub const Selection = struct {
    arena: std.heap.ArenaAllocator,
    provider: Provider,
    transport: Transport,
    model: []const u8,
    effort: []const u8,
    source: []const u8,
    effort_source: ?[]const u8,
    role: ?[]const u8,
    caller: []const u8,
    access: Access,
    access_source: []const u8,
    tools: ToolFilter,
    router: ?RouterConfig,
    harness_args: []const []const u8,

    pub fn deinit(self: *Selection) void;
    pub fn writeExplainJson(self: *const Selection, writer: *std.Io.Writer) !void;
};

pub fn loadHomeConfig(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, err_out: *ErrorDetail) ConfigError!LoadedConfig;
pub fn parseConfig(gpa: std.mem.Allocator, bytes: []const u8, err_out: *ErrorDetail) ConfigError!LoadedConfig;
pub fn createStarterConfig(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) CreateConfigError!CreateConfigResult;
pub fn detectCaller(env: *const std.process.Environ.Map) []const u8;
pub fn resolveSelection(gpa: std.mem.Allocator, cfg: *const UserConfig, req: SelectionRequest, caller: []const u8, err_out: *ErrorDetail) SelectionError!Selection;
pub fn splitHarnessArgs(arena: std.mem.Allocator, raw: []const u8) HarnessArgsError![]const []const u8;
pub fn checkNative(sel: *const Selection, err_out: *ErrorDetail) SelectionError!void;

/// Simple explicit duration parser: integer seconds ("300"), "<N>s", "<N>m", "<N>h".
/// Rejects zero, negative, fractional, empty, or overflow (> 24h or u64 ns overflow).
pub fn parseTimeout(raw: []const u8) TimeoutParseError!std.Io.Duration;
```

**Design note on `ErrorDetail`:** Rather than losing diagnostic specificity in a flat Zig error enum, functions that validate user input take an optional `err_out: ?*ErrorDetail` (small fixed buffer or allocator-backed diagnostic message with `Codec(T)` byte offset + JSON path), so CLI stderr and library callers get actionable messages ("`roles["review"].tools` may set allow or deny, not both") while error unions stay crisp and idiomatic.

### 3.4 `zig/src/store.zig` (Single Private Session Directory)

```zig
pub const TurnState = enum { idle, running, uncertain };

pub const NativeState = union(enum) {
    codex_exec: struct {
        thread_id: ?[]const u8 = null,
        codex_home: []const u8,
        pub const json_schema = .{ .require_nullable_fields = false };
    },
    // Future Sprint 0020+ arms: codex_app_server, claude, agy, pi
};

pub const ActiveTurn = struct {
    turn: u64,
    started_at: []const u8,
    has_schema: bool,
};

pub const OutcomeKind = enum { completed, invalid_output, failed, uncertain };

pub const LastOutcome = struct {
    kind: OutcomeKind,
    turn: u64,
    finished_at: []const u8,
    reason: ?[]const u8 = null,
    request_id: ?[]const u8 = null,
    accepted: ?bool = null,
    usage: ?Usage = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const SessionHeader = struct {
    version: u32 = 1,
    id: []const u8,
    provider: Provider,
    transport: Transport,
    model: []const u8,
    effort: []const u8,
    workdir: []const u8,
    access: Access,
    created_at: []const u8,
    updated_at: []const u8,
    state: TurnState,
    closed: bool = false,
    release_confirmed: bool = false,
    turn_count: u64 = 0,
    native: NativeState,
    active_turn: ?ActiveTurn = null,
    last_outcome: ?LastOutcome = null,
    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const SessionHandle = struct {
    dir: std.Io.Dir,
    lock_file: std.Io.File,
    events_file: std.Io.File,
    dir_path: []u8,         // owned
    header_arena: std.heap.ArenaAllocator,
    header: SessionHeader,  // strings owned by header_arena

    pub fn saveHeaderAtomic(self: *SessionHandle, io: std.Io) StoreError!void;
    pub fn appendEvent(self: *SessionHandle, io: std.Io, ev: Event, sync_now: bool) StoreError!void;
    pub fn syncEvents(self: *SessionHandle, io: std.Io) StoreError!void;
    pub fn release(self: *SessionHandle, gpa: std.mem.Allocator, io: std.Io) void;
};

pub fn resolveStateRoot(gpa: std.mem.Allocator, explicit: ?[]const u8, env: *const std.process.Environ.Map) ![]u8;
pub fn generateSessionId(io: std.Io) [40]u8; // "session_" ++ 32 lowercase hex chars
pub fn isValidSessionId(id: []const u8) bool;
pub fn createSession(gpa: std.mem.Allocator, io: std.Io, state_root: []const u8, initial: SessionHeader) StoreError!SessionHandle;
pub fn openLocked(gpa: std.mem.Allocator, io: std.Io, state_root: []const u8, id: []const u8) StoreError!SessionHandle;
```

**On-disk invariants:**
- Directory `<state_root>/sessions/<id>/` created `0700`; `openLocked` opens with `O_NOFOLLOW` + verifies directory kind (rejects symlinks and traversal).
- `owner.lock` opened `0600` (`O_NOFOLLOW`) and locked via `lock_file.tryLock(io, .exclusive)` (`flock(LOCK_EX | LOCK_NB)`). Returns `error.SessionBusy` immediately on contention.
- `saveHeaderAtomic` encodes `SessionHeader` via `Codec(SessionHeader).encode`, writes to `dir.createFileAtomic(io, "session.json", .{ .permissions = .fromMode(0o600), .replace = true })`, calls `af.file.sync(io)`, calls `af.replace(io)`, and `fsync`s `dir.handle`.
- `events.jsonl` is opened `0600` (`O_APPEND | O_CREAT | O_NOFOLLOW`), each line is `{turn,seq,ts,kind,data}` newline-terminated; `syncEvents()` flushes & `fsync`s on identity capture and turn settlement.
- `saveHeaderAtomic` is always executed under `io.swapCancelProtection(.blocked)` during turn settlement/close so an in-flight signal cannot leave `session.json` stuck in `running`.

### 3.5 `zig/src/transport/proc.zig`

```zig
pub const SpawnOptions = struct {
    argv: []const []const u8,
    cwd: []const u8,
    envp: []const [*:0]const u8,   // strict allowlist built by provider; never inherits parent env
    stdin: StdIo = .pipe,
    stdout: StdIo = .pipe,
    stderr: StdIo = .pipe,
    graceful_signal: std.posix.SIG = .TERM,
    interrupt_grace_ms: u32 = 5_000,
    post_exit_drain_ms: u32 = 5_000,
    canceled_drain_ms: u32 = 100,
};

pub const Process = struct {
    pid: ?std.posix.pid_t,         // also pgid because child calls setpgid(0, 0)
    stdin: ?std.Io.File,
    stdout: ?std.Io.File,
    stderr: ?std.Io.File,
    graceful_signal: std.posix.SIG,
    interrupt_grace_ms: u32,

    /// Spawns child in its own process group (pgid = 0).
    /// On Linux: fork + prctl(PR_SET_PDEATHSIG, SIGTERM) + getppid() race check + setpgid(0,0) + signal reset + execve.
    /// On macOS/other POSIX: std.process.spawn(io, .{ .pgid = 0, ... }).
    pub fn spawn(gpa: std.mem.Allocator, io: std.Io, opts: SpawnOptions) SpawnError!Process;

    /// Cancelable wait for child exit. Does NOT kill child if canceled; caller handles teardown.
    pub fn wait(self: *Process, io: std.Io) WaitError!std.process.Child.Term;

    /// Cancel-protected process-group teardown:
    /// kill(-pgid, graceful_signal) -> race wait vs interrupt_grace_ms -> kill(-pgid, SIGKILL) -> uncancelable reap.
    /// Idempotent; safe to call in defer. Guarantees no zombie and no leaked fds.
    pub fn terminateGroupAndReap(self: *Process, io: std.Io) std.process.Child.Term;

    pub fn closeStdin(self: *Process, io: std.Io) void;
    pub fn closePipes(self: *Process, io: std.Io) void;
};

/// POSIX self-pipe signal trap (SIGINT, SIGTERM, SIGHUP).
/// First signal writes signal byte to self-pipe and restores SIG_DFL so a second signal terminates immediately.
pub const SignalTrap = struct {
    read_file: std.Io.File,
    write_fd: std.posix.fd_t,
    prev_int: std.posix.Sigaction,
    prev_term: std.posix.Sigaction,
    prev_hup: std.posix.Sigaction,

    pub fn install() !SignalTrap;
    pub fn wait(self: *SignalTrap, io: std.Io) std.Io.Cancelable!std.posix.SIG;
    pub fn uninstall(self: *SignalTrap, io: std.Io) void;
};

/// Watches stdin for EOF ONLY if stdin is a pipe/FIFO (stat.kind == .named_pipe).
/// Returns cleanly on EOF (caller triggers cancellation); exits on error.Canceled.
pub fn watchPipeStdinEof(io: std.Io) std.Io.Cancelable!bool;
```

**Why Linux `fork` + `prctl` matters:**
We verified `std/Io/Threaded.zig:L15535-L15554` sets `setpgid(0, 0)` but does not call `prctl(PR_SET_PDEATHSIG, SIGTERM)`. On Linux, our ~120 LOC helper resolves `argv[0]` on `PATH` and builds null-terminated `argv`/`envp` in the **parent** before `fork()` (zero allocation in the child!), opens an `O_CLOEXEC` error pipe, forks, calls:
1. `linux.prctl(@intFromEnum(linux.PR.SET_PDEATHSIG), @intFromEnum(posix.SIG.TERM), 0, 0, 0)`
2. `if (linux.getppid() != parent_pid) linux.exit_group(127);` (closes the classic fork/parent-death race!)
3. `linux.setpgid(0, 0)`
4. Reset `SIGINT`/`SIGTERM`/`SIGHUP`/`SIGPIPE` to `SIG_DFL`
5. `chdir(cwd)`, `dup2` stdio pipes (and `/dev/null` for `.ignore`), close extra fds (all pipes opened `O_CLOEXEC`)
6. `linux.execve(exe_path_z, argv_z, envp_z)` — on failure writes `errno` to error pipe and `_exit(127)`.
The parent reads the error pipe (`EOF` means `execve` succeeded; 4 bytes means exact `exec` error).

### 3.6 `zig/src/providers/codex_cli.zig`

```zig
pub const CodexConfig = struct {
    program: []const u8 = "codex",
    codex_home: ?[]const u8 = null,       // override; else env CODEX_HOME, else $HOME/.codex
    pass_env: []const []const u8 = &.{},
    interrupt_grace_ms: u32 = 5_000,
    archive_timeout_ms: u32 = 30_000,
};

pub const TurnCallbacks = struct {
    context: *anyopaque,
    /// Called immediately on `thread.started` BEFORE forwarding further events.
    onIdentity: *const fn (ctx: *anyopaque, thread_id: []const u8) anyerror!void,
    /// Called with each raw JSONL event (kind + verbatim JSON line) as it arrives.
    onRawEvent: *const fn (ctx: *anyopaque, kind: []const u8, data_json: []const u8) anyerror!void,
};

pub const RawTurnResult = union(enum) {
    completed: struct {
        answer_text: []u8,   // owned by caller arena
        usage: Usage,
    },
    failed: struct {
        reason: []u8,
    },
    uncertain: struct {
        request_id: []u8,    // thread_id or "codex-exec"
        accepted: bool,
        reason: []u8,
    },
};

pub fn resolveCodexHome(gpa: std.mem.Allocator, cfg: CodexConfig, workdir: []const u8, env: *const std.process.Environ.Map) ![]u8;
pub fn buildCommandArgs(arena: std.mem.Allocator, params: CommandParams) ![][]const u8;
pub fn buildChildEnv(arena: std.mem.Allocator, parent_env: *const std.process.Environ.Map, codex_home: []const u8, pass_env: []const []const u8) ![][*:0]const u8;
pub fn findRollout(io: std.Io, codex_home: []const u8, thread_id: []const u8, archived: bool) !?RolloutStat;
pub fn runTurn(arena: std.mem.Allocator, io: std.Io, params: RunTurnParams, callbacks: TurnCallbacks) !RawTurnResult;
pub fn archiveThread(gpa: std.mem.Allocator, io: std.Io, cfg: CodexConfig, parent_env: *const std.process.Environ.Map, codex_home: []const u8, thread_id: []const u8, timeout: std.Io.Timeout) ArchiveResult;
```

**Codex CLI Wire Protocol Details (verified against `crates/agent-harness/src/codex_exec.rs` and `fixtures/codex`):**
- **Argv**: `codex exec --skip-git-repo-check -C <workdir>` + (if access set: `--sandbox <danger-full-access|workspace-write|read-only>`) + `--json --model <model>` + (if access set: `-c approval_policy=never`) + (if effort non-empty: `-c model_reasoning_effort="<effort>"`) + (if schema: `--output-schema <tmp_path>`) + (opening only: `harness_args...`, `--`, `-` | resume: `resume`, `--`, `<thread_id>`, `-`).
- **Env allowlist**: `HOME`, `PATH`, `USER`, `LOGNAME`, `SHELL`, `TMPDIR`, `TERM`, `LANG`, `TZ`, `SSL_CERT_FILE`, `SSL_CERT_DIR`, `HTTPS_PROXY`/`https_proxy`, `HTTP_PROXY`/`http_proxy`, `NO_PROXY`/`no_proxy`, `ALL_PROXY`/`all_proxy`, all `LC_*`, `cfg.pass_env`, plus pinned `CODEX_HOME=<codex_home>` and `AGENT_CALLER=codex`.
- **Line framing & JSON parsing**:
  - Read stdout line-by-line up to `MAX_EVENT_BYTES` (32 MiB) into a reusable `ArrayList(u8)` scratch buffer cleared on every iteration. Reject partial final line without `\n`, oversized lines, non-UTF-8, non-JSON-object, or missing/empty string `"type"`.
  - Why NOT closed-object `Codec(T)` for raw Codex stdout lines? Codex CLI legitimately emits unknown event `"type"`s and evolving extra fields on known events, which closed-object `Codec(T)` rejects by design. We use a small, strict single-pass `std.json.Scanner` extractor (~90 LOC) to validate JSON syntax and pull `type`, `thread_id`, `item.{type,text}`, `usage.{input_tokens,cached_input_tokens,cache_write_input_tokens,output_tokens,reasoning_output_tokens}`, `error.message`, and `message`, forwarding the raw JSON line verbatim to `onRawEvent`.
- **State machine**:
  1. `thread.started`: once only, valid UUID (`isNativeId`), must match expected `thread_id` on resume; immediately calls `onIdentity` (durably updates `session.json` before any further events!).
  2. `turn.started`: requires `thread.started`, once only; marks `accepted = true`.
  3. `item.completed`: when `item.type == "agent_message"` and `item.text` is string, saves latest `answer_text` (owning copy).
  4. `turn.completed`: requires `turn.started`, once only; computes `Usage` (`input = satSub(input_tokens, cached_input_tokens)`, `cache.read = cached_input_tokens`, `cache.write = cache_write_input_tokens`, `reasoning = reasoning_output_tokens`, `output = satSub(output_tokens, reasoning_output_tokens)`).
  5. `turn.failed` / `error`: records native error string.
- **Concurrent I/O orchestration inside `runTurn` (`Io.Group` / `Io.Select`)**:
  - Four bounded concurrent tasks inside a single structured scope (joined unconditionally before `runTurn` returns — Promise #3!):
    1. **Stdin writer**: streams prompt bytes + closes stdin pipe; tolerates `error.BrokenPipe`.
    2. **Stderr drainer**: reads until EOF, retaining first `MAX_DIAGNOSTIC_BYTES` (16 KiB) and draining the rest so the child never blocks on a full stderr buffer.
    3. **Stdout reader**: parses JSONL lines incrementally and invokes `onIdentity` / `onRawEvent` live *before* the process exits (`stream` mode!). On protocol/callback error or premature EOF without completion, signals local abort.
    4. **Supervisor / waiter**: races `proc.wait(io)` against optional deadline timer and local abort / external `std.Io` cancellation. On abort/cancel/timeout: runs `proc.terminateGroupAndReap(io)` under cancel protection, then cancels stdin/stdout/stderr tasks after `canceled_drain_ms` (100ms). On normal exit: waits up to `post_exit_drain_ms` (5s) for stdout/stderr readers to reach EOF naturally, then cancels any descendant-held pipe readers (`retained-input` / `retained-output`) and joins all 4 tasks!
- **Rollout check**:
  - Resume pre-check: `findRollout(io, codex_home, thread_id, false)` must return non-null before spawn (else pre-dispatch `.failed`).
  - Post-completion check: after exit 0 + `turn.completed`, `findRollout` must find a non-empty rollout whose `(size, mtime)` differs from the pre-dispatch snapshot — otherwise return `.uncertain` (`accepted = true`).

### 3.7 `zig/src/session.zig` (Public Session API)

```zig
pub const StoreConfig = struct {
    state_root: []const u8,
    codex: codex_cli.CodexConfig = .{},
};

pub const Store = struct {
    config: StoreConfig,

    pub fn init(config: StoreConfig) Store;

    pub fn start(
        self: *const Store,
        gpa: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        req: StartRequest,
    ) StartError!Session;

    pub fn resumeSession(
        self: *const Store,
        gpa: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        req: ResumeRequest,
    ) ResumeError!Session;

    pub fn closeSession(
        self: *const Store,
        gpa: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        req: CloseRequest,
    ) CloseError!CloseReport;
};

pub const StartRequest = struct {
    selection: *const config.Selection,
    workdir: []const u8,
};

pub const ResumeRequest = struct {
    session_id: []const u8,
    assert_provider: ?Provider = null,
    assert_model: ?[]const u8 = null,
    assert_effort: ?[]const u8 = null,
    assert_workdir: ?[]const u8 = null,
    access_override: ?Access = null, // one-shot for this turn only
};

pub const TurnRequest = struct {
    prompt: []const u8,
    output_schema: ?[]const u8 = null,
    timeout: std.Io.Timeout = .none,
};

/// Value-copying observer interface.
/// Each Event passed to `onEvent` owns its own freshly allocated bytes (copied before
/// the producer reuses its line buffer). If the sink wants to retain the event past
/// the callback, it moves/clones it; otherwise Session frees it after the callback,
/// OR callers use `BoundedEventChannel` for async cross-task consumption.
pub const EventObserver = struct {
    context: *anyopaque,
    onEvent: *const fn (ctx: *anyopaque, event: Event) anyerror!void,
};

/// Optional bounded queue adapter (Promise #2 & #3) with byte cap and stalled-reader grace.
pub const BoundedEventChannel = struct {
    queue: std.Io.Queue(Event),
    max_bytes: usize = 4 * 1024 * 1024,
    stalled_grace_ms: u32 = 2_000,
    // push() copies Event by value, blocks if full, aborts if stalled past grace after cancel.
    // drainAndFree(gpa) cleans up any unread events on close/cancel (Example 7 guarantee).
};

pub const TurnOutcome = union(enum) {
    completed: struct {
        output: []const u8,    // raw text if no schema; validated JSON if schema set
        usage: ?Usage,
    },
    invalid_schema: struct {
        reason: []const u8,
    },
    invalid_output: struct {
        output: []const u8,
        reason: []const u8,
        usage: ?Usage,
    },
    failed: struct {
        reason: []const u8,
    },
    uncertain: struct {
        request_id: []const u8,
        accepted: bool,
        reason: []const u8,
    },
};

pub const TurnReport = struct {
    arena: std.heap.ArenaAllocator,
    session_id: []const u8,
    native_id: ?[]const u8,
    resumable: bool,
    outcome: TurnOutcome,
    detach_error: ?[]const u8 = null,

    pub fn deinit(self: *TurnReport) void;
};

pub const CloseReport = struct {
    arena: std.heap.ArenaAllocator,
    session_id: []const u8,
    already_closed: bool,
    release_confirmed: bool,
    warning: ?[]const u8 = null,

    pub fn deinit(self: *CloseReport) void;
};

pub const Session = struct {
    store: *const Store,
    handle: store.SessionHandle,
    is_fresh: bool,
    effective_access: ?Access,         // full/workspace/read-only on fresh; null on plain resume
    harness_args: []const []const u8,  // fresh opening turn only

    pub fn id(self: *const Session) []const u8;
    pub fn dirPath(self: *const Session) []const u8;
    pub fn header(self: *const Session) *const store.SessionHeader;

    /// Steering capability seam (deferred to first steerable route).
    pub fn supportsSteering(self: *const Session) bool; // false for codex-exec
    pub fn steer(self: *Session, io: std.Io, message: []const u8) SteerResult; // returns .unsupported

    pub fn runTurn(
        self: *Session,
        gpa: std.mem.Allocator,
        io: std.Io,
        env: *const std.process.Environ.Map,
        req: TurnRequest,
        observer: ?EventObserver,
    ) TurnReport;

    pub fn deinit(self: *Session, gpa: std.mem.Allocator, io: std.Io) void;
};
```

**Turn Settlement State Machine (`Session.runTurn`):**
1. **Pre-dispatch validation**:
   - Reject blank prompt → `.failed`.
   - If `output_schema` is non-empty, validate it parses as a single JSON object (no trailing bytes, valid UTF-8) → on failure return `.invalid_schema` (`resumable = !self.is_fresh`; if fresh, mark `closed = true`).
   - Check `io.checkCancel()` → if already canceled, return `.failed` (`resumable = !self.is_fresh`; if fresh, mark `closed = true`).
   - If resuming, verify rollout exists → if missing, return `.failed` (`resumable = false`).
2. **Checkpoint-before-dispatch**:
   - Increment `turn = header.turn_count + 1`, set `header.state = .running`, `header.active_turn = .{ ... }`, call `handle.saveHeaderAtomic(io)` (`fsync`). If checkpoint fails, abort before spawn (`resumable = !self.is_fresh`).
3. **Dispatch & live observation**:
   - `onIdentity`: updates `header.native.codex_exec.thread_id`, calls `handle.saveHeaderAtomic(io)` (`fsync`) BEFORE returning so `thread.started` is durable prior to forwarding!
   - `onRawEvent`: constructs owned `Event` (copying `kind` and `data_json`), appends to `events.jsonl` via `handle.appendEvent(io, ev, is_milestone)`, then passes copied `Event` to `observer` (if any) and frees temporary copy.
4. **Cancel-protected outcome persistence** (`io.swapCancelProtection(.blocked)`):
   - Sync `events.jsonl`.
   - On `.completed`:
     - If `output_schema != null`, validate answer is a single valid JSON value with recursively unique keys. If invalid → outcome `.invalid_output`, `state = .idle`, `resumable = true`.
     - If valid → outcome `.completed`, `state = .idle`, `resumable = true`.
   - On `.uncertain`: `state = .uncertain`, `resumable = false` (blocks future `--resume`, directs `--close`).
   - On `.failed`: if `is_fresh` and `native.thread_id == null` → `closed = true`, `state = .idle`, `resumable = false`; if `native.thread_id != null` → `state = .uncertain`, `resumable = false` (never guess whether native thread accepted work!).
   - Persist `last_outcome`, clear `active_turn`, update `turn_count`, `saveHeaderAtomic(io)`. If the **final checkpoint write itself fails**, promote a `.completed` outcome to `.uncertain` (`resumable = false`)!

### 3.8 `zig/src/cli/` (`main.zig`, `args.zig`, `rex_osc.zig`)

- **`args.zig`**: Uses `clap.parseParamsComptime` + `clap.parse(clap.Help, &params, clap.parsers.default, init.minimal.args, .{ .allocator = gpa, .diagnostic = &diag })`.
  - Clean modes (mutually exclusive):
    - Help / empty args → print help, exit 0
    - `--version` → print `agent <version> (zig 0.17.1)`, exit 0
    - `--create-config` → must be alone
    - `--explain` → selection flags only, no prompt/resume/close/schema
    - `--close <id>` → only `--state-dir` and `--timeout` allowed
    - `--resume <id> <prompt>` → rejects fresh-only flags (`--role`, `--router`, `--api-key-env`, `--harness-args`)
    - Fresh `<prompt>` → requires nonblank prompt
  - Rejects unknown flags and invalid `--timeout` cleanly with exit code 2.
- **`main.zig`**:
  - Ignores `SIGPIPE` (`posix.sigaction(.PIPE, &.{ .handler = .{ .handler = posix.SIG.IGN }, ... }, null)`).
  - Installs `proc.SignalTrap` and (when `--cancel-on-stdin-eof` is passed) spawns `watchPipeStdinEof` alongside the turn inside a structured `Io.Select` (buffer size 3: `.turn`, `.signal`, `.stdin_eof`).
  - When `.signal` or `.stdin_eof` fires first, cancels the `.turn` future and drains/joins the `TurnReport` cleanly (never leaks the report or skips cancel-protected persistence!).
  - **Stdout**: only final answer + `\n` (or `--explain` JSON + `\n`, or `--create-config` line + `\n`).
  - **Stderr**: session ID, state dir, fresh selection summary (`provider`, `transport`, `model`, `access`), diagnostics/warnings, and:
    - If `report.resumable`: POSIX shell-quoted continuation command (`agent --resume <id> [--state-dir '<dir>'] '<prompt>'`).
    - If `report.outcome == .uncertain`: explicit advice to inspect/close with `agent --close <id>` and start a fresh session.
- **`rex_osc.zig` (~40 LOC)**:
  - Enabled iff `env.get("REX_BLOCK")` is non-empty AND `std.Io.File.stderr().isTty(io)` is true.
  - Emits `\x1b]7501;program_status=<state>\x07` (`working` on turn start, throttled ≥250ms on progress events, immediate `done` or `error` on turn exit). Zero Rex dependency; writes are best-effort and never fail a turn.

---

## 4. Ownership, Lifetimes & Three Promises Compliance

| Promise | Concrete Enforcement in Sprint 0019 |
| --- | --- |
| **1. Allocate by lifetime** | `LoadedConfig`, `Selection`, `SessionHandle.header`, `TurnReport`, and `CloseReport` each own a dedicated `ArenaAllocator` backed by caller `gpa`. One `deinit()` frees the entire object graph deterministically. Per-line JSONL parsing reuses one scratch `ArrayList(u8)` reset (`clearRetainingCapacity()`) per line, bounded to `MAX_EVENT_BYTES` (and shrunk back to 64 KiB if a single giant line > 256 KiB occurs, preventing retained RSS bloat!). |
| **2. Communicate by value** | `Event` copies `kind` and `data_json` out of the stdout line buffer before invoking observers or enqueuing into `BoundedEventChannel`; `ts_rfc3339` is inline `[20]u8`. `BoundedEventChannel` enforces a hard byte cap (`max_bytes`) and never aliases producer scratch buffers. `SessionHandle` has one exclusive owner guarded by OS `flock`. |
| **3. Join before returning** | Every concurrent construct (`Io.Group`, `Io.Select`, `SignalTrap` watcher, stdin/stdout/stderr/waiter tasks in `codex_cli.runTurn`) cancels and joins ALL spawned tasks on every normal, error, timeout, and signal exit path before any stack state, pipe fd, or arena is released. `Io.Select` buffers are sized `>= task_count` and drained via `while (sel.cancel()) |late| late.deinit(gpa)` so late-arriving owned values are freed exactly once. |

---

## 5. Edge Cases & Failure Modes

| Hazard | Mitigation |
| --- | --- |
| **Real `~/.agent/config.json` compatibility** | All optional top-level/nested keys have `require_nullable_fields = false` + `codec.Map(V)` for `providers`/`callers`/`roles`/`aliases`/`routers`, plus optional `compaction`. Tested directly against `starter-config.json` and real config shapes. |
| **Concurrent `--create-config` or dangling symlink at `~/.agent/config.json`** | `dir.createFileAtomic(..., .{ .permissions = .fromMode(0o600), .replace = false })` + `af.link(io)` fails atomically with `PathAlreadyExists` on any existing regular file, dir, or dangling symlink; never overwrites. |
| **Concurrent `--resume` or `--close` on same session** | `owner.lock` nonblocking `flock(LOCK_EX \| LOCK_NB)` immediately returns `error.SessionBusy` without mutating `session.json` or `events.jsonl`. |
| **Crash/SIGKILL mid-turn** | `session.json` was checkpointed `state = .running` + `fsync` before spawn. Next `resumeSession` sees `state != .idle` and refuses continuation (`error.SessionPending` / `SessionUncertain`), directing `--close`. Never replays an unresolved turn. |
| **Final checkpoint write failure after completed turn** | Caught under cancel protection; outcome is promoted to `.uncertain` (`resumable = false`) rather than falsely claiming durable completion. |
| **Double signal (`SIGINT`/`SIGTERM`/`SIGHUP`)** | First signal triggers self-pipe wakeup → cooperative `std.Io` cancel → cancel-protected group teardown + `session.json` flush. Handler immediately restores `SIG_DFL` so a second signal terminates immediately. |
| **Parent killed with `SIGKILL` (Linux)** | Child runs `prctl(PR_SET_PDEATHSIG, SIGTERM)` + `getppid() != parent_pid` check immediately after `fork()`, ensuring orphan prevention even on hard parent crash. |
| **Descendant holds stdin/stdout/stderr open (`retained-input` / `retained-output`)** | Stdin writer tolerates `BrokenPipe` and is canceled on child exit; stdout/stderr readers drain up to `post_exit_drain_ms` (5s normal / 100ms canceled) after `waitpid` returns, then are canceled via `std.Io` syscall interruption and joined. |
| **Child writes to broken pipe / parent writes to dead child stdin** | CLI sets `SIGPIPE = SIG_IGN` at startup (reset to `SIG_DFL` in children after `fork`). |
| **Missing or unchanged Codex rollout (`norollout`)** | Pre-dispatch rollout `(size, mtime)` snapshot compared against post-exit rollout; missing, empty, or unchanged rollout returns `.uncertain`. |
| **Deleted workdir before `--close`** | `archiveThread` runs `codex archive <id>` with `cwd = codex_home` (or `/`), never failing because the user deleted the original project directory. |
| **Credential leakage into child `codex`** | `buildChildEnv` clears env completely and only forwards `DEFAULT_ENV` + `LC_*` + `pass_env` + `CODEX_HOME` + `AGENT_CALLER=codex`. Verified by `PLANTED_SECRET` / `ANTHROPIC_*` leak check in fixture tests. |
| **Oversized or partial JSONL line from Codex** | Framed with hard 32 MiB cap (`MAX_EVENT_BYTES`) and required `\n` terminator; violation triggers local abort + group teardown + `.uncertain`. |
| **Symlink / path traversal in session ID** | `isValidSessionId` strictly requires `session_` + 32 lowercase hex chars; `openLocked` opens session dir and `owner.lock` with `O_NOFOLLOW`. |
| **Temp `--output-schema` file leak** | Written `0600` inside session dir (`.schema-<turn>.json`) and deleted via `defer` under cancel protection on every exit path. |

---

## 6. File-by-File Work Breakdown (Swarm-Ready Parallel Waves)

### Wave 0 — Foundation & Shared Contracts (Single Author, lands first)
- **Owns**: `zig/src/codec/*`, `zig/src/types.zig`, `zig/src/root.zig` (exports), `zig/build.zig`, `zig/build.zig.zon`, `zig/tests/codec_map_test.zig`, `zig/README.md` (link updates).
- **Tasks**:
  1. Move 10 codec files to `zig/src/codec/`; update 4 paths in `zig/build.zig`.
  2. Implement `codec.Map(V)` + unit/adversarial/compile-fail tests in `zig/tests/codec_map_test.zig`.
  3. Pin `Hejsil/zig-clap` `0.13.0` (`1653611`) in `zig/build.zig.zon`.
  4. Define `zig/src/types.zig` and wire `agent` lib + `agent` exe + test steps in `zig/build.zig`.
- **Gate**: `just zig-check`, `just zig-fuzz`, `just zig-bench` all green.

### Wave 1 — Core Subsystems (4 Parallel Authors, Disjoint Files)
- **Author A (Config & Catalog)** — owns `zig/src/catalog.zig`, `zig/src/config.zig`, `zig/tests/config_test.zig`:
  - Comptime 15-family model catalog + prefix inference + alias validation.
  - `Codec(UserConfig)` decoding (including optional `compaction`), `--create-config` atomic `0600`, `detectCaller`, `resolveSelection`, `splitHarnessArgs`, `checkNative`, `writeExplainJson`, `parseTimeout`.
- **Author B (Private Session Store)** — owns `zig/src/store.zig`, `zig/tests/store_test.zig`:
  - State root resolution, CSPRNG `session_<32hex>`, `O_NOFOLLOW` + `0700` dir, `flock` `owner.lock`, atomic `Codec(SessionHeader)` `session.json` + dir `fsync`, linear `events.jsonl` append/sync.
- **Author C (Process & Signal Transport)** — owns `zig/src/transport/proc.zig`, `zig/tests/proc_test.zig`:
  - Linux `fork`+`PR_SET_PDEATHSIG(SIGTERM)`+`setpgid(0,0)`+error-pipe / macOS `std.process.spawn(.pgid=0)`, cancel-protected `SIGTERM`→grace→`SIGKILL`+reap, `SignalTrap` self-pipe (first signal cancels, second restores `SIG_DFL`), `watchPipeStdinEof`.
- **Author D (Codex CLI Route)** — owns `zig/src/providers/codex_cli.zig` (+ unit tests inside or `zig/tests/codex_cli_test.zig`):
  - `resolveCodexHome`, `buildCommandArgs`, `buildChildEnv` (allowlist), streaming JSONL scanner/state machine, rollout recursive scanner, concurrent stdin/stdout/stderr/waiter orchestration on `transport/proc.zig`, `archiveThread`. (Integrates with Author C's `proc.zig` signature locked in Wave 0/contract.)

### Wave 2 — Session API, CLI & Integration (2 Parallel Authors after Wave 1 merges)
- **Author E (Public Session API)** — owns `zig/src/session.zig`, `zig/src/root.zig` (final wiring):
  - `Store` (`start`, `resumeSession`, `closeSession`), `Session` (`runTurn`, `supportsSteering`, `steer`, `deinit`), `BoundedEventChannel`, schema JSON pre-check & unique-key output check, checkpoint-before-dispatch & cancel-protected outcome settlement.
- **Author F (Single-Process CLI & Fixture Suite)** — owns `zig/src/cli/args.zig`, `zig/src/cli/rex_osc.zig`, `zig/src/cli/main.zig`, `zig/tests/codex_fixture_test.zig`:
  - `zig-clap` `0.13.0` CLI flags & mode validation, single-process signal/timeout/stdin-eof supervision, stdout/stderr formatting + POSIX-quoted continuation command, OSC 7501 `REX_BLOCK` seam, and comprehensive end-to-end fixture suite.

---

## 7. Verification & Test Plan

### 7.1 Automated Offline Checks (Wired into `just zig-check`, Debug + ReleaseSafe, 0 Leaks)

Every test uses `std.testing.allocator` (catching every heap leak) and `std.testing.io` (where applicable):

1. **Codec regression + `codec.Map(V)` (`just zig-check`, `just zig-fuzz`, `just zig-bench`)**:
   - All existing Sprint 0018 unit, compile-fail, fuzz, adversarial, and fixture tests pass unmodified.
   - `codec_map_test.zig`: empty map, nested map of structs, escaped keys, duplicate key rejection with exact `Diagnostic` path, wrong value type, `writeSchema` `additionalProperties`, round-trip encode/decode, zero leaks on mid-parse errors.
2. **Config & Selection (`config_test.zig`)**:
   - Decode `crates/agent-cli/tests/fixtures/cli/starter-config.json` and configs with optional `compaction` block.
   - Reject unknown keys, duplicate keys, top-level `null`, invalid access, `allow`+`deny` both set, invalid router URL/scheme/env/limits, invalid alias targets, historical bare `flash`/`pro`.
   - `--create-config`: creates `0700` dir + `0600` file; second call returns `.existing` without modifying file; dangling symlink returns `.existing` without overwriting.
   - Selection precedence: explicit → role → provider → caller (`AGENT_CALLER` vs `CLAUDECODE`/`CODEX_THREAD_ID` conflict) → default.
   - Pre-launch rejection: `workspace` rejected on `claude`/`agy`/`pi`; tool filters rejected on `codex`; reserved `--harness-args` rejected (`--json`, `--model`, `--sandbox`, `-C`, `--`, `resume`, `fork`, `review`, `-c approval_policy=...`).
   - `--explain` JSON shape & field order; `parseTimeout` valid (`300`, `300s`, `20m`, `1h`) and invalid (`0`, `0s`, `-5s`, `1.5m`, `abc`, overflow).
3. **Store (`store_test.zig`)**:
   - Private modes (`0700` dir, `0600` files); `isValidSessionId` rejects bad lengths, uppercase, `..`, `/`.
   - Symlinked session dir or `owner.lock` rejected (`O_NOFOLLOW`).
   - Second `openLocked` while first holds `owner.lock` returns `error.SessionBusy`; succeeds immediately after first releases.
   - Atomic `session.json` round-trip across `idle` / `running` / `uncertain` states; `events.jsonl` linear append & read-back.
4. **Process & Signal Transport (`proc_test.zig`)**:
   - Child runs in own process group (`pgid == child_pid != parent_pgid`).
   - `terminateGroupAndReap` kills both child and grandchild (`sleep`) cleanly; child trapping `SIGTERM` is killed by `SIGKILL` after short grace (e.g., 150ms in test) and reaped (no zombie in `/proc/<pid>`).
   - Linux `PR_SET_PDEATHSIG` verification: spawn helper parent that spawns grandchild via `proc.spawn`, `SIGKILL` helper parent, verify grandchild receives `SIGTERM` and exits.
   - `SignalTrap`: sending `SIGTERM` to self wakes `trap.wait(io)` with `.TERM` and restores `SIG_DFL`.
   - `watchPipeStdinEof`: triggers on closed pipe, returns `false` immediately on `/dev/null` / regular file.
5. **Fake Codex CLI Fixture Suite (`codex_fixture_test.zig`)**:
   Exercises both the public `agent` Zig library AND the compiled `agent` CLI against `crates/agent-cli/tests/fixtures/codex` across all 7 modes:
   - **`ok` lifecycle**: start → verify `session.json` (`state == .idle`, `native.codex_exec.thread_id`), stdout answer, stderr continuation command, `events.jsonl`, zero credential leaks (`PLANTED_SECRET`, `ANTHROPIC_API_KEY` absent) → resume → verify same `thread_id`, retained rollout updated → `--close` → verify `release_confirmed == true`, rollout moved to `archived_sessions/`, subsequent `--resume` fails `SessionClosed`.
   - **Access & `--output-schema`**: verify `full`/`workspace`/`read-only` argv (`--sandbox`, `-c approval_policy=never`), omitted access on plain resume sends no sandbox override, `--output-schema` passes temp file and deletes it on exit; malformed schema rejected pre-dispatch (`.invalid_schema`); non-JSON answer with schema returns `.invalid_output` while keeping session resumable.
   - **`stream` mode**: observer creates `$CODEX_HOME/observed` upon seeing `thread.started` / `turn.started`; verifies `$CODEX_HOME/streamed == "yes"` (proving incremental delivery *before* process exits and value ownership across buffer reuse).
   - **`uncertain` mode**: exits 1 after `turn.started` → `TurnOutcome.uncertain` (`accepted == true`), `session.json` marked `state == .uncertain`, `resumable == false`, stderr directs `--close`, subsequent `--resume` rejected.
   - **`norollout` mode**: exits 0 without rollout file → `TurnOutcome.uncertain`, `resumable == false`.
   - **`hang` mode**: cancel via short `--timeout 1s` AND via `SIGTERM` to `agent` CLI → verifies child + nested `tool` PIDs from `$CODEX_HOME/pids` both terminate promptly, `$CODEX_HOME/interrupts` recorded, `session.json` updated cleanly (never stuck `running`), `owner.lock` released.
   - **`retained-input` & `retained-output` modes**: descendant `sleep 15` holds stdin or stdout/stderr open → turn completes cleanly well under 15s (bounded drain), no hang, no leaked worker threads.
   - **Busy lock contention**: hold `owner.lock` from test harness, invoke `agent --resume <id>` → immediate busy failure without corrupting `session.json`.
   - **OSC 7501 seam**: unit test `rex_osc.zig` writer output when `REX_BLOCK` is set + simulated TTY flag (emits `working` → `done`/`error`, throttles intermediate bursts, emits nothing when `REX_BLOCK` unset or non-TTY).

### 7.2 Live Smoke Test (Manual / Opt-in on Bob with Real `codex` Login)

Using the compiled Zig `agent` binary (`zig/zig-out/bin/agent`) against a temporary `--state-dir` and scratch `--workdir`:
1. `agent --explain --provider codex --model sol` → verify valid JSON with `"transport":"codex-exec"`.
2. Start a turn reading a random marker file → verify marker on stdout, session ID + continuation command on stderr, `session.json` has valid UUID `thread_id`.
3. Delete marker file, run printed `--resume <id>` command asking to recall the marker from memory → verify exact recall and unchanged `thread_id`.
4. Run `agent --close <id>` → verify confirmed release (`codex archive` succeeded) and subsequent `--resume` rejected.
5. Verify zero orphan `codex` processes and zero stray temp files in `<state_dir>/sessions/<id>/`.
