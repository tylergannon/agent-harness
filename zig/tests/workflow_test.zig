//! `Workflow` proving matrix: `TapeDriver` adversarial cases, `RecordDriver` composition, and a
//! `LiveDriver` warm conversation over `fake-codex`.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const codec = @import("codec");
const build_options = @import("build_options");

const wf = agent.workflow;
const TapeDriver = agent.TapeDriver;
const Tape = agent.Workflow(TapeDriver);

const roles = [_]agent.RoleEntry{
    .{ .role = "writer", .binding = .{ .model = "tape-model", .access = .@"read-only" } },
    .{ .role = "critic", .binding = .{ .model = "tape-model", .access = .@"read-only" } },
};

const Reply = struct { ok: bool, note: []const u8 };
const good_reply = "{\"ok\":true,\"note\":\"fine\"}";
const bad_reply = "{\"ok\":true}";
const follow_up_prefix = "Your previous JSON response failed schema validation at ";

/// Temporary evidence directory plus a `TapeDriver` and a `Run` over it.
const Fixture = struct {
    tmp: testing.TmpDir,
    dir: [:0]u8,
    tape: TapeDriver,
    run: Tape.Run,

    /// Initializes in place: `run` keeps a pointer to `tape`.
    fn init(self: *Fixture, steps: []const agent.TapeStep, overrides: struct { max_prompt_bytes: usize = 1024 * 1024, close_timeout_ms: u64 = 15_000 }) !void {
        const io = testing.io;
        const gpa = testing.allocator;
        self.tmp = testing.tmpDir(.{});
        errdefer self.tmp.cleanup();
        self.dir = try self.tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(self.dir);
        self.tape = try TapeDriver.init(gpa, steps);
        errdefer self.tape.deinit();
        self.run = try Tape.Run.init(gpa, io, &self.tape, .{
            .evidence_dir = self.dir,
            .workdir = self.dir,
            .roles = &roles,
            .max_prompt_bytes = overrides.max_prompt_bytes,
            .close_timeout_ms = overrides.close_timeout_ms,
        });
    }

    fn deinit(self: *Fixture) void {
        self.run.deinit();
        self.tape.deinit();
        testing.allocator.free(self.dir);
        self.tmp.cleanup();
    }

    /// Current on-disk `run.jsonl`; caller frees.
    fn journal(self: *const Fixture) ![]u8 {
        return self.tmp.dir.readFileAlloc(testing.io, wf.journal.file_name, testing.allocator, .limited(1024 * 1024));
    }

    /// Decode every complete row and check the exact sequence, including any injected gaps.
    fn rows(self: *const Fixture, arena: std.mem.Allocator, seqs: ?[]const u64) ![]const wf.journal.Row {
        const bytes = try self.journal();
        defer testing.allocator.free(bytes);
        try testing.expect(bytes.len != 0 and bytes[bytes.len - 1] == '\n');
        const decoded = try arena.alloc(wf.journal.Row, std.mem.countScalar(u8, bytes, '\n'));
        if (seqs) |expected| try testing.expectEqual(expected.len, decoded.len);
        const C = codec.Codec(wf.journal.Row);
        var ws = codec.ExpandableWorkspace(C.Workspace.Cell).init(testing.allocator);
        defer ws.deinit();
        var lines = std.mem.splitScalar(u8, bytes[0 .. bytes.len - 1], '\n');
        for (decoded, 0..) |*row, i| {
            row.* = try C.decodeWithWorkspace(arena, &ws, lines.next().?, null);
            try testing.expectEqual(if (seqs) |ids| ids[i] else i, row.seq);
            try testing.expectEqual(20, row.ts.len);
        }
        try testing.expect(lines.next() == null);
        return decoded;
    }

    fn expectJournalCount(self: *const Fixture, needle: []const u8, want: usize) !void {
        const bytes = try self.journal();
        defer testing.allocator.free(bytes);
        try testing.expectEqual(want, std.mem.count(u8, bytes, needle));
    }
};

test "workflow case 1: wire repair 1->2 sends a concise follow-up and keeps the logical generation" {
    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .output = bad_reply }, .{ .output = good_reply } }, .{});
    defer fx.deinit();

    const root = fx.run.root();
    try root.set("topic", "BASE-CONTEXT");
    const sess = try root.session("writer");
    var detail: wf.TurnDetail = .{};
    const reply = try sess.generate(Reply, root, "BASE-PROMPT", .{ .detail_out = &detail });

    try testing.expect(reply.ok);
    try testing.expectEqualStrings("fine", reply.note);
    try testing.expectEqual(@as(u32, 1), detail.generation);
    try testing.expectEqual(@as(u32, 2), detail.attempts);
    try testing.expectEqual(wf.TurnEnd.completed, detail.outcome);

    const reqs = fx.tape.requests();
    try testing.expectEqual(@as(usize, 2), reqs.len);
    try testing.expectEqualStrings("BASE-PROMPT\n\n## topic\n\nBASE-CONTEXT", reqs[0].prompt);
    try testing.expect(reqs[0].typed and reqs[1].typed);
    try testing.expectEqual(@as(u32, 2), reqs[1].turn);
    try testing.expect(std.mem.startsWith(u8, reqs[1].prompt, follow_up_prefix));
    try testing.expect(std.mem.indexOf(u8, reqs[1].prompt, "MissingKey") != null);
    try testing.expect(std.mem.indexOf(u8, reqs[1].prompt, "BASE-") == null);

    try fx.expectJournalCount("\"type\":\"turn_attempt_rejected\"", 1);
    try fx.expectJournalCount("\"generation\":1,\"attempt\":2},\"typed\":true", 1);
    try fx.expectJournalCount("\"generation\":2", 0);
    try fx.expectJournalCount("\"type\":\"turn_ended\"", 1);
}

