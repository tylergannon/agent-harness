//! `Workflow` drivers: comptime duck-typed seams under `Run` (no VTables).
//!
//! A driver type `D` provides:
//!
//! - `Session`: per-session driver state owned by the workflow `Session`.
//! - `openSession(*D, gpa, io, SessionSpec) OpenError!Session`
//! - `runTurn(*D, io, gpa, *Session, TurnRef, TurnRequest, sink) DriverTurnError!TurnReport`
//!   (one raw turn; `sink` is any inline `EventSink`)
//! - `isSessionUncertain(*const D, *const Session) bool`
//! - `canContinue(*const D, *const Session) bool`
//! - `closeSession(*D, io, *Session, CloseOptions) Allocator.Error!CloseResult`
//! - `deinitSession(*D, *Session) void`
//!
//! Drivers run raw turns only. Typed `Codec(T)` decoding and wire repair live once in
//! `core.zig`, above this seam.

const std = @import("std");
const shared = @import("../types.zig");
const events = @import("../events.zig");
const ah = @import("../agent_harness.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

/// Fails compilation unless `D` implements every required driver declaration.
pub fn requireDriver(comptime D: type) void {
    const required = .{
        "Session",
        "openSession",
        "runTurn",
        "isSessionUncertain",
        "canContinue",
        "closeSession",
        "deinitSession",
    };
    inline for (required) |name| {
        if (!@hasDecl(D, name)) {
            @compileError(@typeName(D) ++ " is not a Workflow driver: missing `" ++ name ++ "`");
        }
    }
}

// ============================================================================
// LiveDriver
// ============================================================================

/// Runs real upstream sessions through `AgentHarness` (Codex CLI today).
pub const LiveDriver = struct {
    config: Config,

    /// Provider-specific settings shared by every session this driver opens.
    pub const Config = struct {
        program: []const u8 = "codex",
        codex_home: []const u8,
        /// Borrowed; must outlive every session opened through this driver.
        parent_env: ?*const std.process.Environ.Map = null,
        parent_path: ?[]const u8 = null,
        pass_env: []const []const u8 = &.{},
        interrupt_grace_ms: ?u64 = null,
        canceled_drain_ms: ?u64 = null,
    };

    pub const Session = ah.AgentHarness;

    pub fn init(config: Config) LiveDriver {
        return .{ .config = config };
    }

    pub fn openSession(self: *LiveDriver, gpa: Allocator, _: std.Io, spec: types.SessionSpec) types.OpenError!Session {
        if (spec.binding.provider != .codex) return error.UnsupportedProvider;
        if (spec.binding.host != null) return error.UnsupportedHost;
        var opts: ah.CodexCliOptions = .{
            .program = self.config.program,
            .workdir = spec.workdir,
            .codex_home = self.config.codex_home,
            .model = spec.binding.model,
            .effort = spec.binding.effort,
            .parent_env = self.config.parent_env,
            .parent_path = self.config.parent_path,
            .pass_env = self.config.pass_env,
        };
        if (self.config.interrupt_grace_ms) |ms| opts.interrupt_grace_ms = ms;
        if (self.config.canceled_drain_ms) |ms| opts.canceled_drain_ms = ms;
        return ah.AgentHarness.initCodexExec(gpa, opts);
    }

    pub fn runTurn(
        _: *LiveDriver,
        io: std.Io,
        gpa: Allocator,
        session: *Session,
        _: types.TurnRef,
        req: types.TurnRequest,
        sink: anytype,
    ) types.DriverTurnError!types.TurnReport {
        const rep = try session.runTurn(io, gpa, req, sink);
        // The continuation was cloned into `rep.arena`, so `native_id` moves with the arena.
        return .{
            .arena = rep.arena,
            .dispatched = rep.dispatch_attempted,
            .accepted = rep.accepted,
            .interruption = rep.interruption,
            .native_id = rep.continuation.nativeId(),
            .usage = rep.usage,
            .outcome = rep.outcome,
        };
    }

    pub fn isSessionUncertain(_: *const LiveDriver, session: *const Session) bool {
        return session.isUncertain();
    }

    pub fn canContinue(_: *const LiveDriver, session: *const Session) bool {
        return session.capabilities().resume_session and !session.isUncertain() and
            session.continuation().nativeId() != null;
    }

    pub fn closeSession(_: *LiveDriver, io: std.Io, session: *Session, opts: types.CloseOptions) Allocator.Error!types.CloseResult {
        return session.close(io, opts);
    }

    pub fn deinitSession(_: *LiveDriver, session: *Session) void {
        session.deinit();
    }
};

// ============================================================================
// TapeDriver
// ============================================================================

/// Replays a deterministic script of raw provider responses (offline rehearsal).
///
/// Each turn consumes the first unused step whose optional `role`, `session`, and
/// `attempt` constraints match. Steps without constraints therefore replay sequentially.
/// A turn with no matching step settles as an undispatched `.failed` outcome.
pub const TapeDriver = struct {
    gpa: Allocator,
    steps: []const Step,
    used: []bool,
    /// Owns `calls` and their copied strings.
    arena: std.heap.ArenaAllocator,
    /// Every turn this driver served, in order (for assertions and demos).
    calls: std.ArrayList(Call) = .empty,

    pub const Step = struct {
        role: ?[]const u8 = null,
        session: ?[]const u8 = null,
        attempt: ?u32 = null,
        outcome: shared.OutcomeKind = .completed,
        /// Raw provider output (`.completed` and `.invalid_output`).
        output: []const u8 = "",
        /// Provider reason (every outcome except `.completed`).
        reason: []const u8 = "",
        accepted: bool = true,
        interruption: types.Interruption = .none,
        native_id: ?[]const u8 = null,
        usage: ?types.Usage = null,
        /// Whether the session can take a follow-up turn after this step.
        continuable: bool = true,
    };

    pub const Call = struct {
        ref: types.TurnRef,
        role: []const u8,
        prompt: []const u8,
        output_schema: bool,
        workdir: []const u8,
        access: types.Access,
    };

    pub const Session = struct {
        role: []const u8,
        workdir: []const u8,
        continuable: bool = true,
        uncertain: bool = false,
        closed: bool = false,
    };

    /// `steps` is borrowed and must outlive the driver.
    pub fn init(gpa: Allocator, steps: []const Step) Allocator.Error!TapeDriver {
        const used = try gpa.alloc(bool, steps.len);
        @memset(used, false);
        return .{ .gpa = gpa, .steps = steps, .used = used, .arena = .init(gpa) };
    }

    pub fn deinit(self: *TapeDriver) void {
        self.gpa.free(self.used);
        self.arena.deinit();
        self.* = undefined;
    }

    /// Number of script steps not yet replayed.
    pub fn remaining(self: *const TapeDriver) usize {
        var n: usize = 0;
        for (self.used) |u| n += @intFromBool(!u);
        return n;
    }

    pub fn openSession(_: *TapeDriver, _: Allocator, _: std.Io, spec: types.SessionSpec) types.OpenError!Session {
        return .{ .role = spec.role, .workdir = spec.workdir };
    }

    pub fn runTurn(
        self: *TapeDriver,
        _: std.Io,
        gpa: Allocator,
        session: *Session,
        ref: types.TurnRef,
        req: types.TurnRequest,
        sink: anytype,
    ) types.DriverTurnError!types.TurnReport {
        if (session.closed) return error.SessionClosed;
        if (session.uncertain) return error.SessionUncertain;

        try self.logCall(session, ref, req);

        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        const index = self.match(session.role, ref) orelse {
            const reason = try std.fmt.allocPrint(a, "tape has no step for {s} attempt {d}", .{ ref.session, ref.attempt });
            return .{
                .arena = arena,
                .dispatched = false,
                .accepted = false,
                .outcome = .{ .failed = .{ .reason = reason } },
            };
        };
        const step = self.steps[index];
        self.used[index] = true;

        const output = try a.dupe(u8, step.output);
        const reason = try a.dupe(u8, step.reason);
        const native_id = if (step.native_id) |id| try a.dupe(u8, id) else null;
        const usage = try shared.Usage.cloneOptional(a, step.usage);

        session.continuable = step.continuable;
        if (step.outcome == .uncertain) session.uncertain = true;

        if (step.outcome == .completed or step.outcome == .invalid_output) {
            _ = events.emitEvent(sink, .{ .text_delta = .{ .text = output, .final = true } });
        }

        return .{
            .arena = arena,
            .dispatched = true,
            .accepted = step.accepted,
            .interruption = step.interruption,
            .native_id = native_id,
            .usage = usage,
            .outcome = switch (step.outcome) {
                .completed => .{ .completed = .{ .output = output, .usage = usage } },
                .invalid_output => .{ .invalid_output = .{ .output = output, .reason = reason, .usage = usage } },
                .invalid_schema => .{ .invalid_schema = .{ .reason = reason } },
                .failed => .{ .failed = .{ .reason = reason } },
                .uncertain => .{ .uncertain = .{
                    .request_id = native_id orelse "",
                    .accepted = step.accepted,
                    .reason = reason,
                } },
            },
        };
    }

    fn match(self: *const TapeDriver, role: []const u8, ref: types.TurnRef) ?usize {
        for (self.steps, self.used, 0..) |step, used, i| {
            if (used) continue;
            if (step.role) |r| if (!std.mem.eql(u8, r, role)) continue;
            if (step.session) |s| if (!std.mem.eql(u8, s, ref.session)) continue;
            if (step.attempt) |n| if (n != ref.attempt) continue;
            return i;
        }
        return null;
    }

    fn logCall(self: *TapeDriver, session: *const Session, ref: types.TurnRef, req: types.TurnRequest) Allocator.Error!void {
        const a = self.arena.allocator();
        try self.calls.append(a, .{
            .ref = .{
                .run_id = try a.dupe(u8, ref.run_id),
                .scope = try a.dupe(u8, ref.scope),
                .session = try a.dupe(u8, ref.session),
                .generation = ref.generation,
                .attempt = ref.attempt,
            },
            .role = try a.dupe(u8, session.role),
            .prompt = try a.dupe(u8, req.prompt),
            .output_schema = req.output_schema != null,
            .workdir = try a.dupe(u8, session.workdir),
            .access = req.access,
        });
    }

    pub fn isSessionUncertain(_: *const TapeDriver, session: *const Session) bool {
        return session.uncertain;
    }

    pub fn canContinue(_: *const TapeDriver, session: *const Session) bool {
        return session.continuable and !session.uncertain;
    }

    pub fn closeSession(self: *TapeDriver, _: std.Io, session: *Session, _: types.CloseOptions) Allocator.Error!types.CloseResult {
        session.closed = true;
        return .{ .arena = .init(self.gpa), .release_confirmed = true };
    }

    pub fn deinitSession(_: *TapeDriver, session: *Session) void {
        session.* = undefined;
    }
};

// ============================================================================
// RecordDriver
// ============================================================================

/// Wraps any driver and records every actually dispatched turn as a `TapeDriver.Step`
/// (raw output bytes plus usage, outcome, interruption, and continuability) so the run,
/// including wire repair, replays faithfully on `TapeDriver`.
pub fn RecordDriver(comptime Inner: type) type {
    comptime requireDriver(Inner);
    return struct {
        const Self = @This();

        inner: *Inner,
        /// Owns every recorded step and its strings; independent of any `Run`.
        arena: std.heap.ArenaAllocator,
        steps: std.ArrayList(TapeDriver.Step) = .empty,

        pub const Session = struct {
            inner: Inner.Session,
            role: []const u8,
        };

        pub fn init(gpa: Allocator, inner: *Inner) Self {
            return .{ .inner = inner, .arena = .init(gpa) };
        }

        pub fn deinit(self: *Self) void {
            self.arena.deinit();
            self.* = undefined;
        }

        /// Recorded steps in dispatch order, ready for `TapeDriver.init`.
        pub fn tape(self: *const Self) []const TapeDriver.Step {
            return self.steps.items;
        }

        pub fn openSession(self: *Self, gpa: Allocator, io: std.Io, spec: types.SessionSpec) types.OpenError!Session {
            // `spec.role` lives in the `Run` arena, which outlives every session.
            return .{ .inner = try self.inner.openSession(gpa, io, spec), .role = spec.role };
        }

        pub fn runTurn(
            self: *Self,
            io: std.Io,
            gpa: Allocator,
            session: *Session,
            ref: types.TurnRef,
            req: types.TurnRequest,
            sink: anytype,
        ) types.DriverTurnError!types.TurnReport {
            var report = try self.inner.runTurn(io, gpa, &session.inner, ref, req, sink);
            errdefer report.deinit();
            if (report.dispatched) {
                try self.record(session, ref, &report);
            }
            return report;
        }

        fn record(self: *Self, session: *const Session, ref: types.TurnRef, report: *const types.TurnReport) Allocator.Error!void {
            const a = self.arena.allocator();
            const output: []const u8, const reason: []const u8 = switch (report.outcome) {
                .completed => |c| .{ c.output, "" },
                .invalid_output => |x| .{ x.output, x.reason },
                .invalid_schema => |x| .{ "", x.reason },
                .failed => |x| .{ "", x.reason },
                .uncertain => |x| .{ "", x.reason },
            };
            try self.steps.append(a, .{
                .role = try a.dupe(u8, session.role),
                .session = try a.dupe(u8, ref.session),
                .attempt = ref.attempt,
                .outcome = report.outcome.kind(),
                .output = try a.dupe(u8, output),
                .reason = try a.dupe(u8, reason),
                .accepted = report.accepted,
                .interruption = report.interruption,
                .native_id = if (report.native_id) |id| try a.dupe(u8, id) else null,
                .usage = try shared.Usage.cloneOptional(a, report.usage),
                .continuable = self.inner.canContinue(&session.inner),
            });
        }

        pub fn isSessionUncertain(self: *const Self, session: *const Session) bool {
            return self.inner.isSessionUncertain(&session.inner);
        }

        pub fn canContinue(self: *const Self, session: *const Session) bool {
            return self.inner.canContinue(&session.inner);
        }

        pub fn closeSession(self: *Self, io: std.Io, session: *Session, opts: types.CloseOptions) Allocator.Error!types.CloseResult {
            return self.inner.closeSession(io, &session.inner, opts);
        }

        pub fn deinitSession(self: *Self, session: *Session) void {
            self.inner.deinitSession(&session.inner);
        }
    };
}
