const std = @import("std");
const codec = @import("codec");
const workflow = @import("workflow");
const sprint_review = @import("sprint_review");

const testing = std.testing;
const gpa = testing.allocator;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Script = workflow.ScriptDriver;
const Run = workflow.Run(Script);
const bindings: []const workflow.RoleBinding = &.{ .{ .role = "critic" }, .{ .role = "editor" } };
const options: workflow.RunOptions = .{ .bindings = bindings };
const watchdog: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(10) } };

const drafts = [_]sprint_review.Draft{
    .{ .author = "ana", .text = "Ana draft only. Separate dispatch from validation." },
    .{ .author = "ben", .text = "Ben draft only. Prove cancellation drains workers." },
    .{ .author = "cy", .text = "Cy draft only. Preserve rejected evidence." },
};
const critic_paths = [_][]const u8{ "/sprint_review/critic-ana", "/sprint_review/critic-ben", "/sprint_review/critic-cy" };
const editor_path = "/sprint_review/editor";
const intent = "Qualify the offline planner.";
const intent_section = "\n\n## intent\n\n" ++ intent;
const ana_section = "\n\n## draft:ana\n\n" ++ drafts[0].text;
const ben_section = "\n\n## draft:ben\n\n" ++ drafts[1].text;
const cy_section = "\n\n## draft:cy\n\n" ++ drafts[2].text;
const review_prompt = "Review each supplied peer draft exactly once. Identify what to keep and what to fix.";
const editor_prompt = "Synthesize a sprint recommendation from the intent, drafts, and accepted peer reviews.";
const brief_prompt = "Write a short executive brief of the recommendation in plain prose.";
const brief = "  Keep the \"draft\" {as prose}.\nThen qualify it.\n";
const recommendation = "{\"title\":\"Qualify the planner\",\"summary\":\"Keep proof and evidence.\",\"priorities\":[\"Join workers\",\"Validate reviews\"]}";
const ana_row = "{\"author\":\"ana\",\"keep\":\"dispatch\",\"fix\":\"name the phase\"}";
const ben_row = "{\"author\":\"ben\",\"keep\":\"drain\",\"fix\":\"show the hold gate\"}";
const cy_row = "{\"author\":\"cy\",\"keep\":\"evidence\",\"fix\":\"show the diagnostic\"}";
const outsider_row = "{\"author\":\"extra\",\"keep\":\"scope\",\"fix\":\"target a peer\"}";
const bad_coverage = "{\"per_draft\":[" ++ ben_row ++ "," ++ ben_row ++ "," ++ outsider_row ++ "]}";
const invalid_wire = "{\"per_draft\":[{\"author\":42}]}";
const good_repair = " { \"per_draft\" : [ " ++ ben_row ++ " ] } \n";
const two_replies = [_][]const u8{
    "{\"per_draft\":[" ++ ben_row ++ "]}",
    "{\"per_draft\":[" ++ ana_row ++ "]}",
};
const three_replies = [_][]const u8{
    "{\"per_draft\":[" ++ ben_row ++ "," ++ cy_row ++ "]}",
    "{\"per_draft\":[" ++ ana_row ++ "," ++ cy_row ++ "]}",
    "{\"per_draft\":[" ++ ana_row ++ "," ++ ben_row ++ "]}",
};
const two_prompts = [_][]const u8{
    review_prompt ++ intent_section ++ ben_section,
    review_prompt ++ intent_section ++ ana_section,
};
const three_prompts = [_][]const u8{
    review_prompt ++ intent_section ++ ben_section ++ cy_section,
    review_prompt ++ intent_section ++ ana_section ++ cy_section,
    review_prompt ++ intent_section ++ ana_section ++ ben_section,
};

fn happyScript(comptime n: usize) [n + 2]workflow.Expectation {
    const prompts = if (n == 2) two_prompts else three_prompts;
    const replies = if (n == 2) two_replies else three_replies;
    const expected_editor = editor_prompt ++ intent_section ++ ana_section ++ ben_section ++
        (if (n == 3) cy_section else "") ++
        "\n\n## review:ana\n\n" ++ replies[0] ++ "\n\n## review:ben\n\n" ++ replies[1] ++
        (if (n == 3) "\n\n## review:cy\n\n" ++ replies[2] else "");
    var expectations: [n + 2]workflow.Expectation = undefined;
    for (0..n) |i| expectations[i] = .{
        .scope_path = critic_paths[i],
        .participant = drafts[i].author,
        .expected_mode = .typed,
        .expected_prompt = prompts[i],
        .reply = .{ .ok = replies[i] },
    };
    expectations[n] = .{
        .scope_path = editor_path,
        .participant = "editor",
        .expected_mode = .typed,
        .expected_prompt = expected_editor,
        .reply = .{ .ok = recommendation },
    };
    expectations[n + 1] = .{
        .scope_path = editor_path,
        .participant = "editor",
        .turn = 2,
        .expected_mode = .prose,
        .expected_prompt = brief_prompt ++ "\n\n## recommendation\n\n" ++ recommendation,
        .reply = .{ .ok = brief },
    };
    return expectations;
}

// A typed adapter records native close order and schema delivery. Matching and
// holding remain entirely in the public scripted driver.
const TraceDriver = struct {
    pub const Handle = struct { script: Script.Handle, critic: ?usize };

    script: *Script,
    editor_starts: std.atomic.Value(u32) = .init(0),
    typed_requests: std.atomic.Value(u32) = .init(0),
    prose_requests: std.atomic.Value(u32) = .init(0),
    schema_mismatch: std.atomic.Value(bool) = .init(false),
    late_bytes: std.atomic.Value(usize) = .init(0),
    close_events: [drafts.len]Io.Event = @splat(.unset),
    order_lock: Io.Mutex = .init,
    closed_order: [drafts.len]usize = undefined,
    closed_count: usize = 0,

    pub fn start(self: *TraceDriver, io: Io, request: workflow.StartRequest) error{StartFailed}!Handle {
        if (std.mem.eql(u8, request.binding.role, "editor")) _ = self.editor_starts.fetchAdd(1, .monotonic);
        return .{
            .script = try self.script.start(io, request),
            .critic = for (drafts, 0..) |draft, i| {
                if (std.mem.eql(u8, draft.author, request.participant)) break i;
            } else null,
        };
    }

    pub fn turn(self: *TraceDriver, io: Io, handle: *Handle, request: workflow.TurnRequest, reply_alloc: Allocator) workflow.DriverReply {
        switch (request.mode) {
            .typed => _ = self.typed_requests.fetchAdd(1, .monotonic),
            .prose => _ = self.prose_requests.fetchAdd(1, .monotonic),
        }
        const has_schema = if (request.schema_json) |schema| schema.len != 0 else false;
        if ((request.mode == .typed and !has_schema) or (request.mode == .prose and request.schema_json != null))
            self.schema_mismatch.store(true, .release);

        var counted: testing.FailingAllocator = .init(reply_alloc, .{});
        const reply = self.script.turn(io, &handle.script, request, counted.allocator());
        if (reply.cancel_observed) _ = self.late_bytes.fetchAdd(counted.allocated_bytes, .monotonic);
        return reply;
    }

    pub fn close(self: *TraceDriver, io: Io, handle: *Handle, deadline: Io.Clock.Timestamp) error{ CloseFailed, CloseTimedOut }!void {
        const result = self.script.close(io, &handle.script, deadline);
        if (handle.critic) |i| {
            self.order_lock.lockUncancelable(io);
            self.closed_order[self.closed_count] = i;
            self.closed_count += 1;
            self.order_lock.unlock(io);
            self.close_events[i].set(io);
        }
        return result;
    }
};

