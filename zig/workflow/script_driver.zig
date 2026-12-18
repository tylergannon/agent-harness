const std = @import("std");
const types = @import("./types.zig");

pub const ScriptProblem = struct {
    kind: enum { missing, ambiguous, unused, prompt_mismatch, mode_mismatch, reply_out_of_memory },
    scope_path: []const u8,
    participant: []const u8,
    turn: u32,

    fn key(self: ScriptProblem) types.StepKey {
        return .{ .scope_path = self.scope_path, .participant = self.participant, .turn = self.turn };
    }

    fn lessThan(_: void, a: ScriptProblem, b: ScriptProblem) bool {
        return switch (a.key().order(b.key())) {
            .lt => true,
            .gt => false,
            .eq => @backingInt(a.kind) < @backingInt(b.kind),
        };
    }
};

pub const Expectation = struct {
    scope_path: []const u8,
    participant: []const u8,
    turn: u32 = 1,
    expected_mode: ?types.ReplyMode = null,
    expected_prompt: ?[]const u8 = null,
    reply: types.DriverReply.Payload,
    continuable: bool = true,
    hold: ?*types.HoldGate = null,
    late_alloc_on_cancel: bool = false,
    required: bool = true,
    close_fails: bool = false,

    fn key(self: Expectation) types.StepKey {
        return .{ .scope_path = self.scope_path, .participant = self.participant, .turn = self.turn };
    }
};

