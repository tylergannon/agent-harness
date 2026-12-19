//! Public `SessionStore` + `Session` lifecycle shim above `AgentHarness` and `EventStream`.
//!
//! ## Three Promises (Ownership & Concurrency)
//! 1. **Allocate by lifetime:** `SessionStore`, `Session`, `TurnReport`, and `CloseReport`
//!    each own an explicit `ArenaAllocator` backed by the caller's `gpa`.
//! 2. **Communicate by value:** `Session` copies `Selection` strings and runtime options into
//!    session-owned storage on `start`/`resumeSession`. Events flow as owned `EventEnvelope`
//!    values over `EventStream` (zero type-erased callbacks).
//! 3. **Join before returning:** `Session.runTurn` launches `AgentHarness.runTurn` via
//!    `io.concurrent`, drains `EventStream` to `session.json` + `events.jsonl`, and always
//!    closes and joins the worker on every exit path (including errors and cancellation).

const std = @import("std");
const codec = @import("codec");
const types = @import("types.zig");
const config = @import("config.zig");
const store = @import("store.zig");
const event_stream = @import("event_stream.zig");
const proc = @import("transport/proc.zig");
const codex_cli = @import("providers/codex_cli.zig");
const agent_harness = @import("agent_harness.zig");

pub const Access = types.Access;
pub const Provider = types.Provider;
pub const Transport = types.Transport;
pub const Effort = types.Effort;
pub const Lifecycle = types.Lifecycle;
pub const TurnState = types.TurnState;
pub const OutcomeKind = types.OutcomeKind;
pub const Term = types.Term;
pub const SessionId = types.SessionId;
pub const NativeId = types.NativeId;
pub const Continuation = types.Continuation;
pub const Usage = types.Usage;
pub const ModelUsage = types.ModelUsage;
pub const Event = event_stream.Event;
pub const EventEnvelope = event_stream.EventEnvelope;
pub const EventStream = event_stream.EventStream;
pub const TurnOutcome = types.TurnOutcome;
pub const TurnReport = types.TurnReport;
pub const CloseStopReason = types.CloseStopReason;
pub const CloseReport = types.CloseReport;
pub const SteerError = types.SteerError;
pub const AgentHarness = agent_harness.AgentHarness;
pub const Interruption = agent_harness.Interruption;

/// Runtime options for launching Codex CLI (`codex exec` / `codex archive`).
pub const CodexOptions = struct {
    /// Executable name or path (defaults to `"codex"`; tests point this at `fake-codex`).
    program: []const u8 = "codex",
    /// Explicit `CODEX_HOME` directory override (optional; falls back to parent env `CODEX_HOME` -> `$HOME/.codex`).
    codex_home: ?[]const u8 = null,
    /// Borrowed parent environment map filtered through `codex_cli`'s strict allowlist.
    /// Caller guarantees its lifetime exceeds the `SessionStore` and any `Session` created
    /// from it (unless overridden per call via `StartOptions` / `TurnOptions` / `CloseOptions`).
    parent_env: ?*const std.process.Environ.Map = null,
    /// Optional parent `PATH` used only to resolve `program` when it contains no `'/'`.
    parent_path: ?[]const u8 = null,
    /// Additional parent env variable names forwarded (never overriding `CODEX_HOME` or `AGENT_CALLER`).
    pass_env: []const []const u8 = &.{},
    /// Initial graceful signal sent to `-pgid` on abort/cancel/timeout (defaults to `SIGINT`).
    graceful_signal: proc.Signal = .int,
    /// Grace window before unconditional `SIGKILL` to `-pgid`.
    interrupt_grace_ms: u64 = codex_cli.DEFAULT_INTERRUPT_GRACE_MS,
    /// Bounded post-exit pipe drain window on normal exit.
    post_exit_drain_ms: u64 = codex_cli.DEFAULT_POST_EXIT_DRAIN_MS,
    /// Bounded post-SIGKILL pipe drain window on abort/cancel/timeout.
    canceled_drain_ms: u64 = codex_cli.DEFAULT_CANCELED_DRAIN_MS,
    /// Maximum allowed bytes per stdout JSONL event line.
    max_event_bytes: usize = codex_cli.MAX_EVENT_BYTES,
    /// Optional borrowed fault-injection hooks forwarded to `transport/proc.zig` for testing.
    /// Caller guarantees its lifetime exceeds the `SessionStore` and any `Session` created from it.
    proc_faults: ?*const proc.FaultHooks = null,
};

pub const StartOptions = struct {
    /// Resolved fresh selection (must pass `ensureDispatchSupported()`).
    selection: *const config.Selection,
    /// Working directory for the session (must exist and be a directory; canonicalized before store creation).
    workdir: []const u8,
    /// Optional explicit session ID (CSPRNG generated when `null`).
    session_id: ?SessionId = null,
    /// Optional per-session `CODEX_HOME` override.
    codex_home: ?[]const u8 = null,
    /// Optional inline `--output-schema` validated BEFORE creating any session directory.
    output_schema: ?[]const u8 = null,
    /// Optional prompt validated as nonblank BEFORE creating any session directory.
    prompt: ?[]const u8 = null,
    /// Optional parent environment override used to resolve `CODEX_HOME`/`HOME`.
    parent_env: ?*const std.process.Environ.Map = null,
    /// Optional diagnostic message slot populated from caller `gpa` on error (`""` on success).
    err_msg: ?*[]const u8 = null,
};

/// Effort assertion supplied on `--resume`.
pub const EffortAssertion = union(enum) {
    /// No effort assertion supplied; accept whatever was saved.
    unspecified,
    /// Explicit `--effort ""` asserting the saved session has `effort == null`.
    none_set,
    /// Explicit `--effort <value>` asserting the saved session has `effort == value`.
    value: Effort,

    pub fn fromRaw(raw: ?[]const u8) error{InvalidEffort}!EffortAssertion {
        const s = raw orelse return .unspecified;
        if (s.len == 0) return .none_set;
        const parsed = config.parseEffort(s) orelse return error.InvalidEffort;
        return .{ .value = parsed };
    }
};

pub const ResumeOptions = struct {
    /// Optional provider assertion (must match saved provider).
    provider: ?Provider = null,
    /// Optional model assertion (must match saved model).
    model: ?[]const u8 = null,
    /// Optional effort assertion (must match saved effort).
    effort: EffortAssertion = .unspecified,
    /// Optional workdir assertion (canonicalized and matched against saved workdir).
    workdir: ?[]const u8 = null,
    /// Optional diagnostic message slot populated from caller `gpa` on error (`""` on success).
    err_msg: ?*[]const u8 = null,
};

pub const TurnMeta = struct {
    turn_number: u64 = 0,
    exec_confirmed: bool = false,
    interruption: Interruption = .none,
    term: ?types.Term = null,
    storage_warning: bool = false,
};

