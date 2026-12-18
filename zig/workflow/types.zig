const std = @import("std");
const codec = @import("codec");

/// Six-state chapter/workflow outcome model.
/// Pre-dispatch rejections (`PreDispatchError`) and local codec resource errors
/// (`codec.ResourceError`) are returned as Zig errors rather than mapped here.
pub const Outcome = enum {
    ok,
    invalid_output,
    provider_error,
    cancelled,
    timed_out,
    uncertain,
};

/// Pre-dispatch rejections. Every error in this set fails BEFORE lazy session
/// start or provider turn dispatch, causing zero provider work.
pub const PreDispatchError = error{
    PromptTooLarge,
    UnknownContextKey,
    DuplicateContextKey,
    SessionBusy,
    SessionOutOfScope,
    SessionClosed,
    InvalidRole,
};

/// Errors that abort a `generate*` call immediately (never auto-corrected).
/// Includes `PreDispatchError`, `codec.ResourceError` (contains `OutOfMemory`),
/// and `std.Io.Cancelable` (`error.Canceled`).
pub const GenerateError = PreDispatchError || codec.ResourceError || std.Io.Cancelable;

/// Logical workflow role label (provider- and host-agnostic).
pub const Role = []const u8;

/// Monotonic session identifier scoped to one `Run`.
pub const SessionId = u32;

/// Access authority resolved for a role binding.
pub const Access = enum { full, workspace, read_only };

/// Run-startup binding mapping a logical workflow role to concrete settings.
pub const RoleBinding = struct {
    role: Role,
    provider: []const u8 = "script",
    model: []const u8 = "script",
    access: Access = .read_only,
};

/// Stable participant/step + 1-based turn key, independent of concurrent
/// completion order.
pub const StepKey = struct {
    scope_path: []const u8,
    participant: []const u8,
    turn: u32,

    pub fn eql(a: StepKey, b: StepKey) bool {
        return a.turn == b.turn and
            std.mem.eql(u8, a.scope_path, b.scope_path) and
            std.mem.eql(u8, a.participant, b.participant);
    }

    pub fn order(a: StepKey, b: StepKey) std.math.Order {
        const s_ord = std.mem.order(u8, a.scope_path, b.scope_path);
        if (s_ord != .eq) return s_ord;
        const p_ord = std.mem.order(u8, a.participant, b.participant);
        if (p_ord != .eq) return p_ord;
        return std.math.order(a.turn, b.turn);
    }
};

/// Owned copy of `codec.Diagnostic` fields for wire-validation failures.
/// NEVER construct from a `codec.ResourceError` — `codec.Diagnostic.reason` and
/// `offset` are `undefined` unless a `codec.WireError` occurred.
pub const WireDiagnostic = struct {
    reason: codec.Reason,
    offset: usize,
    path: []const u8,
    depth: usize,

    pub fn fromCodecDiagnostic(
        alloc: std.mem.Allocator,
        diag: *const codec.Diagnostic,
    ) std.mem.Allocator.Error!WireDiagnostic {
        var out = std.Io.Writer.Allocating.init(alloc);
        errdefer out.deinit();

        out.writer.writeByte('$') catch return error.OutOfMemory;
        for (diag.path) |seg| {
            switch (seg) {
                .field => |name| out.writer.print(".{s}", .{name}) catch return error.OutOfMemory,
                .index => |idx| out.writer.print("[{d}]", .{idx}) catch return error.OutOfMemory,
            }
        }
        if (diag.depth > diag.path.len) {
            out.writer.writeAll("...") catch return error.OutOfMemory;
        }
        return .{
            .reason = diag.reason,
            .offset = diag.offset,
            .path = try out.toOwnedSlice(),
            .depth = diag.depth,
        };
    }

    pub fn dupe(self: WireDiagnostic, alloc: std.mem.Allocator) std.mem.Allocator.Error!WireDiagnostic {
        return .{
            .reason = self.reason,
            .offset = self.offset,
            .path = try alloc.dupe(u8, self.path),
            .depth = self.depth,
        };
    }

    pub fn formatExplanation(self: WireDiagnostic, alloc: std.mem.Allocator) std.mem.Allocator.Error![]u8 {
        return std.fmt.allocPrint(
            alloc,
            "{s} at byte {d} ({s})",
            .{ @tagName(self.reason), self.offset, self.path },
        );
    }
};

