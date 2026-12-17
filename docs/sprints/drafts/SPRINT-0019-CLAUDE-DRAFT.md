# Sprint 0019: Vertical Slice 1 — single-process Zig `agent` over the Codex CLI route

Chapter: `CHAPTER-0002` - The headless Zig harness
Draft: Claude (independent). Target: Zig 0.17.1 only. No Go or Rust changes.

## Context

Sprint 0018 landed the clean-sheet `Codec(T)`. The Zig tree is still a codec library with no product surface: no executable, no config, no session store, no child-process transport. Chapter 0002 makes Zig the tip implementation and asks for a headless harness built from simple local decisions. This sprint cuts the first vertical slice through every layer: `agent "prompt"` resolves `~/.agent/config.json`, opens a durable session, drives one Codex CLI turn in a **single process** (no `_turn` re-exec), prints only the final answer on stdout, and leaves a session that `--resume` and `--close` can act on honestly. Everything else (four other routes, steering, HTTP/WS, workflows) is deferred, but the seams they need are fixed here.

**L0.** One binary, one process, one route, honest outcomes.
**L1.** Codec moves to `src/codec/` and gains two small extensions (string-keyed maps, opt-in unknown-key tolerance). New modules: `config`, `store`, `transport/proc`, `providers/codex_cli`, `session`, and a zig-clap CLI that consumes only the public `agent` module.
**L2.** Sections 2–7 below.

---

## 1. Goals, Non-Goals & Deliberate Deferrals

### Goals

1. **Layout.** Codec under `zig/src/codec/`, still imported as `@import("codec")`; `just zig-check`, `zig-fuzz`, `zig-bench` stay green. New `agent` library module and `agent` executable. `Hejsil/zig-clap` pinned at `0.13.0` (commit `16536116d63546662a96e7b8d6111334704206dc`).
2. **Config.** `Codec(T)` decode and validation of `~/.agent/config.json`; `--create-config` (0600, never overwrites); resolution precedence with rejection before any process launch; `--explain`; `--timeout`.
3. **Store.** `~/.agent/sessions/<id>/` (0700) with `owner.lock` (flock), atomic `session.json` (`idle | running | uncertain`), append-only `events.jsonl`. Checkpoint before dispatch; outcome durable before any continuation command is printed.
4. **Process transport.** Own process group, Linux `PR_SET_PDEATHSIG(SIGTERM)`, SIGTERM → grace → SIGKILL with guaranteed reap, cooperative cancellation from SIGINT/SIGTERM/SIGHUP with cancel-protected cleanup, opt-in `--cancel-on-stdin-eof`.
5. **Session API + Codex CLI route.** Public `Session` (`start`, `resume`, `turn`, `close`), streaming events, deadline and cancellation, typed outcome that separates definite failure from uncertainty, usage, native thread ID; access `full | workspace | read-only`; `--output-schema`; rollout archival on close.
6. **CLI.** stdout = final answer only. stderr = diagnostics, session ID, continuation command. `--resume`, `--close`, `--output-schema`, `--explain`, `--create-config`, and a ~40 LOC OSC 7501 `REX_BLOCK` seam.

### Non-Goals

- Quirk parity with Rust or Go: no `_turn` re-exec, no `--mode`, no lock inheritance by children, no Rust transcript format, no hard-link publish dance where `File.Atomic.link` already gives no-overwrite.
- Local JSON Schema validation of answers (`h0rv/jsonschema` stays out). This sprint checks the schema file is well-formed JSON before dispatch and the answer is well-formed JSON after.
- Windows. macOS compiles on the fallback spawn path but is not qualified; **Linux x86_64 on Bob is the qualified platform**.

### Deliberate Deferrals (seam left, nothing built)

| Deferred | Seam left this sprint |
| --- | --- |
| `steer.sock` + `agent steer` | `Session.turn` owns a single-frame event loop; a later `steer` adds one more input to that loop. `Provider` vtable reserves `steer: ?*const fn` as `null`. |
| `lalinsky/dusty` | Not added to `build.zig.zon`. No HTTP/WS route exists yet, and staying libc-free keeps the raw `fork` path in `proc.zig` safe. Add with the first Pi or app-server route. |
| Workflow API | None needed; `Session` is the unit it will compose. |
| Claude Code, Antigravity, Codex app-server, Pi routes | `config.resolve` already selects all five providers; `session.zig` rejects the four unbuilt ones before launch with `error.RouteUnavailable`. |
| `--router`, `--api-key-env`, `--harness-args`, role tool filters | Config fields decode and validate now; flags are added with the routes that use them. |
| Pi compaction behavior | `compaction` and router `contextWindow`/`maxTokens` decode and validate now; unused until Pi. |

---

## 2. Architecture & Verified Zig 0.17.1 API Signatures

### 2.1 Layout

```
zig/
  build.zig            # codec module, agent module, agent exe, fake_codex test exe
  build.zig.zon        # + .dependencies.clap (0.13.0)
  src/
    codec/             # moved verbatim: root cursor decode diag encode layout meta number schema workspace
    agent.zig          # root of module "agent": re-exports the public API below
    config.zig
    store.zig
    session.zig
    transport/proc.zig
    providers/codex_cli.zig
    cli/main.zig       # root of the exe; imports only "agent", "clap", std
    cli/osc.zig
  tests/
    agent.zig          # integration suite against fake_codex
    fake_codex.zig     # scripted stand-in for `codex`
```

`build.zig` changes: every `b.path("src/root.zig")` becomes `b.path("src/codec/root.zig")` (module definition, `cf_options.addOptionPath("codec_root", …)`, the Debug/ReleaseSafe `check` modules, fuzz). Add `agent_mod = b.addModule("agent", .{ .root_source_file = b.path("src/agent.zig"), .imports = &.{.{ .name = "codec", .module = codec_mod }} })`; `exe = b.addExecutable(.{ .name = "agent", .root_module = b.createModule(.{ .root_source_file = b.path("src/cli/main.zig"), .imports = agent + clap }) })`; `b.installArtifact(exe)`. Add `tests/agent.zig` to the suites table with a build option carrying the installed `fake_codex` path. `check` gains the agent module and exe in Debug and ReleaseSafe. Files under `src/` outside `codec/` must import the codec only as `@import("codec")`.