const TracedRun = workflow.Run(TraceDriver);

fn rehearse(io: Io, driver: *TraceDriver, inspection: *workflow.Inspection, input: sprint_review.SprintInput, result_alloc: Allocator) !sprint_review.SprintReport {
    var run = TracedRun.init(gpa, io, driver, inspection, options);
    defer run.deinit();
    return sprint_review.sprintReview(TraceDriver, &run, input, result_alloc);
}

fn findTurn(inspection: *const workflow.Inspection, path: []const u8, participant: []const u8, first_attempt: u32) !*const workflow.TurnEvidence {
    for (inspection.turns()) |*turn| {
        if (turn.attempts.len != 0 and turn.attempts[0].turn == first_attempt and
            std.mem.eql(u8, turn.scope_path, path) and std.mem.eql(u8, turn.participant, participant)) return turn;
    }
    return error.MissingTurnEvidence;
}

fn expectNoEditor(driver: *const TraceDriver, inspection: *const workflow.Inspection, report: sprint_review.SprintReport, n: u32) !void {
    try testing.expectEqual(@as(u32, 0), driver.editor_starts.load(.monotonic));
    try testing.expectEqual(n, driver.script.startCount());
    try testing.expectEqual(n, driver.script.closeCount());
    try testing.expectEqual(.skipped, std.meta.activeTag(report.synthesis));
    try testing.expect(inspection.findTurn(editor_path, "editor") == null);
}

fn expectHappy(comptime n: usize, inspection: *const workflow.Inspection, report: sprint_review.SprintReport) !void {
    const expected = happyScript(n);
    try testing.expectEqual(.ok, report.status);
    try testing.expectEqual(n, report.critics.len);
    try testing.expectEqual(n + 2, inspection.turns().len);
    for (report.critics, 0..) |critic, i| {
        try testing.expectEqualStrings(drafts[i].author, critic.author);
        try testing.expectEqual(.ok, critic.status);
        try testing.expectEqual(n - 1, critic.per_draft.len);
        var k: usize = 0;
        for (drafts[0..n], 0..) |peer, j| {
            if (i == j) continue;
            try testing.expectEqualStrings(peer.author, critic.per_draft[k].author);
            k += 1;
        }
        const turn = try findTurn(inspection, critic_paths[i], critic.author, 1);
        try testing.expectEqual(@as(usize, 1), turn.attempts.len);
        try testing.expectEqualStrings(expected[i].expected_prompt.?, turn.attempts[0].prompt);
        try testing.expect(std.mem.indexOf(u8, turn.attempts[0].prompt, drafts[i].text) == null);
        try testing.expectEqualStrings(expected[i].reply.ok, turn.attempts[0].accepted_canonical_json.?);
    }
    const synth = try findTurn(inspection, editor_path, "editor", 1);
    const summary = try findTurn(inspection, editor_path, "editor", 2);
    try testing.expectEqualStrings(expected[n].expected_prompt.?, synth.attempts[0].prompt);
    try testing.expectEqualStrings(expected[n + 1].expected_prompt.?, summary.attempts[0].prompt);
    try testing.expectEqualStrings(recommendation, synth.attempts[0].accepted_canonical_json.?);
    try testing.expectEqualStrings(brief, summary.attempts[0].accepted_prose.?);
    try testing.expectEqual(.complete, std.meta.activeTag(report.synthesis));
    try testing.expectEqualStrings("Qualify the planner", report.synthesis.complete.recommendation.title);
    try testing.expectEqualStrings(brief, report.synthesis.complete.brief);
}

test "two-author consumer isolates drafts and sends both typed reviews to the editor" {
    const expectations = happyScript(2);
    var script = try Script.init(gpa, &expectations);
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();

    const report = try rehearse(testing.io, &driver, &inspection, .{ .drafts = drafts[0..2], .intent = intent }, results.allocator());
    try script.finish();
    try expectHappy(2, &inspection, report);
    try testing.expectEqual(@as(u32, 3), script.startCount());
    try testing.expectEqual(@as(u32, 3), script.closeCount());
    try testing.expectEqual(@as(u32, 1), driver.editor_starts.load(.monotonic));
    try testing.expectEqual(@as(u32, 3), driver.typed_requests.load(.monotonic));
    try testing.expectEqual(@as(u32, 1), driver.prose_requests.load(.monotonic));
    try testing.expect(!driver.schema_mismatch.load(.acquire));
}

fn permutedRun(order: [3]usize, output_alloc: Allocator) ![]u8 {
    const io = testing.io;
    var gates: [3]workflow.HoldGate = @splat(.{});
    var expectations = happyScript(3);
    for (&gates, expectations[0..3]) |*gate, *expectation| expectation.hold = gate;
    var script = try Script.init(gpa, &expectations);
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();

    const input: sprint_review.SprintInput = .{ .drafts = &drafts, .intent = intent };
    var future = try io.concurrent(rehearse, .{ io, &driver, &inspection, input, results.allocator() });
    defer {
        for (&gates) |*gate| gate.open(io);
        _ = future.cancel(io) catch {};
    }

    for (&gates) |*gate| try gate.entered.waitTimeout(io, watchdog);
    for (order) |i| {
        gates[i].open(io);
        try driver.close_events[i].waitTimeout(io, watchdog);
    }
    const report = try future.await(io);
    try testing.expectEqual(@as(usize, 3), driver.closed_count);
    try testing.expectEqualSlices(usize, &order, &driver.closed_order);
    try script.finish();
    try expectHappy(3, &inspection, report);
    try testing.expectEqual(@as(u32, 4), script.startCount());
    try testing.expectEqual(@as(u32, 4), script.closeCount());

    var snapshot: Io.Writer.Allocating = .init(output_alloc);
    defer snapshot.deinit();
    try codec.Codec(sprint_review.SprintReport).encode(&snapshot.writer, report);
    try snapshot.writer.writeByte('\n');
    try inspection.writeReport(gpa, &snapshot.writer);
    for (expectations) |step| {
        const turn = try findTurn(&inspection, step.scope_path, step.participant, step.turn);
        try std.json.Stringify.value(turn.attempts[0].prompt, .{}, &snapshot.writer);
        try snapshot.writer.writeByte('\n');
    }
    return snapshot.toOwnedSlice();
}