/// Distinguishes codec wire-validation failures (eligible for bounded workflow
/// correction) from workflow-level semantic/coverage rejections (never
/// auto-corrected).
pub const InvalidKind = enum {
    wire,
    coverage,
};

/// Detail carried on `TurnResult(T).invalid_output`. All slices are owned by
/// the caller's result allocator.
pub const InvalidDetail = struct {
    kind: InvalidKind,
    /// Total provider attempts made during this logical turn (1-based).
    attempts: u8,
    /// Populated when `kind == .wire`; `null` when `kind == .coverage`.
    wire_diag: ?WireDiagnostic = null,
    /// Actionable human-readable explanation (e.g. wire diagnostic summary or
    /// missing/duplicate/unexpected peer names).
    explanation: []const u8,
};

/// Terminal outcome of a logical `generate*` call over the six-state model.
/// Owned slices (including decoded `T`, `invalid_output.explanation`,
/// `provider_error`, and `uncertain`) live in the caller's result allocator and
/// outlive per-turn scratch, scope, and run teardown.
pub fn TurnResult(comptime T: type) type {
    return union(Outcome) {
        ok: T,
        invalid_output: InvalidDetail,
        provider_error: []const u8,
        cancelled: void,
        timed_out: void,
        uncertain: []const u8,
    };
}

/// Whether a turn requests schema-free plain prose or a locally codec-validated
/// typed struct.
pub const ReplyMode = enum { prose, typed };

/// Passed to `Driver.start` on a session's first turn (lazy start).
pub const StartRequest = struct {
    session_id: SessionId,
    scope_path: []const u8,
    participant: []const u8,
    binding: RoleBinding,
};

/// Passed to `Driver.turn`. All slices are borrowed for the duration of the
/// call only (Promise 2).
pub const TurnRequest = struct {
    scope_path: []const u8,
    participant: []const u8,
    role: Role,
    /// 1-based attempt/turn index on this logical session.
    turn: u32,
    /// Literal rendered prompt bytes delivered to the driver.
    prompt: []const u8,
    mode: ReplyMode,
    /// Populated with JSON Schema bytes when `mode == .typed`; `null` on `.prose`.
    schema_json: ?[]const u8 = null,
};

/// Returned by `Driver.turn`. Slices in `payload` are allocated from the
/// runtime-supplied `reply_alloc` (per-turn scratch arena) or static memory.
/// The runtime resets `reply_alloc` after decoding/copying, discarding raw
/// provider bytes on typed `.ok` by construction.
pub const DriverReply = struct {
    payload: Payload,
    /// Set to `true` ONLY when the driver actually consumed an `error.Canceled`
    /// while servicing this turn, so the runtime calls `io.recancel()` after
    /// recording evidence. Never set this flag when no cancellation occurred.
    cancel_observed: bool = false,
    /// Whether the underlying session remains continuable after this reply.
    /// Workflow-owned bounded wire-validation correction is only eligible when
    /// `continuable == true`.
    continuable: bool = true,

    pub const Payload = union(enum) {
        ok: []const u8,
        provider_error: []const u8,
        cancelled: void,
        timed_out: void,
        uncertain: []const u8,
    };
};