`build.zig.zon`: `zig fetch --save=clap https://github.com/Hejsil/zig-clap/archive/16536116d63546662a96e7b8d6111334704206dc.tar.gz` (network needed; the package is not in `~/.cache/zig/p`). Upstream manifest: `.name = .clap`, `.version = "0.13.0"`, `.minimum_zig_version = "0.17.0-dev.1941+71115f0ab"`, module name `clap`.

### 2.2 Codec extensions (`src/codec/`)

The codec today has closed objects only and no string-keyed map. Config has user-keyed sections and Codex events carry fields we do not model. Two additions, nothing else:

```zig
// root.zig
pub fn Map(comptime V: type) type {
    return struct {
        entries: []const Entry = &.{},
        pub const Entry = struct { key: []const u8, value: V };
        pub const codec_map = {};                       // marker read by meta.zig
        pub fn get(m: @This(), key: []const u8) ?*const V { … linear scan … }
    };
}
```

- Wire form is a JSON object. Insertion order preserved. Duplicate key → `error.DuplicateKey`. Honors the field's `max_items`. Schema: `{"type":"object","additionalProperties":<V schema>}`. Measured and allocated by the same count-then-allocate pass as a slice of structs.
- Struct-level `pub const json_schema = .{ .unknown_keys = .ignore }`: unknown keys are skipped with the existing `cursor.skipValue(ctx, remaining_depth)`; duplicates of known keys still fail. Schema omits `additionalProperties:false` for that struct. Default stays `.reject`. Config types never use `.ignore`.

### 2.3 `config.zig`

```zig
pub const Access   = enum { full, workspace, @"read-only" };
pub const Provider = enum { codex, @"codex-app-server", claude, agy, pi };
pub const Caller   = enum { shell, claude, codex };

pub const File = struct {                       // every field optional via json_schema .fields.<f>.required = false
    default: ?[]const u8 = null,
    providers: ?Providers = null,               // closed struct: codex, @"codex-app-server", claude, agy, pi : ?[]const u8
    callers: ?Callers = null,                   // closed struct: claude, codex : ?[]const u8
    roles: ?codec.Map(Role) = null,
    aliases: ?codec.Map([]const u8) = null,     // alias name -> model
    router: ?[]const u8 = null,
    routers: ?codec.Map(Router) = null,
    access: ?Access = null,
    compaction: ?Compaction = null,
};
pub const Role       = struct { model: ?[]const u8 = null, effort: ?[]const u8 = null, access: ?Access = null, tools: ?ToolFilter = null };
pub const ToolFilter = struct { allow: ?[]const []const u8 = null, deny: ?[]const []const u8 = null };
pub const Router     = struct { baseURL: []const u8, apiKeyEnv: []const u8, contextWindow: ?u32 = null, maxTokens: ?u32 = null };
pub const Compaction = struct { enabled: ?bool = null, reserveTokens: ?u32 = null, keepRecentTokens: ?u32 = null,
                                modelOverrides: ?codec.Map(CompactionOverride) = null };

pub const Loaded = struct { file: File, path: []const u8 };          // slices live in the caller's arena
pub fn load(arena: Allocator, io: Io, home: []const u8, diag: *Diagnostic) LoadError!Loaded;   // missing file => empty File
pub fn validate(file: *const File, diag: *Diagnostic) ValidateError!void;
pub fn createStarter(io: Io, home: []const u8) CreateError!void;      // error.Existing if anything is at the path

pub const Request = struct { provider: ?Provider = null, model: ?[]const u8 = null, role: ?[]const u8 = null,
                             effort: ?[]const u8 = null, access: ?Access = null, caller: Caller };
pub const Source  = enum { explicit, role, provider_default, caller, global_default, builtin };
pub const Resolved = struct { provider: Provider, model: []const u8, model_source: Source,
                              effort: ?[]const u8, access: Access, access_source: Source, role: ?[]const u8 };
pub fn resolve(file: *const File, req: Request, diag: *Diagnostic) ResolveError!Resolved;      // pure; no I/O
pub fn detectCaller(environ: *const std.process.Environ.Map) error{CallerConflict}!Caller;
pub fn parseTimeout(text: []const u8) error{InvalidTimeout}!Io.Duration;                       // "300s" | "20m" | "300"; > 0
```

Behavior (product parity, from `docs/rust-index/sources/configuration.md`):

- **Model:** explicit → role → provider default (when `--provider` given) → caller default → `default`. Aliases are applied once to the chosen name (no chained aliases; an alias naming another alias is a validation error, which removes any need to chase chains).
- **Provider:** explicit, else inferred from the model by a small static prefix table in `config.zig` (`gpt-`, `o1`/`o3`/`o4`, and the Codex family names → `codex`; `claude-` and Claude family names → `claude`; `gemini-` → `agy`; `diffusion/` → `pi`). Unknown model without `--provider` → `error.UnknownModel` naming the flag.
- **Access:** explicit → role → config `access` → `full`. `workspace` only on Codex routes; `agy` only `full`. Role `tools` on a Codex route → rejected.
- **Caller:** `AGENT_CALLER`, else `CLAUDECODE`/`CLAUDE_CODE_SESSION_ID` → claude, `CODEX_THREAD_ID` → codex, both → `error.CallerConflict`, else shell.
- **Validation:** names contain no space, tab, CR, LF, NUL; `router` must name a `routers` entry or the built-in `diffusion`; `Router` strings non-empty.
- **Starter config:** the same content as `crates/agent-cli/tests/fixtures/cli/starter-config.json`, encoded by `Codec(File).encode` from a comptime `File` literal so the starter always round-trips through our own decoder.
- `--explain` prints `Codec(Explain).encode` of `{ resolved, caller, config_path, state_root, timeout_seconds }` to stdout and exits 0 with no session and no process.

### 2.4 `store.zig`