test "three-author consumer remains byte-identical across forced critic completion permutations" {
    const forward = try permutedRun(.{ 0, 1, 2 }, gpa);
    defer gpa.free(forward);
    const reverse = try permutedRun(.{ 2, 1, 0 }, gpa);
    defer gpa.free(reverse);
    try testing.expectEqualStrings(forward, reverse);
}

test "generateText preserves literal non-JSON prose without schema or correction" {
    var script = try Script.init(gpa, &.{.{
        .scope_path = "/prose",
        .participant = "writer",
        .expected_mode = .prose,
        .expected_prompt = "Say it plainly.",
        .reply = .{ .ok = brief },
    }});
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();

    const answer = blk: {
        var run = TracedRun.init(gpa, testing.io, &driver, &inspection, options);
        defer run.deinit();
        var scope = try run.rootScope("prose");
        defer scope.deinit();
        const session = try scope.session("critic", "writer");
        break :blk try scope.generateText(session, .{ .prompt = "Say it plainly.", .result_alloc = results.allocator(), .max_corrections = 4 });
    };
    try script.finish();
    try testing.expectEqual(.ok, std.meta.activeTag(answer));
    try testing.expectEqualStrings(brief, answer.ok);
    try testing.expectEqual(@as(u32, 1), driver.prose_requests.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), driver.typed_requests.load(.monotonic));
    try testing.expect(!driver.schema_mismatch.load(.acquire));
    const turn = try findTurn(&inspection, "/prose", "writer", 1);
    try testing.expectEqual(.prose, turn.mode);
    try testing.expectEqual(@as(usize, 1), turn.attempts.len);
    try testing.expectEqualStrings(brief, turn.attempts[0].accepted_prose.?);
    try testing.expect(turn.attempts[0].accepted_canonical_json == null);
    try testing.expect(turn.attempts[0].rejected_raw == null);
}

test "literal prompts use shadowed context and a frozen snapshot across concurrent siblings" {
    const io = testing.io;
    const left_prompt = "Inspect.\n\n## intent\n\nshadow\n\n## draft\n\nleft bytes";
    const right_prompt = "Inspect.\n\n## intent\n\nancestor\n\n## draft\n\nright bytes";
    var script = try Script.init(gpa, &.{
        .{ .scope_path = "/context/left", .participant = "left", .expected_prompt = left_prompt, .reply = .{ .ok = "left" } },
        .{ .scope_path = "/context/right", .participant = "right", .expected_prompt = right_prompt, .reply = .{ .ok = "right" } },
    });
    defer script.deinit();
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var execution = Run.init(gpa, io, &script, &inspection, options);
    defer execution.deinit();
    var root = try execution.rootScope("context");
    defer root.deinit();
    try root.set("intent", "ancestor");
    try testing.expectError(error.DuplicateContextKey, root.set("intent", "duplicate"));

    const Body = struct {
        pub const Out = []const u8;
        gates: *[2]workflow.HoldGate,
        worker_io: Io,

        pub fn run(self: @This(), scope: *Run.Scope, i: usize, alloc: Allocator) !workflow.TurnResult(Out) {
            const names = [_][]const u8{ "left", "right" };
            const private_keys = [_][]const u8{ "left-private", "right-private" };
            try scope.set(private_keys[i], "private value");
            try scope.set("draft", if (i == 0) "left bytes" else "right bytes");
            if (i == 0) try scope.set("intent", "shadow");
            if (self.gates[i].park(self.worker_io)) return error.Canceled;
            try testing.expect(scope.get(private_keys[1 - i]) == null);
            try testing.expect(scope.get("late-parent") == null);
            try testing.expectEqualStrings(if (i == 0) "shadow" else "ancestor", scope.get("intent").?);
            const session = try scope.session("critic", names[i]);
            return scope.generateText(session, .{ .prompt = "Inspect.", .context_keys = &.{ "intent", "draft" }, .result_alloc = alloc });
        }

        fn flow(scope: *const Run.Scope, body: @This()) !Run.FanOut(@This()) {
            return scope.fanOut(@This(), body, &.{ "left", "right" });
        }
    };

    var gates: [2]workflow.HoldGate = @splat(.{});
    var future = try io.concurrent(Body.flow, .{ &root, Body{ .gates = &gates, .worker_io = io } });
    var joined = false;
    defer if (!joined) {
        for (&gates) |*gate| gate.open(io);
        if (future.cancel(io)) |fan| {
            var owned = fan;
            owned.deinit();
        } else |_| {}
    };
    for (&gates) |*gate| try gate.entered.waitTimeout(io, watchdog);
    try root.set("late-parent", "new binding");
    for (&gates) |*gate| gate.open(io);
    const completed = future.await(io);
    joined = true;
    var fan = try completed;
    defer fan.deinit();
    for (fan.slots) |slot| try testing.expectEqualStrings(slot.label, (try slot.result).ok);
    try testing.expect(!fan.cancelled);
    try testing.expect(root.get("left-private") == null and root.get("right-private") == null);
    try testing.expectEqualStrings(left_prompt, (try findTurn(&inspection, "/context/left", "left", 1)).attempts[0].prompt);
    try testing.expectEqualStrings(right_prompt, (try findTurn(&inspection, "/context/right", "right", 1)).attempts[0].prompt);
    try script.finish();
}

test "unknown and oversized context selection reject before any session start or turn" {
    var script = try Script.init(gpa, &.{});
    defer script.deinit();
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var run = Run.init(gpa, testing.io, &script, &inspection, .{ .bindings = bindings, .max_prompt_bytes = 24 });
    defer run.deinit();

    {
        var scope = try run.rootScope("bounds");
        defer scope.deinit();
        try scope.set("intent", "larger than the prompt limit");
        const session = try scope.session("critic", "reviewer");
        try testing.expectError(error.UnknownContextKey, scope.generateText(session, .{
            .prompt = "Read",
            .context_keys = &.{"missing"},
            .result_alloc = testing.failing_allocator,
        }));
        try testing.expectError(error.PromptTooLarge, scope.generateText(session, .{
            .prompt = "Read",
            .context_keys = &.{"intent"},
            .result_alloc = testing.failing_allocator,
        }));
    }
    try testing.expectEqual(@as(u32, 0), script.startCount());
    try testing.expectEqual(@as(u32, 0), script.closeCount());
    try testing.expectEqual(@as(usize, 0), inspection.turns().len);
    try script.finish();
}

