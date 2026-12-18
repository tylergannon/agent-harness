const std = @import("std");
const workflow = @import("workflow");
const codec = @import("codec");

pub const Draft = struct { author: []const u8, text: []const u8 };
pub const SprintInput = struct { intent: []const u8, drafts: []const Draft, max_corrections: u8 = 1 };
pub const PeerReview = struct { author: []const u8, keep: []const u8, fix: []const u8 };
pub const Review = struct { per_draft: []const PeerReview };
pub const Recommendation = struct { title: []const u8, summary: []const u8, priorities: []const []const u8 };

pub const Status = enum { ok, invalid_output, provider_error, cancelled, timed_out, uncertain, local_error };
pub const CriticOutcome = struct {
    author: []const u8,
    status: Status,
    detail: []const u8 = "",
    per_draft: []const PeerReview = &.{},
};
pub const SprintReport = struct {
    status: Status,
    critics: []const CriticOutcome,
    synthesis: Synthesis = .{ .skipped = .{} },
    editor_detail: []const u8 = "",

    pub const Synthesis = union(enum) {
        skipped: struct {},
        recommendation_only: struct { recommendation: Recommendation },
        complete: struct { recommendation: Recommendation, brief: []const u8 },
    };
};

pub const CoverageCheck = struct {
    expected_authors: []const []const u8,

    pub fn check(self: CoverageCheck, value: *const Review, alloc: std.mem.Allocator) std.mem.Allocator.Error!?[]const u8 {
        var explanation: std.Io.Writer.Allocating = .init(alloc);
        defer explanation.deinit();

        for (self.expected_authors) |author| {
            if (!hasReview(value.per_draft, author)) try addIssue(&explanation, "missing", author);
        }
        for (value.per_draft, 0..) |peer, i| {
            if (hasReview(value.per_draft[0..i], peer.author)) continue;
            if (hasReview(value.per_draft[i + 1 ..], peer.author)) try addIssue(&explanation, "duplicate", peer.author);
            for (self.expected_authors) |author| {
                if (std.mem.eql(u8, author, peer.author)) break;
            } else try addIssue(&explanation, "unexpected", peer.author);
        }

        if (explanation.written().len == 0) return null;
        return try explanation.toOwnedSlice();
    }

    fn hasReview(reviews: []const PeerReview, author: []const u8) bool {
        for (reviews) |review| {
            if (std.mem.eql(u8, review.author, author)) return true;
        }
        return false;
    }

    fn addIssue(out: *std.Io.Writer.Allocating, kind: []const u8, author: []const u8) std.mem.Allocator.Error!void {
        if (out.written().len != 0) out.writer.writeByte(' ') catch return error.OutOfMemory;
        out.writer.print("{s}=", .{kind}) catch return error.OutOfMemory;
        std.json.Stringify.value(author, .{}, &out.writer) catch return error.OutOfMemory;
    }
};

const root_label = "sprint_review";
const editor_path = "/" ++ root_label ++ "/editor";
const review_prompt = "Review each supplied peer draft exactly once. Identify what to keep and what to fix.";
const synthesis_prompt = "Synthesize a sprint recommendation from the intent, drafts, and accepted peer reviews.";
const brief_prompt = "Write a short executive brief of the recommendation in plain prose.";

/// The returned report's slices are allocated from out_alloc. Use a report-lifetime
/// arena so codec values and all copied review data can be reclaimed together.
pub fn sprintReview(comptime Driver: type, run: *workflow.Run(Driver), input: SprintInput, out_alloc: std.mem.Allocator) !SprintReport {
    try validateDrafts(input.drafts);
    var scratch: std.heap.ArenaAllocator = .init(out_alloc);
    defer scratch.deinit();
    const alloc = scratch.allocator();

    var root_scope = try run.rootScope(root_label);
    defer root_scope.deinit();
    try root_scope.set("intent", input.intent);

    const labels = try alloc.alloc([]const u8, input.drafts.len);
    for (input.drafts, labels) |draft, *label| label.* = try std.fmt.allocPrint(alloc, "critic-{s}", .{draft.author});
    const critics = try out_alloc.alloc(CriticOutcome, input.drafts.len);
    var report: SprintReport = .{ .status = .ok, .critics = critics };
    {
        const Body = CriticBody(Driver);
        var fan = try root_scope.fanOut(Body, .{ .input = input }, labels);
        defer fan.deinit();

        if (fan.cancelled) report.status = .cancelled;
        for (fan.slots, input.drafts, critics) |slot, draft, *critic| {
            critic.* = try ownCritic(out_alloc, draft.author, slot.result);
            report.status = aggregateStatus(report.status, critic.status);
        }
    }

    if (report.status == .ok) try synthesize(Driver, &root_scope, input.drafts, &report, alloc, out_alloc);
    return report;
}