/// Compile-time structural verification of a duck-typed `Driver` (zero vtable,
/// zero `*anyopaque`). Required surface on `D`:
/// - `pub const Handle: type`
/// - `pub fn start(*D, std.Io, StartRequest) E!D.Handle`
/// - `pub fn turn(*D, std.Io, *D.Handle, TurnRequest, std.mem.Allocator) DriverReply`
/// - `pub fn close(*D, std.Io, *D.Handle, std.Io.Clock.Timestamp) E!void`
pub fn assertDriver(comptime D: type) void {
    comptime {
        if (@typeInfo(D) != .@"struct") {
            @compileError("workflow Driver must be a struct, got " ++ @typeName(D));
        }
        if (!@hasDecl(D, "Handle")) {
            @compileError(@typeName(D) ++ " must declare `pub const Handle`");
        }
        if (@TypeOf(D.Handle) != type) {
            @compileError(@typeName(D) ++ ".Handle must be a type");
        }
        const Handle = D.Handle;

        // Check `start(*D, std.Io, StartRequest) E!Handle`
        if (!@hasDecl(D, "start")) {
            @compileError(@typeName(D) ++ " must declare `pub fn start(*Self, std.Io, StartRequest) !Handle`");
        }
        const start_info = @typeInfo(@TypeOf(D.start));
        if (start_info != .@"fn" or start_info.@"fn".param_types.len != 3 or
            start_info.@"fn".param_types[0] != *D or
            start_info.@"fn".param_types[1] != std.Io or
            start_info.@"fn".param_types[2] != StartRequest)
        {
            @compileError(@typeName(D) ++ ".start must have signature fn(*Self, std.Io, StartRequest) !Handle");
        }
        const start_ret = start_info.@"fn".return_type orelse @compileError("start must have a concrete return type");
        if (@typeInfo(start_ret) != .error_union or @typeInfo(start_ret).error_union.payload != Handle) {
            @compileError(@typeName(D) ++ ".start must return an error union with payload " ++ @typeName(Handle));
        }

        // Check `turn(*D, std.Io, *Handle, TurnRequest, std.mem.Allocator) DriverReply`
        if (!@hasDecl(D, "turn")) {
            @compileError(@typeName(D) ++ " must declare `pub fn turn(*Self, std.Io, *Handle, TurnRequest, std.mem.Allocator) DriverReply`");
        }
        const turn_info = @typeInfo(@TypeOf(D.turn));
        if (turn_info != .@"fn" or turn_info.@"fn".param_types.len != 5 or
            turn_info.@"fn".param_types[0] != *D or
            turn_info.@"fn".param_types[1] != std.Io or
            turn_info.@"fn".param_types[2] != *Handle or
            turn_info.@"fn".param_types[3] != TurnRequest or
            turn_info.@"fn".param_types[4] != std.mem.Allocator or
            turn_info.@"fn".return_type != DriverReply)
        {
            @compileError(@typeName(D) ++ ".turn must have signature fn(*Self, std.Io, *Handle, TurnRequest, std.mem.Allocator) DriverReply");
        }

        // Check `close(*D, std.Io, *Handle, std.Io.Clock.Timestamp) E!void`
        if (!@hasDecl(D, "close")) {
            @compileError(@typeName(D) ++ " must declare `pub fn close(*Self, std.Io, *Handle, std.Io.Clock.Timestamp) !void`");
        }
        const close_info = @typeInfo(@TypeOf(D.close));
        if (close_info != .@"fn" or close_info.@"fn".param_types.len != 4 or
            close_info.@"fn".param_types[0] != *D or
            close_info.@"fn".param_types[1] != std.Io or
            close_info.@"fn".param_types[2] != *Handle or
            close_info.@"fn".param_types[3] != std.Io.Clock.Timestamp)
        {
            @compileError(@typeName(D) ++ ".close must have signature fn(*Self, std.Io, *Handle, std.Io.Clock.Timestamp) !void");
        }
        const close_ret = close_info.@"fn".return_type orelse @compileError("close must have a concrete return type");
        if (@typeInfo(close_ret) != .error_union or @typeInfo(close_ret).error_union.payload != void) {
            @compileError(@typeName(D) ++ ".close must return an error union with payload void");
        }
    }
}

/// Evidence captured for one provider attempt inside a logical turn.
/// Owned by `Inspection` (lives until `Inspection.deinit`).
pub const AttemptEvidence = struct {
    turn: u32,
    prompt: []const u8,
    outcome: Outcome,
    /// Populated ONLY on plain-prose `.ok`. NEVER populated on typed `.ok`.
    accepted_prose: ?[]const u8 = null,
    /// Optional canonical codec-encoded JSON for typed `.ok` (re-encoded from
    /// validated `T`, never raw provider bytes).
    accepted_canonical_json: ?[]const u8 = null,
    /// Populated ONLY on rejected attempts (`.invalid_output`, wire or coverage).
    rejected_raw: ?[]const u8 = null,
    wire_diag: ?WireDiagnostic = null,
    coverage_explanation: ?[]const u8 = null,
    error_message: ?[]const u8 = null,
};

