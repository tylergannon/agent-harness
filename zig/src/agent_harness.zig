//! Store-free `AgentHarness` closed tagged union over supported upstream AI harnesses.
//!
//! Zero `~/.agent/` disk files, zero VTables, and zero imports of
//! `config.zig`, `store.zig`, or `catalog.zig`.
//!
//! - `events == null` runs inline on 1 thread with zero queues and zero event allocations.
//! - `events != null` streams owned `EventEnvelope` values politely onto the caller's `EventStream`.
//! - `runTurnTyped(T)` generates a schema with `Codec(T).writeSchema`, runs one turn, and decodes
//!   directly into caller's `result_alloc` via `Codec(T).decodeWithWorkspace` inside a throwaway
//!   scratch arena, freeing raw JSON on `.ok` by construction and separating local
//!   `codec.ResourceError` from wire `.invalid_output` without ever auto-retrying.

const std = @import("std");
const codec = @import("codec");
const types = @import("types.zig");
const event_stream = @import("event_stream.zig");
const codex_cli = @import("providers/codex_cli.zig");

pub const Access = types.Access;
pub const Capabilities = types.Capabilities;
pub const Continuation = types.Continuation;
pub const Term = types.Term;
pub const Usage = types.Usage;
pub const ModelUsage = types.ModelUsage;
pub const TurnOutcome = types.TurnOutcome;
pub const OutcomeKind = types.OutcomeKind;
pub const EventStream = event_stream.EventStream;
pub const CodexCli = codex_cli.CodexCli;
pub const CodexCliOptions = codex_cli.CodexCliOptions;

pub const TurnError = error{
    SessionUncertain,
    SessionClosed,
    OutOfMemory,
};

/// Structured wire-decode rejection diagnostic emitted on `TypedTurnOutcome(T).invalid_output`
/// so callers (such as `Workflow` repair loops) can build concise repair prompts without parsing strings.
pub const WireDiagnostic = struct {
    reason: codec.Reason,
    offset: usize,
    /// JSONPath-like location owned by `TypedTurnReport(T).arena` (e.g. `"$"`, `"$.score"`, `"$.items[2]"`).
    path: []const u8,
};

/// Clean post-dispatch stop/interruption classification decoupled from transport internals.
pub const Interruption = enum {
    none,
    canceled,
    timed_out,
    protocol_error,
    stdout_line_too_long,
};

/// Explicit per-turn request. Notice `access` has NO default on `AgentHarness`:
/// library callers must always declare the turn's access level explicitly.
pub const TurnRequest = struct {
    prompt: []const u8,
    /// Required explicit per-turn filesystem/execution access policy.
    access: Access,
    /// Optional raw inline JSON Schema string (native forwarding + JSON syntax check).
    output_schema: ?[]const u8 = null,
    /// Optional inactivity timeout in milliseconds with zero agent output (`null` = unlimited).
    idle_timeout_ms: ?u64 = null,
    parent_env: ?*const std.process.Environ.Map = null,
    parent_path: ?[]const u8 = null,
};