fn validateDrafts(drafts: []const Draft) !void {
    if (drafts.len < 2) return error.TooFewDrafts;
    for (drafts, 0..) |draft, i| {
        if (draft.author.len == 0 or std.mem.indexOfAny(u8, draft.author, "/\r\n") != null) return error.InvalidAuthor;
        for (drafts[0..i]) |earlier| {
            if (std.mem.eql(u8, earlier.author, draft.author)) return error.DuplicateAuthor;
        }
    }
}

fn CriticBody(comptime Driver: type) type {
    return struct {
        pub const Out = Review;
        input: SprintInput,

        pub fn run(self: @This(), scope: *workflow.Run(Driver).Scope, index: usize, result_alloc: std.mem.Allocator) workflow.GenerateError!workflow.TurnResult(Out) {
            const keys = try result_alloc.alloc([]const u8, self.input.drafts.len);
            const peers = try result_alloc.alloc([]const u8, self.input.drafts.len - 1);
            keys[0] = "intent";
            var peer_index: usize = 0;
            for (self.input.drafts, 0..) |draft, i| {
                if (i == index) continue;
                const key = try std.fmt.allocPrint(result_alloc, "draft:{s}", .{draft.author});
                try scope.set(key, draft.text);
                keys[peer_index + 1] = key;
                peers[peer_index] = draft.author;
                peer_index += 1;
            }
            const session = try scope.session("critic", self.input.drafts[index].author);
            return scope.generateChecked(Out, session, .{
                .prompt = review_prompt,
                .context_keys = keys,
                .result_alloc = result_alloc,
                .max_corrections = self.input.max_corrections,
            }, CoverageCheck{ .expected_authors = peers });
        }
    };
}

fn ownCritic(alloc: std.mem.Allocator, author: []const u8, result: workflow.GenerateError!workflow.TurnResult(Review)) !CriticOutcome {
    var critic: CriticOutcome = .{ .author = try alloc.dupe(u8, author), .status = .ok };
    const turn = result catch |err| {
        critic.status = localStatus(err);
        critic.detail = @errorName(err);
        return critic;
    };
    critic.status = turnStatus(turn);
    critic.detail = try alloc.dupe(u8, turnDetail(turn));
    if (turn == .ok) {
        const owned = try alloc.alloc(PeerReview, turn.ok.per_draft.len);
        for (turn.ok.per_draft, owned) |peer, *copy| {
            copy.* = .{
                .author = try alloc.dupe(u8, peer.author),
                .keep = try alloc.dupe(u8, peer.keep),
                .fix = try alloc.dupe(u8, peer.fix),
            };
        }
        critic.per_draft = owned;
    }
    return critic;
}

fn localStatus(err: workflow.GenerateError) Status {
    return if (err == error.Canceled) .cancelled else .local_error;
}

fn turnStatus(turn: anytype) Status {
    return switch (turn) {
        inline else => |_, tag| @field(Status, @tagName(tag)),
    };
}

fn turnDetail(turn: anytype) []const u8 {
    return switch (turn) {
        .ok => "",
        .invalid_output => |invalid| invalid.explanation,
        .provider_error, .uncertain => |message| message,
        .cancelled => "Turn cancelled",
        .timed_out => "Turn timed out",
    };
}

fn aggregateStatus(current: Status, next: Status) Status {
    if (next == .cancelled or current == .cancelled) return .cancelled;
    if (next == .uncertain or current == .uncertain) return .uncertain;
    return if (current == .ok) next else current;
}

fn encode(alloc: std.mem.Allocator, comptime T: type, value: T) ![]u8 {
    var json: std.Io.Writer.Allocating = .init(alloc);
    defer json.deinit();
    try codec.Codec(T).encode(&json.writer, value);
    return json.toOwnedSlice();
}