```zig
pub const Id    = [40]u8;                                  // "session_" + 32 lowercase hex, from io.randomSecure
pub const State = enum { idle, running, uncertain };
pub const Record = struct {
    version: u32 = 1, id: []const u8, state: State,
    provider: config.Provider, model: []const u8, effort: ?[]const u8, access: config.Access,
    workdir: []const u8, native_id: ?[]const u8, turns: u32,
    created_ms: i64, updated_ms: i64, uncertain_reason: ?[]const u8,
};
pub const Handle = struct {                                // owns: dir handle, lock fd, events fd
    dir: Io.Dir, lock: Io.File, events: Io.File,
    pub fn create(io: Io, root: Io.Dir, id: *const Id, first: *const Record) CreateError!Handle;
    pub fn open(io: Io, root: Io.Dir, id: []const u8) OpenError!Handle;            // error.Busy if lock held, error.NotFound
    pub fn readRecord(h: *Handle, arena: Allocator, io: Io) ReadError!Record;
    pub fn writeRecord(h: *Handle, io: Io, rec: *const Record) WriteError!void;    // atomic + fsync file + fsync dir
    pub fn appendLine(h: *Handle, io: Io, line: []const u8) WriteError!void;       // one write: line ++ "\n"
    pub fn syncEvents(h: *Handle, io: Io) WriteError!void;
    pub fn remove(h: *Handle, io: Io) RemoveError!void;                            // deletes the three known files, then the dir
    pub fn deinit(h: *Handle, io: Io) void;                                        // unlock + close; cannot fail
};
pub fn openRoot(io: Io, state_dir_flag: ?[]const u8, environ: *const Environ.Map) RootError!Io.Dir;  // --state-dir, AGENT_STATE_DIR, ~/.agent
```

- `owner.lock`: `dir.createFile(io, "owner.lock", .{ .read = true, .truncate = false, .permissions = .fromMode(0o600) })` then `file.tryLock(io, .exclusive)`; `false` → `error.Busy`. Zig opens with `O_CLOEXEC`, so children never hold the lock.
- `session.json`: `dir.createFileAtomic(io, "session.json", .{ .permissions = .fromMode(0o600), .replace = true })`, encode through `atomic.file.writer(io, &buf)`, `flush`, `atomic.file.sync(io)`, `atomic.replace(io)`, `defer atomic.deinit(io)`, then fsync the directory.
- `events.jsonl`: opened append-only 0600. Native provider lines are stored **verbatim**. Harness lines are `Codec(HarnessEvent)` with `type` values prefixed `agent.` (`agent.turn_started`, `agent.outcome`, `agent.unparsed{text}`), so no raw-JSON embedding is ever needed. fsync at checkpoint and at outcome, not per line.

### 2.5 `transport/proc.zig`

```zig
pub const Spec = struct {
    argv: []const []const u8,                  // argv[0] resolved against PATH by proc before fork
    cwd: []const u8,
    environ: *const std.process.Environ.Map,
    stdin: Io.File,                            // a regular file; never a pipe (see 6.3)
};
pub const Child = struct {
    pid: std.posix.pid_t,                      // also the pgid
    stdout: Io.File, stderr: Io.File,
    pub fn spawn(gpa: Allocator, io: Io, spec: Spec) SpawnError!Child;
    pub fn tryReap(c: *Child) ?Term;                                   // wait4(WNOHANG)
    pub fn reapBy(c: *Child, io: Io, deadline: Io.Timeout) Io.Cancelable!?Term;   // 10 ms WNOHANG steps
    pub fn terminate(c: *Child, io: Io, grace: Io.Duration) Term;      // never fails, never canceled, always reaps
};
pub const Term = std.process.Child.Term;       // union(enum){ exited: u8, signal: posix.SIG, stopped, unknown: u32 }
pub fn runToEnd(gpa: Allocator, io: Io, spec: Spec, limit: usize, timeout: Io.Timeout) RunError!RunResult;  // for `codex archive`
```

- **Linux spawn (qualified path).** `std.process.spawn` has no pre-exec hook and no PDEATHSIG support (`Io/Threaded.zig` `spawnPosix`), so `proc.zig` owns a ~120 LOC fork/exec. Before fork: resolve the executable to an absolute path, build NUL-terminated `argv`/`envp`, create stdout/stderr pipes and an error pipe with `linux.pipe2(.{ .CLOEXEC = true })`, record `linux.getpid()`. Child, raw syscalls only: `dup2` ×3, `setpgid(0, 0)`, `prctl(PR.SET_PDEATHSIG, SIGTERM)`, exit if `getppid()` no longer equals the recorded parent, `chdir`, `execve`; on failure write `errno` to the error pipe and `exit_group(127)`. Parent: close child ends, read the error pipe (EOF = exec succeeded), wrap fds as `Io.File{ .handle = fd, .flags = .{ .nonblocking = false } }`.
- **Other POSIX (compiles, unqualified).** `std.process.spawn(io, .{ .argv, .cwd = .{ .path = … }, .environ_map, .stdin = .{ .file = … }, .stdout = .pipe, .stderr = .pipe, .pgid = 0 })`; no PDEATHSIG.
- **`terminate`.** Under `io.swapCancelProtection(.blocked)`: `posix.kill(-pid, .TERM)` → poll `wait4(WNOHANG)` up to `grace` (default 5 s) → `posix.kill(-pid, .KILL)` → blocking `wait4`. After every reap, normal or not, one more `posix.kill(-pid, .KILL)` (ignoring `ESRCH`) sweeps stragglers in the group.

### 2.6 `providers/codex_cli.zig`

