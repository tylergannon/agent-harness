const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const build_options = @import("build_options");

const wf = agent.workflow;
const TapeDriver = wf.TapeDriver;
const LiveDriver = wf.LiveDriver;
const TapeFlow = wf.Workflow(TapeDriver, void);

const Verdict = struct {
    verdict: []const u8,
};

const tape_roles = [_]wf.RoleBinding{
    .{ .role = "author", .provider = .codex, .model = "tape-model", .access = .workspace },
    .{ .role = "critic", .provider = .codex, .model = "tape-model", .access = .@"read-only", .effort = .high },
};

/// Static single-model usage for tape steps.
fn tokens(comptime input: u64, comptime output: u64) agent.Usage {
    return .{ .models = .{ .entries = &.{.{
        .key = "tape-model",
        .value = .{ .tokens = .{ .input = input, .output = output } },
    }} } };
}

fn inputTokens(usage: agent.Usage) u64 {
    const m = usage.models.get("tape-model") orelse return 0;
    return m.tokens.input;
}

const Sandbox = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    evidence: []u8,
    workdir: []u8,
    codex_home: []u8,
    parent_env: std.process.Environ.Map,

    fn init(gpa: std.mem.Allocator, io: std.Io) !Sandbox {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);
        const evidence = try std.fs.path.join(gpa, &.{ root, "evidence" });
        errdefer gpa.free(evidence);
        const workdir = try std.fs.path.join(gpa, &.{ root, "work" });
        errdefer gpa.free(workdir);
        try std.Io.Dir.cwd().createDirPath(io, workdir);
        const codex_home = try std.fs.path.join(gpa, &.{ root, "codex_home" });
        errdefer gpa.free(codex_home);
        try std.Io.Dir.cwd().createDirPath(io, codex_home);

        var env = std.process.Environ.Map.init(gpa);
        errdefer env.deinit();
        try env.put("HOME", root);
        try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");

        return .{
            .tmp = tmp,
            .root = root,
            .evidence = evidence,
            .workdir = workdir,
            .codex_home = codex_home,
            .parent_env = env,
        };
    }

    fn deinit(self: *Sandbox, gpa: std.mem.Allocator) void {
        self.parent_env.deinit();
        gpa.free(self.codex_home);
        gpa.free(self.workdir);
        gpa.free(self.evidence);
        gpa.free(self.root);
        self.tmp.cleanup();
        self.* = undefined;
    }

    fn options(self: *const Sandbox, roles: []const wf.RoleBinding) wf.RunOptions {
        return .{
            .run_id = "run-test",
            .evidence_dir = self.evidence,
            .workdir = self.workdir,
            .roles = roles,
        };
    }

    fn liveDriver(self: *const Sandbox) LiveDriver {
        return .init(.{
            .program = build_options.fake_codex_bin,
            .codex_home = self.codex_home,
            .parent_env = &self.parent_env,
            .interrupt_grace_ms = 200,
            .canceled_drain_ms = 50,
        });
    }

    fn writeCodexFile(self: *const Sandbox, io: std.Io, gpa: std.mem.Allocator, name: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, name });
        defer gpa.free(path);
        const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, data);
    }

    fn readCodexFile(self: *const Sandbox, io: std.Io, gpa: std.mem.Allocator, name: []const u8) ![]u8 {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, name });
        defer gpa.free(path);
        return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1024 * 1024));
    }

    fn readJournal(self: *const Sandbox, io: std.Io, gpa: std.mem.Allocator) ![]u8 {
        const path = try std.fs.path.join(gpa, &.{ self.evidence, "run.jsonl" });
        defer gpa.free(path);
        return std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(4 * 1024 * 1024));
    }
};

/// Asserts every line is a JSON object with `ts`, `seq` (contiguous from 0), and `event`.
fn expectWellFormedJournal(gpa: std.mem.Allocator, bytes: []const u8) !usize {
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        var parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer parsed.deinit();
        const obj = parsed.value.object;
        const ts = obj.get("ts").?.string;
        try testing.expectEqual(@as(usize, 24), ts.len);
        try testing.expect(ts[ts.len - 1] == 'Z' and ts[19] == '.');
        try testing.expectEqual(@as(i64, @intCast(n)), obj.get("seq").?.integer);
        try testing.expect(obj.get("event") != null);
        n += 1;
    }
    try testing.expect(bytes.len == 0 or bytes[bytes.len - 1] == '\n');
    return n;
}