pub const ScriptDriver = struct {
    const Self = @This();

    pub const Handle = struct {
        close_fails: bool,
        closed: bool = false,
    };

    gpa: std.mem.Allocator,
    expectations: []const Expectation,
    used: []bool,
    mutex: std.Io.Mutex = .init,
    starts: std.atomic.Value(u32) = .init(0),
    closes: std.atomic.Value(u32) = .init(0),
    problem_bytes: std.heap.ArenaAllocator,
    problem_list: std.ArrayList(ScriptProblem) = .empty,
    problem_recording_failed: bool = false,
    finished: bool = false,

    /// The fixture table and its bytes remain immutable and live until deinit.
    /// A hold gate, when present, must also remain live until its worker joins.
    pub fn init(gpa: std.mem.Allocator, expectations: []const Expectation) error{ AmbiguousExpectation, OutOfMemory }!Self {
        if (findAmbiguity(expectations) != null) return error.AmbiguousExpectation;

        const used = try gpa.alloc(bool, expectations.len);
        @memset(used, false);
        return .{
            .gpa = gpa,
            .expectations = expectations,
            .used = used,
            .problem_bytes = .init(gpa),
        };
    }

    /// Identifies an init-time ambiguity. The returned identity borrows fixture bytes.
    pub fn findAmbiguity(expectations: []const Expectation) ?ScriptProblem {
        for (expectations, 0..) |expectation, i| {
            for (expectations[0..i]) |earlier| {
                if (expectation.key().eql(earlier.key())) return .{
                    .kind = .ambiguous,
                    .scope_path = expectation.scope_path,
                    .participant = expectation.participant,
                    .turn = expectation.turn,
                };
            }
        }
        return null;
    }

    pub fn deinit(self: *Self) void {
        self.problem_list.deinit(self.gpa);
        self.problem_bytes.deinit();
        self.gpa.free(self.used);
    }

    pub fn startCount(self: *const Self) u32 {
        return self.starts.load(.monotonic);
    }

    pub fn closeCount(self: *const Self) u32 {
        return self.closes.load(.monotonic);
    }

    /// Read after all workers have joined. Calling finish may invalidate the slice.
    pub fn problems(self: *const Self) []const ScriptProblem {
        return self.problem_list.items;
    }

    /// Finalize the script once all turns and closes have finished.
    pub fn finish(self: *Self) error{ScriptMismatch}!void {
        if (!self.finished) {
            for (self.expectations, self.used) |expectation, used| {
                if (expectation.required and !used) self.recordProblem(.unused, expectation.key());
            }
            std.mem.sort(ScriptProblem, self.problem_list.items, {}, ScriptProblem.lessThan);
            self.finished = true;
        }
        if (self.problem_list.items.len != 0 or self.problem_recording_failed) return error.ScriptMismatch;
    }

    pub fn start(self: *Self, _: std.Io, request: types.StartRequest) error{StartFailed}!Handle {
        _ = self.starts.fetchAdd(1, .monotonic);
        for (self.expectations) |expectation| {
            if (expectation.close_fails and
                std.mem.eql(u8, expectation.scope_path, request.scope_path) and
                std.mem.eql(u8, expectation.participant, request.participant))
            {
                return .{ .close_fails = true };
            }
        }
        return .{ .close_fails = false };
    }

    pub fn turn(self: *Self, io: std.Io, handle: *Handle, request: types.TurnRequest, reply_alloc: std.mem.Allocator) types.DriverReply {
        const key: types.StepKey = .{
            .scope_path = request.scope_path,
            .participant = request.participant,
            .turn = request.turn,
        };
        const expectation = self.match(io, key, request, handle.closed) orelse
            return .{ .payload = .{ .provider_error = "ScriptMismatch" }, .continuable = false };

        if (expectation.hold) |hold| {
            if (hold.park(io)) {
                if (expectation.late_alloc_on_cancel) {
                    // No payload on .cancelled. The caller resets the reply arena.
                    if (reply_alloc.dupe(u8, "late scripted reply")) |_| {} else |_| {
                        self.recordReplyOom(io, key);
                    }
                }
                return .{ .payload = .cancelled, .cancel_observed = true, .continuable = expectation.continuable };
            }
        }

        const payload: types.DriverReply.Payload = copyPayload(reply_alloc, expectation.reply) catch blk: {
            self.recordReplyOom(io, key);
            break :blk .{ .provider_error = "OutOfMemory" };
        };
        return .{ .payload = payload, .continuable = expectation.continuable };
    }

    pub fn close(
        self: *Self,
        io: std.Io,
        handle: *Handle,
        deadline: std.Io.Clock.Timestamp,
    ) error{ CloseFailed, CloseTimedOut }!void {
        if (handle.closed) return error.CloseFailed;
        handle.closed = true;
        _ = self.closes.fetchAdd(1, .monotonic);
        if (handle.close_fails) return error.CloseFailed;
        if (deadline.durationFromNow(io).raw.nanoseconds <= 0) return error.CloseTimedOut;
    }

    fn match(self: *Self, io: std.Io, key: types.StepKey, request: types.TurnRequest, closed: bool) ?Expectation {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);

        const schema_matches_mode = (request.mode == .typed) == (request.schema_json != null);
        if (!closed) for (self.expectations, self.used) |expectation, *used| {
            if (used.* or !key.eql(expectation.key())) continue;
            used.* = true;

            if (!schema_matches_mode or request.mode != (expectation.expected_mode orelse request.mode)) {
                self.recordProblem(.mode_mismatch, key);
                return null;
            }
            if (expectation.expected_prompt) |prompt| {
                if (!std.mem.eql(u8, prompt, request.prompt)) {
                    self.recordProblem(.prompt_mismatch, key);
                    return null;
                }
            }
            return expectation;
        };

        self.recordProblem(if (schema_matches_mode) .missing else .mode_mismatch, key);
        return null;
    }

    fn recordReplyOom(self: *Self, io: std.Io, key: types.StepKey) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.recordProblem(.reply_out_of_memory, key);
    }

    fn recordProblem(self: *Self, kind: @FieldType(ScriptProblem, "kind"), key: types.StepKey) void {
        self.appendProblem(kind, key) catch {
            self.problem_recording_failed = true;
        };
    }

    fn appendProblem(self: *Self, kind: @FieldType(ScriptProblem, "kind"), key: types.StepKey) std.mem.Allocator.Error!void {
        const alloc = self.problem_bytes.allocator();
        try self.problem_list.append(self.gpa, .{
            .kind = kind,
            .scope_path = try alloc.dupe(u8, key.scope_path),
            .participant = try alloc.dupe(u8, key.participant),
            .turn = key.turn,
        });
    }

    fn copyPayload(alloc: std.mem.Allocator, payload: types.DriverReply.Payload) std.mem.Allocator.Error!types.DriverReply.Payload {
        return switch (payload) {
            inline .ok, .provider_error, .uncertain => |bytes, tag| @unionInit(
                types.DriverReply.Payload,
                @tagName(tag),
                try alloc.dupe(u8, bytes),
            ),
            .cancelled, .timed_out => payload,
        };
    }
};

comptime {
    types.assertDriver(ScriptDriver);
}

const testing = std.testing;

fn testStart(path: []const u8, participant: []const u8, id: types.SessionId) types.StartRequest {
    return .{ .session_id = id, .scope_path = path, .participant = participant, .binding = .{ .role = "critic" } };
}

fn testTurn(path: []const u8, participant: []const u8, turn_number: u32) types.TurnRequest {
    return .{ .scope_path = path, .participant = participant, .role = "critic", .turn = turn_number, .prompt = "question", .mode = .prose };
}