```zig
pub const TurnInput = struct { route: *const config.Resolved, workdir: []const u8, native_id: ?[]const u8,
                               schema_path: ?[]const u8, codex_exe: []const u8, codex_home: []const u8 };
pub fn buildArgv(arena: Allocator, in: TurnInput) Allocator.Error![]const []const u8;
pub fn buildEnviron(arena: Allocator, parent: *const Environ.Map, codex_home: []const u8) Allocator.Error!Environ.Map;
pub const Event = union(enum) {                       // json discriminator "type"; every arm .unknown_keys = .ignore
    @"thread.started": struct { thread_id: []const u8 },
    @"turn.started": struct {},
    @"item.completed": struct { item: Item },         // Item{ type: []const u8, text: ?[]const u8 }
    @"turn.completed": struct { usage: ?WireUsage },
    @"turn.failed": struct { @"error": WireError },   // WireError{ message: []const u8 }
    @"error": struct { message: []const u8 },
};
pub const Fold = struct {                             // pure state machine; no I/O; unit-testable line by line
    pub fn feed(f: *Fold, arena: Allocator, line: []const u8) FeedError!?session.Event;
    pub fn finish(f: *const Fold, term: proc.Term) session.Outcome;
};
pub fn rolloutPresent(io: Io, codex_home: Io.Dir, native_id: []const u8) bool;
pub fn archive(gpa: Allocator, io: Io, in: ArchiveInput) ArchiveError!void;
```

Wire contract (Codex CLI 0.177.3, from `crates/agent-harness/src/codex_exec.rs` and local `codex exec --help`):

- Open: `codex exec --skip-git-repo-check -C <workdir> [--sandbox read-only|workspace-write] --json --model <m> [-c approval_policy=never] [-c model_reasoning_effort="<effort>"] [--output-schema <path>] -- -`. Access `full` → `--sandbox danger-full-access` and no approval override; `workspace` → `workspace-write`; `read-only` → `read-only`; both sandboxed modes add `-c approval_policy=never`.
- Resume: same `exec …` prefix, then `resume -- <thread_id> -`.
- Prompt arrives on stdin. Environment is rebuilt from an allowlist (`HOME PATH USER LOGNAME SHELL TMPDIR TERM LANG TZ SSL_CERT_FILE SSL_CERT_DIR`, proxy variables in both cases, every `LC_*`) plus `CODEX_HOME` and `AGENT_CALLER=codex`.
- `Event` decodes with one pass; `error.UnknownTag` means an event type we do not model, which is appended to `events.jsonl` verbatim and otherwise ignored. Any other decode error is a protocol error.
- Usage: `input = input_tokens − cached_input_tokens` (floor 0), `cached = cached_input_tokens`, `output = output_tokens − reasoning_output_tokens` (floor 0), `reasoning = reasoning_output_tokens`.
- Answer = `text` of the last `item.completed` whose `item.type == "agent_message"`.

### 2.7 `session.zig` (public API)

```zig
pub const Usage = struct { input: u64 = 0, cached: u64 = 0, output: u64 = 0, reasoning: u64 = 0 };
pub const Event = union(enum) {                 // payload slices are valid only during the sink call
    native_thread: []const u8, accepted, message: []const u8, usage: Usage, diagnostic: []const u8,
    pub fn dupe(e: Event, arena: Allocator) Allocator.Error!Event;
};
pub const Sink = struct { ctx: ?*anyopaque, on_event: *const fn (ctx: ?*anyopaque, event: Event) void };

pub const Outcome = union(enum) {
    completed: struct { answer: []const u8, usage: Usage, native_id: []const u8, resumable: bool },
    failed:    struct { kind: FailKind, message: []const u8 },        // definite: session returns to idle
    uncertain: struct { reason: UncertainReason, message: []const u8 },// session becomes uncertain
};
pub const FailKind = enum { spawn_failed, provider_rejected, canceled_before_accept, timed_out_before_accept };
pub const UncertainReason = enum { canceled, timed_out, protocol_incomplete, protocol_invalid, line_too_long,
                                   nonzero_exit, no_answer, crashed_owner };

pub const Env = struct { gpa: Allocator, io: Io, state_root: Io.Dir, environ: *const Environ.Map,
                         codex_exe: []const u8 = "codex", grace: Io.Duration = .fromSeconds(5) };
pub const TurnRequest = struct { prompt: []const u8, output_schema: ?[]const u8 = null,   // schema JSON text
                                 access_override: ?config.Access = null,
                                 deadline: Io.Timeout = .none, sink: ?Sink = null };

pub const Session = struct {
    pub fn start(env: Env, route: config.Resolved, workdir: []const u8) StartError!Session;
    pub fn @"resume"(env: Env, id: []const u8) ResumeError!Session;   // Busy, NotFound, Uncertain, RouteUnavailable
    pub fn turn(s: *Session, arena: Allocator, req: TurnRequest) TurnError!Outcome;
    pub fn close(s: *Session) CloseError!void;                        // archive native thread, remove session dir
    pub fn deinit(s: *Session) void;                                  // release lock and fds; cannot fail
    pub fn id(s: *const Session) []const u8;
    pub fn state(s: *const Session) store.State;
    pub fn nativeId(s: *const Session) ?[]const u8;
};
```

`turn` returns an `Outcome` for everything that happened to the *turn*; `TurnError` is reserved for failures of the harness itself (`OutOfMemory`, store write failure). Cancellation is not an error to the caller: a canceled turn returns `.failed{canceled_before_accept}` or `.uncertain{canceled}` after cleanup, then `turn` calls `io.recancel()` so the caller's own frame still observes `error.Canceled` at its next cancellation point.

**Turn sequence (one frame, no helper tasks):**

1. Refuse unless state is `idle`. Write the schema (if any) and the prompt to 0600 files in the session dir (`schema.json`, `input.txt`).
2. **Checkpoint:** `appendLine(agent.turn_started)`, `syncEvents`, `writeRecord(state = running)`.
3. `proc.Child.spawn` with stdin = `input.txt`.
4. Loop on `Io.File.MultiReader` over `{stdout, stderr}`: `mr.fill(64 KiB, req.deadline)`, then take every complete line from `mr.reader(0)`: `appendLine` verbatim, `Fold.feed`, forward the resulting `Event` to the sink. stderr keeps only its last 16 KiB. A line that passes 32 MiB without a newline ends the loop as `line_too_long`. On `thread.started`, `writeRecord` with `native_id` **before** forwarding the event.
5. Loop exit: EOF → `reapBy(deadline)`; `error.Timeout`, `error.Canceled`, protocol error → `terminate`.
6. `Fold.finish(term)` → `Outcome`. On `completed`, `rolloutPresent` decides `resumable`.
7. **Outcome durable:** `appendLine(agent.outcome)`, `syncEvents`, `writeRecord(state = idle | uncertain)`. Delete `input.txt` and `schema.json`. Only then return.

