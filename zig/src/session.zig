//! Public `Store` + `Session` lifecycle and single-owner turn coordinator (Sprint 0019).
//!
//! ## Three Promises (Ownership & Concurrency)
//! 1. **Allocate by lifetime:** `Store`, `Session`, `TurnReport`, and `CloseReport` each own
//!    an explicit `ArenaAllocator` backed by the caller's `gpa` (never storing self-referential
//!    `arena.allocator()` pointers across value moves).
//! 2. **Communicate by value:** `Session` copies `Selection` strings and runtime config into
//!    session-owned storage on `start`/`resumeSession` (zero cross-arena dangling pointers).
//!    Synchronous `EventObserver` borrows immutable `Event` slices valid only during the callback;
//!    callers that retain events call `event.dupe(allocator)`.
//! 3. **Join before returning:** Single mutable `Session` owner with zero hidden background
//!    threads and zero library-installed signal handlers. Child process supervision in
//!    `transport/proc.zig` joins and reaps every child before `runTurn` or `close` returns.

const std = @import("std");
const builtin = @import("builtin");
const codec = @import("codec");
const types = @import("types.zig");
const config = @import("config.zig");
const store = @import("store.zig");
const proc = @import("transport/proc.zig");
const codex_cli = @import("providers/codex_cli.zig");

pub const Access = types.Access;
pub const Provider = types.Provider;
pub const Transport = types.Transport;
pub const Effort = types.Effort;
pub const Lifecycle = types.Lifecycle;
pub const TurnState = types.TurnState;
pub const OutcomeKind = types.OutcomeKind;
pub const SessionId = types.SessionId;
pub const NativeId = types.NativeId;
pub const Usage = types.Usage;
pub const ModelUsage = types.ModelUsage;
pub const Event = types.Event;
pub const TurnOutcome = types.TurnOutcome;
pub const TurnReport = types.TurnReport;
pub const CloseStopReason = types.CloseStopReason;
pub const CloseReport = types.CloseReport;
pub const ObserverError = types.ObserverError;
pub const EventObserver = types.EventObserver;
pub const SteerError = types.SteerError;

/// Runtime options for launching Codex CLI (`codex exec` / `codex archive`).
pub const CodexOptions = struct {
    /// Executable name or path (defaults to `"codex"`; tests point this at `fake-codex`).
    program: []const u8 = "codex",
    /// Explicit `CODEX_HOME` directory override (optional; falls back to parent env `CODEX_HOME` -> `$HOME/.codex`).
    codex_home: ?[]const u8 = null,
    /// Borrowed parent environment map filtered through `codex_cli`'s strict allowlist.
    parent_env: ?*const std.process.Environ.Map = null,
    /// Optional parent `PATH` used only to resolve `program` when it contains no `'/'`.
    parent_path: ?[]const u8 = null,
    /// Additional parent env variable names forwarded (never overriding `CODEX_HOME` or `AGENT_CALLER`).
    pass_env: []const []const u8 = &.{},
    /// Initial graceful signal sent to `-pgid` on abort/cancel/timeout.
    graceful_signal: proc.Signal = .term,
    /// Grace window before unconditional `SIGKILL` to `-pgid`.
    interrupt_grace_ms: u64 = codex_cli.DEFAULT_INTERRUPT_GRACE_MS,
    /// Bounded post-exit pipe drain window on normal exit.
    post_exit_drain_ms: u64 = codex_cli.DEFAULT_POST_EXIT_DRAIN_MS,
    /// Bounded post-SIGKILL pipe drain window on abort/cancel/timeout.
    canceled_drain_ms: u64 = codex_cli.DEFAULT_CANCELED_DRAIN_MS,
    /// Maximum allowed bytes per stdout JSONL event line.
    max_event_bytes: usize = codex_cli.MAX_EVENT_BYTES,
    /// Optional fault-injection hooks forwarded to `transport/proc.zig` for testing.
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
    /// One-shot access override for the next resumed turn ONLY (never persisted to `session.json`).
    access_override: ?Access = null,
    /// Optional diagnostic message slot populated from caller `gpa` on error (`""` on success).
    err_msg: ?*[]const u8 = null,
};

