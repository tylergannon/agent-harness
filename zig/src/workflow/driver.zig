//! Comptime duck-typed `Workflow` drivers (zero VTables, never a tagged union).
//!
//! A `Driver` is any type with a `Session` declaration and these methods:
//!
//! - `openSession(*Driver, gpa, io, OpenSessionSpec) DriverOpenError!Session`
//! - `runTurn(*Driver, *Session, io, TurnRequest, ?*EventStream) TurnError!TurnReport`
//! - `runTurnTyped(*Driver, comptime T, *Session, io, TurnRequest, result_alloc, ?*EventStream) TypedTurnError!TypedTurnReport(T)`
//! - `closeSession(*Driver, *Session, io, CloseOptions) Allocator.Error!CloseResult`
//! - `deinitSession(*Driver, *Session) void`
//! - Optional `isSessionUncertain` and `canContinue` queries preserve driver state across failures.
//!
//! All report and request types are `AgentHarness`'s own; drivers never re-declare them.

const std = @import("std");
const codec = @import("codec");
const shared = @import("../types.zig");
const ah = @import("../agent_harness.zig");
const types = @import("types.zig");

const Allocator = std.mem.Allocator;

/// Runs real upstream harness sessions through `AgentHarness`.
/// Host defaults apply to every role unless its `RoleBinding` overrides them.
pub const LiveDriver = struct {
    codex_home: []const u8,
    program: []const u8 = "codex",
    /// Borrowed; MUST outlive every session opened through this driver.
    parent_env: ?*const std.process.Environ.Map = null,
    parent_path: ?[]const u8 = null,
    pass_env: []const []const u8 = &.{},
    interrupt_grace_ms: ?u64 = null,
    canceled_drain_ms: ?u64 = null,

    pub const Session = ah.AgentHarness;

    pub fn openSession(self: *LiveDriver, gpa: Allocator, _: std.Io, spec: types.OpenSessionSpec) types.DriverOpenError!Session {
        if (spec.binding.provider != .codex) return error.UnsupportedProvider;
        if (spec.binding.host != null) return error.UnsupportedHost;
        var opts: ah.CodexCliOptions = .{
            .program = spec.binding.program orelse self.program,
            .workdir = spec.workdir,
            .codex_home = spec.binding.codex_home orelse self.codex_home,
            .model = spec.binding.model,
            .effort = spec.binding.effort,
            .parent_env = self.parent_env,
            .parent_path = self.parent_path,
            .pass_env = self.pass_env,
        };
        if (self.interrupt_grace_ms) |ms| opts.interrupt_grace_ms = ms;
        if (self.canceled_drain_ms) |ms| opts.canceled_drain_ms = ms;
        return ah.AgentHarness.initCodexExec(gpa, opts);
    }

    pub fn runTurn(_: *LiveDriver, sess: *Session, io: std.Io, req: ah.TurnRequest, events: ?*ah.EventStream) ah.TurnError!ah.TurnReport {
        return sess.runTurn(io, req, events);
    }

    pub fn runTurnTyped(_: *LiveDriver, comptime T: type, sess: *Session, io: std.Io, req: ah.TurnRequest, alloc: Allocator, events: ?*ah.EventStream) ah.TypedTurnError!ah.TypedTurnReport(T) {
        return sess.runTurnTyped(T, io, req, alloc, events);
    }

    pub fn isSessionUncertain(_: *const LiveDriver, sess: *const Session) bool {
        return sess.isUncertain();
    }

    pub fn canContinue(_: *const LiveDriver, sess: *const Session) bool {
        return sess.capabilities().resume_session and !sess.isUncertain();
    }

    pub fn closeSession(_: *LiveDriver, sess: *Session, io: std.Io, opts: ah.CloseOptions) Allocator.Error!ah.CloseResult {
        return sess.close(io, opts);
    }

    pub fn deinitSession(_: *LiveDriver, sess: *Session) void {
        sess.deinit();
    }
};