Steps 5–7 run under `io.swapCancelProtection(.blocked)`.

**Outcome rules.** `completed` needs: exit 0, `turn.completed` seen, non-empty answer. `failed{provider_rejected}` needs `turn.failed` or `error` **and** a clean protocol end; `failed{…_before_accept}` when the stop happened before `turn.started`. Everything else is `uncertain`. `completed` with `resumable = false` (rollout missing) still delivers the answer but stores state `uncertain`.

**Resume rules.** `uncertain` → refused; the message directs `--close` and a fresh start. `running` with the lock free means the previous owner died: rewrite to `uncertain{crashed_owner}` and refuse the same way. `access_override` applies to one turn and is not persisted.

### 2.8 `cli/`

```zig
pub fn main(init: std.process.Init) !void     // init.minimal.args, init.gpa, init.arena, init.io, init.environ_map
```

- Parse with `clap.parse(clap.Help, &params, parsers, init.minimal.args, .{ .allocator = gpa, .diagnostic = &diag })`; params from `clap.parseParamsComptime`. Flags: `<prompt>`, `--provider`, `--model`, `--role`, `--effort`, `--access`, `-C/--workdir`, `--timeout`, `--state-dir`, `--resume <id>`, `--close <id>`, `--output-schema <file>`, `--explain`, `--create-config`, `--cancel-on-stdin-eof`, `--help`, `--version`. Enum flags use `clap.parsers.enumeration(T)`.
- Combination rules, checked before any I/O: `--create-config` alone; `--close` allows only `--state-dir` and `--timeout`, no prompt; `--resume` rejects `--provider`, `--model`, `--role`, `--effort`. Prompt is the positional, or stdin when the positional is absent or `-`; with `--cancel-on-stdin-eof` the positional is required and stdin must be a pipe.
- **Signals and cancellation.** A global `Io.Event` plus `std.atomic.Value(u8)` reason. `posix.sigaction` for `INT`, `TERM`, `HUP` with `SA.RESETHAND`: the handler stores the signal number and calls `event.set(io)`; a second signal takes the default fatal action. `main` runs the turn as `io.concurrent(runTurn, …)`, waits on "turn finished or event set" with `Io.Select`, and on the event calls `future.cancel(io)`, which returns the turn's `Outcome` after its protected cleanup. `--cancel-on-stdin-eof` adds one more concurrent task that reads stdin to EOF and sets the same event. Both helpers are canceled and awaited before `main` returns.
- **Output.** stdout: the answer plus a trailing newline if missing, written once after the outcome is durable. stderr: `session: <id>`, the resolved route, and on a resumable outcome `continue: agent --resume <id> "<prompt>"`. An uncertain outcome prints `close: agent --close <id>` instead.
- **Exit codes (Zig contract):** 0 completed; 1 definite failure; 2 usage, config, or pre-launch rejection; 3 uncertain; 124 timed out; 128+signal when canceled by a signal.
- **`osc.zig`.** When `REX_BLOCK` is set and stderr is a TTY, emit OSC 7501 `program_status` `working` at dispatch and `done`/`error` at outcome, exactly as specified in `zig/docs/architecture-and-libraries.md` §4. Two functions, no state.
- Test hook: `AGENT_CODEX_BIN` overrides `Env.codex_exe`.

---

## 3. Three Promises: Ownership & Concurrency Analysis

Promises: **allocate by lifetime, communicate by value, join before returning.**

| Module / boundary | Allocate by lifetime | Communicate by value | Join before returning |
| --- | --- | --- | --- |
| `codec` extensions | `Map` entries land in the same result allocation as slices; no new lifetime. | Decoded value owns copies; nothing aliases the input. | No concurrency. |
| `config` | One arena per invocation holds file bytes and the decoded `File`. `resolve` is pure and returns slices into that arena or static strings. | `Resolved` is copied into `Record` strings by `Session.start`, so a session never points at config memory. | No concurrency. |
| `store` | `Handle` owns exactly three fds, released by `deinit`. `readRecord` allocates in a caller arena. | `Record` is passed by pointer for the duration of a call and encoded immediately. Cross-process exclusion is the flock, not shared memory. | No tasks. Each write returns only after its fsync. |
| `transport/proc` | Fork-time `argv`/`envp`/path buffers live in a scoped arena freed after exec is confirmed. `Child` owns pid and two fds. | Parent and child share nothing after fork except pipes. | `terminate` always reaps; no code path returns a live pid. |
| `providers/codex_cli` | `Fold` keeps the last answer and thread ID in the turn arena. | Wire events decode into fresh values per line. | Pure state machine. |
| `session` | Session-lifetime strings (id, model, native id, workdir) in a session arena on `env.gpa`. Per-turn data in the caller's turn arena, so `Outcome` slices live exactly as long as the caller chose. | Sink events borrow the line buffer only during the call; `Event.dupe` is the documented way to keep one. `Outcome` is a value in the caller's arena. | The turn loop is one frame using `MultiReader`; it starts no tasks. Child reaped and outcome persisted before return, under cancel protection. |
| `cli` | `init.arena` for process-lifetime data, one turn arena. | The signal handler passes one byte through an atomic and sets an `Io.Event`. | Turn future, stdin watcher awaited or canceled-and-awaited before `main` returns. |

Two constraints that follow and must be written into doc comments:

- **Spawn and reap in the same task.** PDEATHSIG fires when the *thread* that forked exits. `Session.turn` forks and reaps within one call, so the thread is occupied for the child's whole life. Embedders may call `turn` from any task but must not split it.
- **The signal handler does two things only:** an atomic store and `Io.Event.set` (atomic exchange plus futex wake). No allocation, no I/O, no locks.

---

## 4. Zig 0.17.1 Stdlib & Token-Cache Verification Notes

Compiler `/usr/bin/zig` 0.17.1, std_dir `/usr/lib/zig/std`. Everything below was read in the installed sources.

### 4.1 Stdlib APIs relied on

