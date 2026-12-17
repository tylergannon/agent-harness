# SPRINT-0019 · Vertical Slice 1 — A retained Codex conversation in Zig

| | |
|---|---|
| Chapter | [CHAPTER-0002 · The headless Zig harness](../chapters/CHAPTER-0002-headless-zig-harness.md) |
| Status | Draft |
| Implementation | Zig 0.17.1 |
| Development host | Bob, `x86_64-linux` |
| Secondary target | macOS `arm64` |
| Starting revision | `9a2ed3b` |
| Predecessor | Sprint 0018 · Clean-sheet generated Zig JSON codec |

## 1. Goals, Scope, and Deliberate Deferrals

### Goal

A user can build the Zig `agent` executable, select a Codex model through their existing home configuration, run a prompt, observe progress, receive an answer, resume the same native conversation in another invocation, and close it safely.

A Zig program can perform the same operations through `@import("agent")` without depending on CLI parsing, terminal state, or global signal handlers.

The sprint establishes the ownership, persistence, cancellation, and provider boundaries that subsequent routes will use.

### End-to-end demonstration

```sh
agent --create-config

agent --explain --provider codex --model sol --access read-only

agent --provider codex --model sol \
    --access read-only \
    --workdir . \
    --timeout 20m \
    "Read README.md and summarize the project."

agent --resume session_0123456789abcdef0123456789abcdef \
    "Which implementation is currently leading?"

agent --close session_0123456789abcdef0123456789abcdef
```

A structured turn also works.

```sh
agent --provider codex --model sol \
    --access read-only \
    --output-schema '{"type":"object","properties":{"language":{"type":"string"}},"required":["language"],"additionalProperties":false}' \
    "Return the leading implementation language."
```

### Included

| Area | Deliverable |
|---|---|
| Build | Preserved `codec` module, public `agent` module, installed executable, pinned `zig-clap` |
| Configuration | Existing home configuration, private creation, model selection, validation, explanation |
| Persistence | Exclusive session ownership, atomic checkpoints, append-only event history |
| Processes | Isolated process groups, cooperative cancellation, deadline enforcement, teardown and reap |
| Session library | Start, resume, close, incremental observation, typed outcomes, usage and native identity |
| Provider | Direct Codex `exec --json`, continuation and rollout archival |
| CLI | Single-process command, structured output, usable continuation instructions, Rex status |
| Qualification | Offline fixtures, failure injection, allocator checks, live Codex demonstration |

### Deliberate deferrals

| Deferred capability | Delivery boundary |
|---|---|
| `steer.sock`, steering receipts and `agent steer` | First steerable provider |
| `lalinsky/dusty` | First HTTP, SSE or WebSocket route |
| Workflow API, `Scope`, typed turns, `fan_out` | Subsequent workflow sprint |
| Compiled sprint planner | Workflow consumer sprint |
| Codex app-server | Dedicated transport and recovery sprint |
| Claude Code | Dedicated native route |
| Antigravity | Dedicated native route |
| Embedded Pi execution, tools and compaction | Embedded Pi sprint |
| Fork | First provider supporting native or local branching |
| Arbitrary local JSON Schema evaluation | Separate decision if provider enforcement proves insufficient |
| Migration of Go or Rust session stores | Outside the chapter |
| Distributed CLI replacement and release qualification | Independent Zig release work |

Pi configuration is accepted and validated now so existing configuration files remain usable.

The direct Codex route has no live steering or fork capability. It creates no socket, exposes no fake steering receipt, and starts no steering worker.

## 2. Architecture & Concrete Zig 0.17.1 Public API Signatures

### 2.1 Module layout

```text
zig/
  .zigversion
  build.zig
  build.zig.zon
  README.md
  src/
    root.zig                  public agent exports
    types.zig                 shared public value types
    config.zig                home configuration and selection
    catalog.zig               offline model catalog
    config/
      decode.zig              dynamic-key object adaptation
      starter.json            private starter configuration
    store.zig                 session ownership and checkpoints
    store/
      files.zig               private and atomic file operations
    transport/
      proc.zig                child and process-group supervision
      linux_exec.zig          Linux-only native exec launcher
      posix.zig               narrow OS operations
    session.zig               public session operations
    providers/
      codex_cli.zig           Codex adapter
      codex_jsonl.zig         bounded Codex event decoder
      rollout.zig             native rollout discovery
    cli/
      main.zig                process entry point
      args.zig                zig-clap declarations and validation
      run.zig                 command execution and rendering
      signals.zig             CLI signal bridge
      rex.zig                 OSC 7501
    codec/
      root.zig
      cursor.zig
      decode.zig
      diag.zig
      encode.zig
      layout.zig
      meta.zig
      number.zig
      schema.zig
      workspace.zig
  tests/
    ...                       existing codec suites
    agent.zig                 public library integration
    config.zig
    store.zig
    proc.zig
    codex.zig
    cli.zig
    fixtures/
      codex/
      config/
      sessions/
    helpers/
      fake_codex.zig
      process_tree.zig
      lock_holder.zig
```

Keep provider implementation details out of the public module. The public dependencies flow in one direction.

```text
cli ────────────────► agent
                       │
                  session.zig
                   /   |    \
              config  store  codex_cli
                 │      │       │
              catalog   │    transport/proc
                 │      │       │
                 └──────┴───────┘
                     types
                       │
                     codec
```

`types.zig` contains shared data contracts. It imports neither session management nor providers. The first route uses direct function calls and a small capability record. There is no provider registry, plugin system, or generalized workflow scheduler.

### 2.2 Build and dependency changes

Move the existing ten codec files together. Preserve their relative imports and public behavior.

Update all four existing codec-root references in `zig/build.zig`.

| Current line | Purpose |
|---|---|
| 41 | Exported `codec` module |
| 54 | Compile-fail test `codec_root` |
| 83 | Debug and ReleaseSafe check modules |
| 122 | ReleaseSafe fuzz module |

All point to `src/codec/root.zig`.

Preserve every existing test and benchmark import of `@import("codec")`. Keep the fixture module, compile-fail subprocesses, independent optimization modes, and benchmark comparison working.

Add the public library and executable using the existing build conventions.

```zig
const codec_mod = b.addModule("codec", .{
    .root_source_file = b.path("src/codec/root.zig"),
    .target = target,
    .optimize = optimize,
});

const agent_mod = b.addModule("agent", .{
    .root_source_file = b.path("src/root.zig"),
    .target = target,
    .optimize = optimize,
});
agent_mod.addImport("codec", codec_mod);

const clap = b.dependency("clap", .{
    .target = target,
    .optimize = optimize,
});

const cli_mod = b.createModule(.{
    .root_source_file = b.path("src/cli/main.zig"),
    .target = target,
    .optimize = optimize,
});
cli_mod.addImport("agent", agent_mod);
cli_mod.addImport("clap", clap.module("clap"));

const exe = b.addExecutable(.{
    .name = "agent",
    .root_module = cli_mod,
});
b.installArtifact(exe);
```

Build and install the Linux-only exec launcher alongside `agent`. Expose its artifact to downstream consumers and integration tests so they can supply its absolute path. Section 2.6 explains its purpose.

Keep `clap` confined to the CLI. The public library and codec remain independent of argument parsing.

Pin the following dependency in `zig/build.zig.zon`.

| Property | Value |
|---|---|
| Package | `Hejsil/zig-clap` |
| Tag | `0.13.0` |
| Full commit | `16536116d63546662a96e7b8d6111334704206dc` |
| Dependency name | `clap` |
| Module name | `clap` |
| URL | `https://github.com/Hejsil/zig-clap/archive/16536116d63546662a96e7b8d6111334704206dc.tar.gz` |

Generate the package hash with the pinned compiler during implementation.

```sh
cd zig
zig fetch --save https://github.com/Hejsil/zig-clap/archive/16536116d63546662a96e7b8d6111334704206dc.tar.gz
```

Commit the compiler-generated `.hash`. Preserve the project fingerprint, version and minimum Zig version. Verify `.paths` includes all sources, embedded configuration, benchmarks and test fixtures.

The package hash was not generated during this read-only planning pass. The full Git commit and upstream module declarations were verified independently.

Extend `test` and `check` with the new library, executable and fixture suites. Build private mode-specific modules inside the existing Debug/ReleaseSafe loop. Keep `fuzz`, `bench`, and `bench-compare` behavior intact.

A first build may populate the Zig dependency cache. All ordinary checks must subsequently work offline.

### 2.3 Shared public types

The following signatures define the implementation contract. Supporting declarations may be split across files without changing the public imports.

```zig
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

pub const Access = enum {
    full,
    workspace,
    @"read-only",
};

pub const Provider = enum {
    codex,
    @"codex-app-server",
    claude,
    agy,
    pi,
};

pub const Transport = enum {
    @"codex-exec",
    @"codex-app-server",
    claude,
    agy,
    pi,
};

pub const Effort = enum {
    none,
    minimal,
    low,
    medium,
    high,
    xhigh,
    max,
};

pub const Capabilities = struct {
    resume_session: bool,
    fork: bool,
    steer: bool,
    output_schema: bool,
};

pub const SessionId = [40]u8;
pub const NativeId = [36]u8;

pub const Usage = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    reasoning_tokens: ?u64 = null,
    cache_read_tokens: ?u64 = null,
    cache_write_tokens: ?u64 = null,
    cost_usd: ?f64 = null,
};

pub const Cancel = struct {
    requested: std.atomic.Value(bool) = .init(false),

    pub fn request(self: *Cancel) void {
        self.requested.store(true, .release);
    }

    pub fn isRequested(self: *const Cancel) bool {
        return self.requested.load(.acquire);
    }
};

pub const Control = struct {
    cancel: ?*const Cancel = null,
    deadline: ?Io.Clock.Timestamp = null,
    cancel_on_eof: ?Io.File = null,
};
```

Session IDs consist of `session_` followed by 32 lowercase hexadecimal characters. Generate 16 bytes with `io.randomSecure` and encode them as lowercase hex. Reject malformed IDs before filesystem access.

Native IDs must match the UUID-shaped Codex thread identifier. Keep them distinct from local session IDs.

Represent IDs as strings in wire DTOs. The codec treats fixed byte arrays as JSON arrays and byte slices as JSON strings. Conversion between validated public IDs and wire strings must be explicit.

Use absolute `.awake` deadlines throughout an operation. A relative timeout is converted once at the outer boundary.

### 2.4 Configuration

#### Public interface

