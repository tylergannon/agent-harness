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
const proc = @import("transport/proc.zig");
const codex_cli = @import("providers/codex_cli.zig");

pub const Access = types.Access;
pub const Capabilities = types.Capabilities;
pub const Continuation = types.Continuation;
pub const Usage = types.Usage;
pub const ModelUsage = types.ModelUsage;
pub const TurnOutcome = types.TurnOutcome;
pub const OutcomeKind = types.OutcomeKind;
pub const EventStream = event_stream.EventStream;
pub const CodexCli = codex_cli.CodexCli;
pub const CodexCliOptions = codex_cli.CodexCliOptions;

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
    deadline: ?std.Io.Timestamp = null,
    timeout_ms: ?u64 = null,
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
    term: ?proc.Term = null,
    usage: ?Usage = null,
    outcome: TurnOutcome,

    pub fn deinit(self: *TurnReport) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const TypedTurnError = codec.ResourceError;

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
        term: ?proc.Term = null,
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

    pub fn capabilities(self: *const AgentHarness) Capabilities {
        return switch (self.*) {
            .codex_exec => |*c| c.capabilities(),
        };
    }

    pub fn continuation(self: *const AgentHarness) Continuation {
        return switch (self.*) {
            .codex_exec => |*c| c.continuation(),
        };
    }

    fn allocator(self: *const AgentHarness) std.mem.Allocator {
        return switch (self.*) {
            .codex_exec => |*c| c.gpa,
        };
    }

    /// Runs one turn on the underlying upstream harness.
    /// When `events == null`, executes inline on 1 thread with zero queues and zero event allocs.
    pub fn runTurn(
        self: *AgentHarness,
        io: std.Io,
        req: TurnRequest,
        events: ?*EventStream,
    ) std.mem.Allocator.Error!TurnReport {
        return self.runTurnInternal(io, req, events, false);
    }

    fn runTurnInternal(
        self: *AgentHarness,
        io: std.Io,
        req: TurnRequest,
        events: ?*EventStream,
        skip_raw_output_validation: bool,
    ) std.mem.Allocator.Error!TurnReport {
        switch (self.*) {
            .codex_exec => |*c| {
                const is_opening = c.thread_id == null;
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
                    .skip_raw_output_validation = skip_raw_output_validation,
                    .schema_dir = c.schema_dir,
                    .parent_env = req.parent_env orelse c.parent_env,
                    .parent_path = req.parent_path orelse c.parent_path,
                    .pass_env = c.pass_env,
                    .events = events,
                    .deadline = req.deadline,
                    .timeout_ms = req.timeout_ms,
                    .graceful_signal = c.graceful_signal,
                    .interrupt_grace_ms = c.interrupt_grace_ms,
                    .post_exit_drain_ms = c.post_exit_drain_ms,
                    .canceled_drain_ms = c.canceled_drain_ms,
                    .max_event_bytes = c.max_event_bytes,
                    .proc_faults = c.proc_faults,
                });
                errdefer prov.deinit();

                const dispatched = prov.dispatched or prov.exec_confirmed;
                try c.updateContinuation(prov.native_id, prov.rollout_relpath, dispatched);

                const arena_alloc = prov.arena.allocator();
                const cont_copy = try c.continuation().clone(arena_alloc);

                return .{
                    .arena = prov.arena,
                    .continuation = cont_copy,
                    .accepted = prov.accepted,
                    .dispatch_attempted = prov.dispatched,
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
    /// - Frees raw JSON on `.completed` by construction.
    /// - Returns local `codec.ResourceError` directly without reading undefined `Diagnostic` fields.
    /// - Maps wire decode rejections to `.invalid_output` without ever auto-retrying.
    pub fn runTurnTyped(
        self: *AgentHarness,
        comptime T: type,
        io: std.Io,
        req: TurnRequest,
        result_alloc: std.mem.Allocator,
        events: ?*EventStream,
    ) TypedTurnError!TypedTurnReport(T) {
        const gpa = self.allocator();
        const C = codec.Codec(T);

        // Throwaway per-attempt scratch arena for schema generation + decode workspace.
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();

        var schema_out = std.Io.Writer.Allocating.init(scratch.allocator());
        C.writeSchema(&schema_out.writer, .{}) catch return error.OutOfMemory;

        var typed_req = req;
        typed_req.output_schema = schema_out.written();

        var raw_report = try self.runTurnInternal(io, typed_req, events, true);
        defer raw_report.deinit();

        var out_arena = std.heap.ArenaAllocator.init(gpa);
        errdefer out_arena.deinit();
        const oalloc = out_arena.allocator();

        const cont_copy = try raw_report.continuation.clone(oalloc);
        const usage_copy = try Usage.cloneOptional(oalloc, raw_report.usage);

        const typed_outcome: TypedTurnOutcome(T) = switch (raw_report.outcome) {
            .completed => |c| blk: {
                var ws = codec.ExpandableWorkspace(C.Workspace.Cell).init(scratch.allocator());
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
                        const reason = try formatWireDiagnostic(oalloc, &diag);
                        break :blk .{ .invalid_output = .{
                            .output = out_copy,
                            .reason = reason,
                            .usage = usage_copy,
                        } };
                    },
                };

                // Notice `raw_report.deinit()` runs via `defer` right as we return,
                // freeing the raw JSON string by construction on `.completed`!
                break :blk .{ .completed = .{
                    .value = value,
                    .usage = usage_copy,
                } };
            },
            .invalid_output => |inv| .{ .invalid_output = .{
                .output = try oalloc.dupe(u8, inv.output),
                .reason = try oalloc.dupe(u8, inv.reason),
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
            .accepted = raw_report.accepted,
            .dispatch_attempted = raw_report.dispatch_attempted,
            .exec_confirmed = raw_report.exec_confirmed,
            .interruption = raw_report.interruption,
            .term = raw_report.term,
            .usage = usage_copy,
            .outcome = typed_outcome,
        };
    }

    pub fn close(
        self: *AgentHarness,
        io: std.Io,
        opts: CloseOptions,
    ) std.mem.Allocator.Error!CloseResult {
        switch (self.*) {
            .codex_exec => |*c| {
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

fn mapStopReason(sr: ?proc.StopReason) Interruption {
    const r = sr orelse return .none;
    return switch (r) {
        .exited => .none,
        .canceled => .canceled,
        .timeout => .timed_out,
        .protocol_error => .protocol_error,
        .stdout_line_too_long => .stdout_line_too_long,
    };
}

fn formatWireDiagnostic(alloc: std.mem.Allocator, diag: *const codec.Diagnostic) std.mem.Allocator.Error![]u8 {
    var path_buf: std.ArrayList(u8) = .empty;
    defer path_buf.deinit(alloc);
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
    return std.fmt.allocPrint(alloc, "invalid typed output at {s} (byte {d}): {s}", .{
        path_buf.items,
        diag.offset,
        @tagName(diag.reason),
    });
}