| File | Verified API |
| --- | --- |
| `start.zig`, `process.zig` | `pub fn main(init: std.process.Init) !void`; `Init{ minimal{ environ, args }, arena, gpa, io, environ_map, preopens }`; default `io` is `std.Io.Threaded`. |
| `process.zig` | `spawn(io, SpawnOptions) SpawnError!Child`; `SpawnOptions{ argv, cwd: Child.Cwd (.inherit \| .dir \| .path), environ_map: ?*const Environ.Map, stdin/stdout/stderr: StdIo (.inherit \| .file \| .ignore \| .pipe \| .close), pgid: ?posix.pid_t, … }`; `run(gpa, io, RunOptions{ argv, stdout_limit, stderr_limit, cwd, environ_map, timeout })`. |
| `process/Child.zig` | `Term = union(enum){ exited: u8, signal: posix.SIG, stopped, unknown: u32 }`. `kill(child, io)` sends SIGTERM to the pid only and then waits: **no group kill, no SIGKILL escalation**, so we do not use it. |
| `Io/Threaded.zig` | `spawnPosix` forks, applies `setpgid(0, pgid)`, execs; pipes are CLOEXEC; **no pre-exec hook, no PDEATHSIG** anywhere in std except the constant `os/linux.zig` `PR.SET_PDEATHSIG`. |
| `os/linux.zig`, `posix.zig` | `fork`, `execve`, `setpgid`, `getppid`, `prctl`, `pipe2`, `wait4`, `fsync`; `posix.kill(pid, sig)` (negative pid = group); `posix.sigaction(sig, ?*const Sigaction, ?*Sigaction) void`; `posix.sigemptyset()`; `SA.RESETHAND`. |
| `Io.zig` | `Timeout = union(enum){ none, duration, deadline }`; `Duration.fromSeconds/fromMilliseconds`; `io.concurrent(fn, args) ConcurrentError!Future(T)`; `Future.cancel(io) T`, `.await(io) T`; `Group`; `Select(U)`; `Event{ set, wait, waitUncancelable }`; `io.swapCancelProtection(.blocked) CancelProtection`; `io.recancel()`; `io.checkCancel()`; `io.sleep(duration, clock)`; `io.randomSecure(buf)`; `Cancelable = error{Canceled}`. |
| `Io/File.zig` | `tryLock(file, io, .exclusive) LockError!bool`; `unlock(file, io)`; `sync(file, io)`; `isTty(io)`; `stat(io)`; `writer(io, buf)`; `writeStreamingAll(io, bytes)`; `Permissions.fromMode(0o600)`; `Flags{ nonblocking }`; `stdout()/stderr()/stdin()`. |
| `Io/File/Atomic.zig` | `link(io)` fails with `PathAlreadyExists`; `replace(io)` needs `.replace = true`; `deinit(io)`. Neither syncs, so we call `atomic.file.sync(io)` first. |
| `Io/File/MultiReader.zig` | `init(mr, gpa, io, streams, files)`, `Buffer(n).toStreams()`, `fill(mr, unused_capacity, timeout) FillError!void` (`error.EndOfStream` when all streams end), `reader(mr, index) *Io.Reader`, `checkAnyError`, `deinit`. This is what `process.run` uses; it gives two-pipe reads with a deadline in one frame. |
| `Io/Dir.zig` | `openDir`, `openFile`, `createFile(io, path, .{ read, truncate, exclusive, permissions })`, `createDirPathStatus(io, path, permissions)`, `createFileAtomic(io, path, .{ permissions, make_path, replace })`, `statFile`, `deleteFile`, `readFileAlloc`, `walk`. |
| `process/Environ.zig` | `Map.init(allocator)`, `put`, `get`, `contains`, `deinit`. |

**Confirm at implementation (not read, or behavior not exercised):** directory fsync (no `Dir.sync`; plan is `Io.File{ .handle = dir.handle, .flags = .{ .nonblocking = false } }.sync(io)`, fallback `linux.fsync(dir.handle)`); `Dir.deleteDir` name; the exact `FillError` member for an elapsed timeout; that `error.Canceled` from `fill` leaves `MultiReader` safe to `deinit`.

### 4.2 zig-clap 0.13.0 (read at the tagged commit)

`clap.parse(comptime Id, comptime params, comptime value_parsers, arguments: std.process.Args, opt: ParseOptions) !Result(…)` with `.args`, `.positionals`, `.deinit()`; `ParseOptions{ allocator, diagnostic: ?*Diagnostic = null, assignment_separators = "=", terminating_positional = maxInt }`; `Diagnostic.reportToFile(io, file, err)`; `clap.helpToFile(io, file, Id, params, opts)`; `clap.parseParamsComptime(str)`; `clap.parsers.default`, `clap.parsers.enumeration(T)`.

### 4.3 Token-cache worked examples

Cache root `/home/tyler/src/agent-harness-token-cache`. The semantic index covers JSON-codec topics only, so these were found by searching the cached repositories directly.

| Feature | Worked example | Fit |
| --- | --- | --- |
| Exclusive file lock | ghostty `src/cli/ssh-cache/DiskCache.zig` L95–104: `file.tryLock(io, .exclusive)` + `defer file.unlock(io)` | Fits `owner.lock` directly. |
| Atomic replace, 0600 | same file L280–300: `createFileAtomic(io, name, .{ .permissions = .fromMode(0o600), .replace = true })`, writer, `flush`, `replace(io)` | Fits `session.json`. It does not fsync; we add file and directory sync. |
| Create without overwrite | groovebasin `server/Config.zig` L338–341: `createFileAtomic(io, path, .{})`, `writeStreamingAll`, `link(io)` | Fits `--create-config`: `link` fails if the path exists. |
| Signal → `Io` bridge | awebo `src/server/cli/server/run.zig` L18–43, L131: global `Io.Event`, `posix.Sigaction` handler calling `event.set(io)`, `waitUncancelable`, `io.concurrent` + `future.cancel(io)` | Fits the CLI cancellation path. We add `SA.RESETHAND` and a reason byte. |
| Spawn with pipes and env | zls `src/bsp.zig` L116–128: `std.process.spawn(io, .{ .argv, .cwd, .environ_map, .stdin = .pipe, … })` with `error.Canceled` passthrough | Fits the non-Linux path and `runToEnd`. |
| Cancel-protected cleanup | zls `src/bsp.zig` L964–965: `const old = io.swapCancelProtection(.blocked); defer _ = io.swapCancelProtection(old);` | Fits `terminate` and turn steps 5–7. |