fn testDeadline(io: std.Io) std.Io.Clock.Timestamp {
    return .fromNow(io, .{ .raw = .fromSeconds(10), .clock = .awake });
}

test "script matches reordered interactions by scope, participant and turn" {
    const io = testing.io;
    const a1 = "first answer from a";
    const expectations: []const Expectation = &.{
        .{ .scope_path = "/review", .participant = "a", .turn = 2, .reply = .{ .uncertain = "delivery unknown" } },
        .{ .scope_path = "/review/other", .participant = "a", .reply = .{ .ok = "other scope" } },
        .{ .scope_path = "/review", .participant = "a", .expected_mode = .prose, .expected_prompt = "question", .reply = .{ .ok = a1 } },
        .{ .scope_path = "/review", .participant = "b", .reply = .timed_out },
    };
    var driver = try ScriptDriver.init(testing.allocator, expectations);
    defer driver.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var b = try driver.start(io, testStart("/review", "b", 1));
    var a = try driver.start(io, testStart("/review", "a", 2));
    var other = try driver.start(io, testStart("/review/other", "a", 3));
    try testing.expectEqual(.timed_out, std.meta.activeTag(driver.turn(io, &b, testTurn("/review", "b", 1), alloc).payload));
    const first = driver.turn(io, &a, testTurn("/review", "a", 1), alloc).payload;
    try testing.expectEqualStrings(a1, first.ok);
    try testing.expect(first.ok.ptr != a1.ptr);
    try testing.expectEqualStrings("delivery unknown", driver.turn(io, &a, testTurn("/review", "a", 2), alloc).payload.uncertain);
    try testing.expectEqualStrings("other scope", driver.turn(io, &other, testTurn("/review/other", "a", 1), alloc).payload.ok);

    try driver.close(io, &other, testDeadline(io));
    try driver.close(io, &a, testDeadline(io));
    try driver.close(io, &b, testDeadline(io));
    try testing.expectEqual(3, driver.startCount());
    try testing.expectEqual(3, driver.closeCount());
    try driver.finish();
}

test "script rejects duplicate identities during init" {
    const expectation: Expectation = .{ .scope_path = "/review", .participant = "a", .reply = .cancelled };
    const fixtures: []const Expectation = &.{ expectation, expectation };
    try testing.expectError(error.AmbiguousExpectation, ScriptDriver.init(testing.failing_allocator, fixtures));
    const problem = ScriptDriver.findAmbiguity(fixtures).?;
    try testing.expectEqual(.ambiguous, problem.kind);
    try testing.expectEqualStrings("/review", problem.scope_path);
    try testing.expectEqualStrings("a", problem.participant);
    try testing.expectEqual(1, problem.turn);
}

test "script reports missing, mismatched, repeated and unused interactions with owned identities" {
    const io = testing.io;
    var driver = try ScriptDriver.init(testing.allocator, &.{
        .{ .scope_path = "/review", .participant = "a", .expected_prompt = "other question", .reply = .cancelled },
        .{ .scope_path = "/review", .participant = "a", .turn = 2, .expected_mode = .typed, .reply = .cancelled },
        .{ .scope_path = "/review", .participant = "a", .turn = 3, .reply = .cancelled, .required = false },
        .{ .scope_path = "/review", .participant = "a", .turn = 4, .reply = .cancelled },
    });
    defer driver.deinit();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    var a = try driver.start(io, testStart("/review", "a", 1));
    var transient = "a".*;
    try testing.expectEqualStrings("ScriptMismatch", driver.turn(io, &a, testTurn("/review", &transient, 1), alloc).payload.provider_error);
    transient[0] = 'X';
    try testing.expectEqualStrings("ScriptMismatch", driver.turn(io, &a, testTurn("/review", "a", 2), alloc).payload.provider_error);
    try testing.expectEqualStrings("ScriptMismatch", driver.turn(io, &a, testTurn("/review", "a", 2), alloc).payload.provider_error);
    try testing.expectEqualStrings("ScriptMismatch", driver.turn(io, &a, testTurn("/review", "a", 7), alloc).payload.provider_error);
    try driver.close(io, &a, testDeadline(io));
    try testing.expectError(error.ScriptMismatch, driver.finish());
    try testing.expectError(error.ScriptMismatch, driver.finish());
    const problems = driver.problems();
    try testing.expectEqual(5, problems.len);
    try testing.expectEqual(.prompt_mismatch, problems[0].kind);
    try testing.expectEqual(.missing, problems[1].kind);
    try testing.expectEqual(.mode_mismatch, problems[2].kind);
    try testing.expectEqual(.unused, problems[3].kind);
    try testing.expectEqual(.missing, problems[4].kind);
    for (problems, [_]u32{ 1, 2, 2, 4, 7 }) |problem, turn_number| {
        try testing.expectEqualStrings("/review", problem.scope_path);
        try testing.expectEqualStrings("a", problem.participant);
        try testing.expectEqual(turn_number, problem.turn);
    }
}