test "workflow case 2: wire repair stops at the attempt cap with a populated detail" {
    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .output = bad_reply }, .{ .output = bad_reply }, .{ .output = bad_reply }, .{ .output = good_reply } }, .{});
    defer fx.deinit();

    const root = fx.run.root();
    const sess = try root.session("writer");
    var detail: wf.TurnDetail = .{};
    try testing.expectError(error.InvalidOutput, sess.generate(Reply, root, "go", .{ .detail_out = &detail }));

    try testing.expectEqual(@as(usize, 3), fx.tape.requests().len);
    try testing.expectEqual(@as(u32, 3), detail.attempts);
    try testing.expectEqual(wf.TurnEnd.invalid_output, detail.outcome);
    try testing.expectEqual(codec.Reason.MissingKey, detail.diagnostic.?.reason);
    try testing.expect(detail.reason != null);
    try fx.expectJournalCount("\"type\":\"turn_attempt_rejected\"", 3);
    try fx.expectJournalCount("\"outcome\":\"invalid_output\"", 1);

    // A non-continuable session is never repaired, and the session stays usable afterwards.
    var fx2: Fixture = undefined;
    try fx2.init(&.{ .{ .output = bad_reply, .continuable = false }, .{ .output = good_reply } }, .{});
    defer fx2.deinit();
    const sess2 = try fx2.run.root().session("writer");
    try testing.expectError(error.InvalidOutput, sess2.generate(Reply, fx2.run.root(), "go", .{}));
    try testing.expectEqual(@as(usize, 1), fx2.tape.requests().len);
    try testing.expect((try sess2.generate(Reply, fx2.run.root(), "again", .{})).ok);
}

test "workflow case 3: codec.ResourceError aborts immediately with zero repair attempts" {
    const DeepNode = struct { children: []const @This() = &.{} };
    const gpa = testing.allocator;
    var deep: std.ArrayList(u8) = .empty;
    defer deep.deinit(gpa);
    for (0..codec.max_depth + 4) |_| try deep.appendSlice(gpa, "{\"children\":[");
    for (0..codec.max_depth + 4) |_| try deep.appendSlice(gpa, "]}");

    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .output = deep.items }, .{ .output = "{}" } }, .{});
    defer fx.deinit();

    const root = fx.run.root();
    const sess = try root.session("writer");
    var detail: wf.TurnDetail = .{};
    try testing.expectError(error.DepthLimit, sess.generate(DeepNode, root, "tree", .{ .detail_out = &detail }));

    try testing.expectEqual(@as(usize, 1), fx.tape.requests().len);
    try testing.expect(fx.tape.requests()[0].outcome == null);
    try testing.expectEqual(wf.TurnEnd.resource_error, detail.outcome);
    try testing.expect(detail.diagnostic == null);
    try fx.expectJournalCount("\"outcome\":\"resource_error\"", 1);
    try fx.expectJournalCount("\"type\":\"turn_attempt_rejected\"", 0);
}

test "workflow case 4: uncertain is never retried and poisons the session" {
    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .kind = .uncertain, .output = "delivery unknown" }, .{ .output = good_reply } }, .{});
    defer fx.deinit();

    const root = fx.run.root();
    const sess = try root.session("writer");
    var detail: wf.TurnDetail = .{};
    try testing.expectError(error.TurnUncertain, sess.generate(Reply, root, "go", .{ .detail_out = &detail }));
    try testing.expectEqualStrings("delivery unknown", detail.reason.?);
    try testing.expectError(error.SessionUncertain, sess.generate(Reply, root, "again", .{}));
    try testing.expectError(error.SessionUncertain, sess.prompt(root, "again", .{}));
    try testing.expectEqual(@as(usize, 1), fx.tape.requests().len);
}

test "workflow cases 5+6: tombstoned scope and session misuse fail pre-dispatch" {
    var fx: Fixture = undefined;
    try fx.init(&.{.{ .output = "never used" }}, .{});
    defer fx.deinit();

    const root = fx.run.root();
    const outer_sess = try root.session("writer");
    const a = try root.child("a");
    const a_sess = try a.session("writer");
    const b = try root.child("b");

    // Cross-subtree: a session owned by `a` is unreachable from sibling `b` and from `root`.
    try testing.expectError(error.SessionOutOfScope, a_sess.prompt(b, "x", .{}));
    try testing.expectError(error.SessionOutOfScope, a_sess.prompt(root, "x", .{}));

    a.end();
    a.end(); // idempotent
    try testing.expectEqualStrings("root/a.1", a.path());
    try testing.expectError(error.ScopeEnded, a.set("k", "v"));
    try testing.expectError(error.ScopeEnded, a.child("c"));
    try testing.expectError(error.ScopeEnded, a.session("writer"));
    try testing.expectError(error.ScopeEnded, a.allocator());
    try testing.expectError(error.ScopeEnded, a_sess.prompt(a, "x", .{}));
    try testing.expectError(error.ScopeEnded, outer_sess.prompt(a, "x", .{}));
    // The owner ended, so its session is closed when addressed from a live scope.
    try testing.expectError(error.SessionClosed, a_sess.prompt(b, "x", .{}));
    try testing.expectError(error.SessionClosed, a_sess.generate(Reply, root, "x", .{}));

    b.end();
    fx.run.finish();
    try testing.expectError(error.ScopeEnded, outer_sess.prompt(root, "x", .{}));
    try testing.expectEqual(@as(usize, 0), fx.tape.requests().len);
    try testing.expectEqual(@as(usize, 0), fx.tape.closes.items.len);
}

test "workflow case 7: PromptTooLarge is rejected before any driver work" {
    var fx: Fixture = undefined;
    try fx.init(&.{.{ .output = "ok" }}, .{ .max_prompt_bytes = 64 });
    defer fx.deinit();

    const root = fx.run.root();
    try root.set("big", &@as([100]u8, @splat('x')));
    const sess = try root.session("writer");
    try testing.expectError(error.PromptTooLarge, sess.prompt(root, "short", .{}));
    try testing.expectError(error.PromptTooLarge, sess.generate(Reply, root, "short", .{}));
    try testing.expectEqual(@as(usize, 0), fx.tape.requests().len);
    // The rejection left the session usable: a narrowed context fits.
    try testing.expectEqualStrings("ok", try sess.prompt(root, "short", .{ .context = .none }));
    try fx.expectJournalCount("\"type\":\"turn_started\"", 1);
}