pub const TurnOptions = struct {
    /// User prompt sent to the provider via stdin.
    prompt: []const u8,
    /// Explicit per-turn access policy (required; sessions never store or enforce access across turns).
    access: Access,
    /// Optional inline JSON Schema string for structured output.
    output_schema: ?[]const u8 = null,
    /// Optional explicit turn request ID (defaults to CSPRNG `"req_<32 hex>"`).
    request_id: ?[]const u8 = null,
    /// Optional caller-owned `EventStream` to receive owned `EventEnvelope`s after `SessionStore`
    /// has durably persisted `session.json` milestones and `events.jsonl`.
    ///
    /// Allocator & concurrency contract (Promise #2):
    /// - `events.allocator()` MUST be thread-safe: the concurrent `AgentHarness` worker allocates
    ///   per-event arenas from `events.allocator()`, and `Session.runTurn` moves ownership into
    ///   `events` zero-copy so envelopes never cross allocators.
    /// - Callers MUST drain `events` concurrently (e.g., via `io.concurrent`) and call
    ///   `events.close(io)` on early exit. `Session.runTurn` closes `events` before returning.
    events: ?*EventStream = null,
    /// Optional absolute monotonic (`.awake`) deadline.
    deadline: ?std.Io.Timestamp = null,
    /// Optional relative timeout in milliseconds (converted once at turn entry to `.awake`).
    timeout_ms: ?u64 = null,
    /// Optional per-turn override of parent environment map (borrowed for the duration of `runTurn`).
    parent_env: ?*const std.process.Environ.Map = null,
    /// Optional per-turn override of parent `PATH`.
    parent_path: ?[]const u8 = null,
    /// Optional metadata output slot populated before `runTurn` returns (useful for CLI exit-code precedence).
    meta_out: ?*TurnMeta = null,
};

pub const CloseOptions = struct {
    /// Optional absolute monotonic (`.awake`) deadline for provider release (`codex archive`).
    deadline: ?std.Io.Timestamp = null,
    /// Optional relative timeout in milliseconds for provider release (default 60 s).
    timeout_ms: ?u64 = codex_cli.DEFAULT_ARCHIVE_TIMEOUT_MS,
    /// Optional per-call override of parent environment map (borrowed for the duration of `close`).
    parent_env: ?*const std.process.Environ.Map = null,
    /// Optional per-call override of parent `PATH`.
    parent_path: ?[]const u8 = null,
};

pub const SessionError = store.StoreError || config.DispatchSupportError || agent_harness.TurnError || std.Io.ConcurrentError || error{
    UnsupportedToolFilter,
    HarnessArgsRequiresFullAccess,
    ForbiddenHarnessArg,
    InvalidSchema,
    BlankPrompt,
    InvalidWorkdir,
    MissingCodexHome,
    MissingNativeSession,
    SelectionConflict,
    InvalidEffort,
};