```zig
pub const Request = struct {
    provider: ?Provider = null,
    model: ?[]const u8 = null,
    role: ?[]const u8 = null,
    effort: ?Effort = null,
    access: ?Access = null,
    workdir: ?[]const u8 = null,
};

pub const Source = enum {
    explicit,
    role,
    provider,
    caller,
    config,
    builtin,
    native,
};

pub const Selection = struct {
    provider: Provider,
    transport: Transport,
    model: []const u8,
    effort: ?Effort,
    access: Access,
    workdir: []const u8,
    role: ?[]const u8,
    provider_source: Source,
    model_source: Source,
    effort_source: Source,
    access_source: Source,
    alias: ?[]const u8,
};

pub const ConfigError = error{
    MissingHome,
    InvalidConfig,
    InvalidName,
    InvalidAlias,
    InvalidRouter,
    InvalidCompaction,
    UnknownRole,
    MissingModel,
    ProviderConflict,
    UnsupportedProvider,
    UnsupportedAccess,
    UnsupportedTools,
    UnsupportedEffort,
    InvalidWorkdir,
    ExistingConfig,
    InvalidTimeout,
    ConfigIo,
} || Allocator.Error || Io.Cancelable;

pub fn load(
    io: Io,
    allocator: Allocator,
    home: []const u8,
    diagnostic: *Diagnostic,
) ConfigError!Config;

pub fn create(
    io: Io,
    home: []const u8,
) ConfigError!void;

pub fn resolve(
    io: Io,
    allocator: Allocator,
    config: *const Config,
    request: Request,
    caller: Caller,
    diagnostic: *Diagnostic,
) ConfigError!Selection;

pub fn explain(
    writer: *Io.Writer,
    selection: Selection,
) codec.EncodeError!void;

pub fn parseTimeout(
    text: []const u8,
) error{InvalidTimeout}!Io.Duration;
```

`load` and `resolve` allocate into a caller-owned configuration or operation arena. They return plain values. Document that those values remain valid until the caller releases that arena.

`Diagnostic` records the operation, source field, optional codec diagnostic and underlying I/O error. Preserve useful filesystem context without exposing configuration contents or credentials.

#### Wire format

The existing home file uses dynamically named objects.

```json
{
  "default": "sol",
  "providers": {
    "codex": "sol",
    "codex-app-server": "sol",
    "claude": "sonnet",
    "agy": "gemini-4-neon-low",
    "pi": "deepseek-flash"
  },
  "callers": {
    "claude": "sol",
    "codex": "opus"
  },
  "roles": {
    "reviewer": {
      "model": "sol",
      "effort": "high",
      "access": "read-only"
    },
    "editor": {
      "model": "sonnet",
      "tools": {
        "deny": ["Bash"]
      }
    }
  },
  "aliases": {},
  "router": "diffusion",
  "routers": {
    "diffusion": {
      "baseURL": "https://router.diffusion.io/v1",
      "apiKeyEnv": "DIFFUSION_API_KEY"
    }
  },
  "access": "workspace",
  "compaction": {
    "enabled": true,
    "reserveTokens": 16384,
    "keepRecentTokens": 20000,
    "modelOverrides": {}
  }
}
```

The checked home file contains the first seven top-level sections. The proposed `compaction` placement adopts the existing Pi settings vocabulary. Freeze that placement in a Zig configuration fixture during Wave 0. The repository currently documents the compaction values without establishing a complete Zig home-file contract for them.

Support arbitrary role, alias, router and model-override names. Do not constrain them to a hard-coded list of examples.

```zig
fn Named(comptime T: type) type {
    return struct {
        name: []const u8,
        value: T,
    };
}

pub const ToolFilter = struct {
    allow: ?[]const []const u8 = null,
    deny: ?[]const []const u8 = null,

    pub const json_schema = .{
        .require_nullable_fields = false,
    };
};

pub const Role = struct {
    model: ?[]const u8 = null,
    effort: ?Effort = null,
    access: ?Access = null,
    tools: ?ToolFilter = null,

    pub const json_schema = .{
        .require_nullable_fields = false,
    };
};

pub const Router = struct {
    baseURL: []const u8,
    apiKeyEnv: ?[]const u8 = null,
    contextWindow: ?i64 = null,
    maxTokens: ?i64 = null,

    pub const json_schema = .{
        .require_nullable_fields = false,
    };
};

pub const Config = struct {
    default: ?[]const u8 = null,
    providers: []const Named([]const u8) = &.{},
    callers: []const Named([]const u8) = &.{},
    roles: []const Named(Role) = &.{},
    aliases: []const Named([]const u8) = &.{},
    router: ?[]const u8 = null,
    routers: []const Named(Router) = &.{},
    access: ?Access = null,
    compaction: Compaction = .{},
};
```

#### Dynamic-key decoding

Sprint 0018's `Codec(T)` supports closed objects and slices. It does not provide a generic JSON object-map shape.

Keep the codec unchanged for this sprint.

Implement a small configuration-only adapter in `config/decode.zig`.

1. Limit configuration input to 1 MiB.
2. Use `std.json.Scanner.initCompleteInput` to identify object members and complete value spans.
3. Decode top-level scalar values and each dynamically named entry through `Codec(T)`.
4. Decode role, router, tool-filter and compaction bodies through their typed codecs.
5. Use `decodeWithWorkspace` with a reusable `ExpandableWorkspace(usize)` wherever the value shape requires expandable storage.
6. Store dynamic entries in ordinary slices of `Named(T)`. Linear lookup is sufficient for home configuration.
7. Reject duplicate decoded names, unknown keys, trailing data, invalid UTF-8, invalid types and malformed JSON.
8. Prefix codec diagnostics with the enclosing section and dynamic member name.

Detect duplicate names after JSON unescaping. `"reviewer"` and `"\u0072eviewer"` identify the same member.

Use the scanner only for framing dynamic objects. Keep typed validation and ordinary JSON contracts in the landed codec.

#### Validation

- A missing configuration file produces an empty configuration.
- An absent or empty `HOME` produces `MissingHome`.
- Reject whitespace-containing model identifiers, invalid names and embedded NUL.
- Validate all five provider names even though only Codex CLI can dispatch.
- Accept configurable caller defaults for `claude` and `codex`.
- Validate role access, effort and tool filters. Preserve the distinction between an absent list and an explicitly empty list.
- Reject simultaneous `tools.allow` and `tools.deny`.
- Validate provider-compatible native model pins. Reject alias chains.
- Validate router URLs, API-key environment-variable names, context limits and router references.
- Permit HTTPS endpoints and HTTP on literal loopback hosts. Reject embedded credentials, query strings and fragments.
- Validate nonnegative compaction limits and optional per-model overrides. Defaults are enabled, 16,384 reserve tokens and 20,000 recent tokens.
- Never read router credentials while loading configuration or explaining a selection.

#### Model catalog and resolution

Use the existing offline model data in `crates/agent-harness/catalog/go-catalog.json` as product evidence. Establish one shared, versioned catalog source or a reproducible Zig projection with an equality test. Avoid a manually maintained second catalog.

Resolve models in this order.

1. Explicit `--model`.
2. Selected role's model.
3. Explicit provider's configured default.
4. Recognized caller's configured default.
5. Global `default`.

An explicitly requested provider without its needed default is an error. A missing role is an error.

Recognize explicit `AGENT_CALLER` values and the documented Claude/Codex caller markers. Keep detection confined to the CLI. The library receives a `Caller` value and performs no environment sniffing.

Resolve family aliases, versioned aliases and native IDs using the offline catalog. A configured pin applies only to the unversioned family. Reject ambiguous native IDs without explicit routing, conflicting providers and unavailable historical aliases.

Map `codex` to `codex-exec`.

Resolve effort from explicit choice, role, then native default. Codex accepts the documented effort vocabulary. Preserve absence so the adapter can omit the setting.

Resolve fresh access from explicit choice, role, configuration, then `full`.

Reject tool filters for Codex. Reject every unsupported execution route before creating a session or spawning a child. Valid configuration for deferred routes must remain loadable.

#### Private configuration creation

`--create-config` runs alone.

Use the existing starter configuration fixture as the product baseline. Preserve the default model, caller defaults, provider defaults, sprint roles and diffusion profile.

Create `~/.agent` privately if absent. Publish a synced `0600` file using `Dir.createFileAtomic` and `File.Atomic.link`. Refuse existing files, directories, symlinks and competing creators.

Sync the containing directory after successful publication.

#### Explain contract

`--explain` runs fresh selection and capability checks without dispatch or session creation. Emit one declaration-order JSON object through `Codec(Explanation)`.

```json
{
  "provider": "codex",
  "transport": "codex-exec",
  "model": "gpt-6.2-sol",
  "effort": "high",
  "access": "read-only",
  "workdir": "/project",
  "role": "reviewer",
  "sources": {
    "provider": "native",
    "model": "role",
    "effort": "role",
    "access": "role"
  },
  "capabilities": {
    "resume_session": true,
    "fork": false,
    "steer": false,
    "output_schema": true
  }
}
```

Report the relevant setting path on failure. Never emit credentials, native argument vectors or unrelated configuration.

#### Timeout grammar

```text
timeout = positive_decimal_integer [ "s" | "m" ]
```

Accept `300`, `300s` and `20m`. Default to 20 minutes.

Reject zero, signs, fractions, spaces, compound durations, unknown suffixes and arithmetic overflow. Check multiplication before calling `Io.Duration.fromSeconds`.

### 2.5 Session store

#### Layout

```text
~/.agent/
  config.json                          0600
  sessions/                            0700
    session_<32 lowercase hex>/        0700
      owner.lock                       0600
      session.json                     0600
      events.jsonl                     0600
```

Temporary schema and atomic-publication files may exist during an operation. No additional permanent per-turn tree is created.

Resolve state root from `--state-dir`, `AGENT_STATE_DIR`, then `~/.agent`. Resolve the configuration independently from `HOME`.

#### Store interface

```zig
pub const TurnState = enum {
    idle,
    running,
    uncertain,
};

pub const Lifecycle = enum {
    open,
    closing,
    closed,
};

pub const StoreError = error{
    InvalidId,
    NotFound,
    Busy,
    Closed,
    Pending,
    Conflict,
    CorruptCheckpoint,
    UnsafePath,
    InvalidPermissions,
    LockUnsupported,
    StoreIo,
    CheckpointFailed,
    EventWriteFailed,
} || Allocator.Error || Io.Cancelable;

pub const Store = struct {
    root: []const u8,

    pub fn create(
        self: Store,
        io: Io,
        allocator: Allocator,
        initial: Initial,
    ) StoreError!Lease;

    pub fn acquire(
        self: Store,
        io: Io,
        allocator: Allocator,
        id: SessionId,
    ) StoreError!Lease;
};

pub const Lease = struct {
    dir: Io.Dir,
    lock: Io.File,
    events: Io.File,
    record: Record,

    pub fn checkpoint(
        self: *Lease,
        io: Io,
        record: Record,
    ) StoreError!void;

    pub fn append(
        self: *Lease,
        io: Io,
        event: StoredEvent,
    ) StoreError!void;

    pub fn deinit(self: *Lease, io: Io) void;
};
```

A `Lease` is an exclusive resource owner. Pass it by pointer after acquisition. Release it exactly once.

The public API never exposes a raw lock descriptor or a mutable record.

#### Checkpoint contract