test "workflow cases 8+9: InvalidRole, duplicate/unknown keys, bad names, and ScopeBusy" {
    var fx: Fixture = undefined;
    try fx.init(&.{}, .{});
    defer fx.deinit();

    const root = fx.run.root();
    try testing.expectError(error.InvalidRole, root.session("nobody"));
    try root.set("k", "v");
    try testing.expectError(error.DuplicateContextKey, root.set("k", "other"));
    try testing.expectError(error.InvalidContextKey, root.set("  ", "v"));
    try testing.expectError(error.InvalidScopeName, root.child(""));
    try testing.expectError(error.InvalidScopeName, root.child("a/b"));

    const sess = try root.session("writer");
    try testing.expectError(error.UnknownContextKey, sess.prompt(root, "x", .{ .context = .{ .only = &.{ "k", "missing" } } }));

    const kid = try root.child("kid");
    try testing.expectError(error.ScopeBusy, root.set("late", "v"));
    try testing.expectError(error.ScopeBusy, root.setJson(u32, "late", 7));
    kid.end();
    try root.set("late", "v");
    try testing.expectEqual(@as(usize, 0), fx.tape.requests().len);
}

const HeldTurn = struct {
    fn run(sess: *Tape.Session, scope: *Tape.Scope, out: *?[]const u8) void {
        out.* = sess.prompt(scope, "held", .{}) catch null;
    }
};

test "workflow cases 10+14: SessionBusy and run.jsonl are observable mid-turn; log errors latch" {
    const io = testing.io;
    var started: std.Io.Event = .unset;
    var release: std.Io.Event = .unset;
    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .output = "held answer", .started_event = &started, .release_event = &release }, .{ .output = "second" } }, .{});
    defer fx.deinit();

    const root = fx.run.root();
    const sess = try root.session("writer");
    var held_result: ?[]const u8 = null;
    {
        var group: std.Io.Group = .init;
        defer group.cancel(io);
        try group.concurrent(io, HeldTurn.run, .{ sess, root, &held_result });
        try started.wait(io);

        // Turn 1 is in flight: its write-ahead record is on disk and nothing has settled.
        try fx.expectJournalCount("\"type\":\"turn_started\"", 1);
        try fx.expectJournalCount("\"type\":\"turn_ended\"", 0);
        try testing.expectError(error.SessionBusy, sess.prompt(root, "competing", .{}));
        try testing.expectEqual(@as(usize, 1), fx.tape.requests().len);

        try testing.expect(fx.tape.requests()[0].outcome == null);
        release.set(io);
        try group.await(io);
    }
    try testing.expectEqualStrings("held answer", held_result.?);
    try fx.expectJournalCount("\"type\":\"turn_ended\"", 1);

    // A failing journal never overrides the turn's own result.
    fx.run.journal().fail_writes.store(true, .monotonic);
    try testing.expectEqualStrings("second", try sess.prompt(root, "after", .{}));
    fx.run.journal().fail_writes.store(false, .monotonic);
    try testing.expectEqual(@as(u64, 2), fx.run.logErrorCount());
    try fx.expectJournalCount("\"type\":\"turn_ended\"", 1);
}

fn failingBody(run: *Tape.Run) !void {
    const scope = try run.root().child("work");
    defer scope.end();
    const sess = try scope.session("writer");
    _ = try sess.prompt(scope, "do it", .{});
    return error.Boom;
}

test "workflow case 11: primary error and close error are both preserved" {
    var fx: Fixture = undefined;
    try fx.init(&.{.{ .output = "done" }}, .{});
    defer fx.deinit();
    fx.tape.close_release_confirmed = false;
    fx.tape.close_warning = "archive refused";

    try testing.expectError(error.Boom, failingBody(&fx.run));
    const errs = fx.run.closeErrors();
    try testing.expectEqual(@as(usize, 1), errs.len);
    try testing.expectEqualStrings("root/work.1", errs[0].scope);
    try testing.expectEqualStrings("writer", errs[0].role);
    try testing.expectEqualStrings("archive refused", errs[0].message);
    try testing.expectEqual(@as(u64, 0), fx.run.droppedCloseErrors());
    try fx.expectJournalCount("\"started\":true,\"release_confirmed\":false", 1);
}

test "workflow case 12: lexical ordering, shadowing, sibling isolation, filters, ordinal paths" {
    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .output = "1" }, .{ .output = "2" }, .{ .output = "3" }, .{ .output = "4" } }, .{});
    defer fx.deinit();

    const root = fx.run.root();
    try root.set("a", "root-a");
    try root.set("b", "root-b");
    const sess = try root.session("writer");

    const critics = try root.child("critics");
    const r1 = try critics.child("review");
    try r1.set("b", "r1-b"); // shadows root's `b`
    try r1.set("c", "r1-c");
    _ = try sess.prompt(r1, "P", .{});
    _ = try sess.prompt(r1, "P", .{ .context = .{ .only = &.{"b"} } });
    _ = try sess.prompt(r1, "P", .{ .context = .none });
    r1.end();

    const r2 = try critics.child("review");
    _ = try sess.prompt(r2, "P", .{}); // sibling sees none of r1's keys
    try testing.expectEqualStrings("root/critics.1", critics.path());
    try testing.expectEqualStrings("root/critics.1/review.1", r1.path());
    try testing.expectEqualStrings("root/critics.1/review.2", r2.path());

    const reqs = fx.tape.requests();
    try testing.expectEqualStrings("P\n\n## a\n\nroot-a\n\n## b\n\nr1-b\n\n## c\n\nr1-c", reqs[0].prompt);
    try testing.expectEqualStrings("P\n\n## b\n\nr1-b", reqs[1].prompt);
    try testing.expectEqualStrings("P", reqs[2].prompt);
    try testing.expectEqualStrings("P\n\n## a\n\nroot-a\n\n## b\n\nroot-b", reqs[3].prompt);
}