/// Public durable session store rooted at `<state_root>` (`--state-dir` -> `AGENT_STATE_DIR` -> `$HOME/.agent`).
/// Transparent filesystem shim above store-free `AgentHarness` and `EventStream`.
pub const SessionStore = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    inner: store.Store,
    codex: CodexOptions,

    pub fn init(
        gpa: std.mem.Allocator,
        state_root: []const u8,
        codex_opts: CodexOptions,
    ) error{ MissingStateRoot, OutOfMemory }!SessionStore {
        var inner = try store.Store.init(gpa, state_root);
        errdefer inner.deinit();

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();

        const owned_codex = try cloneCodexOptions(arena.allocator(), codex_opts);
        return .{
            .gpa = gpa,
            .arena = arena,
            .inner = inner,
            .codex = owned_codex,
        };
    }

    pub fn initFromOptions(
        gpa: std.mem.Allocator,
        root_opts: store.StateRootOptions,
        codex_opts: CodexOptions,
    ) error{ MissingStateRoot, OutOfMemory }!SessionStore {
        var inner = try store.Store.initFromOptions(gpa, root_opts);
        errdefer inner.deinit();

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();

        const owned_codex = try cloneCodexOptions(arena.allocator(), codex_opts);
        return .{
            .gpa = gpa,
            .arena = arena,
            .inner = inner,
            .codex = owned_codex,
        };
    }

    pub fn deinit(self: *SessionStore) void {
        self.inner.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn stateRoot(self: *const SessionStore) []const u8 {
        return self.inner.state_root;
    }

    /// Preflights all dispatch constraints, workdir, `codex_home`, optional `prompt`, and
    /// optional inline `output_schema` BEFORE creating any session directory on disk.
    ///
    /// On success, returns an exclusively locked single-owner `Session`.
    pub fn start(
        self: *const SessionStore,
        io: std.Io,
        gpa: std.mem.Allocator,
        opts: StartOptions,
    ) SessionError!Session {
        resetErrMsg(opts.err_msg);

        // 1. Preflight dispatch & selection constraints BEFORE touching the filesystem.
        opts.selection.ensureDispatchSupported() catch {
            setErrFmt(gpa, opts.err_msg, "provider transport \"{s}\" is not supported for execution in this build (only codex-exec is supported)", .{
                @tagName(opts.selection.transport),
            });
            return error.UnsupportedProvider;
        };
        if (opts.selection.provider != .codex) {
            setErrFmt(gpa, opts.err_msg, "provider \"{s}\" conflicts with codex-exec transport", .{
                @tagName(opts.selection.provider),
            });
            return error.SelectionConflict;
        }
        if (opts.selection.tools) |tf| {
            if (!tf.isEmpty()) {
                setErrFmt(gpa, opts.err_msg, "codex-exec cannot honor role tool filters", .{});
                return error.UnsupportedToolFilter;
            }
        }
        if (opts.selection.harness_args.len > 0) {
            if (opts.selection.access != .full) {
                setErrFmt(gpa, opts.err_msg, "--harness-args requires full access", .{});
                return error.HarnessArgsRequiresFullAccess;
            }
            codex_cli.checkNativeArgs(
                opts.selection.harness_args,
                gpa,
                opts.err_msg,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ForbiddenHarnessArg => return error.ForbiddenHarnessArg,
            };
        }

        // 2. Optional preflight prompt & inline output_schema checks BEFORE creating any session dir.
        if (opts.prompt) |p| {
            if (std.mem.trim(u8, p, " \t\r\n").len == 0) {
                setErrFmt(gpa, opts.err_msg, "prompt must not be blank", .{});
                return error.BlankPrompt;
            }
        }
        if (opts.output_schema) |raw_schema| {
            codex_cli.validateOutputSchema(gpa, raw_schema) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    setErrFmt(gpa, opts.err_msg, "{s}", .{codex_cli.schemaErrorReason(err)});
                    return error.InvalidSchema;
                },
            };
        }

        // 3. Validate and canonicalize workdir BEFORE creating any session dir.
        const canon_workdir = canonicalizeExistingDir(gpa, io, opts.workdir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                setErrFmt(gpa, opts.err_msg, "invalid workdir \"{s}\": must be an existing directory", .{opts.workdir});
                return error.InvalidWorkdir;
            },
        };
        defer gpa.free(canon_workdir);

        // 4. Resolve and canonicalize CODEX_HOME BEFORE creating any session dir.
        const eff_env = opts.parent_env orelse self.codex.parent_env;
        const canon_codex_home = resolveCodexHome(
            gpa,
            io,
            opts.codex_home orelse self.codex.codex_home,
            eff_env,
        ) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                setErrFmt(gpa, opts.err_msg, "unable to resolve CODEX_HOME (set CODEX_HOME or HOME)", .{});
                return error.MissingCodexHome;
            },
        };
        defer gpa.free(canon_codex_home);

        // 5. All preflight checks passed: create private session directory & acquire exclusive lock.
        var handle = try self.inner.createSession(io, gpa, .{
            .session_id = opts.session_id,
            .provider = opts.selection.provider,
            .transport = opts.selection.transport,
            .model = opts.selection.model,
            .effort = opts.selection.effort,
            .workdir = canon_workdir,
            .continuation = .{
                .codex_exec = .{
                    .codex_home = canon_codex_home,
                },
            },
        });
        errdefer handle.deinit(io);

        var session_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer session_arena.deinit();
        const alloc = session_arena.allocator();

        var runtime_codex = try cloneCodexOptions(alloc, self.codex);
        if (opts.parent_env != null) {
            runtime_codex.parent_env = opts.parent_env;
        }
        const owned_harness_args = try dupeStringSlice(alloc, opts.selection.harness_args);

        return .{
            .gpa = gpa,
            .arena = session_arena,
            .handle = handle,
            .codex = runtime_codex,
            .harness_args = owned_harness_args,
        };
    }

    /// Opens an existing session under exclusive `owner.lock` using the specified `store.OpenMode`.
    pub fn open(
        self: *const SessionStore,
        io: std.Io,
        gpa: std.mem.Allocator,
        id_str: []const u8,
        mode: store.OpenMode,
    ) SessionError!Session {
        var handle = try self.inner.openSession(io, gpa, id_str, mode);
        errdefer handle.deinit(io);

        var session_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer session_arena.deinit();

        const runtime_codex = try cloneCodexOptions(session_arena.allocator(), self.codex);

        return .{
            .gpa = gpa,
            .arena = session_arena,
            .handle = handle,
            .codex = runtime_codex,
            .harness_args = &.{},
        };
    }

    /// Acquires exclusive ownership of a confirmed retained session for continuation.
    pub fn resumeSession(
        self: *const SessionStore,
        io: std.Io,
        gpa: std.mem.Allocator,
        id_str: []const u8,
        opts: ResumeOptions,
    ) SessionError!Session {
        resetErrMsg(opts.err_msg);

        var handle = self.inner.openForResume(io, gpa, id_str) catch |err| {
            switch (err) {
                error.SessionClosed => setErrFmt(gpa, opts.err_msg, "session {s} is closed or closing", .{id_str}),
                error.SessionUncertain => setErrFmt(gpa, opts.err_msg, "session {s} is uncertain and cannot be resumed; close it and start a new session", .{id_str}),
                error.SessionBusy => setErrFmt(gpa, opts.err_msg, "session {s} is currently locked by another active owner", .{id_str}),
                error.SessionNotFound => setErrFmt(gpa, opts.err_msg, "session {s} was not found", .{id_str}),
                error.InvalidSessionId => setErrFmt(gpa, opts.err_msg, "invalid session ID \"{s}\"", .{id_str}),
                error.UnsupportedVersion => setErrFmt(gpa, opts.err_msg, "session {s} uses an unsupported record schema version", .{id_str}),
                else => {},
            }
            return err;
        };
        errdefer handle.deinit(io);

        if (handle.record.transport != .@"codex-exec") {
            setErrFmt(gpa, opts.err_msg, "session {s} uses unsupported transport \"{s}\"", .{
                id_str,
                @tagName(handle.record.transport),
            });
            return error.UnsupportedProvider;
        }
        if (handle.record.provider != .codex) {
            setErrFmt(gpa, opts.err_msg, "session {s} provider \"{s}\" conflicts with codex-exec transport", .{
                id_str,
                @tagName(handle.record.provider),
            });
            return error.SelectionConflict;
        }
        if (handle.record.codexHome() == null) {
            setErrFmt(gpa, opts.err_msg, "session {s} is missing Codex continuation metadata", .{id_str});
            return error.CorruptSession;
        }

        const raw_nid = handle.record.native_id orelse {
            setErrFmt(gpa, opts.err_msg, "session {s} has no retained native Codex session to resume", .{id_str});
            return error.MissingNativeSession;
        };
        if (!isValidSessionNativeId(handle.record.transport, raw_nid)) {
            setErrFmt(gpa, opts.err_msg, "session {s} has a corrupt native ID", .{id_str});
            return error.CorruptSession;
        }

        if (opts.provider) |p| {
            if (p != handle.record.provider) {
                setErrFmt(gpa, opts.err_msg, "--provider {s} conflicts with saved provider {s}", .{
                    @tagName(p),
                    @tagName(handle.record.provider),
                });
                return error.SelectionConflict;
            }
        }
        if (opts.model) |m| {
            if (!std.mem.eql(u8, m, handle.record.model)) {
                setErrFmt(gpa, opts.err_msg, "--model \"{s}\" conflicts with saved model \"{s}\"", .{
                    m,
                    handle.record.model,
                });
                return error.SelectionConflict;
            }
        }
        switch (opts.effort) {
            .unspecified => {},
            .none_set => {
                if (handle.record.effort != null) {
                    setErrFmt(gpa, opts.err_msg, "--effort \"\" conflicts with saved effort {s}", .{
                        @tagName(handle.record.effort.?),
                    });
                    return error.SelectionConflict;
                }
            },
            .value => |eff| {
                if (handle.record.effort != eff) {
                    if (handle.record.effort) |saved| {
                        setErrFmt(gpa, opts.err_msg, "--effort {s} conflicts with saved effort {s}", .{
                            @tagName(eff),
                            @tagName(saved),
                        });
                    } else {
                        setErrFmt(gpa, opts.err_msg, "--effort {s} conflicts with saved default effort", .{
                            @tagName(eff),
                        });
                    }
                    return error.SelectionConflict;
                }
            },
        }
        if (opts.workdir) |wd| {
            const canon = canonicalizeExistingDir(gpa, io, wd) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    setErrFmt(gpa, opts.err_msg, "invalid --workdir \"{s}\": must be an existing directory", .{wd});
                    return error.InvalidWorkdir;
                },
            };
            defer gpa.free(canon);
            if (!std.mem.eql(u8, canon, handle.record.workdir)) {
                setErrFmt(gpa, opts.err_msg, "--workdir \"{s}\" conflicts with saved workdir \"{s}\"", .{
                    canon,
                    handle.record.workdir,
                });
                return error.SelectionConflict;
            }
        }

        const saved_wd = canonicalizeExistingDir(gpa, io, handle.record.workdir) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                setErrFmt(gpa, opts.err_msg, "saved workdir \"{s}\" is no longer accessible", .{handle.record.workdir});
                return error.InvalidWorkdir;
            },
        };
        defer gpa.free(saved_wd);

        var session_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer session_arena.deinit();

        const runtime_codex = try cloneCodexOptions(session_arena.allocator(), self.codex);

        return .{
            .gpa = gpa,
            .arena = session_arena,
            .handle = handle,
            .codex = runtime_codex,
            .harness_args = &.{},
        };
    }

    /// Non-destructive close (`open -> closing -> AgentHarness.close -> closed`).
    pub fn closeSession(
        self: *const SessionStore,
        io: std.Io,
        gpa: std.mem.Allocator,
        id_str: []const u8,
        opts: CloseOptions,
    ) SessionError!CloseReport {
        var session = try self.open(io, gpa, id_str, .close);
        defer session.deinit(io);
        return session.close(io, gpa, opts);
    }
};