const Answer = struct { name: []const u8, score: u32 };

test "inherited session rejects a competing turn, repairs on one handle and closes with its scope" {
    const io = testing.io;
    var gate: workflow.HoldGate = .{};
    var script = try Script.init(gpa, &.{
        .{ .scope_path = "/sessions/owner", .participant = "writer", .expected_prompt = "Rate.", .reply = .{ .ok = "{\"name\":\"incomplete\"}" }, .hold = &gate },
        .{ .scope_path = "/sessions/owner", .participant = "writer", .turn = 2, .reply = .{ .ok = "{\"name\":\"accepted\",\"score\":7}" } },
    });
    defer script.deinit();
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();
    var run = Run.init(gpa, io, &script, &inspection, options);
    defer run.deinit();
    var root = try run.rootScope("sessions");
    defer root.deinit();

    {
        var unused = try root.child("unused");
        defer unused.deinit();
        _ = try unused.session("critic", "lazy");
    }
    try testing.expectEqual(@as(u32, 0), script.startCount());
    try testing.expectEqual(@as(u32, 0), script.closeCount());

    const Caller = struct {
        fn generate(child: *const Run.Scope, session: Run.Session, alloc: Allocator) workflow.GenerateError!workflow.TurnResult(Answer) {
            return child.generate(Answer, session, .{ .prompt = "Rate.", .result_alloc = alloc, .max_corrections = 1 });
        }
    };
    var handle: Run.Session = undefined;
    const answer = blk: {
        var owner = try root.child("owner");
        defer owner.deinit();
        handle = try owner.session("critic", "writer");
        var sibling = try root.child("sibling");
        defer sibling.deinit();
        try testing.expectError(error.SessionOutOfScope, sibling.generateText(handle, .{
            .prompt = "Wrong branch",
            .result_alloc = testing.failing_allocator,
        }));

        var child = try owner.child("child");
        defer child.deinit();
        var future = try io.concurrent(Caller.generate, .{ &child, handle, results.allocator() });
        defer {
            gate.open(io);
            _ = future.cancel(io) catch {};
        }
        try gate.entered.waitTimeout(io, watchdog);
        try testing.expectError(error.SessionBusy, owner.generateText(handle, .{
            .prompt = "Must never dispatch",
            .result_alloc = testing.failing_allocator,
        }));
        try testing.expectEqual(@as(u32, 1), script.startCount());
        try testing.expectEqual(@as(u32, 0), script.closeCount());
        gate.open(io);
        break :blk try future.await(io);
    };

    try testing.expectError(error.SessionClosed, root.generateText(handle, .{
        .prompt = "Too late",
        .result_alloc = testing.failing_allocator,
    }));
    try testing.expectEqualStrings("accepted", answer.ok.name);
    try testing.expectEqual(@as(u32, 7), answer.ok.score);
    try testing.expectEqual(@as(u32, 1), script.startCount());
    try testing.expectEqual(@as(u32, 1), script.closeCount());
    const turn = try findTurn(&inspection, "/sessions/owner", "writer", 1);
    try testing.expectEqual(@as(usize, 2), turn.attempts.len);
    try testing.expectEqual(@as(u32, 2), turn.attempts[1].turn);
    try script.finish();
}

test "consumer repair preserves owned rejected evidence and accepted typed values after teardown" {
    const standard = happyScript(2);
    var first = standard[0];
    first.reply = .{ .ok = invalid_wire };
    var repaired = standard[0];
    repaired.turn = 2;
    repaired.expected_prompt = null;
    repaired.reply = .{ .ok = good_repair };
    var script = try Script.init(gpa, &.{ first, standard[1], repaired, standard[2], standard[3] });
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();

    const report = try rehearse(testing.io, &driver, &inspection, .{ .drafts = drafts[0..2], .intent = intent }, results.allocator());
    try script.finish();
    try testing.expectEqual(.ok, report.status);
    try testing.expectEqualStrings("show the hold gate", report.critics[0].per_draft[0].fix);
    try testing.expectEqualStrings("Join workers", report.synthesis.complete.recommendation.priorities[0]);
    try testing.expectEqual(@as(u32, 3), script.startCount());
    try testing.expectEqual(@as(u32, 3), script.closeCount());

    const turn = try findTurn(&inspection, critic_paths[0], "ana", 1);
    try testing.expectEqual(.ok, turn.final_outcome);
    try testing.expectEqual(@as(usize, 2), turn.attempts.len);
    const rejected = turn.attempts[0];
    const accepted = turn.attempts[1];
    try testing.expectEqual(.invalid_output, rejected.outcome);
    try testing.expectEqualStrings(invalid_wire, rejected.rejected_raw.?);
    try testing.expect(rejected.rejected_raw.?.ptr != invalid_wire.ptr);
    const diagnostic = rejected.wire_diag.?;
    try testing.expectEqual(codec.Reason.Syntax, diagnostic.reason);
    try testing.expectEqualStrings("$.per_draft[0].author", diagnostic.path);
    try testing.expectEqual(@as(usize, 3), diagnostic.depth);
    try testing.expectEqual(std.mem.indexOf(u8, invalid_wire, "42").?, diagnostic.offset);
    try testing.expect(std.mem.indexOf(u8, accepted.prompt, diagnostic.path) != null);
    try testing.expectEqual(.ok, accepted.outcome);
    try testing.expect(accepted.accepted_prose == null and accepted.rejected_raw == null and accepted.wire_diag == null);
    try testing.expectEqualStrings(two_replies[0], accepted.accepted_canonical_json.?);
    try testing.expect(!std.mem.eql(u8, good_repair, accepted.accepted_canonical_json.?));
}