test "workflow case 13: lazy sessions skip native close; started ones close LIFO under one deadline" {
    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .role = "writer", .output = "w" }, .{ .role = "critic", .output = "c" } }, .{});
    defer fx.deinit();

    const root = fx.run.root();
    const scope = try root.child("s");
    const first = try scope.session("writer");
    _ = try scope.session("writer"); // never started
    const inner = try scope.child("inner");
    const third = try inner.session("critic");
    try testing.expectEqualStrings("c", try third.prompt(inner, "x", .{}));
    try testing.expectEqualStrings("w", try first.prompt(scope, "x", .{}));
    scope.end();

    // Child scope first, then the owning scope's sessions in reverse creation order.
    const closes = fx.tape.closes.items;
    try testing.expectEqual(@as(usize, 2), closes.len);
    try testing.expectEqualStrings("critic", closes[0].role);
    try testing.expectEqualStrings("writer", closes[1].role);
    try testing.expect(closes[0].deadline != null);
    try testing.expectEqual(closes[0].deadline.?.nanoseconds, closes[1].deadline.?.nanoseconds);
    try testing.expectError(error.SessionClosed, third.prompt(root, "x", .{}));
    try fx.expectJournalCount("\"type\":\"session_closed\"", 3);
    try fx.expectJournalCount("\"started\":false,\"release_confirmed\":true", 1);
}

test "workflow: usage aggregates across turns and setJson renders encoded context" {
    const usage: agent.Usage = .{ .models = .{ .entries = &.{.{ .key = "tape-model", .value = .{ .tokens = .{ .input = 10, .output = 3 } } }} } };
    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .output = "one", .usage = usage }, .{ .output = good_reply, .usage = usage } }, .{});
    defer fx.deinit();

    const root = fx.run.root();
    try root.setJson(struct { n: u32, tags: []const []const u8 }, "facts", .{ .n = 2, .tags = &.{ "x", "y" } });
    const sess = try root.session("writer");
    var detail: wf.TurnDetail = .{};
    _ = try sess.prompt(root, "P", .{ .detail_out = &detail });
    _ = try sess.generate(Reply, root, "P", .{});

    try testing.expectEqualStrings("P\n\n## facts\n\n{\"n\":2,\"tags\":[\"x\",\"y\"]}", fx.tape.requests()[0].prompt);
    try testing.expectEqual(@as(u64, 10), detail.usage.?.models.get("tape-model").?.tokens.input);
    const total = fx.run.usage().models.get("tape-model").?.tokens;
    try testing.expectEqual(@as(u64, 20), total.input);
    try testing.expectEqual(@as(u64, 6), total.output);
    fx.run.finish();
    try fx.expectJournalCount("\"type\":\"run_ended\"", 1);
    try fx.expectJournalCount("\"input\":20", 1);
}

test "workflow: RecordDriver composes around TapeDriver and records outcomes" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);

    var tape = try TapeDriver.init(gpa, &.{ .{ .output = "prose" }, .{ .output = bad_reply }, .{ .output = good_reply } });
    defer tape.deinit();
    const Recording = agent.RecordDriver(TapeDriver);
    var recording = Recording.init(gpa, &tape);
    defer recording.deinit();

    var run = try agent.Workflow(Recording).Run.init(gpa, io, &recording, .{ .evidence_dir = dir, .workdir = dir, .roles = &roles });
    defer run.deinit();
    const sess = try run.root().session("critic");
    try testing.expectEqualStrings("prose", try sess.prompt(run.root(), "say", .{}));
    try testing.expect((try sess.generate(Reply, run.root(), "judge", .{})).ok);
    run.finish();

    const recs = recording.records();
    try testing.expectEqual(@as(usize, 3), recs.len);
    try testing.expectEqualStrings("critic", recs[0].role);
    try testing.expect(!recs[0].typed and recs[1].typed);
    try testing.expectEqual(agent.OutcomeKind.completed, recs[0].outcome.?);
    try testing.expectEqual(agent.OutcomeKind.invalid_output, recs[1].outcome.?);
    try testing.expectEqual(agent.OutcomeKind.completed, recs[2].outcome.?);
    try testing.expectEqualStrings("prose", recs[0].output.?);
    try testing.expect(recs[1].output == null);
    try testing.expectEqualStrings(good_reply, recs[2].output.?);
    try testing.expectEqual(@as(usize, 1), tape.closes.items.len);
}

test "workflow: LiveDriver rejects unsupported bindings and runs a warm 2-turn fake-codex conversation" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    const codex_home = try std.fs.path.join(gpa, &.{ dir, "codex_home" });
    defer gpa.free(codex_home);
    try std.Io.Dir.cwd().createDirPath(io, codex_home);
    try tmp.dir.writeFile(io, .{ .sub_path = "codex_home/answer", .data = good_reply ++ "\n" });

    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("HOME", dir);
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");

    var driver: agent.LiveDriver = .{
        .codex_home = codex_home,
        .program = build_options.fake_codex_bin,
        .parent_env = &env,
        .interrupt_grace_ms = 200,
        .canceled_drain_ms = 50,
    };
    const live_roles = [_]agent.RoleEntry{
        .{ .role = "writer", .binding = .{ .model = "gpt-6.2-sol", .access = .@"read-only" } },
        .{ .role = "claude", .binding = .{ .provider = .claude, .model = "m", .access = .@"read-only" } },
        .{ .role = "remote", .binding = .{ .model = "m", .access = .@"read-only", .host = "elsewhere" } },
    };
    var run = try agent.Workflow(agent.LiveDriver).Run.init(gpa, io, &driver, .{ .evidence_dir = dir, .workdir = dir, .roles = &live_roles });
    defer run.deinit();
    const root = run.root();

    try testing.expectError(error.UnsupportedProvider, (try root.session("claude")).prompt(root, "x", .{}));
    try testing.expectError(error.UnsupportedHost, (try root.session("remote")).prompt(root, "x", .{}));

    const sess = try root.session("writer");
    try testing.expectEqualStrings(good_reply, try sess.prompt(root, "turn one", .{}));
    const reply = try sess.generate(Reply, root, "turn two", .{});
    try testing.expectEqualStrings("fine", reply.note);
    try testing.expectEqual(@as(u32, 2), sess.generation);

    run.finish();
    try testing.expectEqual(@as(usize, 0), run.closeErrors().len);
    try testing.expectEqual(@as(u64, 0), run.logErrorCount());
    // Turn 2 resumed turn 1's native thread rather than starting a fresh one.
    const trace = try tmp.dir.readFileAlloc(io, "codex_home/trace.jsonl", gpa, .limited(1024 * 1024));
    defer gpa.free(trace);
    try testing.expect(std.mem.indexOf(u8, trace, "\"resume\"") != null);
}