fn countEvents(bytes: []const u8, comptime event: []const u8) usize {
    return std.mem.count(u8, bytes, "\"event\":\"" ++ event ++ "\"");
}

fn expectBefore(bytes: []const u8, first: []const u8, second: []const u8) !void {
    const a = std.mem.indexOf(u8, bytes, first) orelse return error.TestExpectedFirst;
    const b = std.mem.indexOf(u8, bytes, second) orelse return error.TestExpectedSecond;
    try testing.expect(a < b);
}

test "workflow: run.jsonl timestamps are millisecond RFC 3339 UTC" {
    var buf: [wf.journal.timestamp_len]u8 = undefined;
    try testing.expectEqualStrings("1970-01-01T00:00:00.000Z", wf.journal.formatTimestamp(&buf, 0));
    try testing.expectEqualStrings("2026-12-20T18:29:35.123Z", wf.journal.formatTimestamp(&buf, 1_797_791_375_123));
}

test "workflow: lexical shadowing, context filters, provenance, and scope.get" {
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const steps = [_]TapeDriver.Step{
        .{ .output = "one" }, .{ .output = "two" }, .{ .output = "three" }, .{ .output = "four" },
    };
    var tape = try TapeDriver.init(gpa, &steps);
    defer tape.deinit();

    const run = try TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {});
    defer run.deinit();
    const root = run.root();
    try root.set("brief", "Write a blurb.");
    try root.set("tone", "plain");
    const author = try root.session("author", .{});

    {
        const review = try root.enter("review");
        defer review.close();
        try review.set("tone", "punchy");
        try review.set("draft", "A draft.");

        try testing.expectEqualStrings("punchy", review.get("tone").?);
        try testing.expectEqualStrings("plain", root.get("tone").?);
        try testing.expectEqualStrings("Write a blurb.", review.get("brief").?);
        try testing.expect(review.get("missing") == null);

        try testing.expectEqualStrings("one", try author.prompt(review, "Revise.", .{}));
        _ = try author.prompt(review, "Revise.", .{ .context = .{ .only = &.{"tone"} } });
        _ = try author.prompt(review, "Revise.", .{ .context = .{ .except = &.{"draft"} } });
        _ = try author.prompt(review, "Revise.", .{ .context = .none });
    }
    run.finish(.ok);

    const calls = tape.calls.items;
    try testing.expectEqual(@as(usize, 4), calls.len);
    try testing.expectEqualStrings(
        "Revise.\n\n## brief\n\nWrite a blurb.\n\n## tone\n\npunchy\n\n## draft\n\nA draft.",
        calls[0].prompt,
    );
    try testing.expectEqualStrings("Revise.\n\n## tone\n\npunchy", calls[1].prompt);
    try testing.expectEqualStrings("Revise.\n\n## brief\n\nWrite a blurb.\n\n## tone\n\npunchy", calls[2].prompt);
    try testing.expectEqualStrings("Revise.", calls[3].prompt);

    const bytes = try sb.readJournal(io, gpa);
    defer gpa.free(bytes);
    _ = try expectWellFormedJournal(gpa, bytes);
    try testing.expect(std.mem.indexOf(u8, bytes,
        \\"context":[{"key":"brief","scope":"root"},{"key":"tone","scope":"root/review.1"},{"key":"draft","scope":"root/review.1"}]
    ) != null);
    try testing.expect(std.mem.indexOf(u8, bytes,
        \\"event":"value_set","scope":"root/review.1","key":"tone","bytes":6,"value":"punchy","truncated":false
    ) != null);
    try testing.expectEqual(@as(usize, 4), countEvents(bytes, "value_set"));
}