/// Evidence captured for one logical turn (including all repair attempts).
pub const TurnEvidence = struct {
    scope_path: []const u8,
    participant: []const u8,
    role: Role,
    mode: ReplyMode,
    final_outcome: Outcome,
    attempts: []const AttemptEvidence,
};

/// Non-fatal cleanup error recorded during scope teardown without obscuring
/// the workflow's primary outcome.
pub const CleanupErrorRecord = struct {
    scope_path: []const u8,
    participant: []const u8,
    err_name: []const u8,
};

/// Caller-owned, thread-safe inspection ledger that outlives `Run` and `Scope`.
/// Must remain at a stable address while shared with a `Run`.
pub const Inspection = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    mutex: std.Io.Mutex = .init,
    turn_list: std.ArrayList(TurnEvidence) = .empty,
    cleanup_list: std.ArrayList(CleanupErrorRecord) = .empty,
    dropped_cleanup_errors: usize = 0,

    pub fn init(gpa: std.mem.Allocator) Inspection {
        return .{
            .gpa = gpa,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
    }

    pub fn deinit(self: *Inspection) void {
        self.turn_list.deinit(self.gpa);
        self.cleanup_list.deinit(self.gpa);
        self.arena.deinit();
    }

    /// Deep-copies `ev` (including all attempt slices) into `self.arena` under
    /// an uncancelable mutex so evidence is never dropped on cancellation.
    pub fn recordTurn(self: *Inspection, io: std.Io, ev: TurnEvidence) std.mem.Allocator.Error!void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const a = self.arena.allocator();
        const attempts_copy = try a.alloc(AttemptEvidence, ev.attempts.len);
        for (ev.attempts, 0..) |att, i| {
            attempts_copy[i] = .{
                .turn = att.turn,
                .prompt = try a.dupe(u8, att.prompt),
                .outcome = att.outcome,
                .accepted_prose = if (att.accepted_prose) |p| try a.dupe(u8, p) else null,
                .accepted_canonical_json = if (att.accepted_canonical_json) |j| try a.dupe(u8, j) else null,
                .rejected_raw = if (att.rejected_raw) |r| try a.dupe(u8, r) else null,
                .wire_diag = if (att.wire_diag) |wd| try wd.dupe(a) else null,
                .coverage_explanation = if (att.coverage_explanation) |c| try a.dupe(u8, c) else null,
                .error_message = if (att.error_message) |m| try a.dupe(u8, m) else null,
            };
        }
        try self.turn_list.append(self.gpa, .{
            .scope_path = try a.dupe(u8, ev.scope_path),
            .participant = try a.dupe(u8, ev.participant),
            .role = try a.dupe(u8, ev.role),
            .mode = ev.mode,
            .final_outcome = ev.final_outcome,
            .attempts = attempts_copy,
        });
    }

    /// Records a session cleanup error without hiding the primary workflow result.
    /// Never retains borrowed pointers on OOM: if copying or appending fails,
    /// the error is counted in `dropped_cleanup_errors` instead.
    pub fn recordCleanupError(
        self: *Inspection,
        io: std.Io,
        scope_path: []const u8,
        participant: []const u8,
        err_name: []const u8,
    ) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const a = self.arena.allocator();
        const scope_copy = a.dupe(u8, scope_path) catch {
            self.dropped_cleanup_errors += 1;
            return;
        };
        const participant_copy = a.dupe(u8, participant) catch {
            self.dropped_cleanup_errors += 1;
            return;
        };
        const err_copy = a.dupe(u8, err_name) catch {
            self.dropped_cleanup_errors += 1;
            return;
        };
        self.cleanup_list.append(self.gpa, .{
            .scope_path = scope_copy,
            .participant = participant_copy,
            .err_name = err_copy,
        }) catch {
            self.dropped_cleanup_errors += 1;
        };
    }

    /// Call after all workers have joined.
    pub fn turns(self: *const Inspection) []const TurnEvidence {
        return self.turn_list.items;
    }

    /// Call after all workers have joined.
    pub fn cleanupErrors(self: *const Inspection) []const CleanupErrorRecord {
        return self.cleanup_list.items;
    }

    /// Number of cleanup errors that could not be stored due to OOM.
    pub fn droppedCleanupErrors(self: *const Inspection) usize {
        return self.dropped_cleanup_errors;
    }

    /// Returns the first recorded logical turn matching `(scope_path, participant)`.
    pub fn findTurn(self: *const Inspection, scope_path: []const u8, participant: []const u8) ?*const TurnEvidence {
        for (self.turn_list.items) |*t| {
            if (std.mem.eql(u8, t.scope_path, scope_path) and
                std.mem.eql(u8, t.participant, participant))
            {
                return t;
            }
        }
        return null;
    }

    /// Writes a deterministic report sorted by `(scope_path, participant, first_turn)`
    /// so output is byte-identical regardless of concurrent worker completion order.
    pub fn writeReport(self: *const Inspection, alloc: std.mem.Allocator, writer: *std.Io.Writer) !void {
        const indices = try alloc.alloc(usize, self.turn_list.items.len);
        defer alloc.free(indices);
        for (indices, 0..) |*slot, i| slot.* = i;

        const SortCtx = struct {
            items: []const TurnEvidence,
            fn lessThan(ctx: @This(), a_idx: usize, b_idx: usize) bool {
                const a = ctx.items[a_idx];
                const b = ctx.items[b_idx];
                const a_turn: u32 = if (a.attempts.len > 0) a.attempts[0].turn else 0;
                const b_turn: u32 = if (b.attempts.len > 0) b.attempts[0].turn else 0;
                const ka: StepKey = .{ .scope_path = a.scope_path, .participant = a.participant, .turn = a_turn };
                const kb: StepKey = .{ .scope_path = b.scope_path, .participant = b.participant, .turn = b_turn };
                return ka.order(kb) == .lt;
            }
        };
        std.mem.sort(usize, indices, SortCtx{ .items = self.turn_list.items }, SortCtx.lessThan);

        for (indices) |idx| {
            const t = self.turn_list.items[idx];
            try writer.print(
                "turn scope={s} participant={s} role={s} mode={s} outcome={s} attempts={d}\n",
                .{ t.scope_path, t.participant, t.role, @tagName(t.mode), @tagName(t.final_outcome), t.attempts.len },
            );
            for (t.attempts) |att| {
                try writer.print(
                    "  attempt={d} outcome={s} prompt_bytes={d}\n",
                    .{ att.turn, @tagName(att.outcome), att.prompt.len },
                );
                if (att.wire_diag) |wd| {
                    try writer.print(
                        "    wire_diag={s} offset={d} path={s}\n",
                        .{ @tagName(wd.reason), wd.offset, wd.path },
                    );
                }
                if (att.coverage_explanation) |exp| {
                    try writer.print("    coverage={s}\n", .{exp});
                }
                if (att.error_message) |msg| {
                    try writer.print("    error={s}\n", .{msg});
                }
            }
        }
        if (self.cleanup_list.items.len > 0) {
            const c_indices = try alloc.alloc(usize, self.cleanup_list.items.len);
            defer alloc.free(c_indices);
            for (c_indices, 0..) |*slot, i| slot.* = i;

            const CleanupSortCtx = struct {
                items: []const CleanupErrorRecord,
                fn lessThan(ctx: @This(), a_idx: usize, b_idx: usize) bool {
                    const a = ctx.items[a_idx];
                    const b = ctx.items[b_idx];
                    const s_ord = std.mem.order(u8, a.scope_path, b.scope_path);
                    if (s_ord != .eq) return s_ord == .lt;
                    const p_ord = std.mem.order(u8, a.participant, b.participant);
                    if (p_ord != .eq) return p_ord == .lt;
                    return std.mem.order(u8, a.err_name, b.err_name) == .lt;
                }
            };
            std.mem.sort(usize, c_indices, CleanupSortCtx{ .items = self.cleanup_list.items }, CleanupSortCtx.lessThan);

            for (c_indices) |idx| {
                const c = self.cleanup_list.items[idx];
                try writer.print(
                    "cleanup_error scope={s} participant={s} err={s}\n",
                    .{ c.scope_path, c.participant, c.err_name },
                );
            }
        }
        if (self.dropped_cleanup_errors > 0) {
            try writer.print("dropped_cleanup_errors={d}\n", .{self.dropped_cleanup_errors});
        }
    }
};