const sample_usage: agent.Usage = .{ .models = .{ .entries = &.{.{
    .key = "tape-model",
    .value = .{ .tokens = .{ .input = 11, .output = 5, .reasoning = 3, .cache = .{ .read = 7, .write = 2 } } },
}} } };

test "post-dispatch OOM poisons both prompt and generate" {
    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .fail_after_dispatch_oom = true }, .{ .fail_after_dispatch_oom = true } }, .{});
    defer fx.deinit();
    const root = fx.run.root();
    for ([_]bool{ false, true }) |typed| {
        const sess = try root.session("writer");
        var detail: wf.TurnDetail = .{};
        if (typed) {
            try testing.expectError(error.TurnUncertain, sess.generate(Reply, root, "go", .{ .detail_out = &detail }));
        } else {
            try testing.expectError(error.TurnUncertain, sess.prompt(root, "go", .{ .detail_out = &detail }));
        }
        try testing.expectEqual(wf.TurnEnd.uncertain, detail.outcome);
        try testing.expectEqualStrings("OutOfMemory", detail.reason.?);
        try testing.expect(fx.tape.isSessionUncertain(&sess.driver_session.?));
        try testing.expectError(error.SessionUncertain, sess.prompt(root, "again", .{}));
        try testing.expectError(error.SessionUncertain, sess.generate(Reply, root, "again", .{}));
    }
    try testing.expectEqual(2, fx.tape.requests().len);
    for (fx.tape.requests()) |rec| try testing.expect(rec.outcome == null);
    try fx.expectJournalCount("\"outcome\":\"uncertain\"", 2);
}

test "prose allocation precedes detail, and only loss of the answer is a local OOM" {
    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .output = "fits", .usage = sample_usage }, .{ .output = "large" }, .{ .output = good_reply }, .{ .output = "ok" } }, .{});
    defer fx.deinit();
    var buf: [4]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    var detail: wf.TurnDetail = .{};
    const root = fx.run.root();
    const sess = try root.session("writer");
    const opts: wf.PromptOptions = .{ .result_alloc = fixed.allocator(), .detail_out = &detail };
    try testing.expectEqualStrings("fits", try sess.prompt(root, "exact", opts));
    try testing.expect(detail.usage == null and detail.outcome == .completed);
    try testing.expectError(error.OutOfMemory, sess.prompt(root, "too big", opts));
    try testing.expectEqual(wf.TurnEnd.resource_error, detail.outcome);
    try testing.expectError(error.OutOfMemory, sess.generate(Reply, root, "decode", .{ .result_alloc = fixed.allocator(), .detail_out = &detail }));
    try testing.expect(detail.outcome == .resource_error and detail.diagnostic == null);
    try testing.expectEqualStrings("ok", try sess.prompt(root, "still usable", .{}));
    try fx.expectJournalCount("\"outcome\":\"resource_error\"", 2);
}

test "repair requires acceptance and no interruption, and domain decisions stay with the caller" {
    var fx: Fixture = undefined;
    try fx.init(&.{
        .{ .kind = .failed },
        .{ .kind = .invalid_schema },
        .{ .output = bad_reply, .interruption = .timed_out },
        .{ .output = bad_reply, .accepted = false },
        .{ .output = "{\"ok\":false,\"note\":\"rejected\"}" },
        .{ .output = good_reply },
    }, .{});
    defer fx.deinit();
    const root = fx.run.root();
    const sess = try root.session("writer");
    var detail: wf.TurnDetail = .{};
    for ([_]wf.GenerateError{ error.TurnFailed, error.InvalidSchema, error.InvalidOutput, error.InvalidOutput }, 1..) |err, i| {
        try testing.expectError(err, sess.generate(Reply, root, "go", .{ .detail_out = &detail }));
        try testing.expectEqual(1, detail.attempts);
        try testing.expectEqual(i, fx.tape.requests().len);
    }
    const verdict = try sess.generate(Reply, root, "approve?", .{ .detail_out = &detail });
    try testing.expect(!verdict.ok);
    try testing.expect(detail.outcome == .completed and detail.diagnostic == null);
    try testing.expectEqual(5, fx.tape.requests().len);
}

test "an over-budget follow-up preserves the wire rejection" {
    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .output = bad_reply }, .{ .output = good_reply } }, .{ .max_prompt_bytes = 2 });
    defer fx.deinit();
    const root = fx.run.root();
    var detail: wf.TurnDetail = .{};
    try testing.expectError(error.InvalidOutput, (try root.session("writer")).generate(Reply, root, "go", .{ .detail_out = &detail }));
    try testing.expectEqual(1, fx.tape.requests().len);
    try testing.expectEqual(codec.Reason.MissingKey, detail.diagnostic.?.reason);
}

test "nested result and detail survive child teardown in external storage" {
    const Nested = struct { lists: []const []const []const u8 };
    var fx: Fixture = undefined;
    try fx.init(&.{.{ .output = "{\"lists\":[[\"north\",\"south\"],[\"east\"]]}", .usage = sample_usage }}, .{});
    defer fx.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const child = try fx.run.root().child("work");
    const sess = try child.session("writer");
    var detail: wf.TurnDetail = .{};
    const result = try sess.generate(Nested, child, "go", .{ .result_alloc = arena.allocator(), .detail_out = &detail });
    child.end();
    try testing.expectEqualStrings("south", result.lists[0][1]);
    try testing.expectEqualStrings("east", result.lists[1][0]);
    try testing.expectEqual(11, detail.usage.?.models.get("tape-model").?.tokens.input);
}