test "script forwards continuability and rejects missing typed or unexpected prose schemas" {
    const io = testing.io;
    var driver = try ScriptDriver.init(testing.allocator, &.{
        .{ .scope_path = "/review", .participant = "a", .reply = .timed_out, .continuable = false },
        .{ .scope_path = "/review", .participant = "a", .turn = 2, .reply = .timed_out },
        .{ .scope_path = "/review", .participant = "a", .turn = 3, .reply = .timed_out },
        .{ .scope_path = "/review", .participant = "a", .turn = 4, .reply = .timed_out },
    });
    defer driver.deinit();
    var handle = try driver.start(io, testStart("/review", "a", 1));
    const alloc = testing.failing_allocator;

    var typed = testTurn("/review", "a", 1);
    typed.mode = .typed;
    typed.schema_json = "{}";
    const typed_reply = driver.turn(io, &handle, typed, alloc);
    try testing.expectEqual(.timed_out, std.meta.activeTag(typed_reply.payload));
    try testing.expect(!typed_reply.continuable);

    typed.turn = 2;
    typed.schema_json = null;
    try testing.expectEqualStrings("ScriptMismatch", driver.turn(io, &handle, typed, alloc).payload.provider_error);
    var prose = testTurn("/review", "a", 3);
    prose.schema_json = "{}";
    try testing.expectEqualStrings("ScriptMismatch", driver.turn(io, &handle, prose, alloc).payload.provider_error);

    prose.turn = 4;
    prose.schema_json = null;
    const prose_reply = driver.turn(io, &handle, prose, alloc);
    try testing.expectEqual(.timed_out, std.meta.activeTag(prose_reply.payload));
    try testing.expect(prose_reply.continuable);
    try driver.close(io, &handle, testDeadline(io));

    try testing.expectError(error.ScriptMismatch, driver.finish());
    try testing.expectEqual(2, driver.problems().len);
    for (driver.problems(), 2..) |problem, turn_number| {
        try testing.expectEqual(.mode_mismatch, problem.kind);
        try testing.expectEqualStrings("/review", problem.scope_path);
        try testing.expectEqualStrings("a", problem.participant);
        try testing.expectEqual(turn_number, problem.turn);
    }
}

test "script reports reply-copy OOM even when problem storage also runs out" {
    const io = testing.io;
    const expectations: []const Expectation = &.{.{
        .scope_path = "/review",
        .participant = "a",
        .reply = .{ .ok = "bytes to copy" },
    }};
    var failing: testing.FailingAllocator = .init(testing.allocator, .{ .fail_index = 1 });
    for ([_]std.mem.Allocator{ testing.allocator, failing.allocator() }, 0..) |alloc, i| {
        var driver = try ScriptDriver.init(alloc, expectations);
        defer driver.deinit();
        var handle = try driver.start(io, testStart("/review", "a", 1));
        const reply = driver.turn(io, &handle, testTurn("/review", "a", 1), testing.failing_allocator);
        try driver.close(io, &handle, testDeadline(io));
        try testing.expectEqualStrings("OutOfMemory", reply.payload.provider_error);
        try testing.expectError(error.ScriptMismatch, driver.finish());
        if (i == 0) {
            try testing.expectEqual(1, driver.problems().len);
            const problem = driver.problems()[0];
            try testing.expectEqual(.reply_out_of_memory, problem.kind);
            try testing.expectEqualStrings("/review", problem.scope_path);
            try testing.expectEqualStrings("a", problem.participant);
            try testing.expectEqual(1, problem.turn);
        } else {
            try testing.expectEqual(0, driver.problems().len);
        }
    }
}