/// Deterministic concurrency test primitive using Zig 0.17.1 `std.Io.Event`.
/// Use a fresh `HoldGate` per test run (`Event.reset` requires no pending waiters).
pub const HoldGate = struct {
    entered: std.Io.Event = .unset,
    cancel_observed: std.Io.Event = .unset,
    release: std.Io.Event = .unset,

    /// Called by a held worker/driver turn. Signals entry, then waits cancelably
    /// for release. If canceled, signals `cancel_observed` and waits uncancelably
    /// for `release` (simulating slow bounded cleanup before exit), returning
    /// `true` when cancellation was observed and `false` on normal release.
    pub fn park(self: *HoldGate, io: std.Io) bool {
        self.entered.set(io);
        self.release.wait(io) catch {
            self.cancel_observed.set(io);
            self.release.waitUncancelable(io);
            return true;
        };
        return false;
    }

    pub fn waitEntered(self: *HoldGate, io: std.Io) void {
        self.entered.waitUncancelable(io);
    }

    pub fn waitCancelObserved(self: *HoldGate, io: std.Io) void {
        self.cancel_observed.waitUncancelable(io);
    }

    pub fn open(self: *HoldGate, io: std.Io) void {
        self.release.set(io);
    }
};

// ---------------------------------------------------------------------------
// Unit tests
// ---------------------------------------------------------------------------