test "workflow: Run-arena results survive child close; result_alloc overrides" {
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const steps = [_]TapeDriver.Step{
        .{ .output = "prose survives", .native_id = "native-1" },
        .{ .output = "{\"verdict\":\"typed survives\"}", .usage = tokens(3, 1) },
        .{ .output = "{\"verdict\":\"scratch\"}" },
    };
    var tape = try TapeDriver.init(gpa, &steps);
    defer tape.deinit();

    const run = try TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {});
    defer run.deinit();
    const root = run.root();

    var detail: wf.TurnDetail = .{};
    const text, const verdict = blk: {
        const child = try root.enter("draft");
        defer child.close();
        const author = try child.session("author", .{});
        const t = try author.prompt(child, "Write.", .{});
        const v = try author.generate(Verdict, child, "Judge.", .{ .detail = &detail });
        break :blk .{ t, v };
    };
    try testing.expectEqualStrings("prose survives", text);
    try testing.expectEqualStrings("typed survives", verdict.verdict);
    try testing.expectEqualStrings("root/draft.1", detail.scope);
    try testing.expectEqualStrings("root/draft.1/author.1", detail.session);
    try testing.expectEqual(@as(u32, 2), detail.generation);
    try testing.expectEqual(@as(u32, 1), detail.attempts);
    try testing.expectEqual(@as(u64, 3), inputTokens(detail.usage));

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const critic = try root.session("critic", .{});
    const v2 = try critic.generate(Verdict, root, "Judge again.", .{ .result_alloc = scratch.allocator() });
    try testing.expectEqualStrings("scratch", v2.verdict);
    run.finish(.ok);
}

test "workflow: deterministic paths and warm outer session attributed to the active child scope" {
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const steps = [_]TapeDriver.Step{
        .{ .output = "draft" },
        .{ .role = "critic", .output = "{\"verdict\":\"revise\"}" },
        .{ .role = "author", .output = "revised" },
        .{ .role = "critic", .output = "{\"verdict\":\"ship\"}" },
    };
    var tape = try TapeDriver.init(gpa, &steps);
    defer tape.deinit();

    const run = try TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {});
    defer run.deinit();
    const root = run.root();
    const author = try root.session("author", .{});
    _ = try author.prompt(root, "Draft.", .{});

    for (0..2) |round| {
        const review = try root.enter("review");
        defer review.close();
        const critic = try review.session("critic", .{});
        const v = try critic.generate(Verdict, review, "Judge.", .{});
        if (round == 0) {
            try testing.expectEqualStrings("revise", v.verdict);
            _ = try author.prompt(review, "Revise.", .{});
        } else {
            try testing.expectEqualStrings("ship", v.verdict);
        }
    }
    run.finish(.ok);

    const calls = tape.calls.items;
    try testing.expectEqual(@as(usize, 4), calls.len);
    try testing.expectEqualStrings("run-test", calls[0].ref.run_id);
    try testing.expectEqualStrings("root/review.1", calls[1].ref.scope);
    try testing.expectEqualStrings("root/review.1/critic.1", calls[1].ref.session);
    try testing.expect(calls[1].output_schema);
    // Warm outer session: owned by root, attributed to the active child scope.
    try testing.expectEqualStrings("root/review.1", calls[2].ref.scope);
    try testing.expectEqualStrings("root/author.1", calls[2].ref.session);
    try testing.expectEqual(@as(u32, 2), calls[2].ref.generation);
    try testing.expectEqualStrings("root/review.2/critic.1", calls[3].ref.session);
    try testing.expectEqual(agent.Access.@"read-only", calls[3].access);
    try testing.expectEqual(agent.Access.workspace, calls[2].access);
    try testing.expectEqual(@as(usize, 0), tape.remaining());
}