test "all five token counts include each attempt exactly once and the journal decodes in order" {
    var fx: Fixture = undefined;
    try fx.init(&.{ .{ .output = bad_reply, .usage = sample_usage }, .{ .output = good_reply, .usage = sample_usage } }, .{});
    defer fx.deinit();
    const root = fx.run.root();
    const sess = try root.session("writer");
    var detail: wf.TurnDetail = .{};
    _ = try sess.generate(Reply, root, "go", .{ .detail_out = &detail });
    const total: agent.Tokens = .{ .input = 22, .output = 10, .reasoning = 6, .cache = .{ .read = 14, .write = 4 } };
    try testing.expectEqualDeep(total, fx.run.usage().models.get("tape-model").?.tokens);
    try testing.expectEqualDeep(sample_usage, detail.usage.?);
    try testing.expect(detail.diagnostic == null);
    fx.run.finish();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try fx.rows(arena.allocator(), null);
    const expected = [_]std.meta.Tag(wf.RunEvent){
        .run_started,  .scope_began, .session_created, .turn_started, .turn_attempt_rejected,
        .turn_started, .turn_ended,  .session_closed,  .scope_ended,  .run_ended,
    };
    try testing.expectEqual(expected.len, rows.len);
    for (rows, expected) |row, tag| try testing.expectEqual(tag, std.meta.activeTag(row.event));
    try testing.expectEqualDeep(total, rows[9].event.run_ended.usage.models.get("tape-model").?.tokens);
}

test "journal refuses an existing file and injected write losses leave sequence gaps" {
    var fx: Fixture = undefined;
    try fx.init(&.{}, .{});
    defer fx.deinit();
    try testing.expectError(error.PathAlreadyExists, Tape.Run.init(testing.allocator, testing.io, &fx.tape, .{
        .roles = &roles,
        .workdir = fx.dir,
        .evidence_dir = fx.dir,
    }));
    fx.run.journal().fail_writes.store(true, .monotonic);
    try fx.run.root().set("lost", "entry");
    fx.run.journal().fail_writes.store(false, .monotonic);
    fx.run.finish();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try fx.rows(arena.allocator(), &.{ 0, 1, 3, 4 });
    try testing.expect(rows[2].event == .scope_ended);
    try testing.expectEqual(1, rows[3].event.run_ended.log_errors);
}

test "close OOM counts dropped errors and expired deadlines skip native release" {
    for ([_]bool{ false, true }) |expired| {
        var fx: Fixture = undefined;
        try fx.init(&.{.{ .output = "ok" }}, .{ .close_timeout_ms = if (expired) 0 else 15_000 });
        defer fx.deinit();
        fx.tape.fail_close_oom = !expired;
        const root = fx.run.root();
        const sess = try root.session("writer");
        _ = try sess.prompt(root, "go", .{});
        fx.run.finish();
        try testing.expect(sess.driver_session == null);
        try testing.expectEqual(1, fx.tape.deinits.load(.monotonic));
        try testing.expectEqual(0, fx.tape.closes.items.len);
        if (expired) {
            try testing.expectEqual(1, fx.run.closeErrors().len);
            try testing.expectEqualStrings("close deadline expired before native release", fx.run.closeErrors()[0].message);
            try testing.expectEqual(0, fx.run.droppedCloseErrors());
        } else {
            try testing.expectEqual(1, fx.run.droppedCloseErrors());
        }
        try fx.expectJournalCount("\"release_confirmed\":false", 1);
    }
}

test "tape retains close roles after run and caller role storage are gone" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(dir);
    var tape = try TapeDriver.init(gpa, &.{.{ .output = "ok" }});
    defer tape.deinit();
    {
        const role = try gpa.dupe(u8, "temporary");
        defer gpa.free(role);
        const table = [_]agent.RoleEntry{.{ .role = role, .binding = roles[0].binding }};
        var run = try Tape.Run.init(gpa, testing.io, &tape, .{ .evidence_dir = dir, .workdir = dir, .roles = &table });
        defer run.deinit();
        _ = try (try run.root().session(role)).prompt(run.root(), "go", .{});
    }
    try testing.expectEqualStrings("temporary", tape.closes.items[0].role);
}

test "held cancellation remains pending through journal settlement and scope end" {
    const io = testing.io;
    var started: std.Io.Event = .unset;
    var release: std.Io.Event = .unset;
    var fx: Fixture = undefined;
    try fx.init(&.{.{ .started_event = &started, .release_event = &release }}, .{});
    defer fx.deinit();

    const Worker = struct {
        fn run(scope: *Tape.Scope, sess: *Tape.Session) !void {
            var detail: wf.TurnDetail = .{};
            try testing.expectError(error.TurnUncertain, sess.generate(Reply, scope, "held", .{ .detail_out = &detail }));
            try testing.expectEqual(wf.TurnEnd.uncertain, detail.outcome);
            scope.end();
            try testing.expectError(error.Canceled, testing.io.checkCancel());
        }
    };
    const root = fx.run.root();
    var worker = try io.concurrent(Worker.run, .{ root, try root.session("writer") });
    defer release.set(io);
    errdefer worker.cancel(io) catch {};
    try started.wait(io);
    try worker.cancel(io);
    try testing.expectEqual(agent.OutcomeKind.uncertain, fx.tape.requests()[0].outcome.?);
    try testing.expectEqual(1, fx.tape.closes.items.len);
    try testing.expectEqual(0, fx.run.closeErrors().len);
    try testing.expectEqual(0, fx.run.logErrorCount());
    try fx.expectJournalCount("\"outcome\":\"uncertain\"", 1);
    try fx.expectJournalCount("\"type\":\"scope_ended\"", 1);
}