test "WireDiagnostic copies codec.Diagnostic path safely without aliasing stack storage" {
    const testing = std.testing;
    const Sample = struct { items: []const struct { name: []const u8 } };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var ws = codec.ExpandableWorkspace(usize).init(arena.allocator());
    var segs: [codec.max_depth]codec.Segment = undefined;
    var diag: codec.Diagnostic = .{ .storage = &segs };

    const bad_json = "{\"items\":[{\"name\":123}]}";
    const err = codec.Codec(Sample).decodeWithWorkspace(arena.allocator(), &ws, bad_json, &diag);
    try testing.expectError(error.Syntax, err);

    const owned = try WireDiagnostic.fromCodecDiagnostic(testing.allocator, &diag);
    defer testing.allocator.free(owned.path);

    // Clobber stack storage to prove `owned.path` does not alias `segs`.
    @memset(&segs, .{ .index = 999 });

    try testing.expectEqual(codec.Reason.Syntax, owned.reason);
    try testing.expectEqualStrings("$.items[0].name", owned.path);
    try testing.expectEqual(@as(usize, 3), owned.depth);

    const exp = try owned.formatExplanation(testing.allocator);
    defer testing.allocator.free(exp);
    try testing.expect(std.mem.indexOf(u8, exp, "Syntax") != null);
    try testing.expect(std.mem.indexOf(u8, exp, "$.items[0].name") != null);
}

test "assertDriver accepts valid duck-typed driver" {
    const FakeDriver = struct {
        pub const Handle = u32;
        pub fn start(_: *@This(), _: std.Io, req: StartRequest) error{StartFailed}!Handle {
            return req.session_id;
        }
        pub fn turn(_: *@This(), _: std.Io, _: *Handle, _: TurnRequest, _: std.mem.Allocator) DriverReply {
            return .{ .payload = .{ .ok = "hi" } };
        }
        pub fn close(_: *@This(), _: std.Io, _: *Handle, _: std.Io.Clock.Timestamp) error{CloseFailed}!void {}
    };
    comptime assertDriver(FakeDriver);
}