pub const TurnMeta = struct {
    turn_number: u64 = 0,
    exec_confirmed: bool = false,
    stop_reason: ?proc.StopReason = null,
    term: ?proc.Term = null,
};

pub const TurnOptions = struct {
    /// User prompt sent to the provider via stdin.
    prompt: []const u8,
    /// Optional inline JSON Schema string for structured output.
    output_schema: ?[]const u8 = null,
    /// Optional explicit turn request ID (defaults to CSPRNG `"req_<32 hex>"`).
    request_id: ?[]const u8 = null,
    /// Optional one-shot access override for a resume turn (overrides `ResumeOptions.access_override` if set).
    access_override: ?Access = null,
    /// Optional synchronous observer receiving borrowed `Event` slices.
    observer: ?EventObserver = null,
    /// Optional absolute monotonic (`.awake`) deadline.
    deadline: ?std.Io.Timestamp = null,
    /// Optional relative timeout in milliseconds (converted once at turn entry to `.awake`).
    timeout_ms: ?u64 = null,
    /// Optional nonblocking read end of a 1-byte wake pipe (`proc.WakePipe.read_fd`). Borrowed.
    wake_fd: ?proc.fd_t = null,
    /// Optional verified pipe stdin fd for `--cancel-on-stdin-eof`. Borrowed.
    stdin_eof_fd: ?proc.fd_t = null,
    /// Optional per-turn override of parent environment map.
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
    /// Optional nonblocking read end of a 1-byte wake pipe. Borrowed.
    wake_fd: ?proc.fd_t = null,
    /// Optional per-call override of parent environment map.
    parent_env: ?*const std.process.Environ.Map = null,
    /// Optional per-call override of parent `PATH`.
    parent_path: ?[]const u8 = null,
};