fn synthesize(comptime Driver: type, root_scope: *workflow.Run(Driver).Scope, drafts: []const Draft, report: *SprintReport, scratch: std.mem.Allocator, out_alloc: std.mem.Allocator) !void {
    var editor = try root_scope.child("editor");
    defer editor.deinit();

    const keys = try scratch.alloc([]const u8, 1 + 2 * drafts.len);
    keys[0] = "intent";
    for (drafts, report.critics, 0..) |draft, critic, i| {
        const draft_key = try std.fmt.allocPrint(scratch, "draft:{s}", .{draft.author});
        const review_key = try std.fmt.allocPrint(scratch, "review:{s}", .{critic.author});
        try editor.set(draft_key, draft.text);
        try editor.set(review_key, try encode(scratch, Review, .{ .per_draft = critic.per_draft }));
        keys[1 + i] = draft_key;
        keys[1 + drafts.len + i] = review_key;
    }

    const session = try editor.session("editor", "editor");
    const recommendation_turn = editor.generate(Recommendation, session, .{
        .prompt = synthesis_prompt,
        .context_keys = keys,
        .result_alloc = out_alloc,
    }) catch |err| {
        report.status = localStatus(err);
        report.editor_detail = @errorName(err);
        return;
    };
    if (recommendation_turn != .ok) {
        report.status = turnStatus(recommendation_turn);
        report.editor_detail = turnDetail(recommendation_turn);
        return;
    }

    const recommendation = recommendation_turn.ok;
    report.synthesis = .{ .recommendation_only = .{ .recommendation = recommendation } };
    try editor.set("recommendation", try encode(scratch, Recommendation, recommendation));
    const brief_turn = editor.generateText(session, .{
        .prompt = brief_prompt,
        .context_keys = &.{"recommendation"},
        .result_alloc = out_alloc,
    }) catch |err| {
        report.status = localStatus(err);
        report.editor_detail = @errorName(err);
        return;
    };
    report.status = turnStatus(brief_turn);
    report.editor_detail = turnDetail(brief_turn);
    if (brief_turn == .ok) report.synthesis = .{ .complete = .{ .recommendation = recommendation, .brief = brief_turn.ok } };
}

const Scenario = enum {
    @"two-author",
    @"three-author",
    repair,
    @"plain-prose",
    @"coverage-reject",
    @"critic-failures",
    uncertain,

    fn expectedStatus(self: Scenario) Status {
        return switch (self) {
            .@"coverage-reject" => .invalid_output,
            .@"critic-failures" => .provider_error,
            .uncertain => .uncertain,
            else => .ok,
        };
    }
};

const fixture_intent = "Ship the offline workflow rehearsal with deterministic evidence and clean cancellation.";
const alpha_draft: Draft = .{ .author = "alpha", .text = "Start with typed reviews and compiler qualification." };
const beta_draft: Draft = .{ .author = "beta", .text = "Build the scripted driver and prove cleanup under cancellation." };
const gamma_draft: Draft = .{ .author = "gamma", .text = "Keep a compiled example and inspect rejected attempts." };
const two_drafts: []const Draft = &.{ alpha_draft, beta_draft };
const three_drafts: []const Draft = &.{ alpha_draft, beta_draft, gamma_draft };

const intent_section = "\n\n## intent\n\n" ++ fixture_intent;
const alpha_section = "\n\n## draft:alpha\n\n" ++ alpha_draft.text;
const beta_section = "\n\n## draft:beta\n\n" ++ beta_draft.text;
const gamma_section = "\n\n## draft:gamma\n\n" ++ gamma_draft.text;
const about_alpha = "{\"author\":\"alpha\",\"keep\":\"typed review\",\"fix\":\"name both build modes\"}";
const about_beta = "{\"author\":\"beta\",\"keep\":\"hold gate\",\"fix\":\"check late allocations\"}";
const about_gamma = "{\"author\":\"gamma\",\"keep\":\"compiled example\",\"fix\":\"include a rejection scenario\"}";