test "workflow: per-session workdir, access, effort, and idle timeout reach LiveDriver + fake codex" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const other = try std.fs.path.join(gpa, &.{ sb.root, "other" });
    defer gpa.free(other);
    try std.Io.Dir.cwd().createDirPath(io, other);

    const roles = [_]wf.RoleBinding{
        .{ .role = "author", .provider = .codex, .model = "gpt-6.2-sol", .access = .@"read-only", .effort = .high },
        .{ .role = "critic", .provider = .codex, .model = "gpt-6.2-sol", .access = .workspace },
        .{ .role = "sleeper", .provider = .codex, .model = "gpt-6.2-sol", .access = .@"read-only", .idle_timeout_ms = 300 },
        .{ .role = "remote", .provider = .codex, .model = "gpt-6.2-sol", .access = .@"read-only", .host = "bob" },
        .{ .role = "claude", .provider = .claude, .model = "opus", .access = .@"read-only" },
    };
    var live = sb.liveDriver();
    const LiveFlow = wf.Workflow(LiveDriver, void);
    const run = try LiveFlow.Run.init(gpa, io, &live, sb.options(&roles), {});
    defer run.deinit();
    const root = run.root();

    try testing.expectError(error.UnsupportedHost, root.session("remote", .{}));
    try testing.expectError(error.UnsupportedProvider, root.session("claude", .{}));

    const author = try root.session("author", .{});
    const critic = try root.session("critic", .{ .workdir = other });
    try testing.expectEqualStrings("answer 1", try author.prompt(root, "First.", .{}));
    try testing.expectEqualStrings("answer 2", try critic.prompt(root, "Second.", .{}));

    const calls = try sb.readCodexFile(io, gpa, "calls");
    defer gpa.free(calls);
    var lines = std.mem.splitScalar(u8, calls, '\n');
    const first = lines.next().?;
    const second = lines.next().?;
    const author_dir = try std.fmt.allocPrint(gpa, "-C {s} ", .{sb.workdir});
    defer gpa.free(author_dir);
    const critic_dir = try std.fmt.allocPrint(gpa, "-C {s} ", .{other});
    defer gpa.free(critic_dir);
    try testing.expect(std.mem.indexOf(u8, first, author_dir) != null);
    try testing.expect(std.mem.indexOf(u8, first, "--sandbox read-only") != null);
    try testing.expect(std.mem.indexOf(u8, first, "model_reasoning_effort=\"high\"") != null);
    try testing.expect(std.mem.indexOf(u8, second, critic_dir) != null);
    try testing.expect(std.mem.indexOf(u8, second, "--sandbox workspace-write") != null);
    try testing.expect(std.mem.indexOf(u8, second, "model_reasoning_effort") == null);

    // The binding's idle timeout reaches the provider: a silent child is interrupted.
    try sb.writeCodexFile(io, gpa, "mode", "hang\n");
    const sleeper = try root.session("sleeper", .{});
    try testing.expectError(error.TurnUncertain, sleeper.prompt(root, "Wait.", .{}));
    run.finish(.ok);

    const bytes = try sb.readJournal(io, gpa);
    defer gpa.free(bytes);
    _ = try expectWellFormedJournal(gpa, bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"interruption\":\"timed_out\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"session\":\"root/critic.1\",\"scope\":\"root\",\"role\":\"critic\",\"provider\":\"codex\"") != null);
    try testing.expectEqual(@as(usize, 3), countEvents(bytes, "session_created"));
}

test "workflow: wire repair sends a concise follow-up and keeps usage from every attempt" {
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const steps = [_]TapeDriver.Step{
        .{ .output = "verdict: ship", .usage = tokens(10, 2) },
        .{ .output = "{\"verdict\":\"ship\"}", .usage = tokens(5, 1) },
    };
    var tape = try TapeDriver.init(gpa, &steps);
    defer tape.deinit();

    const run = try TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {});
    defer run.deinit();
    const root = run.root();
    try root.set("draft", "A draft.");
    const critic = try root.session("critic", .{});

    var detail: wf.TurnDetail = .{};
    const v = try critic.generate(Verdict, root, "Judge the draft.", .{ .detail = &detail });
    try testing.expectEqualStrings("ship", v.verdict);
    try testing.expectEqual(@as(u32, 2), detail.attempts);
    try testing.expectEqual(@as(u64, 15), inputTokens(detail.usage));
    try testing.expectEqual(@as(u64, 15), inputTokens(run.usage()));

    const calls = tape.calls.items;
    try testing.expectEqual(@as(usize, 2), calls.len);
    try testing.expectEqual(@as(u32, 2), calls[1].ref.attempt);
    try testing.expectEqual(@as(u32, 1), calls[1].ref.generation);
    try testing.expect(std.mem.indexOf(u8, calls[1].prompt, "JSON value") != null);
    try testing.expect(std.mem.indexOf(u8, calls[1].prompt, "rejected: Syntax at $") != null);
    try testing.expect(std.mem.indexOf(u8, calls[1].prompt, "Judge the draft.") == null);
    run.finish(.ok);

    const bytes = try sb.readJournal(io, gpa);
    defer gpa.free(bytes);
    _ = try expectWellFormedJournal(gpa, bytes);
    try testing.expectEqual(@as(usize, 1), countEvents(bytes, "turn_attempt_rejected"));
    try testing.expect(std.mem.indexOf(u8, bytes, "\"output\":\"verdict: ship\",\"output_truncated\":false,\"repair\":true") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"attempts\":2,\"outcome\":\"completed\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, ",\"result\":{\"verdict\":\"ship\"}}\n") != null);
}