test "exhausted wire correction stops at exactly one plus the bound and skips synthesis" {
    const standard = happyScript(2);
    const bound = 2;
    const expectations = [_]workflow.Expectation{
        .{ .scope_path = critic_paths[0], .participant = "ana", .reply = .{ .ok = invalid_wire } },
        .{ .scope_path = critic_paths[0], .participant = "ana", .turn = 2, .reply = .{ .ok = invalid_wire } },
        .{ .scope_path = critic_paths[0], .participant = "ana", .turn = 3, .reply = .{ .ok = invalid_wire } },
        standard[1],
    };
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();
    {
        var script = try Script.init(gpa, expectations[0 .. 1 + bound]);
        defer script.deinit();
        var inspection: workflow.Inspection = .init(gpa);
        defer inspection.deinit();
        var run = Run.init(gpa, testing.io, &script, &inspection, options);
        defer run.deinit();
        var root = try run.rootScope("sprint_review");
        defer root.deinit();
        {
            var critic = try root.child("critic-ana");
            defer critic.deinit();
            const session = try critic.session("critic", "ana");
            const result = try critic.generate(sprint_review.Review, session, .{
                .prompt = review_prompt,
                .result_alloc = results.allocator(),
                .max_corrections = bound,
            });
            try testing.expectEqual(.invalid_output, std.meta.activeTag(result));
            try testing.expectEqual(.wire, result.invalid_output.kind);
            try testing.expectEqual(@as(u8, 1 + bound), result.invalid_output.attempts);
        }
        try script.finish();
    }

    var script = try Script.init(gpa, &expectations);
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    const report = try rehearse(testing.io, &driver, &inspection, .{ .drafts = drafts[0..2], .intent = intent, .max_corrections = bound }, results.allocator());
    try script.finish();
    try expectNoEditor(&driver, &inspection, report, 2);
    try testing.expectEqual(.invalid_output, report.status);
    try testing.expectEqual(.invalid_output, report.critics[0].status);
    try testing.expectEqual(.ok, report.critics[1].status);
    try testing.expectEqual(@as(u32, 1 + bound + 1), driver.typed_requests.load(.monotonic));
    const turn = try findTurn(&inspection, critic_paths[0], "ana", 1);
    try testing.expectEqual(@as(usize, 1 + bound), turn.attempts.len);
    for (turn.attempts, 1..) |attempt, n| {
        try testing.expectEqual(n, attempt.turn);
        try testing.expectEqual(.invalid_output, attempt.outcome);
        try testing.expectEqualStrings(invalid_wire, attempt.rejected_raw.?);
        try testing.expect(attempt.wire_diag != null and attempt.coverage_explanation == null);
    }
}

test "real codec DepthLimit is a Zig error without reading diagnostics or issuing a correction" {
    const Node = struct { children: []const @This() };
    const depth = codec.max_depth + 2;
    var deep: Io.Writer.Allocating = .init(gpa);
    defer deep.deinit();
    for (0..depth) |_| try deep.writer.writeAll("{\"children\":[");
    try deep.writer.writeAll("{\"children\":[]}");
    for (0..depth) |_| try deep.writer.writeAll("]}");
    var script = try Script.init(gpa, &.{
        .{ .scope_path = "/resource", .participant = "tree", .expected_mode = .typed, .reply = .{ .ok = deep.written() } },
    });
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();

    {
        var run = TracedRun.init(gpa, testing.io, &driver, &inspection, options);
        defer run.deinit();
        var scope = try run.rootScope("resource");
        defer scope.deinit();
        const session = try scope.session("critic", "tree");
        try testing.expectError(error.DepthLimit, scope.generate(Node, session, .{
            .prompt = "Return a tree.",
            .result_alloc = results.allocator(),
            .max_corrections = 4,
        }));
    }
    try script.finish();
    try testing.expectEqual(@as(u32, 1), driver.typed_requests.load(.monotonic));
    try testing.expectEqual(@as(u32, 1), script.closeCount());
    for (inspection.turns()) |turn| {
        for (turn.attempts) |attempt| try testing.expect(attempt.wire_diag == null);
    }
}

test "schema-valid coverage rejection names every discrepancy and never reaches the editor" {
    const standard = happyScript(3);
    var first = standard[0];
    first.reply = .{ .ok = bad_coverage };
    const explanation = "missing=\"cy\" duplicate=\"ben\" unexpected=\"extra\"";
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();
    {
        var script = try Script.init(gpa, &.{first});
        defer script.deinit();
        var inspection: workflow.Inspection = .init(gpa);
        defer inspection.deinit();
        var run = Run.init(gpa, testing.io, &script, &inspection, options);
        defer run.deinit();
        var root = try run.rootScope("sprint_review");
        defer root.deinit();
        {
            var critic = try root.child("critic-ana");
            defer critic.deinit();
            const session = try critic.session("critic", "ana");
            const rejected = try critic.generateChecked(sprint_review.Review, session, .{
                .prompt = first.expected_prompt.?,
                .result_alloc = results.allocator(),
                .max_corrections = 3,
            }, sprint_review.CoverageCheck{ .expected_authors = &.{ "ben", "cy" } });
            try testing.expectEqual(.invalid_output, std.meta.activeTag(rejected));
            try testing.expectEqual(.coverage, rejected.invalid_output.kind);
            try testing.expectEqual(@as(u8, 1), rejected.invalid_output.attempts);
            try testing.expect(rejected.invalid_output.wire_diag == null);
            try testing.expectEqualStrings(explanation, rejected.invalid_output.explanation);
        }
        try script.finish();
    }

    var script = try Script.init(gpa, &.{ first, standard[1], standard[2] });
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    const report = try rehearse(testing.io, &driver, &inspection, .{ .drafts = &drafts, .intent = intent, .max_corrections = 3 }, results.allocator());
    try script.finish();
    try expectNoEditor(&driver, &inspection, report, 3);
    try testing.expectEqual(.invalid_output, report.status);
    try testing.expectEqualStrings(explanation, report.critics[0].detail);
    try testing.expectEqual(@as(u32, 3), driver.typed_requests.load(.monotonic));

    const turn = try findTurn(&inspection, critic_paths[0], "ana", 1);
    try testing.expectEqual(@as(usize, 1), turn.attempts.len);
    const attempt = turn.attempts[0];
    try testing.expectEqualStrings(bad_coverage, attempt.rejected_raw.?);
    try testing.expectEqualStrings(explanation, attempt.coverage_explanation.?);
    try testing.expect(attempt.wire_diag == null and attempt.accepted_canonical_json == null);
}

test "multiple definite critic failures are exhaustive and attributed in input order" {
    var script = try Script.init(gpa, &.{
        .{ .scope_path = critic_paths[2], .participant = "cy", .reply = .{ .ok = invalid_wire } },
        .{ .scope_path = critic_paths[0], .participant = "ana", .reply = .{ .provider_error = "request rejected" } },
        .{ .scope_path = critic_paths[1], .participant = "ben", .reply = .timed_out },
    });
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();
    const report = try rehearse(testing.io, &driver, &inspection, .{ .drafts = &drafts, .intent = intent, .max_corrections = 0 }, results.allocator());
    try script.finish();
    try expectNoEditor(&driver, &inspection, report, 3);
    const expected = [_]workflow.Outcome{ .provider_error, .timed_out, .invalid_output };
    try testing.expectEqual(@as(usize, 3), report.critics.len);
    for (expected, report.critics, 0..) |status, critic, i| {
        try testing.expectEqualStrings(drafts[i].author, critic.author);
        try testing.expectEqualStrings(@tagName(status), @tagName(critic.status));
        const turn = try findTurn(&inspection, critic_paths[i], critic.author, 1);
        try testing.expectEqual(status, turn.final_outcome);
        try testing.expectEqual(@as(usize, 1), turn.attempts.len);
    }
    try testing.expectEqualStrings("request rejected", report.critics[0].detail);
    try testing.expect(std.mem.indexOf(u8, report.critics[2].detail, "$.per_draft[0].author") != null);
}