/// Single mutable owner of an exclusively locked session directory.
pub const Session = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    handle: store.SessionHandle,
    codex: CodexOptions,
    /// Opening-only harness args (cleared after the opening turn executes).
    harness_args: []const []const u8 = &.{},

    pub fn deinit(self: *Session, io: std.Io) void {
        self.handle.deinit(io);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn sessionId(self: *const Session) SessionId {
        return self.handle.session_id;
    }

    pub fn idSlice(self: *const Session) []const u8 {
        return self.handle.idSlice();
    }

    pub fn sessionDirPath(self: *const Session) []const u8 {
        return self.handle.sessionDirPath();
    }

    pub fn record(self: *const Session) store.SessionRecord {
        return self.handle.record;
    }

    pub fn nativeId(self: *const Session) ?[]const u8 {
        const raw = self.handle.record.native_id orelse return null;
        if (!isValidSessionNativeId(self.handle.record.transport, raw)) return null;
        return raw;
    }

    pub fn isResumable(self: *const Session) bool {
        return self.handle.record.lifecycle == .open and
            self.handle.record.state == .idle and
            self.nativeId() != null;
    }

    pub fn supportsSteering(self: *const Session) bool {
        _ = self;
        return false;
    }

    pub fn steer(self: *Session, io: std.Io, message: []const u8) SteerError!void {
        _ = self;
        _ = io;
        _ = message;
        return error.Unsupported;
    }

    /// Optional fault-injection hook forwarded to the underlying store handle for testing.
    pub fn setFaultHooks(self: *Session, hooks: ?*store.FaultHooks) void {
        self.handle.setFaultHooks(hooks);
    }

    /// Executes one turn under the exclusive session lock via `AgentHarness` + `EventStream`:
    /// 1. Validates pre-dispatch constraints (blank prompt, inline `--output-schema`, rollout existence,
    ///    pre-launch `std.Io` cancellation, expired deadline) WITHOUT mutating `session.json`.
    /// 2. Persists intent (`idle -> running` + fsync) BEFORE launching `AgentHarness`.
    /// 3. Runs `AgentHarness.runTurn` concurrently via `io.concurrent` while draining `EventStream`:
    ///    persists `session.json` on `session_bound`/`step_started` BEFORE `events.jsonl` append,
    ///    wraps `events.jsonl` appends in `io.swapCancelProtection(.blocked)`, and on write failure
    ///    latches a warning and keeps draining until `error.Closed` without erasing `accepted` or
    ///    poisoning a known `AgentHarness` verdict.
    /// 4. Settles durably from authoritative `AgentHarness.TurnReport` BEFORE returning.
    pub fn runTurn(
        self: *Session,
        io: std.Io,
        gpa: std.mem.Allocator,
        opts: TurnOptions,
    ) SessionError!TurnReport {
        defer if (opts.events) |out_stream| out_stream.close(io);
        if (opts.meta_out) |m| m.* = .{};

        // 0. State & transport guards (no side effects).
        if (self.handle.record.lifecycle != .open) return error.SessionClosed;
        if (self.handle.record.state == .uncertain) return error.SessionUncertain;
        if (self.handle.record.state == .running) return error.TurnAlreadyRunning;
        if (self.handle.record.transport != .@"codex-exec") return error.UnsupportedProvider;
        const codex_home_init = self.handle.record.codexHome() orelse return error.CorruptSession;

        var report_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer report_arena.deinit();
        const ralloc = report_arena.allocator();

        const current_native_id_borrowed = self.nativeId();
        const current_native_id: ?[]const u8 = if (current_native_id_borrowed) |nid|
            try ralloc.dupe(u8, nid)
        else
            null;
        const currently_resumable = current_native_id != null;

        // 1. Pre-dispatch validation BEFORE mutating `session.json` or spawning a child.
        if (std.mem.trim(u8, opts.prompt, " \t\r\n").len == 0) {
            return .{
                .arena = report_arena,
                .session_id = self.sessionId(),
                .native_id = current_native_id,
                .resumable = currently_resumable,
                .outcome = .{ .failed = .{ .reason = "prompt must not be blank" } },
            };
        }

        if (opts.output_schema) |raw_schema| {
            codex_cli.validateOutputSchema(gpa, raw_schema) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    return .{
                        .arena = report_arena,
                        .session_id = self.sessionId(),
                        .native_id = current_native_id,
                        .resumable = currently_resumable,
                        .outcome = .{
                            .invalid_schema = .{ .reason = codex_cli.schemaErrorReason(err) },
                        },
                    };
                },
            };
        }

        const is_opening = current_native_id == null;
        if (is_opening and self.harness_args.len > 0) {
            if (opts.access != .full) {
                return error.HarnessArgsRequiresFullAccess;
            }
            var harness_err: []const u8 = "";
            codex_cli.checkNativeArgs(
                self.harness_args,
                ralloc,
                &harness_err,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ForbiddenHarnessArg => {
                    return .{
                        .arena = report_arena,
                        .session_id = self.sessionId(),
                        .native_id = null,
                        .resumable = false,
                        .outcome = .{
                            .failed = .{
                                .reason = if (harness_err.len > 0)
                                    harness_err
                                else
                                    "harness arg overrides a session-owned Codex setting",
                            },
                        },
                    };
                },
            };
        }

        // On resume, verify retained rollout exists before persisting `running` or dispatching.
        if (current_native_id) |nid| {
            var existing = codex_cli.findRolloutCancelable(
                gpa,
                io,
                codex_home_init,
                nid,
                self.handle.record.rolloutRelpath(),
                false,
            ) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => {
                    io.recancel();
                    if (opts.meta_out) |m| m.interruption = .canceled;
                    return .{
                        .arena = report_arena,
                        .session_id = self.sessionId(),
                        .native_id = nid,
                        .resumable = true,
                        .outcome = .{ .failed = .{ .reason = "canceled before Codex exec dispatch" } },
                    };
                },
            };
            if (existing) |*found| {
                found.deinit(gpa);
            } else {
                return .{
                    .arena = report_arena,
                    .session_id = self.sessionId(),
                    .native_id = nid,
                    .resumable = true,
                    .outcome = .{
                        .failed = .{ .reason = "retained Codex exec rollout is missing; no prompt was submitted" },
                    },
                };
            }
        }

        // Pre-dispatch cooperative std.Io cancellation check.
        io.checkCancel() catch {
            io.recancel();
            if (opts.meta_out) |m| m.interruption = .canceled;
            return .{
                .arena = report_arena,
                .session_id = self.sessionId(),
                .native_id = current_native_id,
                .resumable = currently_resumable,
                .outcome = .{ .failed = .{ .reason = "canceled before Codex exec dispatch" } },
            };
        };

        // Convert relative timeout_ms to an absolute `.awake` deadline once at turn entry.
        const turn_deadline: ?std.Io.Timestamp = proc.computeDeadline(io, opts.deadline, opts.timeout_ms);
        if (turn_deadline) |dl| {
            if (std.Io.Clock.awake.now(io).nanoseconds >= dl.nanoseconds) {
                if (opts.meta_out) |m| m.interruption = .timed_out;
                return .{
                    .arena = report_arena,
                    .session_id = self.sessionId(),
                    .native_id = current_native_id,
                    .resumable = currently_resumable,
                    .outcome = .{ .failed = .{ .reason = "turn deadline expired before Codex exec dispatch" } },
                };
            }
        }

        // 2. Build store-free AgentHarness BEFORE mutating `session.json` so pre-spawn OOM
        //    never touches durable turn state.
        const prev_last_turn_id: ?[]const u8 = if (self.handle.record.last_turn_id) |ltid|
            try ralloc.dupe(u8, ltid)
        else
            null;

        var harness = try AgentHarness.initCodexExec(gpa, .{
            .program = self.codex.program,
            .workdir = self.handle.record.workdir,
            .codex_home = self.handle.record.codexHome().?,
            .model = self.handle.record.model,
            .effort = self.handle.record.effort,
            .harness_args = if (is_opening) self.harness_args else &.{},
            .thread_id = current_native_id,
            .rollout_relpath = self.handle.record.rolloutRelpath(),
            .schema_dir = self.handle.sessionDirPath(),
            .parent_env = opts.parent_env orelse self.codex.parent_env,
            .parent_path = opts.parent_path orelse self.codex.parent_path,
            .pass_env = self.codex.pass_env,
            .graceful_signal = self.codex.graceful_signal,
            .interrupt_grace_ms = self.codex.interrupt_grace_ms,
            .post_exit_drain_ms = self.codex.post_exit_drain_ms,
            .canceled_drain_ms = self.codex.canceled_drain_ms,
            .max_event_bytes = self.codex.max_event_bytes,
            .proc_faults = self.codex.proc_faults,
            .dispatch_attempted = self.handle.record.turn_count > 0 or current_native_id != null,
        });
        defer harness.deinit();

        const harness_req: agent_harness.TurnRequest = .{
            .prompt = opts.prompt,
            .access = opts.access,
            .output_schema = opts.output_schema,
            .deadline = turn_deadline,
            .timeout_ms = null,
            .parent_env = opts.parent_env orelse self.codex.parent_env,
            .parent_path = opts.parent_path orelse self.codex.parent_path,
        };

        // 3. Persist turn intent (`idle -> running` + fsync) BEFORE launching AgentHarness.
        const active = try self.handle.beginTurn(io, opts.request_id);
        const turn_number = active.turn;

        var settled = false;
        var dispatched = false;
        var saw_step_started = false;
        // Declared before `errdefer` so LIFO unwinding joins/captures `turn_fut`'s `TurnReport`
        // BEFORE `errdefer` settles `.uncertain`, and frees `captured_prov` AFTER `errdefer`.
        var captured_prov: ?agent_harness.TurnReport = null;
        defer if (captured_prov) |*p| p.deinit();

        errdefer if (!settled and self.handle.record.state == .running) {
            const prev_cancel = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(prev_cancel);
            if (!dispatched) {
                self.handle.abortUnstartedTurn(io, prev_last_turn_id) catch {
                    // Rollback failed: never leave in-memory state pretending `.idle` or stuck `.running`.
                    _ = self.handle.settleTurn(io, .{
                        .target_state = .uncertain,
                        .outcome_kind = .uncertain,
                        .accepted = false,
                        .reason = "failed to roll back unstarted turn",
                        .usage = null,
                        .native_id = self.nativeId(),
                        .continuation = null,
                    }) catch {
                        self.handle.record.state = .uncertain;
                        self.handle.record.active_turn = null;
                    };
                };
            } else {
                const prov_accepted = if (captured_prov) |p| p.accepted else false;
                const prov_cont: ?Continuation = if (captured_prov) |p| p.continuation else null;
                const prov_nid: ?[]const u8 = if (captured_prov) |p|
                    (p.continuation.nativeId() orelse self.nativeId())
                else
                    self.nativeId();
                _ = self.handle.settleTurn(io, .{
                    .target_state = .uncertain,
                    .outcome_kind = .uncertain,
                    .accepted = saw_step_started or prov_accepted,
                    .reason = "turn aborted by error before settlement",
                    .usage = null,
                    .native_id = prov_nid,
                    .continuation = prov_cont,
                }) catch {
                    self.handle.record.state = .uncertain;
                    self.handle.record.active_turn = null;
                };
            }
        };

        // Copy active.request_id out of `handle.record_arena` because mid-turn writes swap it.
        const request_id = try ralloc.dupe(u8, active.request_id);
        if (opts.meta_out) |m| m.turn_number = turn_number;

        // 4. Launch AgentHarness.runTurn concurrently while draining EventStream.
        // Allocate envelopes from `opts.events.allocator()` when forwarding so zero-copy
        // handoff never crosses allocators.
        const stream_gpa = if (opts.events) |out_stream| out_stream.allocator() else gpa;
        var internal_ring: [event_stream.default_capacity]EventEnvelope = undefined;
        var internal_stream = EventStream.init(stream_gpa, &internal_ring);
        defer internal_stream.deinit(io);

        var turn_fut = io.concurrent(runHarnessTask, .{ &harness, io, harness_req, &internal_stream }) catch |err| {
            const prev_cancel = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(prev_cancel);
            self.handle.abortUnstartedTurn(io, prev_last_turn_id) catch {
                _ = self.handle.settleTurn(io, .{
                    .target_state = .uncertain,
                    .outcome_kind = .uncertain,
                    .accepted = false,
                    .reason = "failed to roll back unstarted turn after ConcurrencyUnavailable",
                    .usage = null,
                    .native_id = self.nativeId(),
                    .continuation = null,
                }) catch {
                    self.handle.record.state = .uncertain;
                    self.handle.record.active_turn = null;
                };
                settled = true;
                return error.CheckpointFailed;
            };
            settled = true;
            return err;
        };
        dispatched = true;
        var turn_joined = false;
        defer if (!turn_joined) {
            internal_stream.close(io);
            if (turn_fut.cancel(io)) |report| {
                captured_prov = report;
            } else |_| {}
        };

        const DrainCtx = struct {
            session: *Session,
            io: std.Io,
            stream_gpa: std.mem.Allocator,
            turn_number: u64,
            out_events: ?*EventStream,
            turn_deadline: ?std.Io.Timestamp,
            seq: u64 = 1,
            saw_step_started: *bool,
            identity_persist_failed: bool = false,
            milestone_write_failed: bool = false,
            event_write_failed: bool = false,

            const StepResult = enum {
                continued,
                abort_identity,
                canceled_out,
            };

            fn handleEnvelope(
                ctx: *@This(),
                envelope: EventEnvelope,
                nonblocking_forward: bool,
            ) error{OutOfMemory}!StepResult {
                var env = envelope;
                var env_owned = true;
                defer if (env_owned) env.deinit(ctx.stream_gpa);

                // Persist `session.json` milestones BEFORE appending `events.jsonl` or forwarding.
                switch (env.event) {
                    .session_bound => |sb| {
                        const needs_persist = if (ctx.session.handle.record.native_id) |existing|
                            !std.mem.eql(u8, existing, sb.native_id)
                        else
                            true;
                        if (needs_persist) {
                            const prev_cancel = ctx.io.swapCancelProtection(.blocked);
                            defer _ = ctx.io.swapCancelProtection(prev_cancel);
                            ctx.session.handle.recordNativeIdentity(ctx.io, sb.native_id, null) catch |err| switch (err) {
                                error.OutOfMemory => return error.OutOfMemory,
                                else => {
                                    ctx.identity_persist_failed = true;
                                    return .abort_identity;
                                },
                            };
                        }
                    },
                    .step_started => {
                        ctx.saw_step_started.* = true;
                        const prev_cancel = ctx.io.swapCancelProtection(.blocked);
                        defer _ = ctx.io.swapCancelProtection(prev_cancel);
                        ctx.session.handle.markTurnAccepted(ctx.io) catch |err| switch (err) {
                            error.OutOfMemory => return error.OutOfMemory,
                            else => ctx.milestone_write_failed = true,
                        };
                    },
                    else => {},
                }

                // Wrap `events.jsonl` appends in cancel protection; on any write/encode error latch a
                // storage warning and KEEP draining until `error.Closed` without erasing `accepted`
                // or poisoning a known `AgentHarness` verdict.
                if (!ctx.event_write_failed) {
                    const prev_cancel = ctx.io.swapCancelProtection(.blocked);
                    defer _ = ctx.io.swapCancelProtection(prev_cancel);
                    const now_buf = store.nowRfc3339(ctx.io);
                    ctx.session.handle.appendEvent(ctx.io, .{
                        .turn = ctx.turn_number,
                        .seq = ctx.seq,
                        .ts_rfc3339 = &now_buf,
                        .event = env.event,
                    }) catch {
                        ctx.event_write_failed = true;
                    };
                    ctx.seq += 1;

                    if (!ctx.event_write_failed and env.event == .session_bound) {
                        ctx.session.handle.syncEvents(ctx.io) catch {
                            ctx.event_write_failed = true;
                        };
                    }
                }

                // Forward owned envelope to optional caller stream (zero-copy ownership move).
                if (ctx.out_events) |out_stream| {
                    env_owned = false;
                    if (nonblocking_forward) {
                        _ = out_stream.tryPush(ctx.io, env);
                    } else {
                        const status = if (ctx.turn_deadline) |dl|
                            out_stream.pushUntil(ctx.io, env, dl)
                        else
                            out_stream.pushStatus(ctx.io, env);
                        if (status == .dropped_canceled) {
                            return .canceled_out;
                        }
                    }
                }
                return .continued;
            }

            fn drainBuffered(ctx: *@This(), stream: *EventStream) error{OutOfMemory}!void {
                while (stream.tryNext(ctx.io)) |env| {
                    const res = try ctx.handleEnvelope(env, true);
                    if (res == .abort_identity) return;
                }
            }
        };

        var drain: DrainCtx = .{
            .session = self,
            .io = io,
            .stream_gpa = stream_gpa,
            .turn_number = turn_number,
            .out_events = opts.events,
            .turn_deadline = turn_deadline,
            .saw_step_started = &saw_step_started,
        };
        var canceled_in_drain = false;

        while (true) {
            const env = internal_stream.next(io) catch |err| switch (err) {
                error.Closed => break,
                error.Canceled => {
                    canceled_in_drain = true;
                    io.recancel();
                    try drain.drainBuffered(&internal_stream);
                    break;
                },
            };
            switch (try drain.handleEnvelope(env, false)) {
                .continued => {},
                .abort_identity => break,
                .canceled_out => {
                    canceled_in_drain = true;
                    try drain.drainBuffered(&internal_stream);
                    break;
                },
            }
        }

        // Join the concurrent AgentHarness worker before touching its report.
        // On identity persistence failure, close `internal_stream` and abort the child immediately.
        // On cancellation, keep `internal_stream` open until `turn_fut.cancel(io)` completes so
        // `codex_cli`'s teardown `emitDiagnosticEvent` (`tryPush`) can enqueue stderr diagnostics.
        if (drain.identity_persist_failed) {
            internal_stream.close(io);
        }
        captured_prov = if (canceled_in_drain or drain.identity_persist_failed) blk: {
            turn_joined = true;
            break :blk try turn_fut.cancel(io);
        } else blk: {
            turn_joined = true;
            break :blk try turn_fut.await(io);
        };
        const prov = &captured_prov.?;

        // Final uncancelable drain pass after worker teardown to persist/forward any
        // teardown diagnostics enqueued before `runHarnessTask` closed `internal_stream`.
        if (!drain.identity_persist_failed) {
            try drain.drainBuffered(&internal_stream);
        }
        internal_stream.close(io);

        // Capture monotonic `accepted` before any fallible report allocations so an OOM
        // in `errdefer` never loses provider-confirmed acceptance.
        if (prov.accepted) saw_step_started = true;
        const monotonic_accepted = saw_step_started;
        const base_storage_warning = drain.event_write_failed or
            drain.milestone_write_failed or
            (internal_stream.droppedCount() > 0);

        if (opts.meta_out) |m| {
            m.exec_confirmed = prov.exec_confirmed;
            m.interruption = prov.interruption;
            m.term = prov.term;
            m.storage_warning = base_storage_warning;
        }

        // 5. Classify durable settlement from authoritative AgentHarness.TurnReport.
        const resolved_nid_borrowed: ?[]const u8 = prov.continuation.nativeId() orelse self.nativeId();
        const resolved_nid: ?[]const u8 = if (resolved_nid_borrowed) |nid|
            try ralloc.dupe(u8, nid)
        else
            null;

        if (resolved_nid != null or prov.exec_confirmed or prov.dispatch_attempted) {
            self.harness_args = &.{};
        }

        var settlement: struct {
            params: store.SettleTurnParams,
            outcome: TurnOutcome,
            accepted: bool,
        } = blk: {
            if (drain.identity_persist_failed) {
                const reason = "failed to persist native session identity";
                break :blk .{
                    .params = .{
                        .target_state = .uncertain,
                        .outcome_kind = .uncertain,
                        .accepted = monotonic_accepted,
                        .reason = reason,
                        .usage = null,
                        .native_id = resolved_nid,
                        .continuation = prov.continuation,
                    },
                    .outcome = .{
                        .uncertain = .{
                            .request_id = request_id,
                            .accepted = monotonic_accepted,
                            .reason = reason,
                        },
                    },
                    .accepted = monotonic_accepted,
                };
            }

            switch (prov.outcome) {
                .completed => |c| {
                    const out_copy = try ralloc.dupe(u8, c.output);
                    const usage_copy = try Usage.cloneOptional(ralloc, c.usage);
                    break :blk .{
                        .params = .{
                            .target_state = .idle,
                            .outcome_kind = .completed,
                            .accepted = true,
                            .reason = null,
                            .usage = usage_copy,
                            .native_id = resolved_nid,
                            .continuation = prov.continuation,
                        },
                        .outcome = .{
                            .completed = .{
                                .output = out_copy,
                                .usage = usage_copy,
                            },
                        },
                        .accepted = true,
                    };
                },
                .invalid_output => |inv| {
                    const out_copy = try ralloc.dupe(u8, inv.output);
                    const reason_copy = try ralloc.dupe(u8, inv.reason);
                    const usage_copy = try Usage.cloneOptional(ralloc, inv.usage);
                    break :blk .{
                        .params = .{
                            .target_state = .idle,
                            .outcome_kind = .invalid_output,
                            .accepted = true,
                            .reason = reason_copy,
                            .usage = usage_copy,
                            .native_id = resolved_nid,
                            .continuation = prov.continuation,
                        },
                        .outcome = .{
                            .invalid_output = .{
                                .output = out_copy,
                                .reason = reason_copy,
                                .usage = usage_copy,
                            },
                        },
                        .accepted = true,
                    };
                },
                .invalid_schema => |s| {
                    const reason_copy = try ralloc.dupe(u8, s.reason);
                    break :blk .{
                        .params = .{
                            .target_state = .idle,
                            .outcome_kind = .invalid_schema,
                            .accepted = false,
                            .reason = reason_copy,
                            .usage = null,
                            .native_id = resolved_nid,
                            .continuation = prov.continuation,
                        },
                        .outcome = .{
                            .invalid_schema = .{
                                .reason = reason_copy,
                            },
                        },
                        .accepted = false,
                    };
                },
                .failed => |f| {
                    const reason_copy = try ralloc.dupe(u8, f.reason);
                    if (prov.exec_confirmed or prov.dispatch_attempted) {
                        break :blk .{
                            .params = .{
                                .target_state = .uncertain,
                                .outcome_kind = .uncertain,
                                .accepted = monotonic_accepted,
                                .reason = reason_copy,
                                .usage = null,
                                .native_id = resolved_nid,
                                .continuation = prov.continuation,
                            },
                            .outcome = .{
                                .uncertain = .{
                                    .request_id = request_id,
                                    .accepted = monotonic_accepted,
                                    .reason = reason_copy,
                                },
                            },
                            .accepted = monotonic_accepted,
                        };
                    }
                    // Definite pre-exec failure on a fresh turn with no native thread:
                    // settle directly to `.closed` (`release_confirmed = true`).
                    const close_fresh = resolved_nid == null;
                    break :blk .{
                        .params = .{
                            .target_state = .idle,
                            .outcome_kind = .failed,
                            .accepted = false,
                            .reason = reason_copy,
                            .usage = null,
                            .native_id = resolved_nid,
                            .continuation = prov.continuation,
                            .target_lifecycle = if (close_fresh) .closed else null,
                            .release_confirmed = if (close_fresh) true else null,
                        },
                        .outcome = .{
                            .failed = .{
                                .reason = reason_copy,
                            },
                        },
                        .accepted = false,
                    };
                },
                .uncertain => |u| {
                    const reason_copy = try ralloc.dupe(u8, u.reason);
                    const acc = u.accepted or monotonic_accepted;
                    break :blk .{
                        .params = .{
                            .target_state = .uncertain,
                            .outcome_kind = .uncertain,
                            .accepted = acc,
                            .reason = reason_copy,
                            .usage = null,
                            .native_id = resolved_nid,
                            .continuation = prov.continuation,
                        },
                        .outcome = .{
                            .uncertain = .{
                                .request_id = request_id,
                                .accepted = acc,
                                .reason = reason_copy,
                            },
                        },
                        .accepted = acc,
                    };
                },
            }
        };

        // 6. Settle durably BEFORE returning (failed-final-write safety contract).
        // Wrap in cancel protection so cancellation never aborts durable settlement of `session.json`.
        var settle_events_sync_failed = false;
        settlement.params.events_sync_warning = &settle_events_sync_failed;
        const settle_res = blk: {
            const prev_cancel = io.swapCancelProtection(.blocked);
            defer _ = io.swapCancelProtection(prev_cancel);
            break :blk try self.handle.settleTurn(io, settlement.params);
        };
        settled = true;
        if (opts.meta_out) |m| {
            m.storage_warning = base_storage_warning or settle_events_sync_failed;
        }
        const final_nid: ?[]const u8 = if (self.nativeId()) |nid|
            if (resolved_nid != null and std.mem.eql(u8, resolved_nid.?, nid))
                resolved_nid
            else
                try ralloc.dupe(u8, nid)
        else
            resolved_nid;
        switch (settle_res) {
            .persisted => |persisted_state| {
                return .{
                    .arena = report_arena,
                    .session_id = self.sessionId(),
                    .native_id = final_nid,
                    .resumable = persisted_state == .idle and
                        self.handle.record.lifecycle == .open and
                        final_nid != null,
                    .outcome = settlement.outcome,
                };
            },
            .degraded_to_uncertain => |deg| {
                const reason_copy = try std.fmt.allocPrint(
                    ralloc,
                    "final session write failed ({s}); session marked uncertain",
                    .{deg.reason},
                );
                return .{
                    .arena = report_arena,
                    .session_id = self.sessionId(),
                    .native_id = final_nid,
                    .resumable = false,
                    .outcome = .{
                        .uncertain = .{
                            .request_id = request_id,
                            .accepted = settlement.accepted,
                            .reason = reason_copy,
                        },
                    },
                };
            },
        }
    }

    /// Non-destructively closes this session (`open -> closing -> AgentHarness.close -> closed`):
    /// - If already `closed` with `release_confirmed == true` or `native_id == null`: skips archive
    ///   and returns `already_closed = true`.
    /// - Persists `lifecycle = .closing` before running provider release.
    /// - If `native_id == null`:
    ///   - When `state == .uncertain` (post-exec crash before identity capture): sets
    ///     `release_confirmed = false` with an explicit warning (native thread may exist unarchived).
    ///   - Otherwise (no native session was ever started): confirms `release_confirmed = true`.
    /// - If provider archive fails: preserves `lifecycle = .closing` on disk and returns
    ///   `release_confirmed = false` with a warning so close can be retried while resume stays blocked.
    /// - Preserves the session directory, `session.json`, `events.jsonl`, and `owner.lock`.
    pub fn close(
        self: *Session,
        io: std.Io,
        gpa: std.mem.Allocator,
        opts: CloseOptions,
    ) SessionError!CloseReport {
        var report_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer report_arena.deinit();
        const ralloc = report_arena.allocator();

        if (self.handle.record.lifecycle == .closed and
            (self.handle.record.release_confirmed or self.handle.record.native_id == null))
        {
            const warn_copy: ?[]const u8 = if (self.handle.record.close_warning) |w|
                try ralloc.dupe(u8, w)
            else
                null;
            return .{
                .arena = report_arena,
                .session_id = self.sessionId(),
                .already_closed = true,
                .release_confirmed = self.handle.record.release_confirmed,
                .warning = warn_copy,
            };
        }

        // Persist `lifecycle = .closing` BEFORE attempting provider release.
        try self.handle.beginClose(io);

        // No captured native ID: distinguish definite pre-exec/unused session vs uncertain post-exec crash.
        const raw_nid = self.handle.record.native_id orelse {
            if (self.handle.record.state == .uncertain) {
                const warn = "native Codex session identity was never captured before uncertain turn; native release cannot be confirmed";
                try self.handle.finishClose(io, false, warn);
                const warn_copy = try ralloc.dupe(u8, warn);
                return .{
                    .arena = report_arena,
                    .session_id = self.sessionId(),
                    .already_closed = false,
                    .release_confirmed = false,
                    .warning = warn_copy,
                };
            }
            try self.handle.finishClose(io, true, null);
            return .{
                .arena = report_arena,
                .session_id = self.sessionId(),
                .already_closed = false,
                .release_confirmed = true,
                .warning = null,
            };
        };

        if (!isValidSessionNativeId(self.handle.record.transport, raw_nid)) return error.CorruptSession;
        const codex_home_str = self.handle.record.codexHome() orelse return error.CorruptSession;

        var harness = try AgentHarness.initCodexExec(gpa, .{
            .program = self.codex.program,
            .workdir = self.handle.record.workdir,
            .codex_home = codex_home_str,
            .model = self.handle.record.model,
            .effort = self.handle.record.effort,
            .thread_id = raw_nid,
            .rollout_relpath = self.handle.record.rolloutRelpath(),
            .parent_env = opts.parent_env orelse self.codex.parent_env,
            .parent_path = opts.parent_path orelse self.codex.parent_path,
            .pass_env = self.codex.pass_env,
            .dispatch_attempted = self.handle.record.turn_count > 0 or self.handle.record.state == .uncertain,
            .uncertain = self.handle.record.state == .uncertain,
        });
        defer harness.deinit();

        var arch = try harness.close(io, .{
            .deadline = opts.deadline,
            .timeout_ms = opts.timeout_ms,
            .parent_env = opts.parent_env orelse self.codex.parent_env,
            .parent_path = opts.parent_path orelse self.codex.parent_path,
        });
        defer arch.deinit();

        if (arch.release_confirmed) {
            try self.handle.finishClose(io, true, null);
            return .{
                .arena = report_arena,
                .session_id = self.sessionId(),
                .already_closed = false,
                .release_confirmed = true,
                .warning = null,
            };
        }

        const warning_copy: ?[]const u8 = if (arch.warning) |w|
            try ralloc.dupe(u8, w)
        else
            try ralloc.dupe(u8, "Codex archive did not confirm session release");

        return .{
            .arena = report_arena,
            .session_id = self.sessionId(),
            .already_closed = false,
            .release_confirmed = false,
            .warning = warning_copy,
            .stop_reason = arch.stop_reason,
        };
    }
};