const two_critics: []const workflow.Expectation = &.{
    .{ .scope_path = "/sprint_review/critic-alpha", .participant = "alpha", .expected_mode = .typed, .expected_prompt = review_prompt ++ intent_section ++ beta_section, .reply = .{ .ok = "{\"per_draft\":[" ++ about_beta ++ "]}" } },
    .{ .scope_path = "/sprint_review/critic-beta", .participant = "beta", .expected_mode = .typed, .expected_prompt = review_prompt ++ intent_section ++ alpha_section, .reply = .{ .ok = "{\"per_draft\":[" ++ about_alpha ++ "]}" } },
};
const three_critics: []const workflow.Expectation = &.{
    .{ .scope_path = "/sprint_review/critic-alpha", .participant = "alpha", .expected_mode = .typed, .expected_prompt = review_prompt ++ intent_section ++ beta_section ++ gamma_section, .reply = .{ .ok = "{\"per_draft\":[" ++ about_beta ++ "," ++ about_gamma ++ "]}" } },
    .{ .scope_path = "/sprint_review/critic-beta", .participant = "beta", .expected_mode = .typed, .expected_prompt = review_prompt ++ intent_section ++ alpha_section ++ gamma_section, .reply = .{ .ok = "{\"per_draft\":[" ++ about_alpha ++ "," ++ about_gamma ++ "]}" } },
    .{ .scope_path = "/sprint_review/critic-gamma", .participant = "gamma", .expected_mode = .typed, .expected_prompt = review_prompt ++ intent_section ++ alpha_section ++ beta_section, .reply = .{ .ok = "{\"per_draft\":[" ++ about_alpha ++ "," ++ about_beta ++ "]}" } },
};

const malformed_review = "{\"per_draft\": [";
const recommendation_json =
    \\{"title":"Qualify the offline rehearsal","summary":"Ship typed review and cancellation evidence together.","priorities":["Inspect peer coverage","Run Debug and ReleaseSafe"]}
;
const ordinary_brief = "Qualify the offline rehearsal in both build modes and inspect every peer review.";
const literal_brief = "  Keep the review focused.\nThen qualify the release.\n";

fn scenarioScript(alloc: std.mem.Allocator, scenario: Scenario, drafts: []const Draft, critic_fixtures: []const workflow.Expectation, expected_brief: []const u8) ![]const workflow.Expectation {
    var script: std.ArrayList(workflow.Expectation) = .empty;
    errdefer script.deinit(alloc);
    try script.appendSlice(alloc, critic_fixtures);

    switch (scenario) {
        .repair => {
            var correction = script.items[0];
            correction.turn = 2;
            correction.expected_prompt = null;
            script.items[0].reply = .{ .ok = malformed_review };
            try script.append(alloc, correction);
        },
        .@"coverage-reject" => script.items[0].reply = .{ .ok = "{\"per_draft\":[" ++ about_beta ++ "," ++ about_beta ++ "," ++
            "{\"author\":\"outsider\",\"keep\":\"scope\",\"fix\":\"identify reviewer\"}]}" },
        .@"critic-failures" => {
            script.items[0].reply = .{ .provider_error = "alpha fixture provider failure" };
            script.items[1].reply = .timed_out;
        },
        .uncertain => script.items[0].reply = .{ .uncertain = "alpha delivery could not be confirmed" },
        else => {},
    }
    if (scenario.expectedStatus() == .ok) {
        var editor_prompt: std.Io.Writer.Allocating = .init(alloc);
        defer editor_prompt.deinit();
        try editor_prompt.writer.writeAll(synthesis_prompt ++ intent_section);
        for (drafts) |draft| try editor_prompt.writer.print("\n\n## draft:{s}\n\n{s}", .{ draft.author, draft.text });
        for (critic_fixtures) |critic| {
            try editor_prompt.writer.print("\n\n## review:{s}\n\n{s}", .{ critic.participant, critic.reply.ok });
        }
        const expected_prompt = try editor_prompt.toOwnedSlice();
        errdefer alloc.free(expected_prompt);
        try script.appendSlice(alloc, &.{
            .{ .scope_path = editor_path, .participant = "editor", .expected_mode = .typed, .expected_prompt = expected_prompt, .reply = .{ .ok = recommendation_json } },
            .{ .scope_path = editor_path, .participant = "editor", .turn = 2, .expected_mode = .prose, .expected_prompt = brief_prompt ++ "\n\n## recommendation\n\n" ++ recommendation_json, .reply = .{ .ok = expected_brief } },
        });
    }
    return script.toOwnedSlice(alloc);
}

fn parseScenario(args: []const [:0]const u8) !Scenario {
    const name = switch (args.len) {
        1 => return .@"two-author",
        2 => args[1],
        3 => if (std.mem.eql(u8, args[1], "--scenario")) args[2] else return error.InvalidArguments,
        else => return error.InvalidArguments,
    };
    return std.meta.stringToEnum(Scenario, name) orelse error.UnknownScenario;
}