test "workflow: repair stops after three attempts or on a non-continuable session" {
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const steps = [_]TapeDriver.Step{
        .{ .output = "nope 1" },
        .{ .output = "nope 2" },
        .{ .outcome = .invalid_output, .output = "{broken", .reason = "structured answer is not valid JSON" },
        .{ .role = "author", .output = "{}", .continuable = false },
    };
    var tape = try TapeDriver.init(gpa, &steps);
    defer tape.deinit();

    const run = try TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {});
    defer run.deinit();
    const root = run.root();
    const critic = try root.session("critic", .{});
    try testing.expectError(error.InvalidOutput, critic.generate(Verdict, root, "Judge.", .{}));
    try testing.expectEqual(@as(usize, 3), tape.calls.items.len);
    try testing.expectEqual(@as(u32, 3), tape.calls.items[2].ref.attempt);

    const author = try root.session("author", .{});
    try testing.expectError(error.InvalidOutput, author.generate(Verdict, root, "Judge.", .{}));
    try testing.expectEqual(@as(usize, 4), tape.calls.items.len);
    run.finish(.ok);

    const bytes = try sb.readJournal(io, gpa);
    defer gpa.free(bytes);
    try testing.expectEqual(@as(usize, 4), countEvents(bytes, "turn_attempt_rejected"));
    try testing.expect(std.mem.indexOf(u8, bytes, "MissingKey at $.verdict") != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "\"outcome\":\"invalid_output\""));
}

test "workflow: codec.ResourceError keeps billed usage and never triggers repair" {
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const steps = [_]TapeDriver.Step{
        .{ .output = "{\"verdict\":\"needs memory\"}", .usage = tokens(7, 3) },
        .{ .output = "{\"verdict\":\"never sent\"}" },
    };
    var tape = try TapeDriver.init(gpa, &steps);
    defer tape.deinit();

    const run = try TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {});
    defer run.deinit();
    const root = run.root();
    const critic = try root.session("critic", .{});

    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
    try testing.expectError(error.OutOfMemory, critic.generate(Verdict, root, "Judge.", .{ .result_alloc = failing.allocator() }));
    try testing.expectEqual(@as(usize, 1), tape.calls.items.len);
    try testing.expectEqual(@as(u64, 7), inputTokens(run.usage()));
    run.finish(.ok);

    const bytes = try sb.readJournal(io, gpa);
    defer gpa.free(bytes);
    try testing.expectEqual(@as(usize, 0), countEvents(bytes, "turn_attempt_rejected"));
    try testing.expect(std.mem.indexOf(u8, bytes, "\"outcome\":\"error\",\"reason\":\"OutOfMemory\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"input\":7") != null);
}

test "workflow: an uncertain turn latches the session and blocks further dispatch" {
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const steps = [_]TapeDriver.Step{
        .{ .outcome = .uncertain, .reason = "transport lost after dispatch", .usage = tokens(4, 0) },
        .{ .output = "fresh answer" },
        .{ .outcome = .failed, .reason = "provider refused", .accepted = false },
    };
    var tape = try TapeDriver.init(gpa, &steps);
    defer tape.deinit();

    const run = try TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {});
    defer run.deinit();
    const root = run.root();
    const author = try root.session("author", .{});
    try testing.expectError(error.TurnUncertain, author.prompt(root, "Go.", .{}));
    try testing.expectError(error.SessionUncertain, author.prompt(root, "Again.", .{}));
    try testing.expectEqual(@as(usize, 1), tape.calls.items.len);

    // A fresh session is unaffected; a definite failure is not uncertain.
    const fresh = try root.session("author", .{});
    _ = try fresh.prompt(root, "Go.", .{});
    try testing.expectError(error.TurnFailed, fresh.prompt(root, "Again.", .{}));
    try testing.expectEqualStrings("root/author.2", tape.calls.items[2].ref.session);
    run.finish(.ok);

    const bytes = try sb.readJournal(io, gpa);
    defer gpa.free(bytes);
    try testing.expectEqual(@as(usize, 3), countEvents(bytes, "turn_started"));
    try testing.expect(std.mem.indexOf(u8, bytes, "\"outcome\":\"uncertain\",\"reason\":\"transport lost after dispatch\"") != null);
}