**Not found in the cache:** any use of `.pgid` or `PR_SET_PDEATHSIG`; `vercel-labs/fx`; `joelreymont/pz`; `lalinsky/dusty`; zig-clap at 0.13.0 (the cached copy is `main`, which requires Zig 0.18-dev and does not build on 0.17.1). The fork/exec path therefore has no worked example and gets the heaviest tests (§7). Task T0 adds zig-clap 0.13.0 to the cache as the architecture doc asks.

---

## 5. Parallelizable Task Breakdown

```
T0 ──┬── T1 ──┬── T4 ───────────┐
     ├── T2 ──┼── T5 ── T6 ── T7 ── T8
     └── T3 ──┘────────┘
```

After T0, **T1, T2, T3 run in parallel**. T4 and T5 run in parallel once their inputs land. No two tasks own the same file; `src/agent.zig` is created by T0 with all re-export lines present and commented out, and each task uncomments its own line.

| Task | Owns | Depends | Acceptance |
| --- | --- | --- | --- |
| **T0 Layout** | `build.zig`, `build.zig.zon`, move `src/*.zig` → `src/codec/`, `src/agent.zig`, stub `src/cli/main.zig`, `Justfile` if a recipe path changes | — | `just zig-check`, `just zig-fuzz`, `just zig-bench` pass with no test edits beyond paths. `zig build` installs `agent`; `agent --version` prints the zon version. `zig build --fetch` succeeds offline afterwards. Bench numbers within noise of `bench-compare` baseline. |
| **T1 Codec extensions** | `src/codec/{root,meta,decode,encode,layout,schema}.zig`, new cases in `tests/{main,adversarial,fuzz,compile_fail}.zig` | T0 | `Map(V)` round-trips; duplicate key, over-`max_items`, and non-object inputs fail with the right `WireError` and offset. `.unknown_keys = .ignore` skips nested unknown values to the depth limit and still rejects duplicate known keys. Schema output correct for both. Compile-fail case: `Map` of an unsupported `V`. Existing fuzz and bench suites unchanged and green. |
| **T2 Process transport** | `src/transport/proc.zig` | T0 | Unit tests with `/bin/sh` children: output captured; exec of a missing binary returns `error.FileNotFound` with no zombie; `terminate` on a TERM-ignoring child returns within grace + 1 s with `signal = KILL`; a grandchild in the group is gone afterwards; killing the test's parent helper with SIGKILL kills the child (PDEATHSIG); no fd leaks across 1,000 spawns (`/proc/self/fd` count stable). |
| **T3 Store** | `src/store.zig` | T0 | Dir 0700, files 0600. Second `open` while held → `error.Busy`; lock is released when the holder is SIGKILLed. `writeRecord` leaves either the old or new record under an injected failure between write and replace. `readRecord` rejects unknown keys and unknown states. A child spawned while the lock is held does not hold it. |
| **T4 Config** | `src/config.zig` | T1 | Decodes the Rust starter fixture and a copy of a real config shape. Table test covers every precedence row for model and access, each rejection (workspace on non-Codex, tools on Codex, unknown model, caller conflict, dangling router, alias-to-alias, bad names). `createStarter`: 0600 in a 0700 dir; existing file, symlink, or directory → `error.Existing`; ten concurrent creators yield exactly one success. `parseTimeout` table. Starter output decodes with `Codec(File)`. |
| **T5 Codex provider** | `src/providers/codex_cli.zig` | T1, T2 | `buildArgv` golden tests for open/resume × three access modes × effort × schema. `buildEnviron` drops non-allowlisted variables. `Fold` table tests over recorded JSONL transcripts: success, `turn.failed`, `error`, truncated stream, duplicate or changed `thread_id`, unknown event types, usage arithmetic with floors. |
| **T6 Session** | `src/session.zig`, `tests/fake_codex.zig` | T3, T5 | Against `fake_codex` (scenario chosen by prompt text): every `Outcome` variant is reachable; `session.json` is `running` at the moment the fake starts (the fake checks and reports it); `native_id` is on disk before the sink sees `native_thread`; state after each outcome matches §2.7; resume refuses `uncertain` and crashed-`running`; a canceled or timed-out turn leaves no process in the group. |
| **T7 CLI** | `src/cli/main.zig`, `src/cli/osc.zig` | T4, T6 | Subprocess tests: stdout is byte-exact answer + newline and nothing else in every scenario; stderr carries session ID and the right continuation or close line; all exit codes; every invalid flag combination exits 2 before a session dir exists; `--explain` creates nothing on disk; SIGINT mid-turn exits 130 with no orphan; second SIGINT kills immediately; `--cancel-on-stdin-eof` cancels on pipe close; OSC bytes appear only with `REX_BLOCK` and a TTY stderr. |
| **T8 Delivery** | `README.md` grid, `zig/README.md`, `docs/sprints/ledger.yaml`, `docs/sprints/SPRINT-0019.md` | T7 | Real-Codex smoke checklist (§7.4) recorded with outputs. Feature grid shows Zig: config, sessions, Codex CLI route; other routes marked not yet. Ledger entry `SPRINT-0019`, chapter `CHAPTER-0002`. PR targets `dev`. |

Working rules for every task: keep `just zig-watch` running, run `just zig-check` before handing off, and open each design with the §4.3 worked example it follows.

---

## 6. Subtle Failure Modes & Edge Cases