test "Inspection records turns thread-safely and writes deterministic sorted report" {
    const testing = std.testing;
    const io = testing.io;

    var insp = Inspection.init(testing.allocator);
    defer insp.deinit();

    try insp.recordTurn(io, .{
        .scope_path = "/review/critic:b",
        .participant = "critic",
        .role = "critic",
        .mode = .typed,
        .final_outcome = .ok,
        .attempts = &.{.{
            .turn = 1,
            .prompt = "prompt-b",
            .outcome = .ok,
            .accepted_canonical_json = "{}",
        }},
    });
    try insp.recordTurn(io, .{
        .scope_path = "/review/critic:a",
        .participant = "critic",
        .role = "critic",
        .mode = .prose,
        .final_outcome = .ok,
        .attempts = &.{.{
            .turn = 1,
            .prompt = "prompt-a",
            .outcome = .ok,
            .accepted_prose = "plain prose",
        }},
    });

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    try insp.writeReport(testing.allocator, &out.writer);

    const report = out.written();
    const pos_a = std.mem.indexOf(u8, report, "critic:a") orelse return error.TestUnexpectedResult;
    const pos_b = std.mem.indexOf(u8, report, "critic:b") orelse return error.TestUnexpectedResult;
    try testing.expect(pos_a < pos_b);
}

test "HoldGate observes cancellation and waits uncancelably for release" {
    const testing = std.testing;
    const io = testing.io;

    var gate: HoldGate = .{};
    var observed = std.atomic.Value(bool).init(false);

    const Worker = struct {
        fn run(w_io: std.Io, g: *HoldGate, obs: *std.atomic.Value(bool)) std.Io.Cancelable!void {
            if (g.park(w_io)) {
                obs.store(true, .release);
            }
        }
    };

    var future = try io.concurrent(Worker.run, .{ io, &gate, &observed });
    gate.waitEntered(io);

    const Releaser = struct {
        fn run(r_io: std.Io, g: *HoldGate) void {
            g.waitCancelObserved(r_io);
            g.open(r_io);
        }
    };
    var releaser = try io.concurrent(Releaser.run, .{ io, &gate });
    defer releaser.cancel(io);

    _ = future.cancel(io) catch {};
    releaser.await(io);

    try testing.expect(observed.load(.acquire));
}

test "Inspection sorts cleanup errors deterministically and counts OOM drops without borrowing" {
    const testing = std.testing;
    const io = testing.io;

    var insp = Inspection.init(testing.allocator);
    defer insp.deinit();

    insp.recordCleanupError(io, "/review/b", "beta", "CloseFailed");
    insp.recordCleanupError(io, "/review/a", "alpha", "CloseFailed");

    var out = std.Io.Writer.Allocating.init(testing.allocator);
    defer out.deinit();
    try insp.writeReport(testing.allocator, &out.writer);

    const report = out.written();
    const pos_a = std.mem.indexOf(u8, report, "cleanup_error scope=/review/a") orelse return error.TestUnexpectedResult;
    const pos_b = std.mem.indexOf(u8, report, "cleanup_error scope=/review/b") orelse return error.TestUnexpectedResult;
    try testing.expect(pos_a < pos_b);

    // OOM path must never store borrowed pointers; it increments dropped_cleanup_errors.
    var oom_insp = Inspection.init(testing.failing_allocator);
    defer oom_insp.deinit();

    var local_scope = [_]u8{ '/', 't', 'm', 'p' };
    oom_insp.recordCleanupError(io, &local_scope, "alpha", "CloseFailed");
    @memset(&local_scope, 'X');

    try testing.expectEqual(@as(usize, 0), oom_insp.cleanupErrors().len);
    try testing.expectEqual(@as(usize, 1), oom_insp.droppedCleanupErrors());

    var oom_out = std.Io.Writer.Allocating.init(testing.allocator);
    defer oom_out.deinit();
    try oom_insp.writeReport(testing.allocator, &oom_out.writer);
    try testing.expectEqualStrings("dropped_cleanup_errors=1\n", oom_out.written());
}