/// One dispatched turn as seen by a recording driver. Slices are owned by the recorder.
pub const DispatchRecord = struct {
    role: []const u8,
    prompt: []const u8,
    typed: bool,
    /// 1-based turn ordinal on this session.
    turn: u32,
    /// `null` while in flight or when the driver returned an error instead of a report.
    outcome: ?shared.OutcomeKind = null,
    /// Best-effort RecordDriver capture. Typed results are encoded from the decoded value.
    output: ?[]const u8 = null,
};

/// Thread-safe dispatch log shared by `TapeDriver` and `RecordDriver`.
const Recorder = struct {
    arena: std.heap.ArenaAllocator,
    mu: std.Io.Mutex = .init,
    items: std.ArrayList(DispatchRecord) = .empty,

    /// Caller holds mu through any associated tape claim.
    fn add(self: *Recorder, sess: anytype, prompt: []const u8, typed: bool) Allocator.Error!usize {
        const a = self.arena.allocator();
        try self.items.append(a, .{ .role = try a.dupe(u8, sess.role), .prompt = try a.dupe(u8, prompt), .typed = typed, .turn = sess.turns + 1 });
        sess.turns += 1;
        return self.items.items.len - 1;
    }

    fn settle(self: *Recorder, io: std.Io, index: usize, outcome: anytype, comptime capture: bool) void {
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);
        const rec = &self.items.items[index];
        rec.outcome = outcome.kind();
        if (!capture or outcome != .completed) return;
        const c = outcome.completed;
        const alloc = self.arena.allocator();
        if (@hasField(@TypeOf(c), "output")) {
            rec.output = alloc.dupe(u8, c.output) catch null;
        } else {
            var out = std.Io.Writer.Allocating.init(alloc);
            codec.Codec(@TypeOf(c.value)).encode(&out.writer, c.value) catch return;
            rec.output = out.written();
        }
    }
};

/// One scripted turn of a `TapeDriver`. Slices are borrowed and MUST outlive the driver.
pub const TapeStep = struct {
    /// When set, only a turn on a session of this role consumes the step.
    role: ?[]const u8 = null,
    kind: shared.OutcomeKind = .completed,
    /// Prose or raw JSON for `.completed` / `.invalid_output`; the reason for every other kind.
    output: []const u8 = "",
    usage: ?shared.Usage = null,
    /// `false` reports no native session id, so `Workflow` must not attempt wire repair.
    continuable: bool = true,
    accepted: bool = true,
    interruption: ah.Interruption = .none,
    fail_after_dispatch_oom: bool = false,
    /// Set once the turn is recorded and "in flight" (lets tests observe mid-turn state).
    started_event: ?*std.Io.Event = null,
    /// When set, the turn holds until the test sets it.
    release_event: ?*std.Io.Event = null,
};