test "uncertain delivery survives a definite sibling failure and prevents retry or synthesis" {
    var script = try Script.init(gpa, &.{
        .{ .scope_path = critic_paths[0], .participant = "ana", .reply = .{ .provider_error = "definite refusal" } },
        .{ .scope_path = critic_paths[1], .participant = "ben", .reply = .{ .uncertain = "completion unknown after dispatch" } },
    });
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();
    const report = try rehearse(testing.io, &driver, &inspection, .{ .drafts = drafts[0..2], .intent = intent, .max_corrections = 4 }, results.allocator());
    try script.finish();
    try expectNoEditor(&driver, &inspection, report, 2);
    try testing.expectEqual(.uncertain, report.status);
    try testing.expectEqual(.provider_error, report.critics[0].status);
    try testing.expectEqual(.uncertain, report.critics[1].status);
    try testing.expectEqualStrings("completion unknown after dispatch", report.critics[1].detail);
    try testing.expectEqual(@as(u32, 2), driver.typed_requests.load(.monotonic));
    const turn = try findTurn(&inspection, critic_paths[1], "ben", 1);
    try testing.expectEqual(.uncertain, turn.final_outcome);
    try testing.expectEqual(@as(usize, 1), turn.attempts.len);
}

test "Threaded cancellation joins held critic, preserves a committed value and drains late reply bytes" {
    var threaded: Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var gate: workflow.HoldGate = .{};
    var script = try Script.init(gpa, &.{
        .{ .scope_path = "/cancel/ready", .participant = "ana", .expected_mode = .typed, .reply = .{ .ok = "{\"name\":\"committed\",\"score\":9}" } },
        .{ .scope_path = "/cancel/held", .participant = "ben", .expected_mode = .typed, .reply = .{ .ok = "{\"name\":\"too late\",\"score\":0}" }, .hold = &gate, .late_alloc_on_cancel = true },
    });
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();

    const Body = struct {
        pub const Out = Answer;
        pub fn run(_: @This(), scope: *TracedRun.Scope, i: usize, alloc: Allocator) workflow.GenerateError!workflow.TurnResult(Out) {
            const session = try scope.session("critic", drafts[i].author);
            return scope.generate(Out, session, .{ .prompt = "Rate.", .result_alloc = alloc });
        }
    };
    const Control = struct {
        const Observation = struct {
            cancelled: bool,
            held: workflow.Outcome,
            ready: Answer,
            rearmed: bool,
        };

        fn coordinate(worker_io: Io, script_driver: *TraceDriver, evidence: *workflow.Inspection, alloc: Allocator, done: *Io.Event) !Observation {
            defer done.set(worker_io);
            var execution = TracedRun.init(gpa, worker_io, script_driver, evidence, options);
            defer execution.deinit();
            var scope = try execution.rootScope("cancel");
            defer scope.deinit();
            var fan = try scope.fanOut(Body, .{}, &.{ "ready", "held" });
            defer fan.deinit();
            const outcome = try fan.slots[0].result;
            if (outcome != .ok) return error.CommittedResultLost;
            const rearmed = if (worker_io.checkCancel()) |_| false else |_| true;
            return .{
                .cancelled = fan.cancelled,
                .held = std.meta.activeTag(try fan.slots[1].result),
                .ready = .{ .name = try alloc.dupe(u8, outcome.ok.name), .score = outcome.ok.score },
                .rearmed = rearmed,
            };
        }

        fn release(worker_io: Io, held: *workflow.HoldGate, done: *const Io.Event) !void {
            defer held.open(worker_io);
            try held.cancel_observed.waitTimeout(worker_io, watchdog);
            try testing.expect(!done.isSet());
            try testing.expect(!held.release.isSet());
        }
    };

    var done: Io.Event = .unset;
    var future = try io.concurrent(Control.coordinate, .{ io, &driver, &inspection, results.allocator(), &done });
    defer {
        gate.open(io);
        _ = future.cancel(io) catch {};
    }
    try gate.entered.waitTimeout(io, watchdog);
    // Close starts only after the runtime writes the accepted slot, and this
    // signal is emitted after the native close completes.
    try driver.close_events[0].waitTimeout(io, watchdog);
    try testing.expect(!done.isSet());

    var releaser = try io.concurrent(Control.release, .{ io, &gate, &done });
    const joined = future.cancel(io);
    try releaser.await(io);
    const observed = try joined;
    try script.finish();
    try testing.expect(observed.cancelled and observed.rearmed);
    try testing.expectEqual(.cancelled, observed.held);
    try testing.expectEqualStrings("committed", observed.ready.name);
    try testing.expectEqual(@as(u32, 9), observed.ready.score);
    try testing.expect(done.isSet());
    try testing.expect(driver.close_events[1].isSet());
    try testing.expect(driver.late_bytes.load(.monotonic) > 0);
    try testing.expectEqual(@as(u32, 2), script.closeCount());
    const ready = try findTurn(&inspection, "/cancel/ready", "ana", 1);
    const held = try findTurn(&inspection, "/cancel/held", "ben", 1);
    try testing.expectEqual(.ok, ready.final_outcome);
    try testing.expectEqualStrings("{\"name\":\"committed\",\"score\":9}", ready.attempts[0].accepted_canonical_json.?);
    try testing.expectEqual(.cancelled, held.final_outcome);
    try testing.expect(held.attempts[0].rejected_raw == null and held.attempts[0].accepted_canonical_json == null);
}