test "script finalizes problems in scope, participant, turn, and kind order" {
    const io = testing.io;
    var driver = try ScriptDriver.init(testing.allocator, &.{
        .{ .scope_path = "/z", .participant = "a", .reply = .timed_out },
        .{ .scope_path = "/a", .participant = "a", .turn = 2, .reply = .timed_out },
        .{ .scope_path = "/a", .participant = "a", .expected_prompt = "other", .reply = .timed_out },
    });
    defer driver.deinit();
    var b = try driver.start(io, testStart("/a", "b", 1));
    var a = try driver.start(io, testStart("/a", "a", 2));
    const alloc = testing.failing_allocator;
    _ = driver.turn(io, &b, testTurn("/a", "b", 1), alloc);
    _ = driver.turn(io, &a, testTurn("/a", "a", 1), alloc);
    _ = driver.turn(io, &a, testTurn("/a", "a", 1), alloc);
    try driver.close(io, &a, testDeadline(io));
    try driver.close(io, &b, testDeadline(io));
    try testing.expectError(error.ScriptMismatch, driver.finish());

    const expected: []const ScriptProblem = &.{
        .{ .scope_path = "/a", .participant = "a", .turn = 1, .kind = .missing },
        .{ .scope_path = "/a", .participant = "a", .turn = 1, .kind = .prompt_mismatch },
        .{ .scope_path = "/a", .participant = "a", .turn = 2, .kind = .unused },
        .{ .scope_path = "/a", .participant = "b", .turn = 1, .kind = .missing },
        .{ .scope_path = "/z", .participant = "a", .turn = 1, .kind = .unused },
    };
    try testing.expectEqualDeep(expected, driver.problems());
}

test "script reports close failure for the matching session and counts the close" {
    const io = testing.io;
    var driver = try ScriptDriver.init(testing.allocator, &.{
        .{ .scope_path = "/review", .participant = "a", .turn = 2, .reply = .cancelled, .required = false, .close_fails = true },
    });
    defer driver.deinit();

    var a = try driver.start(io, testStart("/review", "a", 1));
    var b = try driver.start(io, testStart("/review", "b", 2));
    try testing.expectError(error.CloseFailed, driver.close(io, &a, testDeadline(io)));
    try driver.close(io, &b, testDeadline(io));
    try testing.expectEqual(2, driver.startCount());
    try testing.expectEqual(2, driver.closeCount());
    try driver.finish();
}

test "script hold releases the matcher and drains a late cancelled allocation" {
    const io = testing.io;
    const State = struct {
        const Result = struct {
            reply: types.DriverReply,
            allocated: usize,
            freed: usize,
        };

        fn run(driver: *ScriptDriver, worker_io: std.Io, done: *std.atomic.Value(bool)) !Result {
            defer done.store(true, .release);
            var handle = try driver.start(worker_io, testStart("/review", "held", 1));
            errdefer driver.close(worker_io, &handle, testDeadline(worker_io)) catch {};
            var backing: testing.FailingAllocator = .init(testing.allocator, .{});
            const reply = blk: {
                var arena: std.heap.ArenaAllocator = .init(backing.allocator());
                defer arena.deinit();
                break :blk driver.turn(worker_io, &handle, testTurn("/review", "held", 1), arena.allocator());
            };
            try driver.close(worker_io, &handle, testDeadline(worker_io));
            return .{ .reply = reply, .allocated = backing.allocated_bytes, .freed = backing.freed_bytes };
        }

        fn release(gate: *types.HoldGate, worker_io: std.Io, done: *const std.atomic.Value(bool)) bool {
            gate.waitCancelObserved(worker_io);
            const still_running = !done.load(.acquire);
            gate.open(worker_io);
            return still_running;
        }
    };

    var gate: types.HoldGate = .{};
    var driver = try ScriptDriver.init(testing.allocator, &.{
        .{ .scope_path = "/review", .participant = "held", .reply = .timed_out, .hold = &gate, .late_alloc_on_cancel = true },
        .{ .scope_path = "/review", .participant = "free", .reply = .timed_out },
    });
    defer driver.deinit();

    var done: std.atomic.Value(bool) = .init(false);
    var future = try io.concurrent(State.run, .{ &driver, io, &done });
    defer {
        gate.open(io);
        _ = future.cancel(io) catch {};
    }
    gate.waitEntered(io);
    var free_handle = try driver.start(io, testStart("/review", "free", 2));
    const free_reply = driver.turn(io, &free_handle, testTurn("/review", "free", 1), testing.failing_allocator);
    try driver.close(io, &free_handle, testDeadline(io));
    try testing.expectEqual(.timed_out, std.meta.activeTag(free_reply.payload));

    var releaser = try io.concurrent(State.release, .{ &gate, io, &done });
    const result = future.cancel(io);
    try testing.expect(releaser.await(io));
    const joined = try result;
    try testing.expectEqual(.cancelled, std.meta.activeTag(joined.reply.payload));
    try testing.expect(joined.reply.cancel_observed);
    try testing.expect(joined.allocated > 0);
    try testing.expectEqual(joined.allocated, joined.freed);
    try testing.expectEqual(2, driver.closeCount());
    try driver.finish();
}