test "workflow: PromptTooLarge is reported before anything is journaled or dispatched" {
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var tape = try TapeDriver.init(gpa, &.{});
    defer tape.deinit();

    var opts = sb.options(&tape_roles);
    opts.max_prompt_bytes = 64;
    const run = try TapeFlow.Run.init(gpa, io, &tape, opts, {});
    defer run.deinit();
    const root = run.root();
    const diff: [80]u8 = @splat('x');
    try root.set("diff", &diff);
    const author = try root.session("author", .{});
    try testing.expectError(error.PromptTooLarge, author.prompt(root, "Review.", .{}));
    // Narrowing the context brings the prompt under budget.
    try testing.expectError(error.TurnFailed, author.prompt(root, "Review.", .{ .context = .none }));
    try testing.expectEqual(@as(usize, 1), tape.calls.items.len);
    run.finish(.ok);

    const bytes = try sb.readJournal(io, gpa);
    defer gpa.free(bytes);
    try testing.expectEqual(@as(usize, 1), countEvents(bytes, "turn_started"));
}

test "workflow: a failed write-ahead turn_started blocks dispatch" {
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const steps = [_]TapeDriver.Step{.{ .output = "never sent" }};
    var tape = try TapeDriver.init(gpa, &steps);
    defer tape.deinit();

    const run = try TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {});
    defer run.deinit();
    const root = run.root();
    const author = try root.session("author", .{});

    const before = try sb.readJournal(io, gpa);
    defer gpa.free(before);

    // Swap in a read-only descriptor for the same file: every write now fails for real.
    const read_only = try std.Io.Dir.cwd().openFile(io, run.journalPath(), .{});
    run.journal.file.close(io);
    run.journal.file = read_only;

    if (author.prompt(root, "Go.", .{})) |_| {
        return error.TestUnexpectedResult;
    } else |err| {
        try testing.expect(err != error.TurnFailed);
    }
    try testing.expectEqual(@as(usize, 0), tape.calls.items.len);
    try testing.expectEqual(@as(u32, 0), author.generation);
    try testing.expect(run.journal.faulted);
    try testing.expectError(error.JournalFaulted, root.set("late", "value"));
    run.finish(.failed);

    const after = try sb.readJournal(io, gpa);
    defer gpa.free(after);
    try testing.expectEqualStrings(before, after);
    try testing.expectEqual(@as(usize, 0), countEvents(after, "turn_started"));
}

test "workflow: LIFO teardown aggregates close errors without masking turn outcomes" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const roles = [_]wf.RoleBinding{
        .{ .role = "author", .provider = .codex, .model = "gpt-6.2-sol", .access = .@"read-only" },
        .{ .role = "critic", .provider = .codex, .model = "gpt-6.2-sol", .access = .@"read-only" },
    };
    var live = sb.liveDriver();
    const LiveFlow = wf.Workflow(LiveDriver, void);
    const run = try LiveFlow.Run.init(gpa, io, &live, sb.options(&roles), {});
    defer run.deinit();
    const root = run.root();

    try sb.writeCodexFile(io, gpa, "archive_mode", "fail\n");
    {
        const review = try root.enter("review");
        defer review.close();
        const author = try review.session("author", .{});
        _ = try review.session("critic", .{}); // never started: nothing to release
        try testing.expectEqualStrings("answer 1", try author.prompt(review, "One.", .{}));
        const inner = try review.enter("inner");
        const critic = try inner.session("critic", .{});
        try testing.expectEqualStrings("answer 2", try critic.prompt(inner, "Two.", .{}));
        // `inner` is left open: closing `review` tears it down first (LIFO).
    }

    const errs = run.closeErrors();
    try testing.expectEqual(@as(usize, 2), errs.len);
    try testing.expectEqualStrings("root/review.1/inner.1/critic.1", errs[0].session);
    try testing.expectEqualStrings("root/review.1/author.1", errs[1].session);
    try testing.expectEqual(wf.CloseErrorKind.release_unconfirmed, errs[0].kind);
    try testing.expect(errs[0].message != null);
    run.finish(.ok);

    const bytes = try sb.readJournal(io, gpa);
    defer gpa.free(bytes);
    _ = try expectWellFormedJournal(gpa, bytes);
    try expectBefore(bytes, "\"session_closed\",\"session\":\"root/review.1/inner.1/critic.1\"", "\"scope_ended\",\"scope\":\"root/review.1/inner.1\"");
    try expectBefore(bytes, "\"scope_ended\",\"scope\":\"root/review.1/inner.1\"", "\"session_closed\",\"session\":\"root/review.1/critic.1\"");
    try expectBefore(bytes, "\"session_closed\",\"session\":\"root/review.1/critic.1\"", "\"session_closed\",\"session\":\"root/review.1/author.1\"");
    try expectBefore(bytes, "\"session_closed\",\"session\":\"root/review.1/author.1\"", "\"scope_ended\",\"scope\":\"root/review.1\"");
    try testing.expect(std.mem.indexOf(u8, bytes, "\"session\":\"root/review.1/critic.1\",\"started\":false,\"release_confirmed\":true") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"event\":\"run_ended\",\"run_id\":\"run-test\",\"outcome\":\"ok\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"close_error_count\":2") != null);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, bytes, "\"outcome\":\"completed\""));
}