1. **`codex exec resume` accepts neither `-s/--sandbox` nor `-C`** in its own help (0.177.3). The verified Rust form places both on `exec` before the `resume` subcommand. T8's smoke test must prove a resumed read-only turn is actually sandboxed. If it is not, switch resume to `-c sandbox_mode="<mode>"` and rely on the spawn `cwd`. This is the largest open wire risk.
2. **PDEATHSIG is per thread and has a race.** Covered by "spawn and reap in one task" and the `getppid()` check after `prctl`.
3. **Prompt on a pipe can deadlock** (child fills stdout while we are blocked writing stdin). Avoided structurally: stdin is the regular file `input.txt`. It also means a crash leaves evidence of what was dispatched. The file is 0600 inside a 0700 dir and is removed when the outcome is durable.
4. **Grandchild keeps stdout open after the leader exits.** EOF never arrives; the deadline ends the loop and the group kill cleans up. Outcome is whatever `Fold` saw, which is `completed` only if `turn.completed` already arrived.
5. **Leader closes stdout and hangs.** `reapBy(deadline)` then `terminate`; outcome `uncertain{timed_out}` unless the protocol had ended cleanly.
6. **Cancel or timeout before `turn.started`** is a definite failure (nothing was accepted); after it, uncertain. `accepted` is keyed to `turn.started` only.
7. **Crash between checkpoint and spawn.** Record says `running`, lock is free. Next open rewrites to `uncertain{crashed_owner}`. Conservative on purpose: we cannot know whether Codex saw the turn.
8. **Crash after the answer but before the outcome write.** Same path as 7. The answer is recoverable from `events.jsonl`; the session is not resumable. Honest, not clever.
9. **`thread.started` repeated with a different ID, or a resumed turn reporting a different thread.** Protocol invalid → terminate → uncertain.
10. **A 32 MiB line.** Bounded by the explicit cap in the turn loop, since `MultiReader` grows its buffer. stderr is trimmed to its last 16 KiB each fill so it cannot grow either.
11. **Answer lacks a trailing newline, or is empty.** Newline is added only if missing. Empty answer is `uncertain{no_answer}`, never an empty success.
12. **`--output-schema` errors are three different things:** unreadable or malformed schema file → exit 2 before a session exists; answer not well-formed JSON → `uncertain{protocol_invalid}` with the raw text in `events.jsonl`; provider rejects the schema → `failed{provider_rejected}`.
13. **Session dir on a filesystem without flock or fsync semantics (some network mounts).** `tryLock` errors surface as a start failure; we do not fall back to lockless operation.
14. **Stale `input.txt`/`schema.json` after a crash.** Overwritten with truncate at the next turn; `remove` deletes them by name.
15. **`--state-dir` vs config location.** State root moves; config always loads from `$HOME/.agent/config.json`. Missing `HOME` → exit 2.
16. **SIGHUP when the terminal closes.** Writes to stderr may fail; all diagnostic writes after cancellation ignore errors so cleanup still completes.
17. **Second signal during protected cleanup** takes the default action and kills `agent` mid-cleanup. On Linux PDEATHSIG still terminates the Codex leader; the session is left `running` and is handled by case 7.
18. **Codec `Map` and the bench/fuzz baselines.** The map path must not slow the existing struct fast path; T1 runs `zig-bench-compare` and treats a regression as a failure.
19. **Alias resolution.** One hop only, enforced at validation. No cycle detection is needed because chains are illegal.
20. **Raw `fork` in a multithreaded process.** Safe only because the child calls nothing but raw syscalls and the binary does not link libc. Adding `dusty` (or any libc dependency) later must re-examine this; note it in `proc.zig` and the architecture doc.

---

## 7. Test & Verification Plan

### 7.1 Always-on gates

`just zig-check` (now including the agent module, exe, and `tests/agent.zig` in Debug and ReleaseSafe), `just zig-fuzz`, `just zig-bench` with `zig-bench-compare` against the Sprint 0018 baseline. All tests use `std.testing.allocator`; leaks fail.

### 7.2 Unit and table tests

Per the acceptance column in §5: codec extensions (including new fuzz corpus entries for maps and ignored keys, and an adversarial case of deeply nested unknown values), config precedence and rejection tables, `Fold` over recorded transcripts in `zig/fixtures/codex_cli/*.jsonl`, argv and environment goldens, store atomicity and locking, proc lifecycle.

### 7.3 Integration with `fake_codex`

`tests/fake_codex.zig` is built by `build.zig` and selected through `AGENT_CODEX_BIN`. Because the child environment is rebuilt from an allowlist, the scenario is carried in the prompt (`scenario: <name>`). Scenarios: `ok`, `ok-schema`, `turn-failed`, `error-event`, `exit-1-after-answer`, `truncated`, `no-answer`, `hang-before-accept`, `hang-after-accept`, `ignore-sigterm`, `spawn-grandchild-and-exit`, `giant-line`, `thread-id-changes`, `unknown-events`, `check-running-state` (asserts `session.json` says `running` and reports via exit code). Each is asserted at three levels: `Outcome`, on-disk state, and CLI stdout/stderr/exit code. Cancellation tests send real signals to the `agent` process and then assert the process group is empty.

### 7.4 Real Codex smoke (manual, on Bob, recorded in the sprint doc)

1. `agent --create-config` twice: first succeeds 0600, second exits 2 and leaves the file untouched.
2. `agent --explain "x"` with and without `--role`, `--model`, `--access`.
3. `agent "Reply with the single word ok"` → stdout is exactly `ok\n`; stderr shows session and continuation.
4. Run the printed continuation with a follow-up that depends on turn one.
5. `--access read-only` fresh **and resumed**, asking Codex to create a file: no file appears in either (settles failure mode 1).
6. `--access workspace` writes inside the workdir and fails outside.
7. `--output-schema` with a small object schema → stdout parses as JSON matching it.
8. Ctrl-C mid-turn: exit 130, `pgrep -g` shows nothing, session `uncertain`, `--resume` refused, `--close` succeeds and the rollout is under `archived_sessions`.
9. `--timeout 1s` on a long prompt: exit 124, no orphan.
10. `kill -9` the `agent` process mid-turn: Codex exits (PDEATHSIG); the next `--resume` reports the crashed owner.
11. `REX_BLOCK=1` in a terminal: status sequences visible in `script` output; absent when stderr is redirected.

### 7.5 Definition of done

All gates in 7.1 green, 7.3 green in Debug and ReleaseSafe, 7.4 recorded, README grid and ledger updated, PR merged into `dev`, task worktree removed.