/// Authoritative turn settlement report independent of `EventStream`.
pub const TurnReport = struct {
    arena: std.heap.ArenaAllocator,
    continuation: Continuation,
    accepted: bool,
    dispatch_attempted: bool,
    exec_confirmed: bool = false,
    interruption: Interruption = .none,
    term: ?types.Term = null,
    usage: ?Usage = null,
    outcome: TurnOutcome,

    pub fn deinit(self: *TurnReport) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const TypedTurnError = codec.ResourceError || TurnError || error{
    InvalidRequest,
};

pub fn TypedTurnOutcome(comptime T: type) type {
    return union(OutcomeKind) {
        completed: struct {
            value: T,
            usage: ?Usage = null,
        },
        invalid_schema: struct {
            reason: []const u8,
        },
        invalid_output: struct {
            output: []const u8,
            reason: []const u8,
            diagnostic: WireDiagnostic,
            usage: ?Usage = null,
        },
        failed: struct {
            reason: []const u8,
        },
        uncertain: struct {
            request_id: []const u8,
            accepted: bool,
            reason: []const u8,
        },

        pub fn kind(self: @This()) OutcomeKind {
            return std.meta.activeTag(self);
        }
    };
}

pub fn TypedTurnReport(comptime T: type) type {
    return struct {
        arena: std.heap.ArenaAllocator,
        continuation: Continuation,
        accepted: bool,
        dispatch_attempted: bool,
        exec_confirmed: bool = false,
        interruption: Interruption = .none,
        term: ?types.Term = null,
        usage: ?Usage = null,
        outcome: TypedTurnOutcome(T),

        pub fn deinit(self: *@This()) void {
            self.arena.deinit();
            self.* = undefined;
        }
    };
}

pub const CloseOptions = struct {
    deadline: ?std.Io.Timestamp = null,
    timeout_ms: ?u64 = codex_cli.DEFAULT_ARCHIVE_TIMEOUT_MS,
    parent_env: ?*const std.process.Environ.Map = null,
    parent_path: ?[]const u8 = null,
};

pub const CloseResult = struct {
    arena: std.heap.ArenaAllocator,
    release_confirmed: bool,
    skipped_no_native_id: bool = false,
    already_archived: bool = false,
    warning: ?[]const u8 = null,
    stop_reason: ?types.CloseStopReason = null,

    pub fn deinit(self: *CloseResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Closed tagged union over supported upstream AI harnesses (never contains `tape`).
pub const AgentHarness = union(enum) {
    codex_exec: CodexCli,

    pub fn initCodexExec(gpa: std.mem.Allocator, opts: CodexCliOptions) std.mem.Allocator.Error!AgentHarness {
        return .{ .codex_exec = try CodexCli.init(gpa, opts) };
    }

    pub fn deinit(self: *AgentHarness) void {
        switch (self.*) {
            .codex_exec => |*c| c.deinit(),
        }
        self.* = undefined;
    }

    /// Remains true even if constructing the report failed after dispatch.
    pub fn isUncertain(self: *const AgentHarness) bool {
        return switch (self.*) {
            .codex_exec => |*c| c.uncertain,
        };
    }

    pub fn capabilities(self: *const AgentHarness) Capabilities {
        return switch (self.*) {
            .codex_exec => |*c| c.capabilities(),
        };
    }

    /// Returns a borrowed `Continuation` whose slices point into `self`.
    /// Valid only until the next `runTurn` / `runTurnTyped` or `deinit()`.
    /// Use `cloneContinuation` to obtain an owned copy that survives mutations or `deinit()`.
    pub fn continuation(self: *const AgentHarness) Continuation {
        return switch (self.*) {
            .codex_exec => |*c| c.continuation(),
        };
    }

    /// Clones the current `Continuation` into `alloc`.
    pub fn cloneContinuation(
        self: *const AgentHarness,
        alloc: std.mem.Allocator,
    ) std.mem.Allocator.Error!types.Continuation {
        return self.continuation().clone(alloc);
    }

    fn allocator(self: *const AgentHarness) std.mem.Allocator {
        return switch (self.*) {
            .codex_exec => |*c| c.gpa,
        };
    }

    fn checkRunnable(self: *const AgentHarness) TurnError!void {
        switch (self.*) {
            .codex_exec => |*c| {
                if (c.closed) return error.SessionClosed;
                if (c.uncertain) return error.SessionUncertain;
            },
        }
    }

    /// Runs one turn on the underlying upstream harness.
    /// When `events == null`, executes inline on 1 thread with zero queues and zero event allocs.
    /// Returns `error.SessionClosed` after `close()` and `error.SessionUncertain` after an
    /// `.uncertain` turn or post-dispatch error.
    pub fn runTurn(
        self: *AgentHarness,
        io: std.Io,
        req: TurnRequest,
        events: ?*EventStream,
    ) TurnError!TurnReport {
        return self.runTurnInternal(io, req, events, false, false);
    }

    fn runTurnInternal(
        self: *AgentHarness,
        io: std.Io,
        req: TurnRequest,
        events: ?*EventStream,
        trusted_schema: bool,
        skip_raw_output_validation: bool,
    ) TurnError!TurnReport {
        try self.checkRunnable();
        switch (self.*) {
            .codex_exec => |*c| {
                const is_opening = c.thread_id == null;
                var turn_dispatched = false;
                errdefer if (turn_dispatched) {
                    c.dispatch_attempted = true;
                    c.harness_args = &.{};
                    c.uncertain = true;
                };

                var prov = try codex_cli.runTurn(c.gpa, io, .{
                    .program = c.program,
                    .workdir = c.workdir,
                    .codex_home = c.codex_home,
                    .model = c.model,
                    .access = req.access,
                    .effort = c.effort,
                    .harness_args = if (is_opening) c.harness_args else &.{},
                    .native_id = c.thread_id,
                    .rollout_relpath = c.rollout_relpath,
                    .prompt = req.prompt,
                    .output_schema = req.output_schema,
                    .trusted_schema = trusted_schema,
                    .skip_raw_output_validation = skip_raw_output_validation,
                    .schema_dir = c.schema_dir,
                    .dispatch_attempted_out = &turn_dispatched,
                    .parent_env = req.parent_env orelse c.parent_env,
                    .parent_path = req.parent_path orelse c.parent_path,
                    .pass_env = c.pass_env,
                    .events = events,
                    .idle_timeout_ms = req.idle_timeout_ms,
                    .graceful_signal = c.graceful_signal,
                    .interrupt_grace_ms = c.interrupt_grace_ms,
                    .post_exit_drain_ms = c.post_exit_drain_ms,
                    .canceled_drain_ms = c.canceled_drain_ms,
                    .max_event_bytes = c.max_event_bytes,
                    .proc_faults = c.proc_faults,
                });
                errdefer prov.deinit();

                const dispatched = turn_dispatched or prov.dispatched or prov.exec_confirmed;
                if (dispatched) turn_dispatched = true;

                // Perform ALL fallible allocations BEFORE committing any mutation to `c`
                // so OOM never leaves `CodexCli` in a partially mutated state.
                const new_tid_copy: ?[]u8 = if (prov.native_id) |tid| blk: {
                    const need_update = if (c.thread_id) |cur| !std.mem.eql(u8, cur, tid) else true;
                    break :blk if (need_update) try c.gpa.dupe(u8, tid) else null;
                } else null;
                errdefer if (new_tid_copy) |t| c.gpa.free(t);

                const new_rel_copy: ?[]u8 = if (prov.rollout_relpath) |rp| blk: {
                    const need_update = if (c.rollout_relpath) |cur| !std.mem.eql(u8, cur, rp) else true;
                    break :blk if (need_update) try c.gpa.dupe(u8, rp) else null;
                } else null;
                errdefer if (new_rel_copy) |r| c.gpa.free(r);

                const next_cont: Continuation = .{
                    .codex_exec = .{
                        .codex_home = c.codex_home,
                        .thread_id = new_tid_copy orelse c.thread_id,
                        .rollout_relpath = new_rel_copy orelse c.rollout_relpath,
                    },
                };
                const cont_copy = try next_cont.clone(prov.arena.allocator());

                // Infallible atomic state commit on `c`.
                if (dispatched) {
                    c.dispatch_attempted = true;
                    c.harness_args = &.{};
                }
                if (new_tid_copy) |copy| {
                    if (c.thread_id) |old| c.gpa.free(old);
                    c.thread_id = copy;
                }
                if (prov.native_id != null) {
                    c.harness_args = &.{};
                }
                if (new_rel_copy) |copy| {
                    if (c.rollout_relpath) |old| c.gpa.free(old);
                    c.rollout_relpath = copy;
                }
                if (prov.outcome == .uncertain) {
                    c.uncertain = true;
                }

                return .{
                    .arena = prov.arena,
                    .continuation = cont_copy,
                    .accepted = prov.accepted,
                    .dispatch_attempted = dispatched,
                    .exec_confirmed = prov.exec_confirmed,
                    .interruption = mapStopReason(prov.stop_reason),
                    .term = prov.term,
                    .usage = prov.usage,
                    .outcome = prov.outcome,
                };
            },
        }
    }

    /// Generates a JSON Schema via `Codec(T).writeSchema`, runs a single turn, and decodes
    /// the completed output directly into caller's `result_alloc` via `Codec(T).decodeWithWorkspace`
    /// using a throwaway per-attempt scratch arena.
    ///
    /// - Rejects caller-supplied `req.output_schema != null` with `error.InvalidRequest`.
    /// - Returns `error.SessionClosed` after `close()` and `error.SessionUncertain` after `.uncertain`.
    /// - Frees raw JSON on `.completed` by construction.
    /// - Returns local `codec.ResourceError` directly without reading undefined `Diagnostic` fields.
    /// - Maps wire decode rejections to `.invalid_output` (with structured `WireDiagnostic`) without ever auto-retrying.
    pub fn runTurnTyped(
        self: *AgentHarness,
        comptime T: type,
        io: std.Io,
        req: TurnRequest,
        result_alloc: std.mem.Allocator,
        events: ?*EventStream,
    ) TypedTurnError!TypedTurnReport(T) {
        if (req.output_schema != null) return error.InvalidRequest;
        try self.checkRunnable();

        const gpa = self.allocator();

        // Throwaway per-attempt scratch arena for schema generation.
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();

        var schema_out = std.Io.Writer.Allocating.init(scratch.allocator());
        codec.Codec(T).writeSchema(&schema_out.writer, .{}) catch return error.OutOfMemory;

        var typed_req = req;
        typed_req.output_schema = schema_out.written();

        var raw_report = try self.runTurnInternal(io, typed_req, events, true, true);
        defer raw_report.deinit();
        return decodeTypedOutput(T, gpa, result_alloc, &raw_report);
    }

    pub fn close(
        self: *AgentHarness,
        io: std.Io,
        opts: CloseOptions,
    ) std.mem.Allocator.Error!CloseResult {
        switch (self.*) {
            .codex_exec => |*c| {
                if (c.closed and c.release_confirmed) {
                    return .{
                        .arena = std.heap.ArenaAllocator.init(c.gpa),
                        .release_confirmed = true,
                        .skipped_no_native_id = c.thread_id == null,
                        .already_archived = c.thread_id != null,
                    };
                }
                c.closed = true;

                if (c.thread_id == null and c.dispatch_attempted) {
                    var res_arena = std.heap.ArenaAllocator.init(c.gpa);
                    errdefer res_arena.deinit();
                    const warn = try res_arena.allocator().dupe(
                        u8,
                        "native Codex session identity was never captured before uncertain turn; native release cannot be confirmed",
                    );
                    return .{
                        .arena = res_arena,
                        .release_confirmed = false,
                        .skipped_no_native_id = true,
                        .warning = warn,
                    };
                }
                const arch = try codex_cli.archiveSession(c.gpa, io, .{
                    .program = c.program,
                    .workdir = c.workdir,
                    .codex_home = c.codex_home,
                    .native_id = c.thread_id,
                    .parent_env = opts.parent_env orelse c.parent_env,
                    .parent_path = opts.parent_path orelse c.parent_path,
                    .pass_env = c.pass_env,
                    .deadline = opts.deadline,
                    .timeout_ms = opts.timeout_ms,
                });
                if (arch.release_confirmed) {
                    c.release_confirmed = true;
                }
                return .{
                    .arena = arch.arena,
                    .release_confirmed = arch.release_confirmed,
                    .skipped_no_native_id = arch.skipped_no_native_id,
                    .already_archived = arch.already_archived,
                    .warning = arch.warning,
                    .stop_reason = arch.stop_reason,
                };
            },
        }
    }
};

/// Shared typed settlement for every driver that produces a raw `TurnReport` (`AgentHarness`
/// live turns and `Workflow`'s `TapeDriver` replay): converts `raw` into a `TypedTurnReport(T)`
/// whose arena is backed by `gpa`, decoding a `.completed` output directly into `result_alloc`
/// via `Codec(T).decodeWithWorkspace`.
///
/// - Borrows `raw` for the call only; every retained slice is copied into the returned arena.
/// - Local `codec.ResourceError` is returned directly without reading undefined `Diagnostic` fields.
/// - Wire rejections become `.invalid_output` with a structured `WireDiagnostic`; never retries.
pub fn decodeTypedOutput(
    comptime T: type,
    gpa: std.mem.Allocator,
    result_alloc: std.mem.Allocator,
    raw: *const TurnReport,
) codec.ResourceError!TypedTurnReport(T) {
    const C = codec.Codec(T);

    var out_arena = std.heap.ArenaAllocator.init(gpa);
    errdefer out_arena.deinit();
    const oalloc = out_arena.allocator();

    // Drivers must latch raw .uncertain before decoding. Even this first
    // clone can fail, leaving the caller without a typed report.
    const cont_copy = try raw.continuation.clone(oalloc);
    const usage_copy = try Usage.cloneOptional(oalloc, raw.usage);

    const typed_outcome: TypedTurnOutcome(T) = switch (raw.outcome) {
        .completed => |c| blk: {
            // Throwaway per-attempt decode workspace.
            var ws = codec.ExpandableWorkspace(C.Workspace.Cell).init(gpa);
            defer ws.deinit();

            var seg_buf: [codec.max_depth]codec.Segment = undefined;
            var diag: codec.Diagnostic = .{ .storage = &seg_buf };

            const value = C.decodeWithWorkspace(result_alloc, &ws, c.output, &diag) catch |err| switch (err) {
                // Local ResourceErrors leave `diag` completely untouched — propagate directly!
                error.OutOfMemory,
                error.PlanFull,
                error.DepthLimit,
                error.ProbeLimit,
                error.SizeOverflow,
                error.Inconsistent,
                => |re| return re,
                // WireError populates `diag` — classify as `.invalid_output` without auto-retry.
                else => {
                    const out_copy = try oalloc.dupe(u8, c.output);
                    const path_copy = try formatWirePath(oalloc, &diag);
                    const reason = try formatWireDiagnostic(oalloc, path_copy, diag.offset, diag.reason);
                    break :blk .{ .invalid_output = .{
                        .output = out_copy,
                        .reason = reason,
                        .diagnostic = .{
                            .reason = diag.reason,
                            .offset = diag.offset,
                            .path = path_copy,
                        },
                        .usage = usage_copy,
                    } };
                },
            };

            // The caller frees `raw` (and with it the raw JSON string) right after this
            // returns, so raw provider bytes never outlive a `.completed` settlement.
            break :blk .{ .completed = .{
                .value = value,
                .usage = usage_copy,
            } };
        },
        .invalid_output => |inv| .{ .invalid_output = .{
            .output = try oalloc.dupe(u8, inv.output),
            .reason = try oalloc.dupe(u8, inv.reason),
            .diagnostic = .{
                .reason = .Syntax,
                .offset = 0,
                .path = "$",
            },
            .usage = usage_copy,
        } },
        .invalid_schema => |s| .{ .invalid_schema = .{
            .reason = try oalloc.dupe(u8, s.reason),
        } },
        .failed => |f| .{ .failed = .{
            .reason = try oalloc.dupe(u8, f.reason),
        } },
        .uncertain => |u| .{ .uncertain = .{
            .request_id = try oalloc.dupe(u8, u.request_id),
            .accepted = u.accepted,
            .reason = try oalloc.dupe(u8, u.reason),
        } },
    };

    return .{
        .arena = out_arena,
        .continuation = cont_copy,
        .accepted = raw.accepted,
        .dispatch_attempted = raw.dispatch_attempted,
        .exec_confirmed = raw.exec_confirmed,
        .interruption = raw.interruption,
        .term = raw.term,
        .usage = usage_copy,
        .outcome = typed_outcome,
    };
}

fn mapStopReason(sr: ?codex_cli.StopReason) Interruption {
    const r = sr orelse return .none;
    return switch (r) {
        .exited => .none,
        .canceled => .canceled,
        .timeout, .idle_timeout => .timed_out,
        .protocol_error => .protocol_error,
        .stdout_line_too_long => .stdout_line_too_long,
    };
}

fn formatWirePath(alloc: std.mem.Allocator, diag: *const codec.Diagnostic) std.mem.Allocator.Error![]u8 {
    var path_buf: std.ArrayList(u8) = .empty;
    errdefer path_buf.deinit(alloc);
    try path_buf.append(alloc, '$');
    for (diag.path) |seg| {
        switch (seg) {
            .field => |f| {
                try path_buf.append(alloc, '.');
                try path_buf.appendSlice(alloc, f);
            },
            .index => |idx| {
                try path_buf.print(alloc, "[{d}]", .{idx});
            },
        }
    }
    if (diag.depth > diag.path.len) {
        try path_buf.appendSlice(alloc, ".<...>");
    }
    return try path_buf.toOwnedSlice(alloc);
}

fn formatWireDiagnostic(
    alloc: std.mem.Allocator,
    path: []const u8,
    offset: usize,
    reason: codec.Reason,
) std.mem.Allocator.Error![]u8 {
    return std.fmt.allocPrint(alloc, "invalid typed output at {s} (byte {d}): {s}", .{
        path,
        offset,
        @tagName(reason),
    });
}