test "workflow: RecordDriver captures dispatched turns that replay wire repair on TapeDriver" {
    const io = testing.io;
    const gpa = testing.allocator;

    const script = [_]TapeDriver.Step{
        .{ .output = "not json", .usage = tokens(10, 1), .native_id = "thread-a" },
        .{ .output = "{\"verdict\":\"ship\"}", .usage = tokens(6, 2), .native_id = "thread-a" },
    };
    var source = try TapeDriver.init(gpa, &script);
    defer source.deinit();
    const Recorder = wf.RecordDriver(TapeDriver);
    var recorder = Recorder.init(gpa, &source);
    defer recorder.deinit();

    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        const run = try wf.Workflow(Recorder, void).Run.init(gpa, io, &recorder, sb.options(&tape_roles), {});
        defer run.deinit();
        const critic = try run.root().session("critic", .{});
        var detail: wf.TurnDetail = .{};
        const v = try critic.generate(Verdict, run.root(), "Judge.", .{ .detail = &detail });
        try testing.expectEqualStrings("ship", v.verdict);
        try testing.expectEqual(@as(u32, 2), detail.attempts);
        try testing.expectEqualStrings("thread-a", detail.native_id.?);
        // An undispatched turn (the source tape is exhausted) is not recorded.
        try testing.expectError(error.TurnFailed, critic.prompt(run.root(), "More.", .{}));
        run.finish(.ok);
    }

    const recorded = recorder.tape();
    try testing.expectEqual(@as(usize, 2), recorded.len);
    try testing.expectEqualStrings("critic", recorded[0].role.?);
    try testing.expectEqualStrings("root/critic.1", recorded[0].session.?);
    try testing.expectEqual(@as(u32, 1), recorded[0].attempt.?);
    try testing.expectEqualStrings("not json", recorded[0].output);
    try testing.expectEqual(@as(u32, 2), recorded[1].attempt.?);
    try testing.expect(recorded[1].continuable);

    var replay = try TapeDriver.init(gpa, recorded);
    defer replay.deinit();
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);
    const run = try TapeFlow.Run.init(gpa, io, &replay, sb.options(&tape_roles), {});
    defer run.deinit();
    const critic = try run.root().session("critic", .{});
    var detail: wf.TurnDetail = .{};
    const v = try critic.generate(Verdict, run.root(), "Judge.", .{ .detail = &detail });
    try testing.expectEqualStrings("ship", v.verdict);
    try testing.expectEqual(@as(u32, 2), detail.attempts);
    try testing.expectEqual(@as(u64, 16), inputTokens(run.usage()));
    try testing.expectEqual(@as(usize, 0), replay.remaining());
    run.finish(.ok);
}

test "workflow: explicit scope and run verdicts; deinit without finish records aborted" {
    const io = testing.io;
    const gpa = testing.allocator;

    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        var tape = try TapeDriver.init(gpa, &.{});
        defer tape.deinit();
        const run = try TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {});
        defer run.deinit();
        const root = run.root();
        {
            const review = try root.enter("review");
            defer review.close();
            review.fail("ReviewRejected");
        }
        {
            const ok = try root.enter("review");
            defer ok.close();
        }
        run.finish(.failed);

        const bytes = try sb.readJournal(io, gpa);
        defer gpa.free(bytes);
        try testing.expectEqual(@as(usize, 8), try expectWellFormedJournal(gpa, bytes));
        try testing.expect(std.mem.indexOf(u8, bytes, "\"event\":\"scope_ended\",\"scope\":\"root/review.1\",\"outcome\":\"failed\",\"failure\":\"ReviewRejected\"}") != null);
        try testing.expect(std.mem.indexOf(u8, bytes, "\"event\":\"scope_ended\",\"scope\":\"root/review.2\",\"outcome\":\"ok\"}") != null);
        try testing.expect(std.mem.indexOf(u8, bytes, "\"event\":\"run_ended\",\"run_id\":\"run-test\",\"outcome\":\"failed\"") != null);
    }
    {
        var sb = try Sandbox.init(gpa, io);
        defer sb.deinit(gpa);
        var tape = try TapeDriver.init(gpa, &.{});
        defer tape.deinit();
        const run = try TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {});
        _ = try run.root().enter("left-open");
        run.deinit();

        const bytes = try sb.readJournal(io, gpa);
        defer gpa.free(bytes);
        try expectBefore(bytes, "\"scope_ended\",\"scope\":\"root/left-open.1\"", "\"scope_ended\",\"scope\":\"root\"");
        try testing.expect(std.mem.indexOf(u8, bytes, "\"outcome\":\"aborted\"") != null);
    }
}