fn runHarnessTask(
    harness: *AgentHarness,
    io: std.Io,
    req: agent_harness.TurnRequest,
    stream: *EventStream,
) agent_harness.TurnError!agent_harness.TurnReport {
    defer stream.close(io);
    return harness.runTurn(io, req, stream);
}

// ============================================================================
// Internal helpers
// ============================================================================

fn cloneCodexOptions(alloc: std.mem.Allocator, src: CodexOptions) std.mem.Allocator.Error!CodexOptions {
    return .{
        .program = try alloc.dupe(u8, src.program),
        .codex_home = if (src.codex_home) |ch| try alloc.dupe(u8, ch) else null,
        .parent_env = src.parent_env,
        .parent_path = if (src.parent_path) |pp| try alloc.dupe(u8, pp) else null,
        .pass_env = try dupeStringSlice(alloc, src.pass_env),
        .graceful_signal = src.graceful_signal,
        .interrupt_grace_ms = src.interrupt_grace_ms,
        .post_exit_drain_ms = src.post_exit_drain_ms,
        .canceled_drain_ms = src.canceled_drain_ms,
        .max_event_bytes = src.max_event_bytes,
        .proc_faults = src.proc_faults,
    };
}

fn dupeStringSlice(alloc: std.mem.Allocator, src: []const []const u8) std.mem.Allocator.Error![]const []const u8 {
    if (src.len == 0) return &.{};
    const out = try alloc.alloc([]const u8, src.len);
    for (src, 0..) |s, i| {
        out[i] = try alloc.dupe(u8, s);
    }
    return out;
}