/// Deterministic offline replay driver: runs the exact compiled workflow against scripted
/// turns with zero credentials, processes, or network access.
pub const TapeDriver = struct {
    gpa: Allocator,
    steps: []const TapeStep,
    used: []bool,
    recorder: Recorder,
    /// Applied to every started session's close (e.g. unconfirmed release plus warning).
    close_release_confirmed: bool = true,
    close_warning: ?[]const u8 = null,
    fail_close_oom: bool = false,
    /// Counts local releases even when a native close was skipped or failed.
    deinits: std.atomic.Value(usize) = .init(0),
    /// Roles of closed sessions and the deadline each close received, in close order.
    closes: std.ArrayList(CloseRecord) = .empty,

    pub const CloseRecord = struct { role: []const u8, deadline: ?std.Io.Timestamp };
    pub const Session = struct { role: []const u8, turns: u32 = 0, uncertain: bool = false, continuable: bool = false };

    /// `gpa` MUST be thread-safe when sessions run on concurrent tasks.
    pub fn init(gpa: Allocator, steps: []const TapeStep) Allocator.Error!TapeDriver {
        const used = try gpa.alloc(bool, steps.len);
        @memset(used, false);
        return .{ .gpa = gpa, .steps = steps, .used = used, .recorder = .{ .arena = .init(gpa) } };
    }

    pub fn deinit(self: *TapeDriver) void {
        self.closes.deinit(self.gpa);
        self.recorder.arena.deinit();
        self.gpa.free(self.used);
        self.* = undefined;
    }

    /// Every dispatched turn so far, in dispatch order. Read only while no turn is in flight.
    pub fn requests(self: *const TapeDriver) []const DispatchRecord {
        return self.recorder.items.items;
    }

    /// `spec.role` is borrowed from the `Run`'s role table, which outlives every session.
    pub fn openSession(_: *TapeDriver, _: Allocator, _: std.Io, spec: types.OpenSessionSpec) types.DriverOpenError!Session {
        return .{ .role = spec.role };
    }

    pub fn isSessionUncertain(_: *const TapeDriver, sess: *const Session) bool {
        return sess.uncertain;
    }

    pub fn canContinue(_: *const TapeDriver, sess: *const Session) bool {
        return !sess.uncertain and sess.continuable;
    }

    pub fn runTurn(self: *TapeDriver, sess: *Session, io: std.Io, req: ah.TurnRequest, _: ?*ah.EventStream) ah.TurnError!ah.TurnReport {
        var index: ?usize = null;
        const report = try self.replay(sess, io, req, false, &index);
        if (index) |i| self.recorder.settle(io, i, report.outcome, false);
        return report;
    }

    pub fn runTurnTyped(self: *TapeDriver, comptime T: type, sess: *Session, io: std.Io, req: ah.TurnRequest, alloc: Allocator, _: ?*ah.EventStream) ah.TypedTurnError!ah.TypedTurnReport(T) {
        if (req.output_schema != null) return error.InvalidRequest;
        var buf: [256]u8 = undefined;
        var schema = std.Io.Writer.Discarding.init(&buf);
        codec.Codec(T).writeSchema(&schema.writer, .{}) catch return error.OutOfMemory;
        var index: ?usize = null;
        var raw = try self.replay(sess, io, req, true, &index);
        defer raw.deinit();
        const report = try ah.decodeTypedOutput(T, self.gpa, alloc, &raw);
        if (index) |i| self.recorder.settle(io, i, report.outcome, false);
        return report;
    }

    pub fn closeSession(self: *TapeDriver, sess: *Session, io: std.Io, opts: ah.CloseOptions) Allocator.Error!ah.CloseResult {
        self.recorder.mu.lockUncancelable(io);
        defer self.recorder.mu.unlock(io);
        if (self.fail_close_oom) return error.OutOfMemory;
        const role = try self.recorder.arena.allocator().dupe(u8, sess.role);
        try self.closes.append(self.gpa, .{ .role = role, .deadline = opts.deadline });
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const warning = if (self.close_warning) |w| try arena.allocator().dupe(u8, w) else null;
        return .{ .arena = arena, .release_confirmed = self.close_release_confirmed, .warning = warning };
    }

    pub fn deinitSession(self: *TapeDriver, sess: *Session) void {
        _ = self.deinits.fetchAdd(1, .monotonic);
        sess.* = undefined;
    }

    fn replay(self: *TapeDriver, sess: *Session, io: std.Io, req: ah.TurnRequest, typed: bool, index: *?usize) ah.TurnError!ah.TurnReport {
        if (sess.uncertain) return error.SessionUncertain;
        var step: TapeStep = blk: {
            self.recorder.mu.lockUncancelable(io);
            defer self.recorder.mu.unlock(io);
            io.checkCancel() catch {
                io.recancel();
                break :blk .{ .kind = .failed, .accepted = false, .interruption = .canceled, .continuable = false, .output = "canceled before dispatch" };
            };
            index.* = try self.recorder.add(sess, req.prompt, typed);
            for (self.steps, self.used) |candidate, *used| {
                if (used.* or !std.mem.eql(u8, candidate.role orelse sess.role, sess.role)) continue;
                used.* = true;
                break :blk candidate;
            }
            break :blk .{ .kind = .failed, .output = "tape exhausted: no scripted step matches this turn" };
        };
        if (step.started_event) |e| e.set(io);
        if (step.release_event) |e| e.wait(io) catch {
            io.recancel();
            step = .{ .kind = .uncertain, .interruption = .canceled, .output = "canceled after dispatch" };
        };
        sess.uncertain = step.kind == .uncertain or step.fail_after_dispatch_oom;
        if (step.fail_after_dispatch_oom) return error.OutOfMemory;
        if (index.* != null) sess.continuable = step.continuable;

        var arena = std.heap.ArenaAllocator.init(self.gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const text = try a.dupe(u8, step.output);
        const usage = try shared.Usage.cloneOptional(a, step.usage);
        const thread_id: ?[]const u8 = if (step.continuable) "tape-thread" else null;
        return .{
            .arena = arena,
            .continuation = .{ .codex_exec = .{ .codex_home = "tape", .thread_id = thread_id } },
            .accepted = step.accepted,
            .interruption = step.interruption,
            .dispatch_attempted = index.* != null,
            .usage = usage,
            .outcome = switch (step.kind) {
                .completed => .{ .completed = .{ .output = text, .usage = usage } },
                .invalid_output => .{ .invalid_output = .{ .output = text, .reason = "scripted invalid output", .usage = usage } },
                .invalid_schema => .{ .invalid_schema = .{ .reason = text } },
                .failed => .{ .failed = .{ .reason = text } },
                .uncertain => .{ .uncertain = .{ .request_id = "tape", .accepted = step.accepted, .reason = text } },
            },
        };
    }
};

/// Wraps any driver, forwarding every call and logging each dispatched prompt and outcome.
pub fn RecordDriver(comptime Inner: type) type {
    return struct {
        inner: *Inner,
        recorder: Recorder,

        const Self = @This();
        pub const Session = struct { inner: Inner.Session, role: []const u8, turns: u32 = 0 };

        /// `gpa` MUST be thread-safe when sessions run on concurrent tasks.
        pub fn init(gpa: Allocator, inner: *Inner) Self {
            return .{ .inner = inner, .recorder = .{ .arena = .init(gpa) } };
        }

        pub fn deinit(self: *Self) void {
            self.recorder.arena.deinit();
            self.* = undefined;
        }

        /// Every dispatched turn so far, in dispatch order. Read only while no turn is in flight.
        pub fn records(self: *const Self) []const DispatchRecord {
            return self.recorder.items.items;
        }

        pub fn openSession(self: *Self, gpa: Allocator, io: std.Io, spec: types.OpenSessionSpec) types.DriverOpenError!Session {
            // `spec.role` is borrowed from the `Run`'s role table, which outlives every session.
            return .{ .inner = try self.inner.openSession(gpa, io, spec), .role = spec.role };
        }

        pub fn isSessionUncertain(self: *const Self, sess: *const Session) bool {
            return @hasDecl(Inner, "isSessionUncertain") and self.inner.isSessionUncertain(&sess.inner);
        }

        pub fn canContinue(self: *const Self, sess: *const Session) bool {
            return !@hasDecl(Inner, "canContinue") or self.inner.canContinue(&sess.inner);
        }

        fn reserve(self: *Self, sess: *Session, io: std.Io, req: ah.TurnRequest, typed: bool) Allocator.Error!usize {
            self.recorder.mu.lockUncancelable(io);
            defer self.recorder.mu.unlock(io);
            return self.recorder.add(sess, req.prompt, typed);
        }

        pub fn runTurn(self: *Self, sess: *Session, io: std.Io, req: ah.TurnRequest, events: ?*ah.EventStream) ah.TurnError!ah.TurnReport {
            const index = try self.reserve(sess, io, req, false);
            const report = try self.inner.runTurn(&sess.inner, io, req, events);
            self.recorder.settle(io, index, report.outcome, true);
            return report;
        }

        pub fn runTurnTyped(self: *Self, comptime T: type, sess: *Session, io: std.Io, req: ah.TurnRequest, alloc: Allocator, events: ?*ah.EventStream) ah.TypedTurnError!ah.TypedTurnReport(T) {
            const index = try self.reserve(sess, io, req, true);
            const report = try self.inner.runTurnTyped(T, &sess.inner, io, req, alloc, events);
            self.recorder.settle(io, index, report.outcome, true);
            return report;
        }

        pub fn closeSession(self: *Self, sess: *Session, io: std.Io, opts: ah.CloseOptions) Allocator.Error!ah.CloseResult {
            return self.inner.closeSession(&sess.inner, io, opts);
        }

        pub fn deinitSession(self: *Self, sess: *Session) void {
            self.inner.deinitSession(&sess.inner);
        }
    };
}