pub const SessionError = store.StoreError || config.DispatchSupportError || error{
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

/// Public session store rooted at `<state_root>` (`--state-dir` -> `AGENT_STATE_DIR` -> `$HOME/.agent`).
pub const Store = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    inner: store.Store,
    codex: CodexOptions,

    pub fn init(
        gpa: std.mem.Allocator,
        state_root: []const u8,
        codex_opts: CodexOptions,
    ) error{ MissingStateRoot, OutOfMemory }!Store {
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
    ) error{ MissingStateRoot, OutOfMemory }!Store {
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

    pub fn deinit(self: *Store) void {
        self.inner.deinit();
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn stateRoot(self: *const Store) []const u8 {
        return self.inner.state_root;
    }

    /// Preflights all dispatch constraints, workdir, `codex_home`, optional `prompt`, and
    /// optional inline `output_schema` BEFORE creating any session directory on disk.
    ///
    /// On success, returns an exclusively locked single-owner `Session`.
    pub fn start(
        self: *const Store,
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
            config.checkHarnessArgs(
                opts.selection.transport,
                opts.selection.harness_args,
                false,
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
            .access = opts.selection.access,
            .workdir = canon_workdir,
            .codex_home = canon_codex_home,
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
            .pending_access_override = null,
        };
    }

    /// Opens an existing session under exclusive `owner.lock` using the specified `store.OpenMode`.
    /// Intended for low-level inspection or custom close flows; use `resumeSession` for normal continuations.
    pub fn open(
        self: *const Store,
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
            .pending_access_override = null,
        };
    }

    /// Acquires exclusive ownership of a confirmed retained session for continuation.
    ///
    /// - Rejects closed/closing (`error.SessionClosed`), uncertain/crashed (`error.SessionUncertain`),
    ///   busy (`error.SessionBusy`), missing native identity (`error.MissingNativeSession`),
    ///   unsupported transport (`error.UnsupportedProvider`), and selection assertion mismatches
    ///   (`error.SelectionConflict`).
    /// - `opts.access_override` applies to the next resumed turn ONLY and is never persisted.
    pub fn resumeSession(
        self: *const Store,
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
                else => {},
            }
            return err;
        };
        errdefer handle.deinit(io);

        // Verify supported transport and consistent provider.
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

        // Retained native identity must exist and be a valid UUID.
        const raw_nid = handle.record.native_id orelse {
            setErrFmt(gpa, opts.err_msg, "session {s} has no retained native Codex session to resume", .{id_str});
            return error.MissingNativeSession;
        };
        if (!types.isValidNativeId(raw_nid)) {
            setErrFmt(gpa, opts.err_msg, "session {s} has a corrupt native ID", .{id_str});
            return error.CorruptSession;
        }

        // Verify explicit resume assertions against saved selection.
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

        // Verify saved workdir still exists before allowing a resumed turn.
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
            .pending_access_override = opts.access_override,
        };
    }

    /// Non-destructive close (`open -> closing -> codex archive -> closed`):
    /// - Skips `codex archive` with `release_confirmed = true` when `native_id == null`.
    /// - When `codex archive` fails, keeps `lifecycle = .closing` and returns `release_confirmed = false`
    ///   so close can be retried once archive recovers while blocking resume.
    /// - Never deletes the session directory, `session.json`, `events.jsonl`, or `owner.lock`.
    pub fn closeSession(
        self: *const Store,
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
/// Holds no hidden background threads and installs no signal handlers.
pub const Session = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    handle: store.SessionHandle,
    codex: CodexOptions,
    /// Opening-only harness args (cleared after the opening turn executes).
    harness_args: []const []const u8 = &.{},
    /// One-shot access override from `resumeSession` (cleared after the next turn executes).
    pending_access_override: ?Access = null,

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

    pub fn nativeId(self: *const Session) ?NativeId {
        const raw = self.handle.record.native_id orelse return null;
        return types.parseNativeId(raw);
    }

    pub fn isResumable(self: *const Session) bool {
        return self.handle.record.lifecycle == .open and
            self.handle.record.state == .idle and
            self.nativeId() != null;
    }

    /// Steering seam for future steerable transports (e.g., `codex-app-server`, `claude`, `pi`).
    /// Direct `codex-exec` does not support mid-turn steering.
    pub fn supportsSteering(self: *const Session) bool {
        _ = self;
        return false;
    }

    /// Clean steering seam: returns `error.Unsupported` on `codex-exec`.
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

    /// Executes one turn synchronously under the exclusive session lock:
    /// 1. Validates pre-dispatch constraints (blank prompt, inline `--output-schema`, rollout existence,
    ///    pre-launch cancellation) WITHOUT mutating `session.json` or spawning a child.
    /// 2. Persists intent (`idle -> running` + fsync) BEFORE spawning Codex CLI.
    /// 3. Captures `native_id` durably BEFORE forwarding `thread.started` to the observer, streams
    ///    every event linearly to `events.jsonl` under lock, and forwards borrowed `Event`s.
    /// 4. Settles outcome durably BEFORE returning (honoring the P0 failed-final-checkpoint contract).
    pub fn runTurn(
        self: *Session,
        io: std.Io,
        gpa: std.mem.Allocator,
        opts: TurnOptions,
    ) SessionError!TurnReport {
        if (opts.meta_out) |m| m.* = .{};

        // 0. State & transport guards (no side effects).
        if (self.handle.record.lifecycle != .open) return error.SessionClosed;
        if (self.handle.record.state == .uncertain) return error.SessionUncertain;
        if (self.handle.record.state == .running) return error.TurnAlreadyRunning;
        if (self.handle.record.transport != .@"codex-exec") return error.UnsupportedProvider;

        var report_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer report_arena.deinit();
        const ralloc = report_arena.allocator();

        const current_native_id = self.nativeId();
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
            var harness_err: []const u8 = "";
            config.checkHarnessArgs(
                self.handle.record.transport,
                self.harness_args,
                false,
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

        // On resume, verify retained rollout exists before checkpointing `running` or dispatching.
        if (current_native_id) |nid| {
            var existing = try codex_cli.findRollout(
                gpa,
                io,
                self.handle.record.codex_home,
                nid,
                self.handle.record.rollout_relpath,
                false,
            );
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

        // Pre-dispatch cancellation check (nonblocking 0 ms poll on wake_fd).
        if (opts.wake_fd) |wfd| {
            if (isWakeFdReadable(wfd)) {
                proc.WakePipe.drainFd(wfd);
                if (opts.meta_out) |m| m.stop_reason = .canceled;
                return .{
                    .arena = report_arena,
                    .session_id = self.sessionId(),
                    .native_id = current_native_id,
                    .resumable = currently_resumable,
                    .outcome = .{ .failed = .{ .reason = "canceled before Codex exec dispatch" } },
                };
            }
        }

        // Convert relative timeout_ms to an absolute `.awake` deadline once at turn entry.
        const turn_deadline: ?std.Io.Timestamp = computeTurnDeadline(io, opts.deadline, opts.timeout_ms);
        if (turn_deadline) |dl| {
            if (std.Io.Clock.awake.now(io).nanoseconds >= dl.nanoseconds) {
                if (opts.meta_out) |m| m.stop_reason = .timeout;
                return .{
                    .arena = report_arena,
                    .session_id = self.sessionId(),
                    .native_id = current_native_id,
                    .resumable = currently_resumable,
                    .outcome = .{ .failed = .{ .reason = "turn deadline expired before Codex exec dispatch" } },
                };
            }
        }

        // 2. Persist turn intent (`idle -> running` + fsync) BEFORE spawning Codex CLI.
        const active = try self.handle.beginTurn(io, opts.request_id);
        const turn_number = active.turn;

        var bridge: TurnBridge = .{
            .io = io,
            .handle = &self.handle,
            .user_observer = opts.observer,
        };
        // Ensure any error after `beginTurn` (including observer OOM or allocation failure)
        // durably settles `session.json` to `.uncertain` so the session is NEVER left `.running`.
        var settled = false;
        errdefer if (!settled and self.handle.record.state == .running) {
            if (!is_opening) {
                self.pending_access_override = null;
            }
            const reason: []const u8 = if (bridge.observer_oom)
                "event observer ran out of memory"
            else if (bridge.store_error != null)
                if (bridge.identity_checkpoint_failed)
                    "failed to persist native session identity checkpoint"
                else if (bridge.event_write_failed)
                    "failed to persist turn event to events.jsonl"
                else
                    "failed to persist turn progress checkpoint"
            else
                "turn aborted by error before settlement";
            _ = self.handle.settleTurn(io, .{
                .target_state = .uncertain,
                .outcome_kind = .uncertain,
                .accepted = bridge.saw_turn_started,
                .reason = reason,
                .usage = null,
                .native_id = null,
                .rollout_relpath = null,
            }) catch {};
        };

        // Copy active.request_id out of `handle.record_arena` because later record checkpoints swap it.
        const request_id = try ralloc.dupe(u8, active.request_id);
        if (opts.meta_out) |m| m.turn_number = turn_number;

        // Snapshot strings needed for codex_cli.runTurn outside `handle.record_arena` so
        // mid-turn checkpoints (`recordNativeIdentity`, `markTurnAccepted`) cannot invalidate them.
        var dispatch_arena = std.heap.ArenaAllocator.init(gpa);
        defer dispatch_arena.deinit();
        const dalloc = dispatch_arena.allocator();

        const snap_workdir = try dalloc.dupe(u8, self.handle.record.workdir);
        const snap_codex_home = try dalloc.dupe(u8, self.handle.record.codex_home);
        const snap_model = try dalloc.dupe(u8, self.handle.record.model);
        const snap_rollout_relpath: ?[]const u8 = if (self.handle.record.rollout_relpath) |rp|
            try dalloc.dupe(u8, rp)
        else
            null;

        // `codex exec ... resume` (verified on codex-cli 0.177.3) does NOT inherit `sandbox_policy`
        // from the rollout and silently resets to `read-only` if `--sandbox` is omitted. Always pass
        // the session's recorded access on plain `--resume`, while honoring any one-shot `--access`
        // override without mutating `session.json`.
        const effective_access: Access = if (is_opening)
            self.handle.record.access
        else
            (opts.access_override orelse self.pending_access_override orelse self.handle.record.access);
        const effective_harness_args: []const []const u8 = if (is_opening)
            self.harness_args
        else
            &.{};

        // 3. Dispatch to Codex CLI with synchronous identity checkpoint + events.jsonl bridge.
        var prov = try codex_cli.runTurn(gpa, io, .{
            .program = self.codex.program,
            .workdir = snap_workdir,
            .codex_home = snap_codex_home,
            .model = snap_model,
            .access = effective_access,
            .effort = self.handle.record.effort,
            .harness_args = effective_harness_args,
            .native_id = current_native_id,
            .rollout_relpath = snap_rollout_relpath,
            .prompt = opts.prompt,
            .output_schema = opts.output_schema,
            .schema_dir = self.handle.sessionDirPath(),
            .parent_env = opts.parent_env orelse self.codex.parent_env,
            .parent_path = opts.parent_path orelse self.codex.parent_path,
            .pass_env = self.codex.pass_env,
            .turn_number = turn_number,
            .initial_seq = 1,
            .on_identity = .{
                .context = &bridge,
                .onIdentity = TurnBridge.onIdentity,
            },
            .observer = .{
                .context = &bridge,
                .onEvent = TurnBridge.onEvent,
            },
            .deadline = turn_deadline,
            .timeout_ms = null,
            .wake_fd = opts.wake_fd,
            .stdin_eof_fd = opts.stdin_eof_fd,
            .graceful_signal = self.codex.graceful_signal,
            .interrupt_grace_ms = self.codex.interrupt_grace_ms,
            .post_exit_drain_ms = self.codex.post_exit_drain_ms,
            .canceled_drain_ms = self.codex.canceled_drain_ms,
            .max_event_bytes = self.codex.max_event_bytes,
            .proc_faults = self.codex.proc_faults,
        });
        defer prov.deinit();

        // Clear one-shot resume access override immediately after execution attempt.
        if (!is_opening) {
            self.pending_access_override = null;
        }

        if (opts.meta_out) |m| {
            m.exec_confirmed = prov.exec_confirmed;
            m.stop_reason = prov.stop_reason;
            m.term = prov.term;
        }

        // 4. Classify durable settlement parameters from provider result.
        const resolved_nid: ?NativeId = prov.native_id orelse self.nativeId();
        var nid_buf: NativeId = undefined;
        const nid_slice: ?[]const u8 = if (resolved_nid) |nid| blk: {
            nid_buf = nid;
            break :blk &nid_buf;
        } else null;

        // If a native thread was established (or opening turn forked/executed), clear opening-only harness args.
        if (resolved_nid != null or prov.exec_confirmed or prov.dispatched) {
            self.harness_args = &.{};
        }

        const settlement: struct {
            params: store.SettleTurnParams,
            outcome: TurnOutcome,
            accepted: bool,
        } = blk: {
            if (bridge.store_error != null) {
                const reason = if (bridge.identity_checkpoint_failed)
                    "failed to persist native session identity checkpoint"
                else if (bridge.event_write_failed)
                    "failed to persist turn event to events.jsonl"
                else
                    "failed to persist turn progress checkpoint";
                break :blk .{
                    .params = .{
                        .target_state = .uncertain,
                        .outcome_kind = .uncertain,
                        .accepted = bridge.saw_turn_started,
                        .reason = reason,
                        .usage = null,
                        .native_id = nid_slice,
                        .rollout_relpath = prov.rollout_relpath,
                    },
                    .outcome = .{
                        .uncertain = .{
                            .request_id = request_id,
                            .accepted = bridge.saw_turn_started,
                            .reason = reason,
                        },
                    },
                    .accepted = bridge.saw_turn_started,
                };
            }

            switch (prov.outcome) {
                .completed => |c| {
                    const out_copy = try ralloc.dupe(u8, c.output);
                    const usage_copy = try cloneUsage(ralloc, c.usage);
                    break :blk .{
                        .params = .{
                            .target_state = .idle,
                            .outcome_kind = .completed,
                            .accepted = true,
                            .reason = null,
                            .usage = usage_copy,
                            .native_id = nid_slice,
                            .rollout_relpath = prov.rollout_relpath,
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
                    const usage_copy = try cloneUsage(ralloc, inv.usage);
                    break :blk .{
                        .params = .{
                            .target_state = .idle,
                            .outcome_kind = .invalid_output,
                            .accepted = true,
                            .reason = reason_copy,
                            .usage = usage_copy,
                            .native_id = nid_slice,
                            .rollout_relpath = prov.rollout_relpath,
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
                            .native_id = nid_slice,
                            .rollout_relpath = prov.rollout_relpath,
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
                    if (prov.exec_confirmed or prov.dispatched) {
                        // Conservative safety belt: once fork/execve succeeded without confirmed
                        // pre-exec SpawnFailed, never settle as definite `.failed`.
                        break :blk .{
                            .params = .{
                                .target_state = .uncertain,
                                .outcome_kind = .uncertain,
                                .accepted = bridge.saw_turn_started,
                                .reason = reason_copy,
                                .usage = null,
                                .native_id = nid_slice,
                                .rollout_relpath = prov.rollout_relpath,
                            },
                            .outcome = .{
                                .uncertain = .{
                                    .request_id = request_id,
                                    .accepted = bridge.saw_turn_started,
                                    .reason = reason_copy,
                                },
                            },
                            .accepted = bridge.saw_turn_started,
                        };
                    }
                    // Definite pre-exec failure (e.g. SpawnFailed):
                    // On a fresh turn with no native thread (`resolved_nid == null`), settle
                    // directly to `lifecycle = .closed` (`release_confirmed = true`) per SPRINT-0019 §3.6
                    // so a failed opening spawn does not leave an open unresumable dir needing `--close`.
                    const close_fresh = resolved_nid == null;
                    break :blk .{
                        .params = .{
                            .target_state = .idle,
                            .outcome_kind = .failed,
                            .accepted = false,
                            .reason = reason_copy,
                            .usage = null,
                            .native_id = nid_slice,
                            .rollout_relpath = prov.rollout_relpath,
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
                    const acc = u.accepted or bridge.saw_turn_started;
                    break :blk .{
                        .params = .{
                            .target_state = .uncertain,
                            .outcome_kind = .uncertain,
                            .accepted = acc,
                            .reason = reason_copy,
                            .usage = null,
                            .native_id = nid_slice,
                            .rollout_relpath = prov.rollout_relpath,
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

        // 5. Settle durably BEFORE returning (P0 failed-final-checkpoint contract).
        // `error.CheckpointFailed` propagates directly so we NEVER silently report `.uncertain`
        // while leaving a resumable `.idle` record on disk.
        const settle_res = try self.handle.settleTurn(io, settlement.params);
        settled = true;
        switch (settle_res) {
            .persisted => |persisted_state| {
                const final_nid = self.nativeId() orelse resolved_nid;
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
                    "final session checkpoint failed ({s}); session marked uncertain",
                    .{deg.reason},
                );
                return .{
                    .arena = report_arena,
                    .session_id = self.sessionId(),
                    .native_id = self.nativeId() orelse resolved_nid,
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

    /// Non-destructively closes this session (`open -> closing -> codex archive -> closed`):
    /// - If already `closed` with `release_confirmed == true`: skips archive and returns `already_closed = true`.
    /// - Persists `lifecycle = .closing` before running `codex archive`.
    /// - If `native_id == null`: skips `codex archive` and persists `closed`, `release_confirmed = true`.
    /// - If `codex archive` fails: preserves `lifecycle = .closing` on disk and returns `release_confirmed = false`
    ///   with a warning so close can be retried while resume stays blocked.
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

        if (self.handle.record.lifecycle == .closed and self.handle.record.release_confirmed) {
            return .{
                .arena = report_arena,
                .session_id = self.sessionId(),
                .already_closed = true,
                .release_confirmed = true,
                .warning = null,
            };
        }

        // Persist `lifecycle = .closing` BEFORE attempting provider release (idempotent if already `.closing`).
        try self.handle.beginClose(io);

        // No native Codex thread was ever created -> skip archive and confirm release.
        const raw_nid = self.handle.record.native_id orelse {
            try self.handle.finishClose(io, true, null);
            return .{
                .arena = report_arena,
                .session_id = self.sessionId(),
                .already_closed = false,
                .release_confirmed = true,
                .warning = null,
            };
        };

        const nid = types.parseNativeId(raw_nid) orelse return error.CorruptSession;

        var arch = try codex_cli.archiveSession(gpa, io, .{
            .program = self.codex.program,
            .workdir = self.handle.record.workdir,
            .codex_home = self.handle.record.codex_home,
            .native_id = nid,
            .parent_env = opts.parent_env orelse self.codex.parent_env,
            .parent_path = opts.parent_path orelse self.codex.parent_path,
            .pass_env = self.codex.pass_env,
            .deadline = opts.deadline,
            .timeout_ms = opts.timeout_ms,
            .wake_fd = opts.wake_fd,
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

        // Archive failed: leave `lifecycle = .closing` durably on disk so close is retryable
        // and resume remains blocked.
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

// ============================================================================
// Internal turn streaming & persistence bridge
// ============================================================================

const TurnBridge = struct {
    io: std.Io,
    handle: *store.SessionHandle,
    user_observer: ?EventObserver,
    saw_turn_started: bool = false,
    identity_checkpoint_failed: bool = false,
    event_write_failed: bool = false,
    observer_oom: bool = false,
    store_error: ?store.StoreError = null,

    fn onIdentity(ctx_ptr: *anyopaque, native_id: NativeId) codex_cli.IdentityError!void {
        const self: *TurnBridge = @ptrCast(@alignCast(ctx_ptr));

        // Skip redundant rewrite on resume when the exact same `native_id` is already durable on disk.
        if (self.handle.record.native_id) |existing| {
            if (std.mem.eql(u8, existing, &native_id)) return;
        }

        self.handle.recordNativeIdentity(self.io, &native_id, null) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.identity_checkpoint_failed = true;
                self.store_error = err;
                return error.CheckpointFailed;
            },
        };
    }

    fn onEvent(ctx_ptr: *anyopaque, event: Event) ObserverError!void {
        const self: *TurnBridge = @ptrCast(@alignCast(ctx_ptr));

        // 1. Stream linear `events.jsonl` record under exclusive lock.
        self.handle.appendEvent(self.io, event) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.event_write_failed = true;
                self.store_error = err;
                return error.ObserverFailed;
            },
        };

        // 2. Milestone durability before forwarding to caller observer.
        if (std.mem.eql(u8, event.kind, "thread.started")) {
            self.handle.syncEvents(self.io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    self.event_write_failed = true;
                    self.store_error = err;
                    return error.ObserverFailed;
                },
            };
        } else if (std.mem.eql(u8, event.kind, "turn.started")) {
            self.saw_turn_started = true;
            self.handle.markTurnAccepted(self.io) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    self.store_error = err;
                    return error.ObserverFailed;
                },
            };
        }

        // 3. Forward synchronous borrowed `Event` to caller observer.
        if (self.user_observer) |obs| {
            obs.onEvent(obs.context, event) catch |err| {
                if (err == error.OutOfMemory) self.observer_oom = true;
                return err;
            };
        }
    }
};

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

fn cloneUsage(alloc: std.mem.Allocator, opt: ?Usage) std.mem.Allocator.Error!?Usage {
    const u = opt orelse return null;
    if (u.models.entries.len == 0) {
        return .{ .models = .{ .entries = &.{} } };
    }
    const entries = try alloc.alloc(codec.Map(ModelUsage).Entry, u.models.entries.len);
    for (u.models.entries, 0..) |e, i| {
        entries[i] = .{
            .key = try alloc.dupe(u8, e.key),
            .value = e.value,
        };
    }
    return .{ .models = .{ .entries = entries } };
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

    // Fast path: `codex_home` already exists on disk -> verify it is a directory and canonicalize.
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

    // Missing `codex_home`: resolve relative to cwd if needed, canonicalize deepest existing ancestor.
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

    // Walk up ancestors until we find an existing directory to canonicalize.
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

fn computeTurnDeadline(
    io: std.Io,
    abs_deadline: ?std.Io.Timestamp,
    timeout_ms: ?u64,
) ?std.Io.Timestamp {
    const rel_deadline: ?std.Io.Timestamp = if (timeout_ms) |ms|
        proc.deadlineFromMs(std.Io.Clock.awake.now(io), ms)
    else
        null;
    if (abs_deadline == null) return rel_deadline;
    if (rel_deadline == null) return abs_deadline;
    return if (abs_deadline.?.nanoseconds <= rel_deadline.?.nanoseconds)
        abs_deadline
    else
        rel_deadline;
}

fn isWakeFdReadable(fd: proc.fd_t) bool {
    if (builtin.os.tag != .linux or fd < 0) return false;
    const linux = std.os.linux;
    var pfd = [_]linux.pollfd{
        .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
    };
    const rc = linux.poll(&pfd, 1, 0);
    if (linux.errno(rc) != .SUCCESS or rc == 0) return false;
    return (pfd[0].revents & linux.POLL.IN) != 0;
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