test "pre-dispatch cancellation consumes no tape step and preserves cancellation" {
    const io = testing.io;
    var started: std.Io.Event = .unset;
    var tape = try TapeDriver.init(testing.allocator, &.{.{ .output = "still here" }});
    defer tape.deinit();
    var sess: TapeDriver.Session = .{ .role = "writer" };
    defer tape.deinitSession(&sess);
    const Worker = struct {
        fn run(driver: *TapeDriver, session: *TapeDriver.Session, ready: *std.Io.Event) !void {
            var gate: std.Io.Event = .unset;
            ready.set(testing.io);
            gate.wait(testing.io) catch testing.io.recancel();
            var report = try driver.runTurn(session, testing.io, .{ .prompt = "x", .access = .@"read-only" }, null);
            defer report.deinit();
            try testing.expect(report.outcome == .failed and report.interruption == .canceled);
            try testing.expect(!report.accepted and !report.dispatch_attempted);
            try testing.expectError(error.Canceled, testing.io.checkCancel());
        }
    };
    var worker = try io.concurrent(Worker.run, .{ &tape, &sess, &started });
    errdefer worker.cancel(io) catch {};
    try started.wait(io);
    try worker.cancel(io);
    try testing.expectEqual(0, tape.requests().len);
    var next = try tape.runTurn(&sess, io, .{ .prompt = "again", .access = .@"read-only" }, null);
    defer next.deinit();
    try testing.expectEqualStrings("still here", next.outcome.completed.output);
}

/// Observe the blocked closers directly. A timeout is a test failure, never evidence of blocking.
fn awaitClosers(scope: *Tape.Scope, count: u16) !void {
    const until = std.Io.Clock.awake.now(testing.io).addDuration(.fromSeconds(5));
    while (scope.run.cond.state.load(.acquire).waiters < count) {
        if (scope.state_tag.load(.acquire) == .ended) return error.PrematureTeardown;
        if (std.Io.Clock.awake.now(testing.io).nanoseconds >= until.nanoseconds) return error.MissingCloser;
        std.atomic.spinLoopHint();
    }
}

test "concurrent parent teardown drains a child turn on its ancestor session before closing" {
    const io = testing.io;
    var started: std.Io.Event = .unset;
    var release: std.Io.Event = .unset;
    var fx: Fixture = undefined;
    try fx.init(&.{.{ .output = "done", .started_event = &started, .release_event = &release }}, .{});
    defer fx.deinit();
    const root = fx.run.root();
    const sess = try root.session("writer");
    const child = try root.child("work");
    const Worker = struct {
        fn run(session: *Tape.Session, scope: *Tape.Scope, detail: *wf.TurnDetail) void {
            // The scope owns the answer. Do not read it after release races with end.
            _ = session.prompt(scope, "held", .{ .detail_out = detail }) catch return;
        }
    };
    var detail: wf.TurnDetail = .{};
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    defer release.set(io);
    try group.concurrent(io, Worker.run, .{ sess, child, &detail });
    try started.wait(io);
    try group.concurrent(io, Tape.Scope.end, .{root});
    try awaitClosers(child, 1);
    try testing.expect(root.state_tag.load(.acquire) == .ending and child.state_tag.load(.acquire) == .ending);
    try testing.expectEqual(Tape.Session.State.busy, sess.state.load(.acquire));
    try fx.expectJournalCount("\"type\":\"scope_ended\"", 0);
    try fx.expectJournalCount("\"type\":\"session_closed\"", 0);
    release.set(io);
    try group.await(io);
    try testing.expectEqual(wf.TurnEnd.completed, detail.outcome);
    try testing.expect(child.state == null and root.state == null and sess.driver_session == null);
    try testing.expectEqual(1, fx.tape.closes.items.len);
    try testing.expectEqual(0, fx.run.closeErrors().len);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try fx.rows(arena.allocator(), null);
    try testing.expect(rows[5].event == .turn_ended);
    try testing.expectEqualStrings(child.path(), rows[6].event.scope_ended.scope);
    try testing.expect(rows[7].event == .session_closed);
    try testing.expectEqualStrings(root.path(), rows[8].event.scope_ended.scope);
}

test "overlapping end calls both wait for one scope_ended record and destruction" {
    const io = testing.io;
    var started: std.Io.Event = .unset;
    var release: std.Io.Event = .unset;
    var fx: Fixture = undefined;
    try fx.init(&.{.{ .output = "ok", .started_event = &started, .release_event = &release }}, .{});
    defer fx.deinit();
    const root = fx.run.root();
    const sess = try root.session("writer");
    const Closer = struct {
        fn run(scope: *Tape.Scope, done: *std.Io.Event) void {
            scope.end();
            done.set(testing.io);
        }
    };
    var done = [_]std.Io.Event{ .unset, .unset };
    var unused: ?[]const u8 = null;
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    defer release.set(io);
    try group.concurrent(io, HeldTurn.run, .{ sess, root, &unused });
    try started.wait(io);
    for (&done, 1..) |*event, count| {
        try group.concurrent(io, Closer.run, .{ root, event });
        try awaitClosers(root, @intCast(count));
    }
    try testing.expect(!done[0].isSet() and !done[1].isSet());
    try fx.expectJournalCount("\"type\":\"scope_ended\"", 0);
    release.set(io);
    try group.await(io);
    try testing.expect(done[0].isSet() and done[1].isSet() and root.state == null);
    try fx.expectJournalCount("\"type\":\"scope_ended\"", 1);
    try testing.expectEqual(1, fx.tape.closes.items.len);
    try testing.expectEqual(0, fx.run.closeErrors().len);
}