```json
{
  "version": 1,
  "id": "session_0123456789abcdef0123456789abcdef",
  "lifecycle": "open",
  "state": "running",
  "turn": 2,
  "provider": "codex",
  "transport": "codex-exec",
  "model": "gpt-6.2-sol",
  "effort": "high",
  "access": "read-only",
  "workdir": "/project",
  "native_home": "/home/user/.codex",
  "native_id": "00000000-0000-4000-8000-000000000001",
  "accepted": false,
  "last_event": 15,
  "last_outcome": null
}
```

Use `Codec(Record)` for reads and writes. Include a format version, monotonically increasing turn number, lifecycle, delivery state, stable selection, native identity and the most recent settled outcome.

Keep request and outcome details in the linear event history. The checkpoint contains enough information to determine continuation eligibility without replaying the entire history.

`last_outcome` records the outcome kind, turn, usage, native identity, persisted answer or answer-event reference, and any cleanup diagnostic.

#### Ownership and file safety

- Open directories relative to already opened directory handles.
- Reject symlink traversal within the owned state hierarchy.
- Create directories with `.fromMode(0o700)` and files with `.fromMode(0o600)`.
- Verify regular-file kind, ownership, link count and private permissions before using existing mutable files.
- Open existing lock files without truncation or symlink following.
- Use `lock.tryLock(io, .exclusive)`. Return `Busy` immediately on contention.
- Treat unsupported locking as an error.
- Never delete or replace `owner.lock` during normal operation.
- Retain the lock through provider teardown, event finalization and checkpoint publication.

Keep file-and-directory permission changes local to owned paths. A custom state root must never cause unrelated parent directories to be chmodded.

#### Atomic writes

Use the same-directory atomic publication interface.

```zig
var atomic = try dir.createFileAtomic(io, "session.json", .{
    .permissions = .fromMode(0o600),
    .replace = true,
});
defer atomic.deinit(io);

try atomic.file.writeStreamingAll(io, encoded);
try atomic.file.sync(io);
try atomic.replace(io);
try syncDirectory(dir);
```

Implement `syncDirectory` in `store/files.zig` using the verified native directory descriptor and filesystem sync operation. Open directories requiring sync with `.iterate = true` on Linux so the descriptor supports `fsync`.

For config creation use `.replace = false` and `atomic.link(io)`.

Report errors from write, file sync, publication and directory sync separately. If publication succeeded but directory sync failed, retain a persistence warning and refuse to report a cleanly settled turn.

#### Event history

Use a closed tagged union with `type` first.

```json
{"type":"turn_intent","turn":2,"seq":14,"prompt":"Continue","schema":null}
{"type":"thread_started","turn":2,"seq":15,"native_id":"00000000-0000-4000-8000-000000000001"}
{"type":"turn_started","turn":2,"seq":16}
{"type":"text","turn":2,"seq":17,"text":"The Zig implementation leads."}
{"type":"completed","turn":2,"seq":18,"answer":"The Zig implementation leads.","usage":null}
```

Include typed tool progress, bounded diagnostics, native events and distinct failure outcomes.

Write one encoded line plus newline per event. Only the lease owner appends. Obtain the existing file length once under lock and advance a checked offset with `File.writePositionalAll`.

Sync identity, acceptance and terminal events at their durability boundaries. Normal progress can be buffered in bounded batches, with a flush before terminal settlement.

#### Transaction ordering

| Step | Required durable effect |
|---|---|
| 1 | Complete configuration, workspace, schema and route preflight |
| 2 | Acquire the exclusive lease |
| 3 | Append and sync turn intent |
| 4 | Atomically persist `running` with incremented turn number |
| 5 | Recheck cancellation and deadline |
| 6 | Dispatch the provider |
| 7 | Persist native identity before exposing its event |
| 8 | Persist provider acceptance when `turn.started` arrives |
| 9 | Collect completion evidence and reap the child |
| 10 | Append and sync the terminal outcome |
| 11 | Atomically publish `idle` or `uncertain` |
| 12 | Release ownership and return the report |

No provider dispatch occurs before step 4. No continuation is permitted before step 11 succeeds.

#### Recovery

| Observed state | Action |
|---|---|
| `idle`, open, valid native identity and rollout | Permit continuation |
| `running`, lease still held | Return `Busy` |
| `running`, lease acquired after interruption | Persist `uncertain`, refuse dispatch |
| `uncertain` | Refuse resume, permit explicit close |
| `closing` | Retry close only |
| `closed` | Return the stored close result |
| Missing or invalid checkpoint | Return a typed error without repair-by-guessing |
| Damaged event tail | Preserve evidence, refuse automatic continuation if settlement cannot be established |

A changed rollout alone cannot establish the final outcome of an interrupted assignment. Sprint 0019 performs no automatic replay or speculative reconciliation.

### 2.6 Process transport

#### Interface

```zig
pub const ProcessError = error{
    InvalidExecutable,
    LauncherUnavailable,
    LaunchFailed,
    ParentDeathSetupFailed,
    PipeFailed,
    ProcessGroupFailed,
    DeadlineExceeded,
    ObserverFailed,
    ProtocolFailed,
    ReapFailed,
} || Allocator.Error || Io.Cancelable;

pub const Options = struct {
    argv: []const []const u8,
    cwd: []const u8,
    environ: *const std.process.Environ.Map,
    input: []const u8,
    control: Control,
    grace: Io.Duration = .fromSeconds(5),
    launcher_path: ?[]const u8 = null,
};

pub const Sink = struct {
    context: *anyopaque,
    stdout: *const fn (*anyopaque, []const u8) SinkError!void,
    stderr: *const fn (*anyopaque, []const u8) SinkError!void,
};

pub const SinkError = error{
    ProtocolFailed,
    ObserverFailed,
    PersistenceFailed,
    OutOfMemory,
};

pub const Exit = struct {
    term: std.process.Child.Term,
    submitted: bool,
    interrupted: bool,
    input_complete: bool,
    diagnostic: []const u8,
};

pub fn run(
    io: Io,
    allocator: Allocator,
    options: Options,
    sink: Sink,
) ProcessError!Exit;
```

Keep transport concerned with bytes, process lifetime and interruption. Codex protocol interpretation belongs to the provider.

The implementation must retain launch and submission evidence on every failure path. Use an internal execution record, passed by pointer, so an error return cannot erase whether dispatch was attempted.

#### Supervision model

Use `std.process.spawn` with `std.Io` and explicit pipes.

```zig
var child = try std.process.spawn(io, .{
    .argv = argv,
    .cwd = .{ .path = cwd },
    .environ_map = environ,
    .stdin = .pipe,
    .stdout = .pipe,
    .stderr = .pipe,
    .pgid = 0,
});
```

Use one supervisor as the sole owner of `Child`, its PID, parent pipe ends and termination state.

For this subprocess-based route, a bounded POSIX readiness loop is sufficient. Multiplex writable child stdin, readable stdout, readable stderr, optional caller stdin and cancellation state. Keep the library's scheduling policy independent of application callbacks.

- Set the parent pipe ends to nonblocking mode through the narrow POSIX adapter.
- Write prompt bytes incrementally and close the child stdin exactly once.
- Drain stdout and stderr fairly.
- Treat `POLLHUP` as an opportunity to drain remaining bytes.
- Check cancellation and the absolute deadline between bounded batches.
- Bound each wait by the remaining deadline and a maximum cancellation interval of 20 ms.
- Observe child termination without consuming the wait status until teardown is complete.
- Reap through one final protected `Child.wait(io)`.

The readiness loop handles subprocess pipes only. It introduces no command-file polling or background steering infrastructure.

Where pipe handles are closed manually, clear the matching optional `Child` field before its final wait. Preserve ownership of every open handle on setup failure.

#### Linux parent-death handling

Zig 0.17.1 `std.process.SpawnOptions` contains `pgid` and descriptor inheritance. It exposes no post-fork callback, parent-death field or safe arbitrary child initialization hook.

Implement a small Linux-only executable, `agent-exec`, in `transport/linux_exec.zig`.

```text
agent
  └── agent-exec <expected-parent-pid> <status-fd> -- codex ...
          └── exec replacement in the same PID → codex ...
```

The launcher performs these operations.

1. Parse the expected parent PID, startup-status descriptor and provider argv.
2. Mark the status descriptor close-on-exec.
3. Install `PR_SET_PDEATHSIG` with `SIGTERM`.
4. Immediately compare `getppid()` with the expected parent.
5. Abort if the parent has already disappeared.
6. Restore appropriate signal dispositions and mask for the native executable.
7. Replace the launcher image with the intended provider using `std.process.replace`.
8. Report any setup or replacement error through the startup-status descriptor.

The parent creates the status pipe with close-on-exec and passes only the intended writer using `SpawnOptions.inherit_files`. It closes its own writer immediately after spawn.

An explicit launcher failure before provider execution is definite. Unexpected startup-pipe closure without sufficient execution evidence remains conservative. Never infer a successful turn from launcher status.

The launcher contains no configuration resolution, session logic, prompt processing, signal supervision or CLI re-entry. After replacement, the running processes are the original `agent` and the native provider.

Use an absolute launcher path derived from the installed executable directory or supplied explicitly by the embedding application. Never search an arbitrary project directory for the launcher.

On macOS, spawn the provider directly with `pgid = 0`.