test "missing, ambiguous, unused, prompt and mode mismatches identify the script step" {
    const duplicate: workflow.Expectation = .{ .scope_path = "/script", .participant = "reader", .turn = 8, .reply = .timed_out };
    const duplicates: []const workflow.Expectation = &.{ duplicate, duplicate };
    try testing.expectError(error.AmbiguousExpectation, Script.init(gpa, duplicates));
    const ambiguous = Script.findAmbiguity(duplicates).?;
    try testing.expectEqual(.ambiguous, ambiguous.kind);
    try testing.expectEqualStrings("/script", ambiguous.scope_path);
    try testing.expectEqualStrings("reader", ambiguous.participant);
    try testing.expectEqual(@as(u32, 8), ambiguous.turn);

    var script = try Script.init(gpa, &.{
        .{ .scope_path = "/script", .participant = "reader", .expected_prompt = "Exact bytes", .reply = .timed_out },
        .{ .scope_path = "/script", .participant = "reader", .turn = 2, .expected_mode = .typed, .reply = .timed_out },
        .{ .scope_path = "/script", .participant = "reader", .turn = 4, .reply = .timed_out },
    });
    defer script.deinit();
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();
    {
        var run = Run.init(gpa, testing.io, &script, &inspection, options);
        defer run.deinit();
        var scope = try run.rootScope("script");
        defer scope.deinit();
        const session = try scope.session("critic", "reader");
        for (0..3) |_| {
            const result = try scope.generateText(session, .{ .prompt = "Different bytes", .result_alloc = results.allocator() });
            try testing.expectEqual(.provider_error, std.meta.activeTag(result));
            try testing.expectEqualStrings("ScriptMismatch", result.provider_error);
        }
    }
    try testing.expectError(error.ScriptMismatch, script.finish());
    const problems = script.problems();
    const kinds = [_]@FieldType(workflow.ScriptProblem, "kind"){ .prompt_mismatch, .mode_mismatch, .missing, .unused };
    try testing.expectEqual(kinds.len, problems.len);
    for (problems, kinds, 1..) |problem, kind, turn_number| {
        try testing.expectEqual(kind, problem.kind);
        try testing.expectEqualStrings("/script", problem.scope_path);
        try testing.expectEqualStrings("reader", problem.participant);
        try testing.expectEqual(turn_number, problem.turn);
    }
    try testing.expectEqual(@as(usize, 3), inspection.turns().len);
}

test "cleanup errors survive Run teardown alongside a primary success, failure and Zig error" {
    var script = try Script.init(gpa, &.{
        .{ .scope_path = "/cleanup", .participant = "success", .reply = .{ .ok = "owned prose" }, .close_fails = true },
        .{ .scope_path = "/cleanup", .participant = "failure", .reply = .{ .provider_error = "primary failure" }, .close_fails = true },
        .{ .scope_path = "/cleanup", .participant = "resource", .reply = .{ .ok = "{\"name\":\"oom\",\"score\":1}" }, .close_fails = true },
    });
    defer script.deinit();
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();

    var text: []const u8 = undefined;
    var failure: []const u8 = undefined;
    {
        var run = Run.init(gpa, testing.io, &script, &inspection, options);
        defer run.deinit();
        var scope = try run.rootScope("cleanup");
        defer scope.deinit();
        const ask: workflow.Ask = .{ .prompt = "Run.", .result_alloc = results.allocator() };
        text = (try scope.generateText(try scope.session("critic", "success"), ask)).ok;
        failure = (try scope.generateText(try scope.session("critic", "failure"), ask)).provider_error;
        const resource_session = try scope.session("critic", "resource");
        try testing.expectError(error.OutOfMemory, scope.generate(Answer, resource_session, .{
            .prompt = "Run.",
            .result_alloc = testing.failing_allocator,
        }));
    }
    try script.finish();
    try testing.expectEqualStrings("owned prose", text);
    try testing.expectEqualStrings("primary failure", failure);
    try testing.expectEqual(@as(u32, 3), script.closeCount());
    const records = inspection.cleanupErrors();
    try testing.expectEqual(@as(usize, 3), records.len);
    for (records, [_][]const u8{ "resource", "failure", "success" }) |record, participant| {
        try testing.expectEqualStrings("/cleanup", record.scope_path);
        try testing.expectEqualStrings(participant, record.participant);
        try testing.expectEqualStrings("CloseFailed", record.err_name);
    }
}

test "foreign Run session is rejected before either driver starts or turns" {
    var source_script = try Script.init(gpa, &.{});
    defer source_script.deinit();
    var receiving_script = try Script.init(gpa, &.{});
    defer receiving_script.deinit();
    var source_driver: TraceDriver = .{ .script = &source_script };
    var receiving_driver: TraceDriver = .{ .script = &receiving_script };
    var source_inspection: workflow.Inspection = .init(gpa);
    defer source_inspection.deinit();
    var receiving_inspection: workflow.Inspection = .init(gpa);
    defer receiving_inspection.deinit();

    {
        var source = TracedRun.init(gpa, testing.io, &source_driver, &source_inspection, options);
        defer source.deinit();
        var receiving = TracedRun.init(gpa, testing.io, &receiving_driver, &receiving_inspection, options);
        defer receiving.deinit();
        // Each run's first scope receives the same numeric scope ID.
        var owner = try source.rootScope("owner");
        defer owner.deinit();
        var other = try receiving.rootScope("other");
        defer other.deinit();
        const session = try owner.session("critic", "foreign");
        try testing.expectError(error.SessionOutOfScope, other.generateText(session, .{
            .prompt = "Do not dispatch across runs.",
            .result_alloc = testing.failing_allocator,
        }));
    }
    try source_script.finish();
    try receiving_script.finish();
    try testing.expectEqual(@as(u32, 0), source_script.startCount());
    try testing.expectEqual(@as(u32, 0), receiving_script.startCount());
    try testing.expectEqual(@as(u32, 0), receiving_driver.prose_requests.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), receiving_driver.typed_requests.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), receiving_inspection.turns().len);
}