test "recording concurrent sessions settles decoded outcomes independently without holding a lock across dispatch" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var started: std.Io.Event = .unset;
    var release: std.Io.Event = .unset;
    var tape = try TapeDriver.init(gpa, &.{
        .{ .role = "writer", .output = good_reply, .started_event = &started, .release_event = &release },
        .{ .role = "critic", .output = bad_reply },
        .{ .role = "critic", .fail_after_dispatch_oom = true },
    });
    defer tape.deinit();
    const Recording = agent.RecordDriver(TapeDriver);
    const W = agent.Workflow(Recording);
    var driver = Recording.init(gpa, &tape);
    defer driver.deinit();
    var run = try W.Run.init(gpa, io, &driver, .{ .evidence_dir = dir, .workdir = dir, .roles = &roles });
    defer run.deinit();
    const root = run.root();
    const writer = try root.session("writer");
    const critic = try root.session("critic");
    var first: wf.TurnDetail = .{};
    var second: wf.TurnDetail = .{};
    const Worker = struct {
        fn generate(session: *W.Session, scope: *W.Scope, detail: *wf.TurnDetail, done: ?*std.Io.Event) !Reply {
            defer if (done) |e| e.set(testing.io);
            return session.generate(Reply, scope, "go", .{ .detail_out = detail, .max_attempts = 1 });
        }
    };
    var done: std.Io.Event = .unset;
    var a = try io.concurrent(Worker.generate, .{ writer, root, &first, null });
    defer _ = a.cancel(io) catch null;
    try started.wait(io);
    var b = try io.concurrent(Worker.generate, .{ critic, root, &second, &done });
    defer _ = b.cancel(io) catch null;
    defer release.set(io);
    try done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try testing.expectError(error.InvalidOutput, b.await(io));
    try testing.expectEqual(wf.TurnEnd.invalid_output, second.outcome);
    try testing.expectEqual(codec.Reason.MissingKey, second.diagnostic.?.reason);
    release.set(io);
    try testing.expectEqualStrings("fine", (try a.await(io)).note);
    try testing.expect(first.outcome == .completed and first.diagnostic == null);
    try testing.expectError(error.TurnUncertain, critic.generate(Reply, root, "oom", .{}));
    try testing.expectError(error.SessionUncertain, critic.prompt(root, "again", .{}));
    run.finish();
    try testing.expectEqual(3, driver.records().len);
    for (driver.records(), tape.requests()) |outer, inner| {
        try testing.expectEqualStrings(outer.role, inner.role);
        try testing.expectEqual(outer.outcome, inner.outcome);
        try testing.expectEqual(outer.turn, inner.turn);
    }
    try testing.expectEqual(agent.OutcomeKind.completed, driver.records()[0].outcome.?);
    try testing.expectEqual(agent.OutcomeKind.invalid_output, driver.records()[1].outcome.?);
    try testing.expect(driver.records()[2].outcome == null);
    try testing.expectEqual(0, run.closeErrors().len);
}

test "repair prompt allocation failure is a local OOM, not a second wire rejection" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(dir);
    var started: std.Io.Event = .unset;
    var release: std.Io.Event = .unset;
    var tape = try TapeDriver.init(gpa, &.{.{ .output = bad_reply, .started_event = &started, .release_event = &release }});
    defer tape.deinit();
    var failing = testing.FailingAllocator.init(gpa, .{});
    var run = try Tape.Run.init(failing.allocator(), io, &tape, .{ .evidence_dir = dir, .workdir = dir, .roles = &roles });
    defer run.deinit();
    const root = run.root();
    const sess = try root.session("writer");
    var detail: wf.TurnDetail = .{};
    const Worker = struct {
        fn generate(session: *Tape.Session, scope: *Tape.Scope, out: *wf.TurnDetail) wf.GenerateError!Reply {
            return session.generate(Reply, scope, "go", .{ .detail_out = out });
        }
    };
    var task = try io.concurrent(Worker.generate, .{ sess, root, &detail });
    defer _ = task.cancel(io) catch null;
    defer release.set(io);
    try started.wait(io);
    // Tape and codec scratch have independent storage. Only the workflow runs out.
    failing.fail_index = failing.alloc_index;
    release.set(io);
    const result = task.await(io);
    failing.fail_index = std.math.maxInt(usize);
    try testing.expectError(error.OutOfMemory, result);
    try testing.expectEqual(wf.TurnEnd.resource_error, detail.outcome);
    try testing.expectEqual(1, tape.requests().len);
    try testing.expectEqual(agent.OutcomeKind.invalid_output, tape.requests()[0].outcome.?);
}

test "recording output OOM cannot mask a completed prose turn" {
    const gpa = testing.allocator;
    const text = &@as([10000]u8, @splat('x'));
    var tape = try TapeDriver.init(gpa, &.{.{ .output = text }});
    defer tape.deinit();
    var buf: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buf);
    var recorder = agent.RecordDriver(TapeDriver).init(fixed.allocator(), &tape);
    defer recorder.deinit();
    var sess = try recorder.openSession(gpa, testing.io, .{ .role = "writer", .binding = roles[0].binding, .workdir = "." });
    defer recorder.deinitSession(&sess);
    var report = try recorder.runTurn(&sess, testing.io, .{ .prompt = "go", .access = .@"read-only" }, null);
    defer report.deinit();
    try testing.expectEqualStrings(text, report.outcome.completed.output);
    try testing.expectEqual(agent.OutcomeKind.completed, recorder.records()[0].outcome.?);
    try testing.expect(recorder.records()[0].output == null);
}

test "rejected output is valid UTF-8 and bounded in the decoded journal" {
    var fx: Fixture = undefined;
    const rejected = "\xff" ++ @as([wf.max_rejected_log_bytes + 1]u8, @splat('x'));
    try fx.init(&.{.{ .kind = .invalid_output, .output = rejected, .continuable = false }}, .{});
    defer fx.deinit();
    const root = fx.run.root();
    const sess = try root.session("writer");
    try testing.expectError(error.InvalidOutput, sess.generate(Reply, root, "go", .{}));
    fx.run.finish();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rows = try fx.rows(arena.allocator(), null);
    const output = rows[4].event.turn_attempt_rejected.output;
    try testing.expect(output.len <= wf.max_rejected_log_bytes);
    try testing.expect(std.mem.startsWith(u8, output, "\u{fffd}"));
    try testing.expect(std.mem.endsWith(u8, output, "..."));
}