Linux parent-death signaling applies to the creating thread, survives ordinary exec, and is cleared by fork and certain credential-changing execs. Keep the spawning thread alive until the provider is reaped. Document that abrupt supervisor death cannot guarantee termination of detached descendants. See [Linux PR_SET_PDEATHSIG](https://man7.org/linux/man-pages/man2/PR_SET_PDEATHSIG.2const.html).

#### Group termination and reap

On cancellation, timeout, protocol failure, persistence failure, or observer failure:

1. Stop accepting new input and close child stdin.
2. Enter cancel-protected cleanup.
3. Send `std.posix.kill(-pgid, .TERM)`.
4. Continue bounded draining through the configured grace period.
5. Send `std.posix.kill(-pgid, .KILL)` if the group still requires termination.
6. Close remaining pipe ends.
7. Wait for and reap the direct child exactly once.
8. Return primary and cleanup evidence to the session coordinator.

Use non-consuming `waitid` with `WEXITED | WNOHANG | WNOWAIT` to observe leader exit while preserving PID ownership through group cleanup. Linux exposes the syscall directly. A small Darwin adapter can use the system `waitid` declaration from Zig's bundled Darwin headers.

Guard every negative-PID signal with a validated positive child PID. Never signal a recycled process group after consuming the leader's wait status.

`Child.kill` is unsuitable for implementing escalation. The inspected POSIX implementation sends `SIGTERM` to the individual child and waits.

Successful completion also receives bounded pipe draining. A descendant retaining stdout or stderr cannot hold the library indefinitely. Preserve legitimate detached background services on normal completion and terminate the isolated group on interrupted execution.

#### Signals and cancellation

Install handlers only in the executable.

For `SIGINT`, `SIGTERM` and `SIGHUP`, the first signal records a cancellation request in a lock-free atomic flag. The supervisor converts that request into ordinary cancellation.

The handler performs no allocation, logging, filesystem operations, provider calls, or `std.Io` operations.

A second signal restores default fatal behavior. Test this in a subprocess.

The library accepts both caller-owned cancellation and native `std.Io` cancellation. Treat `error.Canceled` as an interruption that still requires completion of cleanup.

```zig
const previous = io.swapCancelProtection(.blocked);
defer _ = io.swapCancelProtection(previous);

// Terminate and reap the provider.
// Persist the terminal outcome.
// Release session ownership.
```

Keep the protected region limited to necessary cleanup and durability work. Never protect the entire provider turn.

#### Opt-in stdin EOF

`--cancel-on-stdin-eof` enables caller-death observation only for pipe stdin.

- Inspect stdin with `Io.File.stat`.
- Require `.named_pipe` for the option.
- Do not consume stdin when the option is absent.
- Treat data as liveness input and drain it in bounded chunks.
- Treat EOF as cancellation.
- Reject TTY and regular-file use with a clear diagnostic.
- Keep caller stdin distinct from the native provider's prompt pipe.

An ordinary invocation must continue normally when its stdin is already closed.

### 2.7 Public session API

Use operation-scoped ownership. A retained conversation is identified by its local session ID. Each operation acquires and releases ownership internally.

```zig
pub const Runtime = struct {
    io: Io,
    allocator: Allocator,
    home: []const u8,
    state_dir: []const u8,
    environ: *const std.process.Environ.Map,
    codex_path: []const u8 = "codex",
    launcher_path: ?[]const u8 = null,
};

pub const Turn = struct {
    prompt: []const u8,
    output_schema: ?[]const u8 = null,
    control: Control = .{},
    observer: ?Observer = null,
};

pub const StartRequest = struct {
    selection: config.Request = .{},
    caller: config.Caller = .shell,
    turn: Turn,
};

pub const ResumeRequest = struct {
    id: SessionId,
    provider: ?Provider = null,
    model: ?[]const u8 = null,
    effort: ?Effort = null,
    workdir: ?[]const u8 = null,
    access: ?Access = null,
    turn: Turn,
};

pub const Session = struct {
    pub fn start(
        runtime: Runtime,
        request: StartRequest,
    ) SessionError!Report;

    pub fn @"resume"(
        runtime: Runtime,
        request: ResumeRequest,
    ) SessionError!Report;

    pub fn close(
        runtime: Runtime,
        id: SessionId,
        control: Control,
    ) SessionError!CloseReport;
};

pub const SessionError = config.ConfigError ||
    store.StoreError ||
    error{
        InvalidPrompt,
        InvalidSchema,
        InvalidNativeIdentity,
        MissingRollout,
        UnsupportedOperation,
        PreflightFailed,
    };
```

`SessionError` covers preparation and ownership failures. Once durable turn intent exists, return a report carrying settlement evidence wherever possible, including on cancellation.

#### Incremental observation

```zig
pub const EventKind = enum {
    session_started,
    thread_started,
    turn_started,
    text,
    tool_started,
    tool_completed,
    diagnostic,
    native,
};

pub const Event = struct {
    kind: EventKind,
    turn: u64,
    sequence: u64,
    chunk: u32,
    final_chunk: bool,
    len: u16,
    bytes: [4096]u8,

    pub fn data(self: *const Event) []const u8 {
        return self.bytes[0..self.len];
    }
};

pub const Observer = struct {
    context: *anyopaque,
    emit: *const fn (
        context: *anyopaque,
        event: Event,
    ) error{ObserverFailed}!void,
};
```

The event owns its payload inline. A callback can copy and retain the complete value after the producer reuses its buffer.

Split larger payloads into ordered chunks. Preserve UTF-8 boundaries for text. Use one sequence number per logical event and increasing chunk indexes.

Use synchronous delivery after successful event append. No unbounded observer queue is required. A slow reader applies backpressure. Document that an observer must return promptly and that arbitrary blocking application code cannot be forcibly canceled safely.

A failing observer interrupts the turn and follows the ordinary settlement path.

Reserve future live interaction through additive fields in the operation options and separate session-addressed methods. Keep progress and final outcomes separate so steering receipts can be added without changing existing callback signatures or requiring a persistent worker handle.

#### Outcomes

```zig
pub const Failure = enum {
    canceled,
    timeout,
    launch,
    provider,
    protocol,
    observer,
    persistence,
    missing_rollout,
    invalid_output,
    resource,
};

pub const Outcome = union(enum) {
    completed: struct {
        answer: []const u8,
        structured: bool,
    },
    invalid_output: struct {
        answer: []const u8,
    },
    failed: struct {
        reason: Failure,
    },
    uncertain: struct {
        reason: Failure,
        accepted: bool,
    },
};

pub const Report = struct {
    id: SessionId,
    native_id: ?NativeId,
    outcome: Outcome,
    usage: ?Usage,
    resumable: bool,
    cleanup_error: ?Failure,
    diagnostic: []const u8,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Report) void;
};

pub const CloseReport = struct {
    closed: bool,
    release_confirmed: bool,
    already_closed: bool,
};
```

The report owns all returned slices through its arena. The caller releases it once. No returned value borrows the provider's read buffer, configuration arena or session lease.

Allocate report ownership before crossing the dispatch boundary. Preserve a bounded fallback diagnostic and typed failure fields if later allocation fails.

#### Settlement rules

| Evidence | Outcome | Resume |
|---|---|---|
| Invalid schema before preparation | `InvalidSchema` | Existing session unchanged |
| Cancellation before dispatch | `failed.canceled` | Existing valid session remains usable |
| Proven provider launch failure | `failed.launch` | Existing valid session remains usable |
| Ordered completion, clean exit, changed rollout, durable settlement | `completed` | Yes |
| Completed native turn with malformed structured answer | `invalid_output` | Yes, after durable settlement |
| Submission possible, final protocol missing | `uncertain` | No |
| Accepted turn interrupted by timeout or signal | `uncertain` | No |
| Completion observed but rollout evidence missing | `uncertain` | No |
| Final durable checkpoint fails | `uncertain` | No |

Failure to observe `turn.started` does not establish non-delivery. A provider may have consumed the prompt before its first observable event.

A failed fresh assignment without a usable native identity becomes non-resumable. A proven pre-dispatch failure on resume preserves the prior settled state.

Keep `resumable`, outcome kind and close confirmation independent.

#### Resume

- Acquire the retained session before reading mutable state.
- Reject closed, closing, running or uncertain sessions.
- Validate stored provider, transport, native identity, home, model and workspace.
- Verify the exact native rollout exists.
- Require supplied provider, model, effort and workdir assertions to agree with the checkpoint.
- Reject fresh-only role and router settings.
- Apply an explicit access override for this invocation only.
- When access is omitted, send no sandbox or approval override.
- Preserve the original retained selection.

#### Close

Persist `closing` before requesting native release.

On confirmed archival, persist `closed` and return `release_confirmed = true`. Preserve the checkpoint and event history.

When archival fails, leave the lifecycle `closing`, return unconfirmed release, and permit another close invocation. Never allow continuation after closing begins.

A repeated close of a confirmed session is idempotent.

For an uncertain turn without a known native ID, preserve uncertainty and report that native release could not be confirmed.

### 2.8 Codex CLI provider

#### Adapter contract

```zig
pub const Options = struct {
    executable: []const u8,
    home: []const u8,
    model: []const u8,
    effort: ?Effort,
    access: ?Access,
    workdir: []const u8,
    native_id: ?NativeId,
    schema_path: ?[]const u8,
};

pub const Hooks = struct {
    context: *anyopaque,
    identity: *const fn (
        *anyopaque,
        NativeId,
    ) HookError!void,
    accepted: *const fn (*anyopaque) HookError!void,
    event: *const fn (
        *anyopaque,
        NativeEvent,
    ) HookError!void,
};

pub const HookError = error{
    PersistenceFailed,
    ObserverFailed,
    OutOfMemory,
};

pub fn commandArgs(
    allocator: Allocator,
    options: Options,
) Allocator.Error![]const []const u8;

pub fn execute(
    runtime: Runtime,
    options: Options,
    turn: Turn,
    hooks: Hooks,
    evidence: *Evidence,
) ProviderError!NativeResult;

pub fn archive(
    runtime: Runtime,
    options: Options,
    control: Control,
) ProviderError!ArchiveResult;
```

`Evidence` captures launcher readiness, possible submission, native identity, observed acceptance, completion, exit status and rollout verification. The session coordinator owns the final classification.

#### Native argv

Fresh invocation:

```text
codex exec --skip-git-repo-check -C <absolute-workdir>
  --sandbox <sandbox>
  --json
  --model <native-model>
  -c approval_policy=never
  -c model_reasoning_effort="<effort>"
  --output-schema <absolute-schema-path>
  -- -
```

Resume invocation:

```text
codex exec --skip-git-repo-check -C <absolute-workdir>
  --json
  --model <native-model>
  resume -- <native-thread-id> -
```

Add effort, schema and explicitly requested resume access options before `resume`. Omit absent options completely.

| Harness access | Codex sandbox |
|---|---|
| `full` | `danger-full-access` |
| `workspace` | `workspace-write` |
| `read-only` | `read-only` |

When access is supplied, include `-c approval_policy=never`.

Construct a literal argv vector. Never invoke a shell to interpret the prompt, model, paths or configuration. Send the prompt through child stdin.

Use the native argument behavior documented in [codex-exec.md](../rust-index/sources/codex-exec.md) and exercised by `crates/agent-harness/src/codex_exec.rs:169–212`.

#### Environment

Start with a fresh `std.process.Environ.Map`.

Allow the documented user, path, locale, temporary-directory, shell, certificate and proxy variables. Include approved `LC_*` variables.

Set:

```text
CODEX_HOME=<resolved absolute native home>
AGENT_CALLER=codex
```

Resolve native home from configured native home, nonempty `CODEX_HOME`, then `HOME/.codex`. Persist the resolved absolute path.

Do not forward unrelated provider credentials, planted test secrets, Rex variables or arbitrary parent environment entries.

Preserve native Codex login behavior through its own home and approved environment.

#### JSONL decoding

Implement an incremental byte framer in `providers/codex_jsonl.zig`.

| Limit | Value |
|---|---|
| Maximum JSONL line | 32 MiB |
| Retained stderr | 16 KiB |
| Observer chunk | 4 KiB |
| Normal post-exit pipe drain | 5 seconds |
| Interrupted post-exit drain | 100 ms, subject to group teardown |
| Default termination grace | 5 seconds |

Read incrementally across arbitrary pipe boundaries. Reject partial final records, malformed UTF-8 and oversized lines. Avoid allocating the maximum line size for ordinary events.

Use a bounded provider-event scratch arena. Decode the open-ended native envelope using the verified standard JSON scanner or `std.json.Value`, with duplicate-key rejection. Extract known fields into typed internal values. The provider is permitted to add unrelated fields without breaking the adapter.

```zig
pub const Evidence = struct {
    submitted: bool = false,
    native_id: ?NativeId = null,
    accepted: bool = false,
    completed: bool = false,
    exit_success: bool = false,
    rollout_changed: bool = false,
};
```

Enforce the following native sequence.

| Native event | Handling |
|---|---|
| `thread.started` | Validate unique UUID, verify resumed identity, checkpoint before observation |
| `turn.started` | Require matching thread and no previous start, persist acceptance |
| `item.started` | Forward tool or native progress |
| `item.updated` | Forward supported incremental progress |
| `item.completed` | Capture completed agent messages and tool outcomes |
| `turn.completed` | Require an accepted turn, capture usage, reject duplicates |
| `turn.failed` or `error` | Retain diagnostic and terminate according to delivery evidence |
| Unknown typed event | Forward as bounded native progress |

Require exactly one matching thread start, turn start and completion for success.

Use the last completed `agent_message` text as the final answer. Never concatenate intermediate agent messages into the answer.

Capture provider-reported token usage.

```text
uncached input = input_tokens -| cached_input_tokens
visible output = output_tokens -| reasoning_output_tokens
```

Keep missing usage and cost fields null. Do not invent cost estimates.

#### Output schema

Accept inline JSON from `--output-schema`.

Before dispatch:

1. Reject blank input, malformed JSON, duplicate keys and non-object schema documents.
2. Validate the supported top-level schema structure.
3. Write the original approved bytes to an exclusive private temporary file.
4. Pass the absolute path through `--output-schema`.
5. Remove the file during protected cleanup.

Codex performs arbitrary schema constraint enforcement. The Zig adapter independently requires exactly one complete JSON answer with recursively unique object members.

For a completed turn returning malformed JSON, preserve the raw answer in `invalid_output`. Do not report it as a transport failure.

The CLI documentation and feature grid must explicitly distinguish provider-enforced schemas from local evaluation of arbitrary JSON Schema constraints. Typed Zig values continue to use `Codec(T)`.

#### Rollout verification and archival

Search beneath the resolved native home.

```text
sessions/**/rollout-*-<native-id>.jsonl
archived_sessions/**/rollout-*-<native-id>.jsonl
```

Match the complete UUID suffix. Accept only regular files and avoid following symlinks during traversal.

Before resume, capture the active rollout's size and modification time. After execution, require a nonempty rollout and evidence of creation or change.

Reject missing or ambiguous active matches before resumed dispatch.

Close uses:

```text
codex archive <native-thread-id>
```

Use the same bounded process supervisor, filtered environment and deadline. If the original workdir has disappeared, choose an existing neutral working directory.

Confirm release through exact-ID archived rollout discovery. An already archived thread is a successful idempotent close.

Never archive an approximately matching thread or silently discard an archival failure.

### 2.9 CLI

#### Entry points

```zig
// cli/main.zig
pub fn main(init: std.process.Init) u8;

// cli/args.zig
pub fn parse(
    allocator: Allocator,
    args: std.process.Args,
) ParseError!Parsed;

// cli/run.zig
pub fn run(
    init: std.process.Init,
    command: Command,
    stdout: *std.Io.Writer,
    stderr: *std.Io.Writer,
) u8;

// cli/rex.zig
pub fn init(
    io: std.Io,
    environ: *const std.process.Environ.Map,
) Status;

pub fn update(
    self: *Status,
    io: std.Io,
    state: State,
) void;
```

`Parsed` owns the `zig-clap` result and releases it after command execution. CLI request slices may borrow the parser's storage for that lifetime.

Use the pinned parser's `parseParamsComptime`, `clap.parse`, diagnostics and `deinit`.

#### Command surface

```text
agent [options] [--] <prompt>
agent --resume <session-id> [options] [--] <prompt>
agent --close <session-id> [--state-dir <dir>] [--timeout <duration>]
agent --explain [selection options]
agent --create-config
agent --help
agent --version
```

| Flag | Fresh | Resume | Close | Explain |
|---|:---:|:---:|:---:|:---:|
| `--provider` | Select | Assert | — | Yes |
| `--model` | Select | Assert | — | Yes |
| `--role` | Yes | — | — | Yes |
| `--effort` | Select | Assert | — | Yes |
| `--access` | Select | Override once | — | Yes |
| `--workdir` | Select | Assert | — | Yes |
| `--state-dir` | Yes | Yes | Yes | — |
| `--timeout` | Yes | Yes | Yes | — |
| `--output-schema` | Yes | Yes | — | — |
| `--cancel-on-stdin-eof` | Yes | Yes | — | — |

Require one nonblank prompt for fresh and resumed turns. Respect `--` for dash-prefixed prompts. Reject conflicting command modes before opening state.

Provide no `_turn`, `--mode`, `--steer-file`, `--fork`, or `agent steer` behavior.

#### Output contract

| Stream | Contents |
|---|---|
| stdout | Final answer plus terminating newline, or structured explanation |
| stderr | Diagnostics, selected route, session ID, progress diagnostics, continuation or close instructions |
| Event file | Ordered retained progress and terminal evidence |

Print a session ID once ownership is established.

On resumable completion, print a usable POSIX-quoted command incorporating the executable and custom state root where applicable.

```text
Session: session_0123456789abcdef0123456789abcdef
Continue: agent --resume session_0123456789abcdef0123456789abcdef
```

On uncertainty, print a close-and-restart instruction. Never advertise a resume command for an unresolved assignment.

Render invalid structured answers to the retained record and diagnostics. Keep stdout empty on failed or uncertain turns.

Proposed exit statuses:

| Status | Meaning |
|---:|---|
| 0 | Successful command |
| 1 | Provider, persistence or unconfirmed-close failure |
| 2 | Argument, configuration or preflight error |
| 3 | Uncertain delivery |
| 4 | Completed invalid output |
| 124 | Deadline expired |
| 130 | Interrupted by SIGINT |
| 143 | Interrupted by SIGTERM |
| 129 | Interrupted by SIGHUP |

Cancellation exit status and delivery classification are independent. An interrupted invocation can return 130 while its retained session is uncertain.

#### Rex seam

Keep `cli/rex.zig` approximately 30–50 production lines.

Enable output only when `REX_BLOCK` is nonempty and `Io.File.stderr().isTty(io)` succeeds.

Emit fixed OSC 7501 reports using the [Program Status Protocol](https://www.superlogical.com/rex/docs/build/program-status).

```text
ESC ] 7501 ; state=working:app=agent ESC \
ESC ] 7501 ; state=done:app=agent ESC \
ESC ] 7501 ; state=error:app=agent ESC \
```

Use `idle` for user-initiated interruption. Suppress duplicate working updates and throttle any repeated progress reports. Final states bypass throttling.

Never include prompt contents, provider diagnostics, secrets or user-generated terminal control sequences.

Status failures must never alter turn settlement or ordinary command output.

## 3. Three Promises Ownership & Concurrency Analysis

### 3.1 Allocate by lifetime

| Lifetime | Owner | Contents | Release |
|---|---|---|---|
| Process | CLI entry point | Parsed arguments, environment, signal state | Program exit |
| Configuration | Configuration arena | Decoded configuration, named entries, resolved settings | After operation |
| Session operation | Session coordinator | Lease, checkpoint DTOs, provider options | After cleanup |
| Provider execution | Process supervisor | Child, pipes, argv, environment | After reap |
| JSONL line | Provider decoder | Native parse tree and temporary strings | After event conversion |
| Published event | Receiver | Complete inline payload | Ordinary value lifetime |
| Final report | Caller | Answer, diagnostics, returned strings | `Report.deinit()` |
| Persistent history | Store | Checkpoint and JSONL bytes | Explicit future retention policy |

Use `ArenaAllocator` for related configuration and turn allocations. Keep the provider's reusable line scratch separate from the final report arena.

Release exceptionally large scratch allocations after processing an oversized-but-valid event. One large native response must not permanently raise retained memory across subsequent operations.

Use the codec's existing exact-block ownership contract. Avoid a second allocation merely to wrap each decoded value.

### 3.2 Communicate by value

- Borrow prompts and configuration only for the operation's duration.
- Copy retained identity into fixed-size validated values.
- Copy public event bytes into the event itself.
- Copy the final answer into report-owned storage before recycling decoder scratch.
- Consume native `std.json.Value` objects entirely within the line decoder.
- Encode persistent records from stable DTOs.
- Give mutable checkpoints one owner.
- Give the process and its termination state one owner.
- Share only the cancellation flag across independent threads.

An observer copying an `Event` receives independent bytes. A test must retain the first event, overwrite every producer buffer, complete the turn, release the session arena and still read the original payload.

### 3.3 Join before returning

The initial process implementation uses one readiness loop, limiting concurrent ownership to what is actually required.

Every successful child spawn establishes a cleanup obligation immediately.

No session operation returns while it still owns:

- A live native child.
- An unreaped child.
- An open child pipe.
- An active supervisor worker.
- A callback in progress.
- A temporary schema file awaiting normal cleanup.
- A session lock.

Should implementation introduce `Io.concurrent` workers for specialized pipe handling, their coordinator must install cleanup immediately after each successful creation. It must cancel and join every worker on each exit path and consume or free any late result.

The library owns synchronization. CLI and embedding callers never manage internal worker groups.

### 3.4 Cancellation ordering

```text
Cancellation requested
        │
        ▼
Stop further submission
        │
        ▼
Protect cleanup from cancellation
        │
        ▼
Terminate and reap provider
        │
        ▼
Classify available delivery evidence
        │
        ▼
Persist terminal event and checkpoint
        │
        ▼
Release lease and temporary storage
        │
        ▼
Return the final report
```

A verified, durably settled completion wins over a late cancellation. Cancellation observed before launch prevents submission. Every ambiguous intermediate state follows the uncertainty rules.

## 4. Zig 0.17.1 Stdlib & Token-Cache Verification Notes

### 4.1 Verification baseline

The installed compiler was inspected on Bob using `zig env`.

| Property | Verified value |
|---|---|
| Compiler | `/usr/bin/zig` |
| Version | `0.17.1` |
| Standard library | `/usr/lib/zig/std` |
| Global cache | `/home/tyler/.cache/zig` |
| Host | `x86_64-linux` |
| Repository pin | `zig/.zigversion` |

The references below are source inspections against that installation. Compilation, runtime probes, dependency hash generation and live qualification remain implementation acceptance work.

### 4.2 Installed standard library

All paths in this table are relative to `/usr/lib/zig/std`.

| Area | Verified source | Consequence |
|---|---|---|
| Program entry | `process.zig:31–58`, `start.zig:778–845` | `std.process.Init` supplies `io`, `gpa`, `arena`, `minimal.args` and `environ_map`. Main may return `u8`. |
| Build modules | `Build.zig:579`, `704–719`, `1459`, `1877`, `2030`; `Build/Module.zig:306` | `addExecutable`, `addModule`, `installArtifact`, dependency module lookup and `addImport` |
| Allocator lifetime | `heap/ArenaAllocator.zig:46–51,112` | Arena initialization, destruction and reset |
| Environment | `process/Environ.zig:163–169,257,286` | Explicit map construction, `put`, `get`, cleanup |
| Secure session IDs | `Io.zig:2680–2693`, `fmt.zig:1140` | `Io.randomSecure`, `std.fmt.bytesToHex` |
| Clock | `Io.zig:854–875,908–950,999–1017` | `.awake`, `Clock.Timestamp.now`, `addDuration`, `durationTo`, `compare` |
| Durations | `Io.zig:1087–1115` | `Duration.fromSeconds(i64)`, `fromMilliseconds` |
| Cancellation | `Io.zig:1296–1325,1451–1488` | `Future.cancel`, `Future.await`, `swapCancelProtection`, `checkCancel` |
| Worker groups | `Io.zig:1384–1429,2571` | `Group.concurrent`, `await`, `cancel`, `Io.concurrent` |
| Atomic flags | `atomic.zig:9–53` | `std.atomic.Value`, `load`, `store`, `swap`, `cmpxchgStrong` |
| File metadata | `Io/File.zig:44–89,141–149` | `File.Stat`, kind, permissions, inode, link count, lock modes |
| Permissions | `Io/File.zig:305,362–383`; `Io/Dir.zig:800,1942–1952` | `Permissions.fromMode`, `createDir`, `setPermissions` |
| Private opens | `Io/Dir.zig:464–488,517–580,589–638` | `follow_symlinks`, exclusive creation, explicit modes |
| Directory synchronization | `Io/Threaded.zig:5474–5490,8923–8947`; `os/linux.zig:3265`; `c.zig:11450` | Linux directory opens may use `O_PATH`. Open syncable directory handles explicitly. |
| Exclusive lock | `Io/File.zig:637–654`; `Io/Threaded.zig:9640,9699–9725` | `tryLock(io, .exclusive)` uses `flock(LOCK_EX | LOCK_NB)` on POSIX |
| File writes | `Io/File.zig:212–234,286,542,573,620` | Close, sync, length, positional and streaming operations |
| Atomic publication | `Io/Dir.zig:1094–1104,1877–1886,1932–1940`; `Io/File/Atomic.zig:23–38,40–63,65–86` | `createFileAtomic`, `link`, `replace`, `deinit`, same-directory rename |
| Atomic backend | `Io/Threaded.zig:4839–4937` | Linux may use `O_TMPFILE` for non-replacing publication |
| TTY detection | `Io/File.zig:91–128,241` | `stdin`, `stdout`, `stderr`, `isTty` |
| Spawn options | `process.zig:383–464` | `std.process.spawn(io, options)`, `.pgid`, `.cwd`, `.environ_map`, pipes and inherited files |
| Linux spawn implementation | `Io/Threaded.zig:15387–15425,15476–15500,15535–15556,15627–15656` | CLOEXEC pipe handling, inherited descriptors, `setpgid`, exec-error reporting |
| Darwin spawn | `Io/Threaded.zig:15976–16024,17650–17664` | Darwin uses `posix_spawnattr_setpgroup` and `SETPGROUP` |
| Child ownership | `process/Child.zig:12–33,94–115,128–153` | Optional PID and file handles, termination union, `kill`, `wait` |
| Wait semantics | `Io/Threaded.zig:15770–15836,15893–15907` | Wait is cancelable and cleanup clears child resources. Protect the final wait. |
| Kill semantics | `Io/Threaded.zig:15849–15891` | POSIX `Child.kill` signals the leader with TERM and waits |
| Group signals | `posix.zig:382–394,948–965`; `os/linux.zig:4925–4954` | `std.posix.kill`, `sigaction`, `sigprocmask`, `.INT`, `.HUP`, `.TERM`, `.KILL` |
| Existing runtime handlers | `Io/Threaded.zig:1699–1709,1759–1763` | Preserve Zig's runtime handling of SIGIO and SIGPIPE |
| Linux parent death | `posix.zig:507–509,1296–1323`; `os/linux.zig:2657–2666,3273,9902–9904` | `getppid`, `prctl`, `PR.SET_PDEATHSIG`, `PR.GET_PDEATHSIG` |
| Exec replacement | `process.zig:284–327`; `Io/Threaded.zig:15296–15365,17364–17434` | `std.process.replace` is available in an independently started launcher. It is explicitly illegal in a raw fork child. |
| Readiness | `posix.zig:406,1009–1026`; `os/linux.zig:1685,1716,1787,2412,8432–8447` | Bounded polling, nonblocking pipe reads and writes, native descriptor flags |
| Exit observation | `os/linux.zig:2266,4665–4671,4693–4699,7430–7440,7484–7498`; `Io/Uring.zig:4760–4808` | Linux `waitid`, `W.EXITED`, `W.NOHANG`, `W.NOWAIT`, `siginfo_t` |
| JSON framing | `json/Scanner.zig:55–83,124–130,242–285,1089–1145` | Complete-input scanner, decoded keys, peek and skip, exact value spans |
| Dynamic native JSON | `json/static.zig:16–50,74–100`; `json/dynamic.zig:20–46,141–159` | `parseFromSliceLeaky`, `Value`, duplicate-field rejection |
| Test facilities | `testing.zig:21–24,606,1145` | `std.testing.allocator`, `std.testing.io`, `tmpDir`, `checkAllAllocationFailures` |

Darwin's bundled `waitid` declaration and constants were also inspected at `/usr/lib/zig/libc/include/any-darwin-any/sys/wait.h:77–84,121,164–174,249`. The Darwin adapter still requires compilation and native execution evidence.

#### Important implementation findings

1. **No post-fork hook exists in `SpawnOptions`.** Use the isolated Linux exec launcher. Issuing `prctl` in the parent would configure the wrong process.
2. **A canceled wait can lose the usable child handle.** The inspected threaded wait defers child cleanup. Observe readiness separately and perform one protected final wait.
3. **`Child.kill` does not implement group escalation.** Use explicit negative-PGID signals.
4. **File sync does not sync directory metadata.** Perform both operations.
5. **`File.Stat` does not expose an owner UID.** The private-file verification adapter needs a native owner check.
6. **`Io.Dir` exposes no general directory `sync` method in this installation.** Keep the OS-specific implementation small and test its error behavior.
7. **The POSIX spawn backend's exec-error return path requires a leak probe.** `Io/Threaded.zig:15627–15656` returns a spawn error after reading the error pipe without an obvious reap at that call site. Exercise repeated launch failure with descriptor and zombie accounting before accepting the transport.

### 4.3 Mission Control token cache

Verified local pointer:

```text
/home/tyler/src/agent-harness/.agents/token-cache.local.json
```

Resolved roots:

```text
/home/tyler/src/agent-harness-token-cache

/home/tyler/src/agent-harness-token-cache/indexes/
d07a5ca1e5637b114adf9e5df909b51ab32b04efc57a34cf9604a486fb9cf293
```

The index currently emphasizes schema-specialized JSON. The ownership route and repository catalog supplied relevant examples. The following paths are relative to the cache root.

| Worked example | Source inspected | Adopt or adapt |
|---|---|---|
| Andrew Kelley, asynchronous result cleanup | `repos/cf460999b20de8588a940c05/3b2e8ec165172e9115ee23383481df7d3caf0ff5/example7.zig:6–23` | Cancellation can still produce owned results. Consume or release every result. |
| Andrew Kelley, queue handoff | Same revision, `example9.zig:6–34` | A literal-backed slice survives the example. Provider buffers need copied bytes or ownership transfer. |
| `lalinsky/json.zig` | `repos/cdc32698f93174822d745019/443bd1c303d75700f769084d82de42628db3b7eb/src/json.zig:113–154` | Explicit arena ownership and cleanup on allocation or decoding failure |
| `zig-clap` cached snapshot | `repos/5f5d75deb00d1d8275172533/dd42665b94763d5b50c0e59fd7818a31ee365b7c/clap.zig:684–705,815–836` | Parser-result lifetime and positional collection. This snapshot is `main` and unsuitable as the pinned dependency. |
| Parent/child progress example | `repos/119ddc8465f5530f853061fe/a5c17c4d9324c8795723ab9005fe49bff99780e4/prog.zig:1–20` | Illustrates progress lifetime. Its historical thread-pool API does not fit the pinned runtime. |
| Zig 0.17.1 language reference | `resources/de78aaf9194bc4e677de1455/e40cf4ee5d0cf73c3582f25fe4b0564c8764ec1aa220d52de881f66bf5dff8da/content.md:1–7,13795–13799` | Confirms the captured compiler version and arena lifetime pattern |

The indexed catalog did not supply a matching `z-kit`, `vercel-labs/fx`, `joelreymont/pz`, or pinned `zig-clap 0.13.0` checkout. No cache example established the complete process-group and parent-death solution.

The installed standard library and the pinned upstream dependency therefore provide the API evidence for those boundaries.

### 4.4 Pinned upstream verification

The `0.13.0` tag resolves to [commit `16536116d63546662a96e7b8d6111334704206dc`](https://github.com/Hejsil/zig-clap/commit/16536116d63546662a96e7b8d6111334704206dc).

- [`build.zig:1–9`](https://github.com/Hejsil/zig-clap/blob/16536116d63546662a96e7b8d6111334704206dc/build.zig#L1-L9) exports module `clap`.
- [`build.zig.zon:1–15`](https://github.com/Hejsil/zig-clap/blob/0.13.0/build.zig.zon#L1-L15) declares version `0.13.0` and its package paths.
- [`clap.zig:97`](https://github.com/Hejsil/zig-clap/blob/16536116d63546662a96e7b8d6111334704206dc/clap.zig#L97) defines `parseParamsComptime`.
- [`clap.zig:647–691`](https://github.com/Hejsil/zig-clap/blob/16536116d63546662a96e7b8d6111334704206dc/clap.zig#L647-L691) defines `parse` and result cleanup.
- [`example/simple.zig:1–34`](https://github.com/Hejsil/zig-clap/blob/16536116d63546662a96e7b8d6111334704206dc/example/simple.zig#L1-L34) demonstrates `std.process.Init`, argument parsing, diagnostics and `deinit`.

### 4.5 Landed codec and product evidence

| Repository source | Contract used |
|---|---|
| `zig/src/root.zig:24–110` | Typed decoding, workspace selection, encoding and schema generation |
| `zig/src/meta.zig:168–215,293–344` | Optional-key metadata, supported slices, enums and unions |
| `zig/src/workspace.zig:86–113` | Reusable expandable workspace |
| `zig/src/encode.zig:46–113` | Optional-key omission, string handling and discriminator-first union encoding |
| `zig/src/diag.zig:3–27` | Wire errors, resource errors and diagnostic storage |
| `docs/rust-index/sources/configuration.md` | Configuration vocabulary, model precedence, provider limitations and router validation |
| `docs/rust-index/sources/sessions.md` | Retained identities, settlement, outcome distinctions and close behavior |
| `docs/rust-index/sources/cli.md` | Command capabilities, stream separation and continuation behavior |
| `docs/rust-index/sources/codex-exec.md` | Codex native argv, environment, JSONL and rollout evidence |
| `crates/agent-cli/tests/fixtures/cli/starter-config.json:1–30` | Existing starter configuration |
| `crates/agent-cli/tests/fixtures/codex:1–90` | Native event shapes, usage, interrupted execution and archive behavior |
| `crates/agent-harness/src/pi/compaction.rs:58–88` | Compaction vocabulary and defaults |

The Rust sources establish product behavior and native wire evidence. Zig owns its API shape, error handling, resource lifetimes, process supervision and storage layout.

## 5. Parallelizable File/Module Task Breakdown

### Dependency order

```text
Wave 0    A. Build, codec move and public contracts
                         │
          ┌──────────────┼──────────────┬──────────────┐
Wave 1    B. Config      C. Store       D. Processes   E. Fixtures
          │              │              │              │
          └──────────────┼──────────────┴──────────────┘
                         │
Wave 2    F. Codex adapter       G. Session coordinator
          H. CLI parsing, signals and Rex
                         │
Wave 3    I. End-to-end integration and recovery
                         │
Wave 4    J. Qualification, documentation and delivery
```

Each task owns its implementation files and its corresponding test module. The integration owner controls shared build declarations and public contracts after Wave 0. Changes to those files are coordinated through that owner.

### Wave 0 — Foundation

#### A. Build, codec move and contracts

**Owns**

- `zig/build.zig`
- `zig/build.zig.zon`
- `zig/src/root.zig`
- `zig/src/types.zig`
- `zig/src/codec/**`
- `zig/tests/agent.zig`

**Work**

- Move the codec without changing its behavior.
- Pin and fetch `zig-clap`.
- Establish the `agent` library, CLI, Linux launcher and fixture build targets.
- Freeze public types, operation signatures, wire enums, cancellation and event contracts.
- Freeze configuration fixtures, capability decisions and settlement terminology.
- Add a downstream import smoke test.
- Establish build-generated fixture paths for subprocess tests.

**Acceptance**

- Existing codec suites and comparison benchmark still compile.
- `@import("codec")` and `@import("agent")` both resolve.
- Debug and ReleaseSafe module instances are correctly isolated.
- The CLI imports the pinned parser.
- A Linux installation includes both executable artifacts.
- No `dusty` dependency appears.

### Wave 1 — Independent infrastructure

#### B. Configuration and selection

**Owns**

- `zig/src/config.zig`
- `zig/src/config/**`
- `zig/src/catalog.zig`
- `zig/tests/config.zig`
- `zig/tests/fixtures/config/**`

**Depends on** A.

**Acceptance**

- Loads the sanitized actual home-file shape.
- Handles arbitrary role names and escaped dynamic keys.
- Private creation survives concurrent creators.
- Catalog and selection precedence tests pass.
- Every invalid combination fails without session creation or process launch.
- `--explain` DTOs have deterministic declaration-order JSON.
- Timeout and Pi configuration boundary tests pass.

#### C. Session store

**Owns**

- `zig/src/store.zig`
- `zig/src/store/**`
- `zig/tests/store.zig`
- `zig/tests/fixtures/sessions/**`

**Depends on** A.

**Acceptance**

- Session layout and modes match the contract.
- Independent processes cannot simultaneously acquire ownership.
- Checkpoint replacement yields complete old or new JSON.
- Turn ordering remains correct under injected failures.
- Interrupted running sessions cannot resume.
- Traversal, symlink and hard-link tests pass.
- Events remain linearly ordered across process invocations.

#### D. Process supervision

**Owns**

- `zig/src/transport/proc.zig`
- `zig/src/transport/posix.zig`
- `zig/src/transport/linux_exec.zig`
- `zig/tests/proc.zig`

**Depends on** A.

**Acceptance**

- Parent and native child use different process groups.
- Linux provider observes `PR_GET_PDEATHSIG == SIGTERM`.
- Immediate parent death and launcher failure are exercised.
- Large simultaneous stdin, stdout and stderr traffic cannot deadlock.
- TERM-resistant groups receive KILL.
- Every spawned direct child is reaped.
- Repeated failures produce no accumulating descriptors or zombies.
- Optional stdin EOF and deadline cancellation work independently.
- Linux implementation passes native tests and Darwin-specific code compiles.

#### E. Native process fixtures

**Owns**

- `zig/tests/helpers/**`
- `zig/tests/fixtures/codex/**`

**Depends on** A.

Provide a deterministic fake Codex executable controlled by files beneath a temporary `CODEX_HOME`.

Record literal argv, prompt bytes, environment names, startup PID, process group, parent PID, relevant descriptors and archive calls.

Provide explicit synchronization barriers so crash and cancellation tests do not depend on arbitrary sleep intervals.

**Acceptance**

- Fixtures run without credentials or network.
- Every route and supervision failure mode can be reproduced independently.
- Waiting fixtures have bounded test-level timeouts.
- Fixture cleanup leaves no child processes running.

### Wave 2 — Product behavior

#### F. Codex adapter

**Owns**

- `zig/src/providers/codex_cli.zig`
- `zig/src/providers/codex_jsonl.zig`
- `zig/src/providers/rollout.zig`
- `zig/tests/codex.zig`

**Depends on** A, D and E. Uses the frozen configuration contract from B.

**Acceptance**

- Native argv matches all three access levels and resume omission rules.
- Environment allowlist passes planted-secret tests.
- JSONL fragmentation, ordering and size tests pass.
- Identity and acceptance hooks precede observation.
- Completion requires valid rollout and exit evidence.
- Structured output and usage are handled correctly.
- Archival is exact-ID and repeatable.

#### G. Session coordinator

**Owns**

- `zig/src/session.zig`
- `zig/tests/session.zig`

**Depends on** B and C. Develop against the frozen provider hook contract while F proceeds.

**Acceptance**

- Start, resume and close work through public imports.
- Preflight precedes creation and dispatch.
- Identity and settled outcomes survive process restart.
- Every settlement matrix case has an automated test.
- Observer values and final reports survive producer cleanup.
- Cancellation during checkpointing cannot bypass protected cleanup.
- No unresolved assignment is dispatched twice.

#### H. CLI, signals and terminal status

**Owns**

- `zig/src/cli/**`
- `zig/tests/cli.zig`

**Depends on** A and B. Develop command parsing and rendering against the frozen session interface while G proceeds.

**Acceptance**

- Supported command matrix passes.
- Unsupported flags and combinations fail before dispatch.
- stdout and stderr contracts are byte-tested.
- Continuation commands work with spaces and quotes in paths.
- The first signal requests ordinary cancellation.
- A second signal restores fatal behavior.
- Rex output appears only under the required environment and TTY conditions.
- No `_turn` or supervising self-re-execution exists.

### Wave 3 — Integration

#### I. End-to-end integration and crash recovery

**Owns**

- `zig/tests/agent.zig`
- `zig/tests/integration/**`
- Final shared build wiring

**Depends on** B through H.

Exercise the installed executable and an embedding application against the same fixtures.

**Acceptance**

- Fresh execution, continuation and close succeed in separate processes.
- The CLI and library produce equivalent outcome classifications.
- Hard termination at every persistence boundary preserves conservative recovery.
- A stalled observer cannot cause unbounded queued bytes.
- Repeated operations leave stable descriptor and worker counts.
- Failures during shutdown preserve the primary failure and cleanup evidence.

### Wave 4 — Delivery

#### J. Qualification and documentation

**Owns**

- `README.md`
- `zig/README.md`
- `zig/docs/architecture-and-libraries.md`
- `docs/sprints/ledger.yaml`
- Sprint evidence notes

**Depends on** I.

**Acceptance**

- All required offline commands succeed.
- Live Codex smoke results are recorded separately.
- Updated feature grid accurately distinguishes available and deferred capabilities.
- README includes an embedding example with `Report.deinit`.
- All active documentation references point to the moved codec.
- Launcher installation, configuration assumptions, cancellation behavior and schema limitations are documented.
- The Zig-only PR targets `dev`. No Rust rebuild is required.

## 6. Subtle Failure Modes & Edge Cases

| Failure mode | Required behavior |
|---|---|
| Two callers resume simultaneously | Exactly one acquires `owner.lock`. The other receives `Busy`. |
| Crash after intent but before `running` | No dispatch has occurred. Preserve the unmatched intent as history and validate the prior checkpoint before continuing. |
| Crash after `running` but before spawn | Conservatively recover as uncertain unless durable non-dispatch evidence exists. |
| Crash after native acceptance | Preserve uncertainty and prohibit replay. |
| Crash after terminal append but before checkpoint | Preserve the terminal evidence. Refuse speculative continuation from a running header. |
| Failure after atomic rename | Report durability uncertainty if directory sync fails. Require successful verification and synchronization before future continuation. |
| Missing native rollout on resume | Fail before provider launch. |
| Missing rollout after apparent success | Report uncertain delivery. |
| Duplicate or conflicting thread identity | Abort, preserve established evidence and refuse continuation. |
| Interrupted archive | Retain `closing` and allow retry. |
| Deleted original project | Permit archive from a neutral existing directory. |
| Unknown checkpoint version | Refuse mutation. |
| Malformed session ID | Reject before resolving a filesystem path. |
| Symlinked session path | Refuse acquisition. |
| Hard-linked mutable record | Refuse mutation. |
| Existing config or dangling symlink | Preserve the existing directory entry. |
| Concurrent config creation | Exactly one private starter is published. |
| Invalid configuration for a deferred route | Report structural validation errors. Valid deferred configuration remains readable. |
| Role supplies unsupported Codex tool filters | Reject before creating a session. |
| Explicit access on resume | Apply once, preserve stored selection. |
| Omitted access on resume | Leave native permission settings intact. |
| Invalid schema | Reject malformed schema input before dispatch. |
| Invalid completed JSON | Preserve the answer and report `invalid_output`. |
| Native schema constraint violation undetectable by the local parser | Document the provider enforcement boundary. Do not claim independent arbitrary-schema validation. |
| Broken child stdin | Retain submission evidence and continue draining available output. |
| Full stderr pipe | Drain continuously while retaining at most 16 KiB. |
| Partial JSONL line at EOF | Protocol failure, classified by delivery evidence. |
| Huge JSONL line | Stop growth at 32 MiB, terminate and settle conservatively. |
| Child exits while descendant holds a pipe | Bound draining and reap the leader. |
| Child ignores TERM | Escalate to group KILL after grace. |
| PID reuse | Complete group signaling before consuming leader wait status. |
| Parent dies before `prctl` installation | Launcher checks its parent immediately after installation and aborts on mismatch. |
| Provider forks detached descendants | Document the limits of Linux PDEATHSIG and process-group ownership. |
| Signal during configuration or initial setup | Stop before submission and release partial resources. |
| Signal during final checkpoint | Complete protected persistence and release. |
| Signal after confirmed settlement | Preserve the settled result. |
| Caller cancels an embedding operation | Apply the same termination and settlement rules as the CLI. |
| stdin already at EOF without opt-in | No cancellation. |
| stdin EOF with opt-in | Cancel cooperatively. |
| Observer returns an error | Abort further observation and classify by native evidence. |
| Observer blocks indefinitely | Document the synchronous callback requirement. No unbounded queue or detached callback is permitted. |
| Allocation failure after dispatch | Preserve available evidence and use the reserved failure-report path. |
| Event append fails after provider action | Retain the unresolved checkpoint and prohibit continuation. |
| Missing or invalid Linux launcher | Fail preflight. Never silently disable parent-death setup. |
| Helper exec failure | Distinguish definitive startup failure from an ambiguous provider disconnect. |
| Terminal escape characters in diagnostics | Sanitize diagnostic rendering and keep OSC reports fixed. |

## 7. Test & Verification Plan

### 7.1 Development workflow

Run on Bob with the pinned compiler.

```sh
zig version
zig env
just zig-watch
```

Keep the watcher running throughout implementation. Inspect its output after each change. Record baseline codec results before moving the files.

After the dependency cache is populated, verify all ordinary checks without credentials or network.

### 7.2 Unit suites

#### Configuration

- Missing home and missing configuration.
- Existing starter and sanitized real configuration.
- Arbitrary names containing `/`, `-`, Unicode and escaped characters.
- Duplicate keys including escaped equivalents.
- Unknown fields, malformed UTF-8, BOM and trailing content.
- Null handling and absent optional fields.
- Provider, caller, role and global precedence.
- Versioned aliases, unversioned pins and native IDs.
- Provider/model conflicts and unavailable historical models.
- Invalid access, effort and tool filters.
- Router endpoint and environment-name validation.
- Pi compaction defaults, overrides and integer limits.
- Exact declaration-order explanation JSON.
- Timeout parsing and overflow boundaries.

#### Store

- Valid and malformed IDs.
- Mode checks under permissive and restrictive umasks.
- Existing lock files and independent-process contention.
- Atomic replacement and no-clobber publication.
- Failed writes, failed sync, failed rename and failed directory sync.
- Missing checkpoint, incompatible version and corrupt event tail.
- Recovery of running, uncertain, closing and closed sessions.
- Linear event numbering across resumed operations.
- No session creation during explain or failed preflight.

#### Process supervision

- Correct process group.
- Linux parent-death signal installation.
- Parent-death race during launcher setup.
- Unavailable executable and failed exec replacement.
- Child waiting for prompt EOF.
- Large prompt with simultaneously saturated output streams.
- TERM-aware and TERM-resistant children.
- Descendant-retained stdin, stdout and stderr.
- Cancellation before launch, during input and during output.
- Expired deadline before dispatch.
- Exactly one direct-child reap.
- Repeated launch failures without zombie or descriptor accumulation.

#### Provider

- Exact argv sequences for fresh and resumed calls.
- Access omission and one-turn overrides.
- Native reasoning-effort quoting.
- Literal workdir and schema paths containing spaces.
- Filtered environment.
- UUID validation and identity mismatch.
- Ordered and reordered protocol events.
- Unknown event types.
- Multiple agent messages.
- Usage subtraction with zero floors.
- New, changed, missing and ambiguous rollouts.
- Already archived, successful archive and failed archive.

#### Public API

- Independent downstream `@import("agent")`.
- Incremental observation before native completion.
- Retained event bytes after scratch reuse.
- Report validity after release of operation storage.
- Repeated close and unconfirmed release.
- Programmatic cancellation without global signal handlers.
- Existing session usability after definite pre-dispatch failure.

### 7.3 Fake Codex executable

Provide these deterministic fixture modes.

| Mode | Fixture behavior | Expected assertion |
|---|---|---|
| `ok` | Valid JSONL and rollout | Completed, resumable |
| `stream` | Pause until observer acknowledgment | Progress precedes completion |
| `fragmented` | Split JSON and UTF-8 across writes | Identical decoded events |
| `multiple_messages` | Several agent messages | Last completed answer wins |
| `tool` | Tool start, update and completion | Ordered copied progress |
| `unknown_event` | Additional native event types | Forward-compatible progress |
| `bad_json` | Malformed provider line | Safe abort |
| `partial_line` | EOF before newline | Protocol rejection |
| `huge_line` | Exceed 32 MiB | Bounded rejection |
| `stderr_flood` | Exceed pipe capacity repeatedly | No deadlock, bounded diagnostics |
| `bad_identity` | Invalid or mismatched thread ID | No continuation |
| `duplicate_start` | Repeat start event | Protocol rejection |
| `uncertain` | Exit after acceptance | Uncertain, no replay |
| `no_rollout` | Complete without rollout | Uncertain |
| `unchanged_rollout` | Resume without native growth | Uncertain |
| `invalid_answer` | Completed malformed structured answer | Invalid output, resumable |
| `hang` | Wait for interruption | TERM and reap |
| `ignore_term` | Ignore TERM and retain descendants | KILL escalation |
| `retained_input` | Descendant retains prompt pipe | Bounded cleanup |
| `retained_output` | Descendant retains output pipe | Bounded drain |
| `archive_failure` | Refuse archival | Closing, retryable |
| `archive_success` | Move exact rollout | Confirmed close |
| `env_probe` | Inspect environment names | No unrelated credentials |

Reuse native JSONL shapes from the existing Codex fixture. Exclude assertions about Rust-specific lease descriptor numbers and worker topology.

### 7.4 Crash injection

Implement test-only synchronization barriers at the following points.

```text
after_lease
after_intent_sync
after_running_checkpoint
after_spawn
after_first_input
after_identity_checkpoint
after_turn_started
after_native_completion
after_terminal_event_sync
after_checkpoint_replace
after_directory_sync
during_archive
```

At each barrier, terminate the test process externally and reopen the session from a fresh process.

Assert:

- The exclusive lock eventually becomes available.
- No incomplete checkpoint is interpreted as settled.
- Unknown delivery is never replayed.
- Previously settled history remains readable.
- No duplicate provider invocation occurs on rejected resume.
- An explicit close follows the correct archival and release rules.
- The Linux native child receives its configured parent-death signal.

### 7.5 Allocator, memory and resource verification

Use `std.testing.allocator`, `std.testing.io` and `std.testing.checkAllAllocationFailures` for suitable deterministic routines.

Exercise at least:

- 100 fresh/resume/close cycles.
- 100 failed launch attempts.
- 100 cancellation cycles.
- One maximum-sized valid event followed by many small events.
- Repeated invalid configuration and schema decoding.
- Observer rejection and checkpoint failures.
- Concurrent lock contention from separate processes.

Record:

| Measurement | Acceptance |
|---|---|
| Testing allocator | Zero leaks |
| Child processes | Zero unreaped direct children |
| File descriptors | No sustained increase across repeated cycles |
| Workers | No outstanding operation-owned workers |
| Retained event payload | Independent after producer teardown |
| Diagnostics | Bounded to configured maximum |
| Oversized input | Rejected without unbounded allocation |
| Session lock | Released on every completed cleanup path |
| Scratch memory | Large-event storage released or demonstrably bounded |

Measure retained RSS separately from allocator-accounted bytes. Record the baseline, peak and post-cycle values without imposing an unmeasured performance threshold.

### 7.6 CLI integration

Run the installed executable under temporary `HOME`, `AGENT_STATE_DIR` and `CODEX_HOME` directories.

Assert exact stdout, stderr, exit status and filesystem effects.

Include:

- Paths containing spaces and single quotes.
- Dash-prefixed prompts with `--`.
- Explain and create-config commands with zero dispatches.
- Valid and invalid mode combinations.
- SIGINT, SIGTERM and SIGHUP from an external process.
- A second signal during protected cleanup.
- Pipe stdin closure with and without opt-in.
- Pseudo-terminal tests with `REX_BLOCK`.
- Redirected stderr with `REX_BLOCK`, producing no OSC bytes.
- A continuation command copied from stderr and executed successfully.

### 7.7 Required build verification

From the repository root:

```sh
just zig-check
just zig-fuzz
just zig-bench
just zig-bench-compare
```

From `zig/`:

```sh
zig build
zig build test
zig build check --summary all
zig build -Doptimize=ReleaseSafe
```

Verify the following:

- Existing Debug and ReleaseSafe codec suites remain green.
- Compile-fail fixtures still target the moved codec.
- Fuzz and adversarial suites remain green.
- All five prepared benchmark workloads still produce valid measurements.
- The optional benchmark comparison still discovers its dependency.
- Agent library, CLI, helper executables and fixture tests run in both checked optimization modes.
- The installed executable resolves its Linux launcher outside the source directory.
- An independent consumer can import both public modules.
- Darwin-specific code compiles against the pinned toolchain, with native macOS verification recorded separately.

### 7.8 Live Codex smoke test

Run separately from ordinary offline checks, using an authenticated native Codex installation, a temporary project and an isolated harness state root.

| Scenario | Required evidence |
|---|---|
| Explain | Actual provider, native model, effort, access and sources with zero dispatch |
| Read-only fresh turn | Correct answer from a known project file |
| Workspace access | Controlled modification confined to the disposable project |
| Full access | Explicit selection and correct native sandbox argument |
| Structured turn | Valid JSON answer through `--output-schema` |
| Resume | Same native UUID and remembered context across processes |
| Resume access override | Override applies once |
| Incremental observation | At least one event received before final return |
| Cancellation | Bounded teardown, no unreaped child, honest settlement |
| Close | Exact native rollout archived and retained local history preserved |
| Repeated close | Stable confirmed release |
| Invalid combination | No provider process and no new session |

Record the compiler version, repository revision, executable digest, Codex version, selected native model, fixture results and live results. Redact credentials and private prompt contents.

### 7.9 Definition of done

- [ ] The landed codec lives under `zig/src/codec/` and retains its public import.
- [ ] `agent` is available as a public Zig module and installed executable.
- [ ] `zig-clap` is pinned by verified commit and compiler-generated package hash.
- [ ] Existing home configuration loads through typed codec-backed decoding.
- [ ] Private configuration creation and explanation work without dispatch.
- [ ] Codex fresh, resume and close operations work through both public interfaces.
- [ ] Session ownership, checkpoint ordering and uncertainty rules survive failure injection.
- [ ] Process groups, Linux parent-death handling, cooperative cancellation and guaranteed direct-child reap pass native tests.
- [ ] All required build, fuzz and benchmark commands pass.
- [ ] Allocator, descriptor, worker and child-process checks pass.
- [ ] Live Codex smoke evidence is recorded separately from fixture evidence.
- [ ] Documentation and the feature grid accurately describe shipped capabilities and limitations.
- [ ] The sprint ledger reflects the delivered status.
- [ ] The Zig-only PR is merged into `dev`, the root checkout is updated, and the watcher and task worktree are cleaned up according to repository instructions.