pub fn main(init: std.process.Init) !u8 {
    var debug: std.heap.DebugAllocator(.{ .thread_safe = true, .safety = true }) = .init;
    defer if (debug.deinit() != .ok) @panic("sprint review leaked memory");
    const gpa = debug.allocator();
    var threaded: std.Io.Threaded = .init(gpa, .{});
    defer threaded.deinit();
    const io = threaded.io();
    var result_arena: std.heap.ArenaAllocator = .init(gpa);
    defer result_arena.deinit();
    const alloc = result_arena.allocator();

    const scenario = try parseScenario(try init.minimal.args.toSlice(alloc));
    const use_three = scenario == .@"three-author" or scenario == .@"coverage-reject";
    const drafts = if (use_three) three_drafts else two_drafts;
    const fixtures = if (use_three) three_critics else two_critics;
    const expected_brief = if (scenario == .@"plain-prose") literal_brief else ordinary_brief;
    const expectations = try scenarioScript(alloc, scenario, drafts, fixtures, expected_brief);

    var inspection = workflow.Inspection.init(gpa);
    defer inspection.deinit();
    var driver = workflow.ScriptDriver.init(gpa, expectations) catch |err| switch (err) {
        error.AmbiguousExpectation => {
            const problem = workflow.ScriptDriver.findAmbiguity(expectations).?;
            std.log.err("ambiguous expectation scope={s} participant={s} turn={d}", .{
                problem.scope_path, problem.participant, problem.turn,
            });
            return err;
        },
        error.OutOfMemory => return err,
    };
    defer driver.deinit();
    const report = blk: {
        var run = workflow.Run(workflow.ScriptDriver).init(gpa, io, &driver, &inspection, .{
            .bindings = &.{ .{ .role = "critic" }, .{ .role = "editor" } },
        });
        defer run.deinit();
        break :blk try sprintReview(workflow.ScriptDriver, &run, .{ .intent = fixture_intent, .drafts = drafts }, alloc);
    };

    const script_result = driver.finish();
    const editor_started = inspection.findTurn(editor_path, "editor") != null;
    var buffer: [4096]u8 = undefined;
    var stdout = std.Io.File.stdout().writerStreaming(io, &buffer);
    const writer = &stdout.interface;
    try writer.print("SCENARIO={s} STATUS={s} CRITICS={d} EDITOR_STARTS={d} STARTS={d} CLOSES={d}\n", .{
        @tagName(scenario), @tagName(report.status), report.critics.len, @intFromBool(editor_started), driver.startCount(), driver.closeCount(),
    });
    try writeResults(writer, report);
    try inspection.writeReport(gpa, writer);
    for (fixtures) |fixture| {
        const turn = inspection.findTurn(fixture.scope_path, fixture.participant) orelse continue;
        try writeAttemptBytes(writer, turn);
    }
    for (inspection.turns()) |*turn| {
        if (std.mem.eql(u8, turn.scope_path, editor_path)) try writeAttemptBytes(writer, turn);
    }
    for (driver.problems()) |problem| {
        try writer.print("SCRIPT_PROBLEM={s} scope={s} participant={s} turn={d}\n", .{
            @tagName(problem.kind), problem.scope_path, problem.participant, problem.turn,
        });
    }
    try writer.flush();

    try script_result;
    try verifyScenario(scenario, report, &driver, &inspection, editor_started, expected_brief);
    return if (report.status == .ok) 0 else 1;
}

fn writeAttemptBytes(writer: *std.Io.Writer, turn: *const workflow.TurnEvidence) !void {
    for (turn.attempts) |attempt| {
        try writer.print("PROMPT participant={s} turn={d} bytes=", .{ turn.participant, attempt.turn });
        try std.json.Stringify.value(attempt.prompt, .{}, writer);
        try writer.writeByte('\n');
        if (attempt.rejected_raw) |raw| {
            try writer.print("REJECTED_RAW participant={s} turn={d} bytes=", .{ turn.participant, attempt.turn });
            try std.json.Stringify.value(raw, .{}, writer);
            try writer.writeByte('\n');
        }
    }
}