fn canonicalizeExistingDir(
    gpa: std.mem.Allocator,
    io: std.Io,
    raw_path: []const u8,
) ![]u8 {
    if (raw_path.len == 0 or std.mem.indexOfScalar(u8, raw_path, 0) != null) {
        return error.InvalidWorkdir;
    }
    var d = std.Io.Dir.cwd().openDir(io, raw_path, .{}) catch return error.InvalidWorkdir;
    d.close(io);

    const real = std.Io.Dir.cwd().realPathFileAlloc(io, raw_path, gpa) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.InvalidWorkdir,
    };
    defer gpa.free(real);
    return try gpa.dupe(u8, real);
}

fn resolveCodexHome(
    gpa: std.mem.Allocator,
    io: std.Io,
    explicit: ?[]const u8,
    parent_env: ?*const std.process.Environ.Map,
) ![]u8 {
    var owned_raw: ?[]u8 = null;
    defer if (owned_raw) |r| gpa.free(r);

    const raw: []const u8 = blk: {
        if (explicit) |e| {
            if (e.len > 0) break :blk e;
        }
        if (parent_env) |env| {
            if (env.get("CODEX_HOME")) |ch| {
                if (ch.len > 0) break :blk ch;
            }
            if (env.get("HOME")) |home| {
                if (home.len > 0) {
                    owned_raw = try std.fs.path.join(gpa, &.{ home, ".codex" });
                    break :blk owned_raw.?;
                }
            }
        }
        return error.MissingCodexHome;
    };

    if (std.mem.indexOfScalar(u8, raw, 0) != null) return error.MissingCodexHome;

    if (std.Io.Dir.cwd().openDir(io, raw, .{})) |dir_val| {
        var dir = dir_val;
        dir.close(io);
        const real = std.Io.Dir.cwd().realPathFileAlloc(io, raw, gpa) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.MissingCodexHome,
        };
        defer gpa.free(real);
        return try gpa.dupe(u8, real);
    } else |err| switch (err) {
        error.FileNotFound => {},
        else => return error.MissingCodexHome,
    }

    var abs_buf: ?[]u8 = null;
    defer if (abs_buf) |b| gpa.free(b);

    const abs_path: []const u8 = if (std.fs.path.isAbsolute(raw)) raw else blk: {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = std.process.currentPath(io, &cwd_buf) catch return error.MissingCodexHome;
        abs_buf = try std.fs.path.resolve(gpa, &.{ cwd_buf[0..n], raw });
        break :blk abs_buf.?;
    };

    const normalized = try std.fs.path.resolve(gpa, &.{abs_path});
    defer gpa.free(normalized);

    var cur: []const u8 = normalized;
    var tail_parts: std.ArrayList([]const u8) = .empty;
    defer tail_parts.deinit(gpa);

    while (true) {
        if (std.Io.Dir.cwd().realPathFileAlloc(io, cur, gpa)) |real_anc| {
            defer gpa.free(real_anc);
            if (tail_parts.items.len == 0) {
                return try gpa.dupe(u8, real_anc);
            }
            var join_list: std.ArrayList([]const u8) = .empty;
            defer join_list.deinit(gpa);
            try join_list.append(gpa, real_anc);
            var i = tail_parts.items.len;
            while (i > 0) {
                i -= 1;
                try join_list.append(gpa, tail_parts.items[i]);
            }
            return try std.fs.path.join(gpa, join_list.items);
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {},
        }

        const parent = std.fs.path.dirname(cur) orelse break;
        if (std.mem.eql(u8, parent, cur)) break;
        const base = std.fs.path.basename(cur);
        if (base.len > 0) {
            try tail_parts.append(gpa, base);
        }
        cur = parent;
    }

    return try gpa.dupe(u8, normalized);
}

fn isValidSessionNativeId(transport: Transport, raw: []const u8) bool {
    return switch (transport) {
        .@"codex-exec" => codex_cli.isValidThreadId(raw),
        else => types.isValidNativeId(raw),
    };
}

fn resetErrMsg(err_msg: ?*[]const u8) void {
    if (err_msg) |slot| slot.* = "";
}

fn setErrFmt(
    alloc: std.mem.Allocator,
    err_msg: ?*[]const u8,
    comptime fmt: []const u8,
    args: anytype,
) void {
    const slot = err_msg orelse return;
    slot.* = std.fmt.allocPrint(alloc, fmt, args) catch "";
}