test "re-armed cancellation prevents native starts and turns on lazy and started sessions" {
    const Pending = struct {
        fn invoke(io: Io, scope: *const TracedRun.Scope, session: TracedRun.Session, gate: *workflow.HoldGate, mode: workflow.ReplyMode, alloc: Allocator) !workflow.Outcome {
            if (!gate.park(io)) return error.ExpectedCancellation;
            io.recancel();
            const ask: workflow.Ask = .{ .prompt = "Do not dispatch.", .result_alloc = alloc };
            const outcome: workflow.Outcome = switch (mode) {
                .prose => std.meta.activeTag(try scope.generateText(session, ask)),
                .typed => std.meta.activeTag(try scope.generate(Answer, session, ask)),
            };
            io.checkCancel() catch return outcome;
            return error.CancellationNotRearmed;
        }

        fn release(io: Io, gate: *workflow.HoldGate) !void {
            defer gate.open(io);
            try gate.cancel_observed.waitTimeout(io, watchdog);
        }

        fn cancelBeforeGenerate(io: Io, scope: *const TracedRun.Scope, session: TracedRun.Session, mode: workflow.ReplyMode, alloc: Allocator) !workflow.Outcome {
            var gate: workflow.HoldGate = .{};
            var future = try io.concurrent(invoke, .{ io, scope, session, &gate, mode, alloc });
            defer {
                gate.open(io);
                _ = future.cancel(io) catch {};
            }
            try gate.entered.waitTimeout(io, watchdog);
            var releaser = try io.concurrent(release, .{ io, &gate });
            const joined = future.cancel(io);
            try releaser.await(io);
            return joined;
        }
    };

    const io = testing.io;
    var script = try Script.init(gpa, &.{.{
        .scope_path = "/pending",
        .participant = "started",
        .expected_prompt = "Start normally.",
        .reply = .{ .ok = "ready" },
    }});
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();
    {
        var run = TracedRun.init(gpa, io, &driver, &inspection, options);
        defer run.deinit();
        var scope = try run.rootScope("pending");
        defer scope.deinit();
        const alloc = results.allocator();
        const lazy = try scope.session("critic", "lazy");
        for ([_]workflow.ReplyMode{ .prose, .typed }) |mode| {
            try testing.expectEqual(.cancelled, try Pending.cancelBeforeGenerate(io, &scope, lazy, mode, alloc));
        }
        try testing.expectEqual(@as(u32, 0), script.startCount());
        try testing.expectEqual(@as(u32, 0), driver.prose_requests.load(.monotonic));
        try testing.expectEqual(@as(u32, 0), driver.typed_requests.load(.monotonic));

        const started = try scope.session("critic", "started");
        const first = try scope.generateText(started, .{ .prompt = "Start normally.", .result_alloc = alloc });
        try testing.expectEqualStrings("ready", first.ok);
        try testing.expectEqual(.cancelled, try Pending.cancelBeforeGenerate(io, &scope, started, .typed, alloc));
    }
    try script.finish();
    try testing.expectEqual(@as(u32, 1), script.startCount());
    try testing.expectEqual(@as(u32, 1), script.closeCount());
    try testing.expectEqual(@as(u32, 1), driver.prose_requests.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), driver.typed_requests.load(.monotonic));
}

test "codec resource error during repair preserves rejected raw bytes and evidence for both attempts" {
    const malformed = "{\"name\":17,\"score\":1}";
    const valid = "{\"name\":\"requires result allocation\",\"score\":1}";
    var script = try Script.init(gpa, &.{
        .{ .scope_path = "/resource-repair", .participant = "reader", .reply = .{ .ok = malformed } },
        .{ .scope_path = "/resource-repair", .participant = "reader", .turn = 2, .reply = .{ .ok = valid } },
    });
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    {
        var run = TracedRun.init(gpa, testing.io, &driver, &inspection, options);
        defer run.deinit();
        var scope = try run.rootScope("resource-repair");
        defer scope.deinit();
        const session = try scope.session("critic", "reader");
        try testing.expectError(error.OutOfMemory, scope.generate(Answer, session, .{
            .prompt = "Rate the plan.",
            .result_alloc = testing.failing_allocator,
            .max_corrections = 2,
        }));
    }
    try script.finish();
    try testing.expectEqual(@as(u32, 2), driver.typed_requests.load(.monotonic));
    const turn = try findTurn(&inspection, "/resource-repair", "reader", 1);
    try testing.expectEqual(@as(usize, 2), turn.attempts.len);
    const wire = turn.attempts[0];
    try testing.expectEqualStrings(malformed, wire.rejected_raw.?);
    try testing.expectEqual(codec.Reason.Syntax, wire.wire_diag.?.reason);
    try testing.expectEqualStrings("$.name", wire.wire_diag.?.path);
    const resource = turn.attempts[1];
    try testing.expectEqual(@as(u32, 2), resource.turn);
    try testing.expect(resource.wire_diag == null);
    try testing.expect(std.mem.indexOf(u8, resource.error_message orelse "", "OutOfMemory") != null);
}

test "non-continuable malformed reply is a wire failure with zero corrections" {
    const raw = "{\"name\":17,\"score\":1}";
    var script = try Script.init(gpa, &.{.{
        .scope_path = "/terminal-wire",
        .participant = "reader",
        .reply = .{ .ok = raw },
        .continuable = false,
    }});
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();
    const result = blk: {
        var run = TracedRun.init(gpa, testing.io, &driver, &inspection, options);
        defer run.deinit();
        var scope = try run.rootScope("terminal-wire");
        defer scope.deinit();
        const session = try scope.session("critic", "reader");
        break :blk try scope.generate(Answer, session, .{
            .prompt = "Rate the plan.",
            .result_alloc = results.allocator(),
            .max_corrections = 2,
        });
    };
    try script.finish();
    try testing.expectEqual(.invalid_output, std.meta.activeTag(result));
    try testing.expectEqual(.wire, result.invalid_output.kind);
    try testing.expectEqual(@as(u8, 1), result.invalid_output.attempts);
    try testing.expectEqual(@as(u32, 1), driver.typed_requests.load(.monotonic));
    const turn = try findTurn(&inspection, "/terminal-wire", "reader", 1);
    try testing.expectEqual(@as(usize, 1), turn.attempts.len);
    try testing.expectEqualStrings(raw, turn.attempts[0].rejected_raw.?);
}

test "bounded close deadline records CloseTimedOut without hanging or hiding primary result" {
    var script = try Script.init(gpa, &.{.{
        .scope_path = "/bounded-close",
        .participant = "reader",
        .reply = .{ .ok = "{\"name\":\"ok\",\"score\":5}" },
    }});
    defer script.deinit();
    var driver: TraceDriver = .{ .script = &script };
    var inspection: workflow.Inspection = .init(gpa);
    defer inspection.deinit();
    var results: std.heap.ArenaAllocator = .init(gpa);
    defer results.deinit();

    const result = blk: {
        var run = TracedRun.init(gpa, testing.io, &driver, &inspection, .{
            .bindings = options.bindings,
            .close_timeout = .zero,
        });
        defer run.deinit();
        var scope = try run.rootScope("bounded-close");
        defer scope.deinit();
        const session = try scope.session("critic", "reader");
        break :blk try scope.generate(Answer, session, .{
            .prompt = "Rate the plan.",
            .result_alloc = results.allocator(),
        });
    };

    try script.finish();
    try testing.expectEqualStrings("ok", result.ok.name);
    try testing.expectEqual(@as(u32, 5), result.ok.score);
    try testing.expectEqual(@as(usize, 1), inspection.cleanupErrors().len);
    const cleanup = inspection.cleanupErrors()[0];
    try testing.expectEqualStrings("/bounded-close", cleanup.scope_path);
    try testing.expectEqualStrings("reader", cleanup.participant);
    try testing.expectEqualStrings("CloseTimedOut", cleanup.err_name);
}