fn writeResults(writer: *std.Io.Writer, report: SprintReport) !void {
    for (report.critics) |critic| {
        try writer.print("CRITIC={s} STATUS={s}", .{ critic.author, @tagName(critic.status) });
        if (critic.detail.len != 0) try writer.print(" DETAIL={s}", .{critic.detail});
        try writer.writeByte('\n');
    }
    if (report.editor_detail.len != 0) try writer.print("EDITOR_DETAIL={s}\n", .{report.editor_detail});
    const recommendation = switch (report.synthesis) {
        .skipped => return,
        .recommendation_only => |partial| partial.recommendation,
        .complete => |complete| complete.recommendation,
    };
    try writer.writeAll("RECOMMENDATION=");
    try codec.Codec(Recommendation).encode(writer, recommendation);
    try writer.writeByte('\n');
    if (report.synthesis == .complete) {
        try writer.writeAll("BRIEF=");
        try std.json.Stringify.value(report.synthesis.complete.brief, .{}, writer);
        try writer.writeByte('\n');
    }
}

fn verifyScenario(scenario: Scenario, report: SprintReport, driver: *const workflow.ScriptDriver, inspection: *const workflow.Inspection, editor_started: bool, expected_brief: []const u8) !void {
    if (report.status != scenario.expectedStatus()) return error.UnexpectedScenarioOutcome;
    const expected_starts = report.critics.len + @intFromBool(report.status == .ok);
    if (driver.startCount() != expected_starts or driver.closeCount() != expected_starts or inspection.cleanupErrors().len != 0)
        return error.UnexpectedSessionLifecycle;
    if (editor_started != (report.status == .ok)) return error.UnexpectedEditorDispatch;
    if (report.status == .ok) {
        if (report.synthesis != .complete or !std.mem.eql(u8, report.synthesis.complete.brief, expected_brief))
            return error.UnexpectedProse;
    }

    const alpha = inspection.findTurn("/sprint_review/critic-alpha", "alpha") orelse return error.MissingCriticEvidence;
    if (alpha.attempts.len != @as(usize, if (scenario == .repair) 2 else 1)) return error.UnexpectedAttemptCount;
    const first = alpha.attempts[0];
    switch (scenario) {
        .repair => {
            if (first.wire_diag == null or !std.mem.eql(u8, first.rejected_raw orelse "", malformed_review))
                return error.MissingWireEvidence;
            if (alpha.attempts[1].outcome != .ok or alpha.attempts[1].rejected_raw != null) return error.UnexpectedRepairOutcome;
        },
        .@"coverage-reject" => {
            const detail = first.coverage_explanation orelse return error.MissingCoverageEvidence;
            for ([_][]const u8{ "missing=\"gamma\"", "duplicate=\"beta\"", "unexpected=\"outsider\"" }) |issue| {
                if (std.mem.indexOf(u8, detail, issue) == null) return error.MissingCoverageEvidence;
            }
            if (first.rejected_raw == null or first.wire_diag != null) return error.MissingCoverageEvidence;
        },
        .@"critic-failures" => {
            if (report.critics[0].status != .provider_error or report.critics[1].status != .timed_out)
                return error.MissingCriticFailures;
        },
        .uncertain => if (first.outcome != .uncertain or report.critics[1].status != .ok) return error.UnexpectedScenarioOutcome,
        else => {},
    }
}

test "coverage reports every discrepancy and accepts exactly one review per peer in any order" {
    const keep = "scope";
    const fix = "details";
    const b: PeerReview = .{ .author = "beta", .keep = keep, .fix = fix };
    const g: PeerReview = .{ .author = "gamma", .keep = keep, .fix = fix };
    const x: PeerReview = .{ .author = "outsider", .keep = keep, .fix = fix };
    const check: CoverageCheck = .{ .expected_authors = &.{ "beta", "gamma", "delta" } };

    const explanation = (try check.check(&.{ .per_draft = &.{ b, b, x, x } }, std.testing.allocator)).?;
    defer std.testing.allocator.free(explanation);
    try std.testing.expectEqualStrings(
        "missing=\"gamma\" missing=\"delta\" duplicate=\"beta\" duplicate=\"outsider\" unexpected=\"outsider\"",
        explanation,
    );
    const two_peers: CoverageCheck = .{ .expected_authors = &.{ "beta", "gamma" } };
    try std.testing.expect((try two_peers.check(&.{ .per_draft = &.{ g, b } }, std.testing.failing_allocator)) == null);
}

test "cancellation takes precedence over uncertain delivery in the summary" {
    try std.testing.expectEqual(.cancelled, aggregateStatus(.uncertain, .cancelled));
    try std.testing.expectEqual(.cancelled, aggregateStatus(.cancelled, .uncertain));
}