test "workflow: Run.init refuses an existing run.jsonl" {
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var tape = try TapeDriver.init(gpa, &.{});
    defer tape.deinit();

    const run = try TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {});
    defer run.deinit();
    try testing.expectError(error.PathAlreadyExists, TapeFlow.Run.init(gpa, io, &tape, sb.options(&tape_roles), {}));
    run.finish(.ok);
}

test "workflow: Run.init failure removes the run.jsonl it created" {
    const io = testing.io;
    var sb = try Sandbox.init(testing.allocator, io);
    defer sb.deinit(testing.allocator);
    var tape = try TapeDriver.init(testing.allocator, &.{});
    defer tape.deinit();

    // Fail each allocation in turn until Run.init succeeds; every failure must leave no file.
    var fail_index: usize = 0;
    while (true) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(testing.allocator, .{ .fail_index = fail_index });
        if (TapeFlow.Run.init(failing.allocator(), io, &tape, sb.options(&tape_roles), {})) |run| {
            run.deinit();
            break;
        } else |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            const path = try std.fs.path.join(testing.allocator, &.{ sb.evidence, "run.jsonl" });
            defer testing.allocator.free(path);
            try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, path, .{}));
        }
    }
    try testing.expect(fail_index > 0);
}

test "workflow: cancellation interrupts a live turn, latches the session, and marks the scope canceled" {
    if (builtin.os.tag != .linux) return;
    const io = testing.io;
    const gpa = testing.allocator;
    var sb = try Sandbox.init(gpa, io);
    defer sb.deinit(gpa);
    try sb.writeCodexFile(io, gpa, "mode", "hang\n");

    const Notifier = struct {
        io: std.Io,
        started: std.Io.Event = .unset,

        pub fn onEvent(self: *@This(), ev: agent.Event) void {
            if (ev == .step_started) self.started.set(self.io);
        }
    };
    const LiveFlow = wf.Workflow(LiveDriver, *Notifier);

    const roles = [_]wf.RoleBinding{
        .{ .role = "author", .provider = .codex, .model = "gpt-6.2-sol", .access = .@"read-only", .idle_timeout_ms = null },
    };
    var notifier: Notifier = .{ .io = io };
    var live = sb.liveDriver();
    const run = try LiveFlow.Run.init(gpa, io, &live, sb.options(&roles), &notifier);
    defer run.deinit();
    const root = run.root();

    const review = try root.enter("review");
    const author = try review.session("author", .{});

    const Worker = struct {
        fn hang(sess: *LiveFlow.Session, scope: *LiveFlow.Scope, out: *?wf.TurnError) void {
            if (sess.prompt(scope, "Hang until canceled.", .{})) |_| {
                out.* = null;
            } else |err| {
                out.* = err;
            }
        }
    };
    var result: ?wf.TurnError = null;
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, Worker.hang, .{ author, review, &result });
    try notifier.started.wait(io);
    group.cancel(io);

    try testing.expectEqual(@as(?wf.TurnError, error.Canceled), result);
    try testing.expectError(error.SessionUncertain, author.prompt(review, "Again.", .{}));
    review.close();
    run.finish(.canceled);

    const bytes = try sb.readJournal(io, gpa);
    defer gpa.free(bytes);
    _ = try expectWellFormedJournal(gpa, bytes);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"outcome\":\"canceled\"") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"event\":\"scope_ended\",\"scope\":\"root/review.1\",\"outcome\":\"canceled\"}") != null);
    try testing.expect(std.mem.indexOf(u8, bytes, "\"event\":\"run_ended\",\"run_id\":\"run-test\",\"outcome\":\"canceled\"") != null);
}
