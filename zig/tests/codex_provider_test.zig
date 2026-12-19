//! Wave 2C: Codex CLI argv/env golden, pure Fold, rollout discovery,
//! and end-to-end `fake-codex` integration tests.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const codec = @import("codec");
const build_options = @import("build_options");

const codex = agent.codex_cli;
const proc = agent.proc;
const types = agent.types;

const sample_uuid_str = "01a25d32-e778-7f43-a411-59f248a668be";
const sample_uuid: types.NativeId = sample_uuid_str;
const other_uuid_str = "ffffffff-ffff-4fff-8fff-ffffffffffff";
const other_uuid: types.NativeId = other_uuid_str;

// ============================================================================
// Test helpers
// ============================================================================

const TestSandbox = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    workdir: []u8,
    codex_home: []u8,

    fn init(gpa: std.mem.Allocator, io: std.Io) !TestSandbox {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);

        const workdir = try std.fs.path.join(gpa, &.{ root, "work" });
        errdefer gpa.free(workdir);
        try std.Io.Dir.cwd().createDirPath(io, workdir);

        const codex_home = try std.fs.path.join(gpa, &.{ root, "codex_home" });
        errdefer gpa.free(codex_home);
        try std.Io.Dir.cwd().createDirPath(io, codex_home);

        return .{
            .tmp = tmp,
            .root = root,
            .workdir = workdir,
            .codex_home = codex_home,
        };
    }

    fn deinit(self: *TestSandbox, gpa: std.mem.Allocator) void {
        gpa.free(self.codex_home);
        gpa.free(self.workdir);
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn writeCodexFile(self: *const TestSandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, rel });
        defer gpa.free(path);
        if (std.fs.path.dirname(path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
        const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, data);
    }

    fn readCodexFile(self: *const TestSandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8) ![]u8 {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, rel });
        defer gpa.free(path);
        const f = try std.Io.Dir.cwd().openFile(io, path, .{});
        defer f.close(io);
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(gpa);
        var buf: [4096]u8 = undefined;
        while (true) {
            const n = f.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) break;
            try out.appendSlice(gpa, buf[0..n]);
        }
        return try out.toOwnedSlice(gpa);
    }

    fn codexFileExists(self: *const TestSandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8) !bool {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, rel });
        defer gpa.free(path);
        std.Io.Dir.cwd().access(io, path, .{}) catch return false;
        return true;
    }
};

fn buildParentEnvWithSecrets(gpa: std.mem.Allocator) !std.process.Environ.Map {
    var env = std.process.Environ.Map.init(gpa);
    errdefer env.deinit();
    try env.put("HOME", "/home/tester");
    try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
    try env.put("LANG", "C.UTF-8");
    try env.put("LC_ALL", "C.UTF-8");
    try env.put("LC_CTYPE", "C.UTF-8");
    try env.put("TZ", "UTC");
    try env.put("PLANTED_SECRET", "must-not-leak");
    try env.put("OPENAI_API_KEY", "sk-secret");
    try env.put("ANTHROPIC_API_KEY", "sk-ant-secret");
    try env.put("DIFFUSION_API_KEY", "df-secret");
    try env.put("CODEX_HOME", "/wrong/parent/codex_home");
    try env.put("AGENT_CALLER", "shell");
    try env.put("CUSTOM_PASS", "allowed-when-requested");
    return env;
}

fn expectStringSliceEq(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |exp, act| {
        try testing.expectEqualStrings(exp, act);
    }
}

fn parseTraceLineArgv(arena: std.mem.Allocator, trace_jsonl: []const u8, line_index: usize) ![]const []const u8 {
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, trace_jsonl, "\n"), '\n');
    var idx: usize = 0;
    while (it.next()) |line| : (idx += 1) {
        if (idx == line_index) {
            const val = try codex.parseBoundedJsonValue(arena, line, codex.MAX_EVENT_BYTES);
            const argv_arr = val.object.get("argv").?.array;
            const out = try arena.alloc([]const u8, argv_arr.items.len);
            for (argv_arr.items, 0..) |item, i| {
                out[i] = item.string;
            }
            return out;
        }
    }
    return error.TestExpectedEqual;
}

fn countFilesWithPrefix(io: std.Io, dir_path: []const u8, prefix: []const u8) !usize {
    var d = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    var count: usize = 0;
    while (try it.next(io)) |entry| {
        if (std.mem.startsWith(u8, entry.name, prefix)) count += 1;
    }
    return count;
}

fn waitPidGone(io: std.Io, pid: std.os.linux.pid_t, max_wait_ms: u64) bool {
    const linux = std.os.linux;
    const deadline = proc.deadlineFromMs(std.Io.Clock.awake.now(io), max_wait_ms);
    while (true) {
        const rc = linux.kill(pid, @fromBackingInt(0));
        if (linux.errno(rc) == .SRCH) return true;
        if (std.Io.Clock.awake.now(io).nanoseconds >= deadline.nanoseconds) return false;
        io.sleep(.fromMilliseconds(10), .awake) catch {};
    }
}

// ============================================================================
// 1. Golden argv, harness_args validation & strict child env isolation
// ============================================================================

test "codex_cli: golden argv for fresh, resume, and archive" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Fresh turn with full access, effort, output schema, and harness args.
    const fresh_full = try codex.buildTurnArgv(a, .{
        .program = "codex",
        .workdir = "/work",
        .model = "gpt-6.2-sol",
        .access = .full,
        .effort = .high,
        .schema_path = "/state/schema.json",
        .harness_args = &.{ "--enable", "web_search", "-c", "foo=bar" },
        .native_id = null,
    });
    try expectStringSliceEq(&.{
        "codex",
        "exec",
        "--skip-git-repo-check",
        "-C",
        "/work",
        "--sandbox",
        "danger-full-access",
        "--json",
        "--model",
        "gpt-6.2-sol",
        "-c",
        "approval_policy=never",
        "-c",
        "model_reasoning_effort=\"high\"",
        "--output-schema",
        "/state/schema.json",
        "--enable",
        "web_search",
        "-c",
        "foo=bar",
        "--",
        "-",
    }, fresh_full);

    // Fresh turns for workspace and read-only access modes (no effort, no schema).
    const fresh_ws = try codex.buildTurnArgv(a, .{
        .workdir = "/work",
        .model = "gpt-6.2-sol",
        .access = .workspace,
    });
    try expectStringSliceEq(&.{
        "codex",
        "exec",
        "--skip-git-repo-check",
        "-C",
        "/work",
        "--sandbox",
        "workspace-write",
        "--json",
        "--model",
        "gpt-6.2-sol",
        "-c",
        "approval_policy=never",
        "--",
        "-",
    }, fresh_ws);

    const fresh_ro = try codex.buildTurnArgv(a, .{
        .workdir = "/work",
        .model = "gpt-6.2-sol",
        .access = .@"read-only",
    });
    try expectStringSliceEq(&.{
        "codex",
        "exec",
        "--skip-git-repo-check",
        "-C",
        "/work",
        "--sandbox",
        "read-only",
        "--json",
        "--model",
        "gpt-6.2-sol",
        "-c",
        "approval_policy=never",
        "--",
        "-",
    }, fresh_ro);

    // Resume with workspace access: emits --sandbox workspace-write and
    // -c approval_policy=never, while omitting opening harness_args.
    const resume_ws = try codex.buildTurnArgv(a, .{
        .workdir = "/work",
        .model = "gpt-6.2-sol",
        .access = .workspace,
        .effort = .low,
        .harness_args = &.{"--ignored-on-resume"},
        .native_id = sample_uuid,
    });
    try expectStringSliceEq(&.{
        "codex",
        "exec",
        "--skip-git-repo-check",
        "-C",
        "/work",
        "--sandbox",
        "workspace-write",
        "--json",
        "--model",
        "gpt-6.2-sol",
        "-c",
        "approval_policy=never",
        "-c",
        "model_reasoning_effort=\"low\"",
        "resume",
        "--",
        sample_uuid_str,
        "-",
    }, resume_ws);

    // Resume with full access: emits --sandbox danger-full-access and
    // -c approval_policy=never, omitting opening harness_args.
    const resume_full = try codex.buildTurnArgv(a, .{
        .workdir = "/work",
        .model = "gpt-6.2-sol",
        .access = .full,
        .effort = null,
        .harness_args = &.{"--ignored-on-resume"},
        .native_id = sample_uuid,
    });
    try expectStringSliceEq(&.{
        "codex",
        "exec",
        "--skip-git-repo-check",
        "-C",
        "/work",
        "--sandbox",
        "danger-full-access",
        "--json",
        "--model",
        "gpt-6.2-sol",
        "-c",
        "approval_policy=never",
        "resume",
        "--",
        sample_uuid_str,
        "-",
    }, resume_full);

    // Resume with read-only access: emits --sandbox read-only and -c approval_policy=never, still omits harness_args.
    const resume_ro = try codex.buildTurnArgv(a, .{
        .workdir = "/work",
        .model = "gpt-6.2-sol",
        .access = .@"read-only",
        .effort = .xhigh,
        .schema_path = "/state/s.json",
        .harness_args = &.{"--ignored-on-resume"},
        .native_id = sample_uuid,
    });
    try expectStringSliceEq(&.{
        "codex",
        "exec",
        "--skip-git-repo-check",
        "-C",
        "/work",
        "--sandbox",
        "read-only",
        "--json",
        "--model",
        "gpt-6.2-sol",
        "-c",
        "approval_policy=never",
        "-c",
        "model_reasoning_effort=\"xhigh\"",
        "--output-schema",
        "/state/s.json",
        "resume",
        "--",
        sample_uuid_str,
        "-",
    }, resume_ro);

    // Archive argv.
    const archive_argv = try codex.buildArchiveArgv(a, "codex", sample_uuid);
    try expectStringSliceEq(&.{ "codex", "archive", sample_uuid_str }, archive_argv);
}

test "codex_cli: config.checkHarnessArgs rejects all session-owned flags (including bypass forms) and accepts benign flags" {
    const gpa = testing.allocator;
    try agent.config.checkHarnessArgs(.@"codex-exec", &.{ "--enable", "feat", "-c", "custom_flag=true", "--config=other=1" }, false, gpa, null);

    const rejected = [_][]const []const u8{
        &.{"--"},
        &.{"resume"},
        &.{"fork"},
        &.{"review"},
        &.{"--full-auto"},
        &.{"--dangerously-bypass-approvals-and-sandbox"},
        &.{"--json"},
        &.{ "-C", "/tmp" },
        &.{"-C/tmp"},
        &.{ "--cd", "/tmp" },
        &.{"--cd=/tmp"},
        &.{ "-m", "gpt-5" },
        &.{"-mgpt-5"},
        &.{ "--model", "gpt-5" },
        &.{"--model=gpt-5"},
        &.{ "-s", "read-only" },
        &.{"-sread-only"},
        &.{ "--sandbox", "read-only" },
        &.{"--sandbox=read-only"},
        &.{ "-a", "never" },
        &.{"-anever"},
        &.{ "--ask-for-approval", "never" },
        &.{"--ask-for-approval=never"},
        &.{ "--output-schema", "/tmp/s.json" },
        &.{"--output-schema=/tmp/s.json"},
        &.{ "-c", "approval_policy=on-request" },
        &.{ "--config", "sandbox_mode=read-only" },
        &.{"--config=model_reasoning_effort=\"high\""},
        &.{"-capproval_policy=never"},
        &.{"-c=sandbox_mode=read-only"},
        &.{ "-c", "\"approval_policy\"=never" },
        &.{ "-c", "model=gpt-5" },
        &.{"-c"},
        &.{""},
        &.{"bad\x00arg"},
    };
    for (rejected) |args| {
        try testing.expectError(
            error.ForbiddenHarnessArg,
            agent.config.checkHarnessArgs(.@"codex-exec", args, false, gpa, null),
        );
    }
}

test "codex_cli: buildChildEnv isolates secrets, keeps LC_*, respects pass_env, and pins CODEX_HOME/AGENT_CALLER" {
    const gpa = testing.allocator;
    var parent = try buildParentEnvWithSecrets(gpa);
    defer parent.deinit();

    var child = try codex.buildChildEnv(
        gpa,
        &parent,
        "/canonical/codex_home",
        &.{ "CUSTOM_PASS", "CODEX_HOME", "AGENT_CALLER" },
    );
    defer child.deinit();

    // Allowed keys preserved.
    try testing.expectEqualStrings("/home/tester", child.get("HOME").?);
    try testing.expectEqualStrings("/usr/local/bin:/usr/bin:/bin", child.get("PATH").?);
    try testing.expectEqualStrings("C.UTF-8", child.get("LANG").?);
    try testing.expectEqualStrings("C.UTF-8", child.get("LC_ALL").?);
    try testing.expectEqualStrings("C.UTF-8", child.get("LC_CTYPE").?);
    try testing.expectEqualStrings("UTC", child.get("TZ").?);
    try testing.expectEqualStrings("allowed-when-requested", child.get("CUSTOM_PASS").?);

    // Pinned keys cannot be overridden by parent or pass_env.
    try testing.expectEqualStrings("/canonical/codex_home", child.get("CODEX_HOME").?);
    try testing.expectEqualStrings("codex", child.get("AGENT_CALLER").?);

    // Secrets dropped.
    try testing.expect(child.get("PLANTED_SECRET") == null);
    try testing.expect(child.get("OPENAI_API_KEY") == null);
    try testing.expect(child.get("ANTHROPIC_API_KEY") == null);
    try testing.expect(child.get("DIFFUSION_API_KEY") == null);
}

// ============================================================================
// 2. Unified bounded JSON parser + schema / structured output validation
// ============================================================================

test "codex_cli: validateOutputSchema and validateStructuredOutput enforce unique-key JSON" {
    const gpa = testing.allocator;

    // Valid schemas.
    try codex.validateOutputSchema(gpa, "{\"type\":\"object\",\"properties\":{\"ok\":{\"type\":\"boolean\"}}}");

    // Invalid schemas.
    try testing.expectError(error.EmptySchema, codex.validateOutputSchema(gpa, ""));
    try testing.expectError(error.EmptySchema, codex.validateOutputSchema(gpa, "   \n\t "));
    try testing.expectError(error.SchemaNotObject, codex.validateOutputSchema(gpa, "[]"));
    try testing.expectError(error.SchemaNotObject, codex.validateOutputSchema(gpa, "\"string\""));
    try testing.expectError(error.SchemaNotObject, codex.validateOutputSchema(gpa, "42"));
    try testing.expectError(error.SchemaNotObject, codex.validateOutputSchema(gpa, "true"));
    try testing.expectError(error.SchemaNotObject, codex.validateOutputSchema(gpa, "null"));
    try testing.expectError(error.DuplicateKey, codex.validateOutputSchema(gpa, "{\"type\":\"object\",\"type\":\"object\"}"));
    try testing.expectError(error.DuplicateKey, codex.validateOutputSchema(gpa, "{\"properties\":{\"a\":1,\"a\":2}}"));
    try testing.expectError(error.InvalidJson, codex.validateOutputSchema(gpa, "{unterminated"));
    try testing.expectError(error.InvalidJson, codex.validateOutputSchema(gpa, "{}{}"));
    try testing.expectError(error.InvalidUtf8, codex.validateOutputSchema(gpa, "{\"a\":\"\xff\"}"));

    // Valid structured outputs.
    try codex.validateStructuredOutput(gpa, "{\"ok\":true,\"items\":[1,2,3]}");
    try codex.validateStructuredOutput(gpa, "[1,2,3]");
    try codex.validateStructuredOutput(gpa, "\"hello\"");

    // Invalid structured outputs.
    try testing.expectError(error.EmptyOutput, codex.validateStructuredOutput(gpa, "  "));
    try testing.expectError(error.DuplicateKey, codex.validateStructuredOutput(gpa, "{\"ok\":true,\"ok\":false}"));
    try testing.expectError(error.InvalidJson, codex.validateStructuredOutput(gpa, "not valid json {"));
    try testing.expectError(error.InvalidJson, codex.validateStructuredOutput(gpa, "{\"ok\":true} {\"extra\":1}"));
    try testing.expectError(error.InvalidUtf8, codex.validateStructuredOutput(gpa, "{\"a\":\"\xfe\"}"));
}

// ============================================================================
// 3. Pure Fold + Usage accumulation unit tests
// ============================================================================

test "codex_cli: pure Fold happy path, answer replacement, unknown events, and usage math" {
    const gpa = testing.allocator;

    var fold = codex.Fold.init(gpa, null);
    defer fold.deinit();

    // 1. thread.started
    {
        const sr = try fold.step("{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}");
        try testing.expectEqualStrings("thread.started", sr.kind);
        try testing.expect(sr.identity_captured);
        try testing.expectEqualStrings(sample_uuid_str, fold.nativeId().?);
        fold.resetScratch();
    }

    // 2. turn.started
    {
        const sr = try fold.step("{\"type\":\"turn.started\"}");
        try testing.expectEqualStrings("turn.started", sr.kind);
        try testing.expect(!sr.identity_captured);
        fold.resetScratch();
    }

    // 3. unknown event preserved
    {
        const sr = try fold.step("{\"type\":\"custom.progress\",\"step\":1}");
        try testing.expectEqualStrings("custom.progress", sr.kind);
        fold.resetScratch();
    }

    // 4. non-agent_message item ignored
    {
        const sr = try fold.step("{\"type\":\"item.completed\",\"item\":{\"type\":\"reasoning\",\"text\":\"thinking\"}}");
        try testing.expectEqualStrings("item.completed", sr.kind);
        try testing.expect(fold.answer == null);
        fold.resetScratch();
    }

    // 5. first agent_message, then replaced by second agent_message
    {
        _ = try fold.step("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"draft\"}}");
        try testing.expectEqualStrings("draft", fold.answer.?);
        _ = try fold.step("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"final answer\"}}");
        try testing.expectEqualStrings("final answer", fold.answer.?);
        fold.resetScratch();
    }

    // 6. turn.completed with full usage fields
    {
        const sr = try fold.step(
            "{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":100,\"cached_input_tokens\":40,\"cache_write_input_tokens\":12,\"output_tokens\":30,\"reasoning_output_tokens\":8,\"cost_usd\":0.0125}}",
        );
        try testing.expectEqualStrings("turn.completed", sr.kind);
        fold.resetScratch();
    }

    try testing.expect(fold.isComplete());

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const usage = (try fold.buildUsage(arena.allocator(), "gpt-6.2-sol")).?;
    const mu = usage.models.get("gpt-6.2-sol").?;
    try testing.expectEqual(@as(u64, 60), mu.tokens.input);
    try testing.expectEqual(@as(u64, 40), mu.tokens.cache.read);
    try testing.expectEqual(@as(u64, 12), mu.tokens.cache.write);
    try testing.expectEqual(@as(u64, 22), mu.tokens.output);
    try testing.expectEqual(@as(u64, 8), mu.tokens.reasoning);
    try testing.expectApproxEqAbs(@as(f64, 0.0125), mu.cost_usd.?, 1e-9);
}

test "codex_cli: pure Fold usage floor math and multi-turn Usage.models accumulation" {
    const gpa = testing.allocator;

    // Floor math: cached > input and reasoning > output clamp to 0 via saturating subtraction.
    var fold = codex.Fold.init(gpa, sample_uuid);
    defer fold.deinit();
    _ = try fold.step("{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}");
    _ = try fold.step("{\"type\":\"turn.started\"}");
    // Empty string answer is valid (distinct from missing answer).
    _ = try fold.step("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"\"}}");
    _ = try fold.step("{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":3,\"cached_input_tokens\":10,\"output_tokens\":2,\"reasoning_output_tokens\":9}}");
    try testing.expect(fold.isComplete());
    try testing.expectEqualStrings("", fold.answer.?);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const usage1 = (try fold.buildUsage(a, "gpt-6.2-sol")).?;
    const m1 = usage1.models.get("gpt-6.2-sol").?;
    try testing.expectEqual(@as(u64, 0), m1.tokens.input);
    try testing.expectEqual(@as(u64, 10), m1.tokens.cache.read);
    try testing.expectEqual(@as(u64, 0), m1.tokens.output);
    try testing.expectEqual(@as(u64, 9), m1.tokens.reasoning);

    const delta_entries = try a.alloc(codec.Map(types.ModelUsage).Entry, 2);
    delta_entries[0] = .{
        .key = "gpt-6.2-sol",
        .value = .{
            .tokens = .{ .input = 50, .output = 25, .reasoning = 5, .cache = .{ .read = 2, .write = 4 } },
            .cost_usd = 0.02,
        },
    };
    delta_entries[1] = .{
        .key = "gpt-6.1-sol",
        .value = .{
            .tokens = .{ .input = 7, .output = 3 },
            .cost_usd = 0.005,
        },
    };
    const usage2: types.Usage = .{ .models = .{ .entries = delta_entries } };
    const acc = (try types.mergeUsageLossy(a, usage1, usage2)).?;
    try testing.expectEqual(@as(usize, 2), acc.models.len());

    const sol62 = acc.models.get("gpt-6.2-sol").?;
    try testing.expectEqual(@as(u64, 50), sol62.tokens.input);
    try testing.expectEqual(@as(u64, 25), sol62.tokens.output);
    try testing.expectEqual(@as(u64, 14), sol62.tokens.reasoning);
    try testing.expectEqual(@as(u64, 12), sol62.tokens.cache.read);
    try testing.expectEqual(@as(u64, 4), sol62.tokens.cache.write);
    try testing.expectApproxEqAbs(@as(f64, 0.02), sol62.cost_usd.?, 1e-9);

    const sol61 = acc.models.get("gpt-6.1-sol").?;
    try testing.expectEqual(@as(u64, 7), sol61.tokens.input);
    try testing.expectEqual(@as(u64, 3), sol61.tokens.output);
}

test "codex_cli: pure Fold diagnostic error/turn.failed allow subsequent completion" {
    const gpa = testing.allocator;

    // Standalone `error` followed by `turn.completed` still completes.
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        _ = try fold.step("{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}");
        _ = try fold.step("{\"type\":\"turn.started\"}");
        _ = try fold.step("{\"type\":\"error\",\"message\":\"transient reconnect warning\"}");
        try testing.expectEqualStrings("transient reconnect warning", fold.diagnostic_failure.?);
        _ = try fold.step("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"recovered\"}}");
        _ = try fold.step("{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":5,\"output_tokens\":2}}");
        try testing.expect(fold.isComplete());
        try testing.expectEqualStrings("recovered", fold.answer.?);
    }

    // Standalone `turn.failed` without completion records diagnostic and leaves fold incomplete.
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        _ = try fold.step("{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}");
        _ = try fold.step("{\"type\":\"turn.started\"}");
        _ = try fold.step("{\"type\":\"turn.failed\",\"error\":{\"message\":\"rate limited\"}}");
        try testing.expectEqualStrings("rate limited", fold.diagnostic_failure.?);
        try testing.expect(!fold.isComplete());
    }
}

test "codex_cli: pure Fold rejects protocol violations, duplicate/wrong thread IDs, and oversized lines" {
    const gpa = testing.allocator;

    // Duplicate thread.started.
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        _ = try fold.step("{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}");
        try testing.expectError(
            error.ProtocolViolation,
            fold.step("{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}"),
        );
    }

    // Wrong thread_id on resume.
    {
        var fold = codex.Fold.init(gpa, sample_uuid);
        defer fold.deinit();
        try testing.expectError(
            error.ProtocolViolation,
            fold.step("{\"type\":\"thread.started\",\"thread_id\":\"" ++ other_uuid_str ++ "\"}"),
        );
    }

    // Invalid UUID in thread.started.
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        try testing.expectError(
            error.ProtocolViolation,
            fold.step("{\"type\":\"thread.started\",\"thread_id\":\"not-a-uuid\"}"),
        );
    }

    // turn.started before thread.started.
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        try testing.expectError(error.ProtocolViolation, fold.step("{\"type\":\"turn.started\"}"));
    }

    // turn.completed before turn.started.
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        _ = try fold.step("{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}");
        try testing.expectError(error.ProtocolViolation, fold.step("{\"type\":\"turn.completed\"}"));
    }

    // Non-object, missing type, empty type, duplicate field, malformed JSON, invalid UTF-8, oversized line.
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        fold.max_event_bytes = 64;

        try testing.expectError(error.ProtocolViolation, fold.step("[1,2,3]"));
        try testing.expectError(error.ProtocolViolation, fold.step("{\"x\":1}"));
        try testing.expectError(error.ProtocolViolation, fold.step("{\"type\":\"\"}"));
        try testing.expectError(error.ProtocolViolation, fold.step("{\"type\":\"a\",\"type\":\"b\"}"));
        try testing.expectError(error.ProtocolViolation, fold.step("{bad json"));
        try testing.expectError(error.ProtocolViolation, fold.step("{\"type\":\"\xff\"}"));
        try testing.expectError(error.LineTooLong, fold.step("{\"type\":\"custom\",\"pad\":\"01234567890123456789012345678901234567890123456789\"}"));
    }
}

// ============================================================================
// 4. Rollout discovery, cached Dir.statFile fast path, recursive fallback & mutation
// ============================================================================

test "codex_cli: findRollout recursive walk, cached Dir.statFile fast path, move fallback, and mutation detection" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try TestSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const rel1 = "2026/12/09/rollout-2026-12-09T00-00-00-" ++ sample_uuid_str ++ ".jsonl";
    try sb.writeCodexFile(io, gpa, "sessions/" ++ rel1, "{\"turn\":1}\n");

    // 1. First lookup (no cache) uses recursive walk.
    var found1 = (try codex.findRollout(gpa, io, sb.codex_home, sample_uuid, null, false)).?;
    defer found1.deinit(gpa);
    try testing.expect(!found1.used_fast_path);
    try testing.expectEqualStrings(rel1, found1.relpath);
    try testing.expect(found1.stat.size > 0);

    // 2. Second lookup with cached relpath hits single Dir.statFile fast path.
    var found2 = (try codex.findRollout(gpa, io, sb.codex_home, sample_uuid, found1.relpath, false)).?;
    defer found2.deinit(gpa);
    try testing.expect(found2.used_fast_path);
    try testing.expectEqualStrings(rel1, found2.relpath);
    try testing.expect(!found1.stat.isMutated(found2.stat));

    // 3. Mutating rollout (appending bytes) changes stat.
    try sb.writeCodexFile(io, gpa, "sessions/" ++ rel1, "{\"turn\":1}\n{\"turn\":2}\n");
    var found3 = (try codex.findRollout(gpa, io, sb.codex_home, sample_uuid, found1.relpath, false)).?;
    defer found3.deinit(gpa);
    try testing.expect(found3.used_fast_path);
    try testing.expect(found1.stat.isMutated(found3.stat));

    // 4. Moving rollout to a new date subdir triggers recursive fallback from stale cache.
    const rel2 = "2026/12/10/rollout-2026-12-10T00-00-00-" ++ sample_uuid_str ++ ".jsonl";
    const old_abs = try std.fs.path.join(gpa, &.{ sb.codex_home, "sessions", rel1 });
    defer gpa.free(old_abs);
    const new_dir = try std.fs.path.join(gpa, &.{ sb.codex_home, "sessions", "2026/12/10" });
    defer gpa.free(new_dir);
    try std.Io.Dir.cwd().createDirPath(io, new_dir);
    const new_abs = try std.fs.path.join(gpa, &.{ sb.codex_home, "sessions", rel2 });
    defer gpa.free(new_abs);
    try std.Io.Dir.cwd().rename(old_abs, .cwd(), new_abs, io);

    var found4 = (try codex.findRollout(gpa, io, sb.codex_home, sample_uuid, rel1, false)).?;
    defer found4.deinit(gpa);
    try testing.expect(!found4.used_fast_path);
    try testing.expectEqualStrings(rel2, found4.relpath);

    // 5. Path traversal cached relpath is ignored safely (falls back to walk).
    var found5 = (try codex.findRollout(gpa, io, sb.codex_home, sample_uuid, "../escape", false)).?;
    defer found5.deinit(gpa);
    try testing.expect(!found5.used_fast_path);
    try testing.expectEqualStrings(rel2, found5.relpath);
}

// ============================================================================
// 5. End-to-end fake-codex integration tests
// ============================================================================

test "codex_cli e2e: start, EventStream ordering, trace argv, per-turn access on resume, and archive" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try TestSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var parent_env = try buildParentEnvWithSecrets(gpa);
    defer parent_env.deinit();

    var ring: [16]agent.EventEnvelope = undefined;
    var stream = agent.EventStream.init(gpa, &ring);
    defer stream.deinit(io);

    const Turn1Worker = struct {
        fn run(
            alloc: std.mem.Allocator,
            w_io: std.Io,
            sbox: *const TestSandbox,
            penv: *const std.process.Environ.Map,
            ev_stream: *agent.EventStream,
        ) !codex.ProviderTurnResult {
            defer ev_stream.close(w_io);
            return codex.runTurn(alloc, w_io, .{
                .program = build_options.fake_codex_bin,
                .workdir = sbox.workdir,
                .codex_home = sbox.codex_home,
                .model = "gpt-6.2-sol",
                .access = .full,
                .effort = .medium,
                .harness_args = &.{ "--enable", "test_feature" },
                .prompt = "hello turn 1",
                .parent_env = penv,
                .events = ev_stream,
            });
        }
    };

    var fut = try io.concurrent(Turn1Worker.run, .{ gpa, io, &sb, &parent_env, &stream });
    var fut_joined = false;
    defer if (!fut_joined) {
        stream.close(io);
        var discarded = fut.cancel(io) catch null;
        if (discarded) |*r| r.deinit();
    };
    const EventTag = std.meta.Tag(agent.Event);
    var kinds: std.ArrayList(EventTag) = .empty;
    defer kinds.deinit(gpa);

    while (stream.next(io)) |env_val| {
        var env = env_val;
        defer env.deinit(gpa);
        try kinds.append(gpa, std.meta.activeTag(env.event));
    } else |err| switch (err) {
        error.Closed => {},
        error.Canceled => return err,
    }

    fut_joined = true;
    var r1 = try fut.await(io);
    defer r1.deinit();

    try testing.expect(r1.exec_confirmed);
    try testing.expectEqual(types.OutcomeKind.completed, r1.outcome.kind());
    try testing.expectEqualStrings("answer 1", r1.outcome.completed.output);
    try testing.expect(r1.native_id != null);
    try testing.expect(r1.rollout_relpath != null);
    try testing.expectEqual(@as(usize, 4), kinds.items.len);
    try testing.expectEqual(EventTag.session_bound, kinds.items[0]);
    try testing.expectEqual(EventTag.step_started, kinds.items[1]);
    try testing.expectEqual(EventTag.text_delta, kinds.items[2]);
    try testing.expectEqual(EventTag.step_ended, kinds.items[3]);

    // Check usage math from fake-codex (input=10, cached=4, output=7, reasoning=2).
    const usage1 = r1.outcome.completed.usage.?;
    const m1 = usage1.models.get("gpt-6.2-sol").?;
    try testing.expectEqual(@as(u64, 6), m1.tokens.input);
    try testing.expectEqual(@as(u64, 4), m1.tokens.cache.read);
    try testing.expectEqual(@as(u64, 5), m1.tokens.output);
    try testing.expectEqual(@as(u64, 2), m1.tokens.reasoning);

    // Zero leaked secrets!
    try testing.expect(!try sb.codexFileExists(io, gpa, "leaks"));

    const nid = r1.native_id.?;
    const cached_rel = r1.rollout_relpath.?;

    // Turn 2: resume with explicit .full access (uses cached rollout_relpath, omits harness_args).
    var r2 = try codex.runTurn(gpa, io, .{
        .program = build_options.fake_codex_bin,
        .workdir = sb.workdir,
        .codex_home = sb.codex_home,
        .model = "gpt-6.2-sol",
        .access = .full,
        .effort = .medium,
        .harness_args = &.{"--should-be-omitted"},
        .native_id = nid,
        .rollout_relpath = cached_rel,
        .prompt = "hello turn 2",
        .parent_env = &parent_env,
    });
    defer r2.deinit();

    try testing.expect(r2.exec_confirmed);
    try testing.expectEqual(types.OutcomeKind.completed, r2.outcome.kind());
    try testing.expectEqualStrings("answer 2", r2.outcome.completed.output);
    try testing.expectEqualStrings(cached_rel, r2.rollout_relpath.?);

    // Turn 3: resume with explicit .@"read-only" access.
    var r3 = try codex.runTurn(gpa, io, .{
        .program = build_options.fake_codex_bin,
        .workdir = sb.workdir,
        .codex_home = sb.codex_home,
        .model = "gpt-6.2-sol",
        .access = .@"read-only",
        .effort = null,
        .native_id = nid,
        .rollout_relpath = r2.rollout_relpath,
        .prompt = "hello turn 3",
        .parent_env = &parent_env,
    });
    defer r3.deinit();

    try testing.expect(r3.exec_confirmed);
    try testing.expectEqual(types.OutcomeKind.completed, r3.outcome.kind());
    try testing.expectEqualStrings("answer 3", r3.outcome.completed.output);

    // Verify exact trace.jsonl argvs for all 3 invocations!
    const trace = try sb.readCodexFile(io, gpa, "trace.jsonl");
    defer gpa.free(trace);
    var trace_arena = std.heap.ArenaAllocator.init(gpa);
    defer trace_arena.deinit();

    const argv1 = try parseTraceLineArgv(trace_arena.allocator(), trace, 0);
    try expectStringSliceEq(&.{
        "exec",
        "--skip-git-repo-check",
        "-C",
        sb.workdir,
        "--sandbox",
        "danger-full-access",
        "--json",
        "--model",
        "gpt-6.2-sol",
        "-c",
        "approval_policy=never",
        "-c",
        "model_reasoning_effort=\"medium\"",
        "--enable",
        "test_feature",
        "--",
        "-",
    }, argv1);

    const argv2 = try parseTraceLineArgv(trace_arena.allocator(), trace, 1);
    try expectStringSliceEq(&.{
        "exec",
        "--skip-git-repo-check",
        "-C",
        sb.workdir,
        "--sandbox",
        "danger-full-access",
        "--json",
        "--model",
        "gpt-6.2-sol",
        "-c",
        "approval_policy=never",
        "-c",
        "model_reasoning_effort=\"medium\"",
        "resume",
        "--",
        nid,
        "-",
    }, argv2);

    const argv3 = try parseTraceLineArgv(trace_arena.allocator(), trace, 2);
    try expectStringSliceEq(&.{
        "exec",
        "--skip-git-repo-check",
        "-C",
        sb.workdir,
        "--sandbox",
        "read-only",
        "--json",
        "--model",
        "gpt-6.2-sol",
        "-c",
        "approval_policy=never",
        "resume",
        "--",
        nid,
        "-",
    }, argv3);

    // Delete workdir before archive to verify neutral cwd fallback to codex_home!
    try std.Io.Dir.cwd().deleteTree(io, sb.workdir);

    var arch = try codex.archiveSession(gpa, io, .{
        .program = build_options.fake_codex_bin,
        .workdir = sb.workdir,
        .codex_home = sb.codex_home,
        .native_id = nid,
        .parent_env = &parent_env,
    });
    defer arch.deinit();
    try testing.expect(arch.release_confirmed);
    try testing.expect(!arch.already_archived);
    try testing.expect(arch.warning == null);

    // Second archive sees rollout in archived_sessions/ and skips spawn.
    var arch2 = try codex.archiveSession(gpa, io, .{
        .program = build_options.fake_codex_bin,
        .workdir = sb.workdir,
        .codex_home = sb.codex_home,
        .native_id = nid,
        .parent_env = &parent_env,
    });
    defer arch2.deinit();
    try testing.expect(arch2.release_confirmed);
    try testing.expect(arch2.already_archived);
}

test "codex_cli e2e: live EventStream delivery and EventEnvelope ownership across buffer reuse" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try TestSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    try sb.writeCodexFile(io, gpa, "mode", "stream");

    var ring: [16]agent.EventEnvelope = undefined;
    var stream = agent.EventStream.init(gpa, &ring);
    defer stream.deinit(io);

    const StreamWorker = struct {
        fn run(alloc: std.mem.Allocator, w_io: std.Io, sbox: *const TestSandbox, s: *agent.EventStream) !codex.ProviderTurnResult {
            defer s.close(w_io);
            return codex.runTurn(alloc, w_io, .{
                .program = build_options.fake_codex_bin,
                .workdir = sbox.workdir,
                .codex_home = sbox.codex_home,
                .model = "gpt-6.2-sol",
                .access = .workspace,
                .prompt = "stream live",
                .events = s,
            });
        }
    };

    var fut = try io.concurrent(StreamWorker.run, .{ gpa, io, &sb, &stream });
    var fut_joined = false;
    defer if (!fut_joined) {
        stream.close(io);
        var discarded = fut.cancel(io) catch null;
        if (discarded) |*r| r.deinit();
    };
    var saved: std.ArrayList(agent.EventEnvelope) = .empty;
    defer {
        for (saved.items) |*e| e.deinit(gpa);
        saved.deinit(gpa);
    }

    while (stream.next(io)) |env| {
        const is_started = env.event == .step_started;
        try saved.append(gpa, env);
        if (is_started) {
            // Signal fake-codex live while the child is still running!
            try sb.writeCodexFile(io, gpa, "observed", "1\n");
        }
    } else |err| switch (err) {
        error.Closed => {},
        error.Canceled => return err,
    }

    fut_joined = true;
    var res = try fut.await(io);
    defer res.deinit();

    try testing.expectEqual(types.OutcomeKind.completed, res.outcome.kind());
    const streamed = try sb.readCodexFile(io, gpa, "streamed");
    defer gpa.free(streamed);
    try testing.expectEqualStrings("yes\n", streamed);
    try testing.expectEqual(@as(usize, 4), saved.items.len);
    try testing.expectEqual(std.meta.Tag(agent.Event).step_ended, std.meta.activeTag(saved.items[3].event));
}

test "codex_cli e2e: unchanged-rollout, norollout, crash-after-thread, crash-before-thread, turn-failed, partial-line -> uncertain" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;

    // 1. norollout on fresh turn -> uncertain (accepted = true)
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "norollout");

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "hello",
        });
        defer r.deinit();
        try testing.expectEqual(types.OutcomeKind.uncertain, r.outcome.kind());
        try testing.expect(r.outcome.uncertain.accepted);
        try testing.expect(r.native_id != null);
    }

    // 2. unchanged-rollout on resume -> uncertain (accepted = true)
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var r1 = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "turn 1",
        });
        defer r1.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, r1.outcome.kind());

        try sb.writeCodexFile(io, gpa, "mode", "unchanged-rollout");
        var r2 = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .native_id = r1.native_id,
            .rollout_relpath = r1.rollout_relpath,
            .prompt = "turn 2",
        });
        defer r2.deinit();
        try testing.expectEqual(types.OutcomeKind.uncertain, r2.outcome.kind());
        try testing.expect(r2.outcome.uncertain.accepted);
        try testing.expect(std.mem.indexOf(u8, r2.outcome.uncertain.reason, "mutat") != null);
    }

    // 3. crash-after-thread -> uncertain (accepted = true, native_id captured)
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "crash-after-thread");

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "hello",
        });
        defer r.deinit();
        try testing.expectEqual(types.OutcomeKind.uncertain, r.outcome.kind());
        try testing.expect(r.outcome.uncertain.accepted);
        try testing.expect(r.native_id != null);
        try testing.expectEqualStrings(r.native_id.?, r.outcome.uncertain.request_id);
        try testing.expect(std.mem.indexOf(u8, r.outcome.uncertain.reason, "simulated transport loss") != null);
    }

    // 4. crash-before-thread -> uncertain (accepted = false, native_id == null, request_id == codex-exec)
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "crash-before-thread");

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "hello",
        });
        defer r.deinit();
        try testing.expect(r.exec_confirmed);
        try testing.expectEqual(types.OutcomeKind.uncertain, r.outcome.kind());
        try testing.expect(!r.outcome.uncertain.accepted);
        try testing.expect(r.native_id == null);
        try testing.expectEqualStrings(codex.LOCAL_REQUEST_ID, r.outcome.uncertain.request_id);
    }

    // 5. turn-failed -> uncertain with diagnostic message preserved
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "turn-failed");

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "hello",
        });
        defer r.deinit();
        try testing.expectEqual(types.OutcomeKind.uncertain, r.outcome.kind());
        try testing.expect(r.outcome.uncertain.accepted);
        try testing.expect(std.mem.indexOf(u8, r.outcome.uncertain.reason, "simulated turn failure") != null);
    }

    // 6. partial-line, duplicate-thread, wrong-thread-id, missing-answer -> uncertain
    for ([_][]const u8{ "partial-line", "duplicate-thread", "missing-answer" }) |mode| {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", mode);

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "hello",
        });
        defer r.deinit();
        try testing.expectEqual(types.OutcomeKind.uncertain, r.outcome.kind());
    }
}

test "codex_cli e2e: diagnostic error-then-complete and unknown-event succeed" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;

    for ([_][]const u8{ "error-then-complete", "unknown-event", "chunked-stream" }) |mode| {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", mode);

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "hello",
        });
        defer r.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, r.outcome.kind());
        try testing.expectEqualStrings("answer 1", r.outcome.completed.output);
    }
}

test "codex_cli e2e: definite pre-exec failures (ENOENT, blank prompt, missing resume rollout)" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try TestSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    // 1. ENOENT -> definite .failed with exec_confirmed == false
    {
        var r = try codex.runTurn(gpa, io, .{
            .program = "/nonexistent/definitely-missing-codex-binary",
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "hello",
        });
        defer r.deinit();
        try testing.expect(!r.exec_confirmed);
        try testing.expectEqual(types.OutcomeKind.failed, r.outcome.kind());
        try testing.expect(std.mem.indexOf(u8, r.outcome.failed.reason, "ENOENT") != null);
    }

    // 2. Blank prompt -> definite .failed pre-launch
    {
        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "   \t\n ",
        });
        defer r.deinit();
        try testing.expect(!r.exec_confirmed);
        try testing.expectEqual(types.OutcomeKind.failed, r.outcome.kind());
        try testing.expect(!try sb.codexFileExists(io, gpa, "calls"));
    }

    // 3. Missing rollout before resume -> definite .failed pre-launch without invoking fake-codex
    {
        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .native_id = sample_uuid,
            .prompt = "resume missing",
        });
        defer r.deinit();
        try testing.expect(!r.exec_confirmed);
        try testing.expectEqual(types.OutcomeKind.failed, r.outcome.kind());
        try testing.expect(!try sb.codexFileExists(io, gpa, "calls"));
    }
}

test "codex_cli e2e: --output-schema valid, invalid_schema pre-launch, and invalid_output resumable" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try TestSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const schema_dir = try std.fs.path.join(gpa, &.{ sb.root, "schema_tmp" });
    defer gpa.free(schema_dir);
    try std.Io.Dir.cwd().createDirPath(io, schema_dir);

    // 1. Invalid schema rejected pre-launch (fake-codex never spawned).
    {
        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "hello",
            .output_schema = "{\"type\":\"object\",\"type\":\"object\"}",
            .schema_dir = schema_dir,
        });
        defer r.deinit();
        try testing.expect(!r.exec_confirmed);
        try testing.expectEqual(types.OutcomeKind.invalid_schema, r.outcome.kind());
        try testing.expect(!try sb.codexFileExists(io, gpa, "calls"));
        try testing.expectEqual(@as(usize, 0), try countFilesWithPrefix(io, schema_dir, "schema-"));
    }

    // 2. Valid schema + valid JSON output -> .completed and temp schema file unlinked!
    {
        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "give json",
            .output_schema = "{\"type\":\"object\",\"properties\":{\"ok\":{\"type\":\"boolean\"}}}",
            .schema_dir = schema_dir,
        });
        defer r.deinit();
        try testing.expect(r.exec_confirmed);
        try testing.expectEqual(types.OutcomeKind.completed, r.outcome.kind());
        try testing.expectEqualStrings("{\"ok\":true}", r.outcome.completed.output);
        try testing.expectEqual(@as(usize, 0), try countFilesWithPrefix(io, schema_dir, "schema-"));
    }

    // 3. Valid schema + invalid JSON answer -> .invalid_output (with usage & rollout retained so session is resumable!)
    {
        try sb.writeCodexFile(io, gpa, "mode", "invalid-answer");
        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "give broken json",
            .output_schema = "{\"type\":\"object\"}",
            .schema_dir = schema_dir,
        });
        defer r.deinit();
        try testing.expect(r.exec_confirmed);
        try testing.expectEqual(types.OutcomeKind.invalid_output, r.outcome.kind());
        try testing.expectEqualStrings("not valid json {", r.outcome.invalid_output.output);
        try testing.expect(r.outcome.invalid_output.usage != null);
        try testing.expect(r.native_id != null);
        try testing.expect(r.rollout_relpath != null);
        try testing.expectEqual(@as(usize, 0), try countFilesWithPrefix(io, schema_dir, "schema-"));

        // Confirm session is genuinely resumable after .invalid_output!
        try sb.writeCodexFile(io, gpa, "mode", "ok");
        var r_next = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .native_id = r.native_id,
            .rollout_relpath = r.rollout_relpath,
            .prompt = "retry valid json",
            .output_schema = "{\"type\":\"object\"}",
            .schema_dir = schema_dir,
        });
        defer r_next.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, r_next.outcome.kind());
        try testing.expectEqualStrings("{\"ok\":true}", r_next.outcome.completed.output);
    }
}

test "codex_cli e2e: retained-output, retained-input, and stderr-flood complete cleanly" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;

    // 1. retained-output: finishes promptly after bounded post_exit_drain_ms despite grandchild holding stdout/stderr.
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "retained-output");
        try sb.writeCodexFile(io, gpa, "retain_ms", "1500");

        const start = std.Io.Clock.awake.now(io);
        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "retained output",
            .post_exit_drain_ms = 120,
        });
        defer r.deinit();
        const elapsed_ms: i64 = @intCast(@divTrunc(std.Io.Clock.awake.now(io).nanoseconds - start.nanoseconds, std.time.ns_per_ms));

        try testing.expectEqual(types.OutcomeKind.completed, r.outcome.kind());
        try testing.expect(elapsed_ms < 1000);

        // Clean up the surviving background grandchild before test exits.
        if (sb.readCodexFile(io, gpa, "retained")) |pid_txt| {
            defer gpa.free(pid_txt);
            const trimmed = std.mem.trim(u8, pid_txt, " \t\r\n");
            if (std.fmt.parseInt(std.os.linux.pid_t, trimmed, 10)) |gpid| {
                _ = std.os.linux.kill(gpid, .KILL);
            } else |_| {}
        } else |_| {}
    }

    // 2. retained-input: completes cleanly without hanging on stdin.
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "retained-input");
        try sb.writeCodexFile(io, gpa, "retain_ms", "1500");

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "retained input",
            .post_exit_drain_ms = 120,
        });
        defer r.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, r.outcome.kind());

        if (sb.readCodexFile(io, gpa, "retained")) |pid_txt| {
            defer gpa.free(pid_txt);
            const trimmed = std.mem.trim(u8, pid_txt, " \t\r\n");
            if (std.fmt.parseInt(std.os.linux.pid_t, trimmed, 10)) |gpid| {
                _ = std.os.linux.kill(gpid, .KILL);
            } else |_| {}
        } else |_| {}
    }

    // 3. stderr-flood: drains >128KiB stderr without deadlock and emits bounded diagnostic event.
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "stderr-flood");

        var ring: [16]agent.EventEnvelope = undefined;
        var stream = agent.EventStream.init(gpa, &ring);
        defer stream.deinit(io);

        const FloodWorker = struct {
            fn run(alloc: std.mem.Allocator, w_io: std.Io, sbox: *const TestSandbox, s: *agent.EventStream) !codex.ProviderTurnResult {
                defer s.close(w_io);
                return codex.runTurn(alloc, w_io, .{
                    .program = build_options.fake_codex_bin,
                    .workdir = sbox.workdir,
                    .codex_home = sbox.codex_home,
                    .model = "gpt-6.2-sol",
                    .access = .full,
                    .prompt = "flood stderr",
                    .events = s,
                });
            }
        };

        var fut = try io.concurrent(FloodWorker.run, .{ gpa, io, &sb, &stream });
        var saw_diag = false;
        var diag_len: usize = 0;

        while (stream.next(io)) |env_val| {
            var env = env_val;
            defer env.deinit(gpa);
            if (env.event == .diagnostic) {
                saw_diag = true;
                diag_len = env.event.diagnostic.message.len;
            }
        } else |err| switch (err) {
            error.Closed => {},
            error.Canceled => return err,
        }

        var r = try fut.await(io);
        defer r.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, r.outcome.kind());
        try testing.expect(saw_diag);
        try testing.expect(diag_len > 0);
        try testing.expect(diag_len <= codex.MAX_DIAGNOSTIC_BYTES);
    }
}

test "codex_cli e2e: hang-ignore-term cancellation kills TERM-ignoring grandchild and settles uncertain" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try TestSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    try sb.writeCodexFile(io, gpa, "mode", "hang-ignore-term");
    try sb.writeCodexFile(io, gpa, "retain_ms", "30000");

    const retained_path = try std.fs.path.join(gpa, &.{ sb.codex_home, "retained" });
    defer gpa.free(retained_path);

    const HangWorker = struct {
        fn run(alloc: std.mem.Allocator, w_io: std.Io, sbox: *const TestSandbox) !codex.ProviderTurnResult {
            return codex.runTurn(alloc, w_io, .{
                .program = build_options.fake_codex_bin,
                .workdir = sbox.workdir,
                .codex_home = sbox.codex_home,
                .model = "gpt-6.2-sol",
                .access = .full,
                .prompt = "hang forever",
                .interrupt_grace_ms = 150,
                .canceled_drain_ms = 50,
            });
        }
    };

    var fut = try io.concurrent(HangWorker.run, .{ gpa, io, &sb });
    var attempts: usize = 0;
    while (attempts < 200) : (attempts += 1) {
        if (std.Io.Dir.cwd().access(io, retained_path, .{})) |_| break else |_| {}
        try io.sleep(.fromMilliseconds(15), .awake);
    }

    var r = try fut.cancel(io);
    defer r.deinit();

    try testing.expectEqual(types.OutcomeKind.uncertain, r.outcome.kind());
    try testing.expectEqual(proc.StopReason.canceled, r.stop_reason.?);
    try testing.expect(r.outcome.uncertain.accepted);

    // Verify the TERM-ignoring grandchild was killed by unconditional SIGKILL!
    const pid_txt = try sb.readCodexFile(io, gpa, "retained");
    defer gpa.free(pid_txt);
    const grandchild_pid = try std.fmt.parseInt(std.os.linux.pid_t, std.mem.trim(u8, pid_txt, " \t\r\n"), 10);
    try testing.expect(waitPidGone(io, grandchild_pid, 2000));
}

test "codex_cli e2e: archive native_id==null skips spawn and archive-fail returns warning" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try TestSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    // 1. native_id == null -> skips archive, reports release_confirmed = true, never spawns fake-codex.
    {
        var arch = try codex.archiveSession(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .native_id = null,
        });
        defer arch.deinit();
        try testing.expect(arch.release_confirmed);
        try testing.expect(arch.skipped_no_native_id);
        try testing.expect(arch.warning == null);
        try testing.expect(!try sb.codexFileExists(io, gpa, "calls"));
    }

    // 2. archive-fail -> reports release_confirmed = false with descriptive warning.
    {
        try sb.writeCodexFile(io, gpa, "archive_mode", "fail");
        var arch = try codex.archiveSession(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .native_id = sample_uuid,
        });
        defer arch.deinit();
        try testing.expect(!arch.release_confirmed);
        try testing.expect(arch.warning != null);
        try testing.expect(std.mem.indexOf(u8, arch.warning.?, "simulated archive failure") != null);
    }
}

test "codex_cli e2e: wrong-thread-id on resume, timeout, pre-dispatch cancel, duplicate-key output, and env-probe" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;

    // 1. wrong-thread-id on resume -> uncertain
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var r1 = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "turn 1",
        });
        defer r1.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, r1.outcome.kind());

        try sb.writeCodexFile(io, gpa, "mode", "wrong-thread-id");
        var r2 = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .native_id = r1.native_id,
            .rollout_relpath = r1.rollout_relpath,
            .prompt = "turn 2 wrong id",
        });
        defer r2.deinit();
        try testing.expectEqual(types.OutcomeKind.uncertain, r2.outcome.kind());
        try testing.expect(std.mem.indexOf(u8, r2.outcome.uncertain.reason, "unexpected thread identity") != null);
    }

    // 2. timeout on slow turn -> uncertain with stop_reason == .timeout
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "slow");
        try sb.writeCodexFile(io, gpa, "delay_ms", "3000");

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "slow turn",
            .idle_timeout_ms = 120,
            .interrupt_grace_ms = 100,
        });
        defer r.deinit();
        try testing.expectEqual(types.OutcomeKind.uncertain, r.outcome.kind());
        try testing.expectEqual(proc.StopReason.idle_timeout, r.stop_reason.?);
        try testing.expect(r.outcome.uncertain.accepted);
        try testing.expect(std.mem.indexOf(u8, r.outcome.uncertain.reason, "inactivity") != null);
    }

    // 3. pre-dispatch std.Io cancellation -> definite .failed without spawning fake-codex
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);

        const PreCancelTask = struct {
            fn run(alloc: std.mem.Allocator, w_io: std.Io, sbox: *const TestSandbox, ready: *std.atomic.Value(bool)) !codex.ProviderTurnResult {
                ready.store(true, .release);
                w_io.sleep(.fromSeconds(10), .awake) catch w_io.recancel();
                return codex.runTurn(alloc, w_io, .{
                    .program = build_options.fake_codex_bin,
                    .workdir = sbox.workdir,
                    .codex_home = sbox.codex_home,
                    .model = "gpt-6.2-sol",
                    .access = .full,
                    .prompt = "canceled before launch",
                });
            }
        };

        var ready = std.atomic.Value(bool).init(false);
        var fut = try io.concurrent(PreCancelTask.run, .{ gpa, io, &sb, &ready });
        while (!ready.load(.acquire)) {
            try io.sleep(.fromMilliseconds(2), .awake);
        }
        try io.sleep(.fromMilliseconds(5), .awake);

        var r = try fut.cancel(io);
        defer r.deinit();
        try testing.expect(!r.exec_confirmed);
        try testing.expect(!r.dispatched);
        try testing.expectEqual(types.OutcomeKind.failed, r.outcome.kind());
        try testing.expectEqual(proc.StopReason.canceled, r.stop_reason.?);
        try testing.expect(!try sb.codexFileExists(io, gpa, "calls"));
    }

    // 4. duplicate-key JSON answer with --output-schema -> .invalid_output
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "answer", "{\"ok\":true,\"ok\":false}");

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "dup key json",
            .output_schema = "{\"type\":\"object\"}",
        });
        defer r.deinit();
        try testing.expectEqual(types.OutcomeKind.invalid_output, r.outcome.kind());
        try testing.expect(std.mem.indexOf(u8, r.outcome.invalid_output.reason, "duplicate") != null);
    }

    // 6. env-probe e2e verifies child process environment drops secrets and pins CODEX_HOME/AGENT_CALLER
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "env-probe");

        var parent_env = try buildParentEnvWithSecrets(gpa);
        defer parent_env.deinit();

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "probe env",
            .parent_env = &parent_env,
            .pass_env = &.{"CUSTOM_PASS"},
        });
        defer r.deinit();
        try testing.expectEqual(types.OutcomeKind.completed, r.outcome.kind());
        try testing.expect(!try sb.codexFileExists(io, gpa, "leaks"));

        const env_dump = try sb.readCodexFile(io, gpa, "env");
        defer gpa.free(env_dump);
        try testing.expect(std.mem.indexOf(u8, env_dump, "AGENT_CALLER=codex\n") != null);
        try testing.expect(std.mem.indexOf(u8, env_dump, "CUSTOM_PASS=allowed-when-requested\n") != null);
        try testing.expect(std.mem.indexOf(u8, env_dump, "LC_ALL=C.UTF-8\n") != null);
        try testing.expect(std.mem.indexOf(u8, env_dump, "PLANTED_SECRET=") == null);
        try testing.expect(std.mem.indexOf(u8, env_dump, "OPENAI_API_KEY=") == null);
        try testing.expect(std.mem.indexOf(u8, env_dump, "ANTHROPIC_API_KEY=") == null);
    }
}

fn countOpenFds(io: std.Io) !usize {
    var dir = try std.Io.Dir.cwd().openDir(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |_| {
        count += 1;
    }
    return count;
}

test "codex_cli: Fold rejects out-of-order item.completed before turn.started and after turn.completed" {
    const gpa = testing.allocator;
    const tid = "11111111-2222-4333-8444-555555555555";

    // 1. item.completed BEFORE turn.started is rejected and never sets answer.
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        _ = try fold.step("{\"type\":\"thread.started\",\"thread_id\":\"" ++ tid ++ "\"}");
        try testing.expectError(
            error.ProtocolViolation,
            fold.step("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"early\"}}"),
        );
        try testing.expect(fold.answer == null);
        try testing.expect(!fold.isComplete());
    }

    // 2. item.completed AFTER turn.completed is rejected and cannot overwrite retained answer.
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        _ = try fold.step("{\"type\":\"thread.started\",\"thread_id\":\"" ++ tid ++ "\"}");
        _ = try fold.step("{\"type\":\"turn.started\"}");
        _ = try fold.step("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"real answer\"}}");
        _ = try fold.step("{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":5,\"output_tokens\":2}}");
        try testing.expect(fold.isComplete());

        try testing.expectError(
            error.ProtocolViolation,
            fold.step("{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"spoofed\"}}"),
        );
        try testing.expectEqualStrings("real answer", fold.answer.?);
        try testing.expect(!fold.isComplete());
    }
}

test "codex_cli: findRollout recursive walk leaks zero FDs on early return" {
    if (builtin.os.tag != .linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try TestSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    const nid = "22222222-3333-4444-8555-666666666666";
    const rel = "sessions/2026/12/09/rollout-2026-12-09T00-00-00-22222222-3333-4444-8555-666666666666.jsonl";
    try sb.writeCodexFile(io, gpa, rel, "{\"turn\":1}\n");

    const fds_before = try countOpenFds(io);
    for (0..25) |_| {
        var found = (try codex.findRollout(gpa, io, sb.codex_home, nid, null, false)) orelse return error.TestUnexpectedResult;
        defer found.deinit(gpa);
        try testing.expect(!found.used_fast_path);
        try testing.expectEqualStrings("2026/12/09/rollout-2026-12-09T00-00-00-22222222-3333-4444-8555-666666666666.jsonl", found.relpath);
    }
    const fds_after = try countOpenFds(io);
    try testing.expectEqual(fds_before, fds_after);
}

test "codex_cli: post-fork transport errors, retained partial line, invalid UTF-8/oversized diagnostics, bypass harness args, and archive timeout" {
    if (builtin.os.tag != .linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    // 1. Post-fork transport errors settle `.uncertain` (`dispatched == true`), never `.failed`.
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);

        const faults_fork: proc.FaultHooks = .{ .fail_after_fork = true };
        var r1 = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "fail after fork",
            .interrupt_grace_ms = 50,
            .canceled_drain_ms = 20,
            .proc_faults = &faults_fork,
        });
        defer r1.deinit();
        try testing.expect(r1.dispatched);
        try testing.expectEqual(types.OutcomeKind.uncertain, r1.outcome.kind());

        const faults_poll: proc.FaultHooks = .{ .fail_poll_after_exec = true };
        var r2 = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "fail poll after exec",
            .interrupt_grace_ms = 50,
            .canceled_drain_ms = 20,
            .proc_faults = &faults_poll,
        });
        defer r2.deinit();
        try testing.expect(r2.dispatched);
        try testing.expectEqual(types.OutcomeKind.uncertain, r2.outcome.kind());
    }

    // 2. Retained-pipe drain deadline with trailing partial JSONL line -> `.uncertain` (never `.completed`).
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "retained-partial-line");
        try sb.writeCodexFile(io, gpa, "retain_ms", "1500");

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "retained partial line",
            .post_exit_drain_ms = 50,
        });
        defer r.deinit();
        try testing.expectEqual(types.OutcomeKind.uncertain, r.outcome.kind());
        try testing.expect(std.mem.indexOf(u8, r.outcome.uncertain.reason, "partial JSONL") != null);

        // Clean up retained grandchild so test exits cleanly.
        if (sb.readCodexFile(io, gpa, "retained")) |raw| {
            defer gpa.free(raw);
            if (std.fmt.parseInt(std.os.linux.pid_t, std.mem.trim(u8, raw, " \t\r\n"), 10)) |pid| {
                _ = std.os.linux.kill(pid, .KILL);
            } else |_| {}
        } else |_| {}
    }

    // 3. Invalid/mid-codepoint-truncated UTF-8 stderr & oversized error.message are sanitized and bounded <= 4 KiB.
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        try sb.writeCodexFile(io, gpa, "mode", "invalid-utf8-stderr");

        var r1 = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "invalid utf8 stderr",
        });
        defer r1.deinit();
        try testing.expectEqual(types.OutcomeKind.uncertain, r1.outcome.kind());
        try testing.expect(std.unicode.utf8ValidateSlice(r1.outcome.uncertain.reason));
        try testing.expect(r1.outcome.uncertain.reason.len <= codex.MAX_REASON_BYTES);
        try testing.expect(std.mem.indexOf(u8, r1.outcome.uncertain.reason, "\u{FFFD}") != null);

        try sb.writeCodexFile(io, gpa, "mode", "oversized-error-event");
        var r2 = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "oversized error",
        });
        defer r2.deinit();
        try testing.expectEqual(types.OutcomeKind.uncertain, r2.outcome.kind());
        try testing.expect(std.unicode.utf8ValidateSlice(r2.outcome.uncertain.reason));
        try testing.expect(r2.outcome.uncertain.reason.len <= codex.MAX_REASON_BYTES);
        try testing.expect(std.mem.endsWith(u8, r2.outcome.uncertain.reason, "..."));
    }

    // 4. Direct codex.runTurn rejects bypass harness-arg forms pre-dispatch.
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        const bypasses = [_][]const []const u8{
            &.{"-c=sandbox_mode=read-only"},
            &.{ "-c", "\"approval_policy\"=never" },
            &.{ "-c", "model=gpt-5" },
            &.{"-c"},
        };
        for (bypasses) |args| {
            var r = try codex.runTurn(gpa, io, .{
                .program = build_options.fake_codex_bin,
                .workdir = sb.workdir,
                .codex_home = sb.codex_home,
                .model = "gpt-6.2-sol",
                .access = .full,
                .harness_args = args,
                .prompt = "bypass",
            });
            defer r.deinit();
            try testing.expect(!r.dispatched);
            try testing.expectEqual(types.OutcomeKind.failed, r.outcome.kind());
        }
        try testing.expect(!try sb.codexFileExists(io, gpa, "calls"));
    }

    // 5. archiveSession timeout propagates typed stop_reason == .timed_out.
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        const nid = "33333333-4444-4555-8666-777777777777";
        try sb.writeCodexFile(io, gpa, "sessions/2026/12/09/rollout-2026-12-09T00-00-00-33333333-4444-4555-8666-777777777777.jsonl", "{}\n");
        try sb.writeCodexFile(io, gpa, "archive_mode", "hang");

        var ar = try codex.archiveSession(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .native_id = nid,
            .timeout_ms = 150,
        });
        defer ar.deinit();
        try testing.expect(!ar.release_confirmed);
        try testing.expectEqual(@as(?types.CloseStopReason, .timed_out), ar.stop_reason);
        try testing.expect(ar.warning != null);
    }
}

test "codex_cli: mapWireEvent covers canonical variants, tool_started input_json, tool_finished ok matrix, null usage, and lenient shapes" {
    const gpa = testing.allocator;

    // 1. Full sequence covering session_bound, step_started, tool_started (command + arguments),
    //    tool_progress, tool_finished (exit_code & status matrix), reasoning_delta (partial + final),
    //    text_delta (partial + final), diagnostic (error + turn.failed), raw_native, and step_ended (5-field usage).
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();

        var ev_arena = std.heap.ArenaAllocator.init(gpa);
        defer ev_arena.deinit();
        const a = ev_arena.allocator();

        // session_bound
        const e_bound = (try fold.stepIntoEvent(a, "{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}")).?;
        try testing.expectEqualStrings(sample_uuid_str, e_bound.session_bound.native_id);

        // step_started
        const e_start = (try fold.stepIntoEvent(a, "{\"type\":\"turn.started\"}")).?;
        try testing.expect(e_start == .step_started);

        // tool_started with real codex-cli 0.177.3 command_execution shape -> populates input_json
        const e_tool_cmd = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"item.started\",\"item\":{\"id\":\"item_1\",\"type\":\"command_execution\",\"command\":\"/usr/bin/bash -lc 'echo probe_ok'\",\"aggregated_output\":\"\",\"exit_code\":null,\"status\":\"in_progress\"}}",
        )).?;
        try testing.expectEqualStrings("item_1", e_tool_cmd.tool_started.call_id.?);
        try testing.expectEqualStrings("/usr/bin/bash -lc 'echo probe_ok'", e_tool_cmd.tool_started.name);
        try testing.expectEqualStrings("{\"command\":\"/usr/bin/bash -lc 'echo probe_ok'\"}", e_tool_cmd.tool_started.input_json.?);

        // tool_started with mcp_tool_call arguments object -> JSON-encoded input_json
        const e_tool_mcp = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"item.started\",\"item\":{\"id\":\"item_2\",\"type\":\"mcp_tool_call\",\"tool\":\"read_file\",\"arguments\":{\"path\":\"README.md\"}}}",
        )).?;
        try testing.expectEqualStrings("read_file", e_tool_mcp.tool_started.name);
        try testing.expectEqualStrings("{\"path\":\"README.md\"}", e_tool_mcp.tool_started.input_json.?);

        // tool_progress
        const e_tool_prog = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"item.updated\",\"item\":{\"id\":\"item_1\",\"type\":\"command_execution\",\"command\":\"echo hi\",\"aggregated_output\":\"hi\\n\"}}",
        )).?;
        try testing.expectEqualStrings("item_1", e_tool_prog.tool_progress.call_id.?);
        try testing.expectEqualStrings("hi\n", e_tool_prog.tool_progress.detail);

        // tool_finished matrix:
        // (a) exit_code == 0 -> ok == true
        const e_tf_zero = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"item.completed\",\"item\":{\"id\":\"item_1\",\"type\":\"command_execution\",\"command\":\"echo ok\",\"aggregated_output\":\"ok\\n\",\"exit_code\":0,\"status\":\"completed\"}}",
        )).?;
        try testing.expect(e_tf_zero.tool_finished.ok);
        try testing.expectEqualStrings("ok\n", e_tf_zero.tool_finished.output.?);

        // (b) exit_code == 1 -> ok == false
        const e_tf_one = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"item.completed\",\"item\":{\"id\":\"item_1b\",\"type\":\"command_execution\",\"command\":\"false\",\"aggregated_output\":\"\",\"exit_code\":1,\"status\":\"failed\"}}",
        )).?;
        try testing.expect(!e_tf_one.tool_finished.ok);

        // (c) exit_code absent/null + status "completed"/"succeeded"/"ok" -> ok == true
        for ([_][]const u8{ "completed", "succeeded", "ok" }) |good_status| {
            const line = try std.fmt.allocPrint(
                a,
                "{{\"type\":\"item.completed\",\"item\":{{\"id\":\"t\",\"type\":\"tool_call\",\"tool\":\"x\",\"exit_code\":null,\"status\":\"{s}\"}}}}",
                .{good_status},
            );
            const ev = (try fold.stepIntoEvent(a, line)).?;
            try testing.expect(ev.tool_finished.ok);
        }

        // (d) exit_code absent/null + status "in_progress"/"failed"/"aborted"/missing -> ok == false
        for ([_][]const u8{ "in_progress", "failed", "aborted", "unknown" }) |bad_status| {
            const line = try std.fmt.allocPrint(
                a,
                "{{\"type\":\"item.completed\",\"item\":{{\"id\":\"t\",\"type\":\"tool_call\",\"tool\":\"x\",\"exit_code\":null,\"status\":\"{s}\"}}}}",
                .{bad_status},
            );
            const ev = (try fold.stepIntoEvent(a, line)).?;
            try testing.expect(!ev.tool_finished.ok);
        }
        const e_tf_no_status = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"item.completed\",\"item\":{\"id\":\"t\",\"type\":\"tool_call\",\"tool\":\"x\"}}",
        )).?;
        try testing.expect(!e_tf_no_status.tool_finished.ok);

        // reasoning_delta (non-final + final)
        const e_r_part = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"item.updated\",\"item\":{\"id\":\"r1\",\"type\":\"reasoning\",\"text\":\"step 1\"}}",
        )).?;
        try testing.expectEqualStrings("step 1", e_r_part.reasoning_delta.text);
        try testing.expect(!e_r_part.reasoning_delta.final);

        const e_r_fin = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"item.completed\",\"item\":{\"id\":\"r1\",\"type\":\"reasoning\",\"text\":\"done thinking\"}}",
        )).?;
        try testing.expectEqualStrings("done thinking", e_r_fin.reasoning_delta.text);
        try testing.expect(e_r_fin.reasoning_delta.final);

        // text_delta (non-final + final with real codex-cli phase field)
        const e_t_part = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"item.updated\",\"item\":{\"id\":\"m1\",\"type\":\"agent_message\",\"text\":\"draft\"}}",
        )).?;
        try testing.expectEqualStrings("draft", e_t_part.text_delta.text);
        try testing.expect(!e_t_part.text_delta.final);

        const e_t_fin = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"item.completed\",\"item\":{\"id\":\"m2\",\"type\":\"agent_message\",\"text\":\"final\",\"phase\":\"final_answer\"}}",
        )).?;
        try testing.expectEqualStrings("final", e_t_fin.text_delta.text);
        try testing.expect(e_t_fin.text_delta.final);

        // error event with fallback error.message object (aligns decodeAndFold + mapWireEvent)
        const e_err = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"error\",\"error\":{\"message\":\"nested error payload\"}}",
        )).?;
        try testing.expectEqual(agent.Severity.@"error", e_err.diagnostic.severity);
        try testing.expectEqualStrings("nested error payload", e_err.diagnostic.message);
        try testing.expectEqualStrings("nested error payload", fold.diagnostic_failure.?);

        // turn.failed event -> diagnostic
        const e_tf = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"turn.failed\",\"error\":{\"message\":\"transient fail\"}}",
        )).?;
        try testing.expectEqual(agent.Severity.@"error", e_tf.diagnostic.severity);
        try testing.expectEqualStrings("transient fail", e_tf.diagnostic.message);
        try testing.expectEqualStrings("transient fail", fold.diagnostic_failure.?);

        // Unexpected upstream JSON shapes on unknown/custom events NEVER abort the turn
        const e_lenient = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"custom.telemetry\",\"thread_id\":123,\"message\":{\"nested\":true},\"usage\":[1,2,3]}",
        )).?;
        try testing.expectEqualStrings("custom.telemetry", e_lenient.raw_native.kind);

        // turn.completed with real codex-cli 0.177.3 5-field usage
        const e_done = (try fold.stepIntoEvent(
            a,
            "{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":13371,\"cached_input_tokens\":9472,\"cache_write_input_tokens\":100,\"output_tokens\":61,\"reasoning_output_tokens\":54}}",
        )).?;
        try testing.expectEqual(agent.StepStatus.completed, e_done.step_ended.status);
        const tok = e_done.step_ended.tokens.?;
        try testing.expectEqual(@as(u64, 13371 - 9472), tok.input);
        try testing.expectEqual(@as(u64, 9472), tok.cache.read);
        try testing.expectEqual(@as(u64, 100), tok.cache.write);
        try testing.expectEqual(@as(u64, 61 - 54), tok.output);
        try testing.expectEqual(@as(u64, 54), tok.reasoning);
        try testing.expect(fold.isComplete());
    }

    // 2. turn.completed with usage == null (or non-object usage) emits step_ended.tokens == null (NOT all-zeros!).
    for ([_][]const u8{
        "{\"type\":\"turn.completed\"}",
        "{\"type\":\"turn.completed\",\"usage\":null}",
        "{\"type\":\"turn.completed\",\"usage\":[]}",
    }) |completed_line| {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        var ev_arena = std.heap.ArenaAllocator.init(gpa);
        defer ev_arena.deinit();
        const a = ev_arena.allocator();

        _ = (try fold.stepIntoEvent(a, "{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}")).?;
        _ = (try fold.stepIntoEvent(a, "{\"type\":\"turn.started\"}")).?;
        _ = (try fold.stepIntoEvent(a, "{\"type\":\"item.completed\",\"item\":{\"type\":\"agent_message\",\"text\":\"ok\"}}")).?;
        const e_done = (try fold.stepIntoEvent(a, completed_line)).?;
        try testing.expectEqual(agent.StepStatus.completed, e_done.step_ended.status);
        try testing.expect(e_done.step_ended.tokens == null);
        try testing.expect(e_done.step_ended.cost_usd == null);
        try testing.expect(try fold.buildUsage(a, "gpt-6.3-astra") == null);
        try testing.expect(fold.isComplete());
    }

    // 3. thread.started with non-string thread_id cleanly returns ProtocolViolation.
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        try testing.expectError(error.ProtocolViolation, fold.step("{\"type\":\"thread.started\",\"thread_id\":123}"));
    }
}

test "codex_cli: Fold.stepIntoEvent OOM fallback preserves fold state" {
    const gpa = testing.allocator;

    // Case A: ev_alloc fails during decodeAndFold -> returns OutOfMemory without mutating fold;
    // releasing failed arena and falling back to fold.step succeeds cleanly.
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();

        const line = "{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}";
        var fail0 = testing.FailingAllocator.init(gpa, .{ .fail_index = 0 });
        try testing.expectError(error.OutOfMemory, fold.stepIntoEvent(fail0.allocator(), line));
        try testing.expect(!fold.thread_started);

        const sr = try fold.step(line);
        try testing.expect(sr.identity_captured);
        try testing.expect(fold.thread_started);
        try testing.expectEqualStrings(sample_uuid_str, fold.nativeId().?);
    }

    // Case B: decodeAndFold succeeds, mapWireEvent hits OOM (on raw_native dupe) -> returns null,
    // while fold state remains valid and committed!
    {
        var fold = codex.Fold.init(gpa, null);
        defer fold.deinit();
        _ = try fold.step("{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}");
        _ = try fold.step("{\"type\":\"turn.started\"}");

        const custom_line = "{\"type\":\"custom.big\",\"note\":\"hello\"}";
        // Find the exact allocation index where decodeAndFold finishes and mapWireEvent's dupe fails.
        var saw_null_fallback = false;
        var fail_idx: usize = 0;
        while (fail_idx < 32) : (fail_idx += 1) {
            var ev_arena = std.heap.ArenaAllocator.init(gpa);
            defer ev_arena.deinit();
            var failing = testing.FailingAllocator.init(ev_arena.allocator(), .{ .fail_index = fail_idx });
            const maybe_ev = fold.stepIntoEvent(failing.allocator(), custom_line) catch |err| switch (err) {
                error.OutOfMemory => continue,
                else => return err,
            };
            if (maybe_ev == null) {
                saw_null_fallback = true;
                break;
            }
            break;
        }
        try testing.expect(saw_null_fallback);
        try testing.expect(fold.protocol_error == null);
    }
}

test "codex_cli: pre-fork zero idle_timeout_ms returns definite .failed with .idle_timeout (not .uncertain) and findRolloutCancelable propagates Canceled" {
    if (builtin.os.tag != .linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    // 1. Pre-fork zero idle_timeout_ms -> definite .failed + stop_reason == .idle_timeout, never spawns fake-codex.
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);

        var r = try codex.runTurn(gpa, io, .{
            .program = build_options.fake_codex_bin,
            .workdir = sb.workdir,
            .codex_home = sb.codex_home,
            .model = "gpt-6.2-sol",
            .access = .full,
            .prompt = "zero idle timeout turn",
            .idle_timeout_ms = 0,
        });
        defer r.deinit();

        try testing.expect(!r.dispatched);
        try testing.expect(!r.exec_confirmed);
        try testing.expectEqual(types.OutcomeKind.failed, r.outcome.kind());
        try testing.expectEqual(@as(?proc.StopReason, .idle_timeout), r.stop_reason);
        try testing.expect(!try sb.codexFileExists(io, gpa, "calls"));
    }

    // 2. findRolloutCancelable propagates error.Canceled immediately (even with cached_relpath present).
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        const rel = "2026/12/09/rollout-2026-12-09T00-00-00-" ++ sample_uuid_str ++ ".jsonl";
        try sb.writeCodexFile(io, gpa, "sessions/" ++ rel, "{}\n");

        const CancelFindTask = struct {
            fn run(
                alloc: std.mem.Allocator,
                task_io: std.Io,
                home: []const u8,
                cached: []const u8,
                ready: *std.Io.Event,
            ) codex.FindRolloutError!?codex.RolloutInfo {
                ready.set(task_io);
                task_io.sleep(.fromSeconds(10), .awake) catch task_io.recancel();
                return codex.findRolloutCancelable(alloc, task_io, home, sample_uuid, cached, false);
            }
        };

        var ready = std.Io.Event.unset;
        var fut = try io.concurrent(CancelFindTask.run, .{ gpa, io, sb.codex_home, rel, &ready });
        try ready.wait(io);
        try testing.expectError(error.Canceled, fut.cancel(io));
    }

    // 3. emitDiagnosticEvent uses non-blocking uncancelable tryPush so teardown stderr diagnostic
    //    is delivered even on a canceled turn and never deadlocks.
    {
        var sb = try TestSandbox.init(gpa, io);
        defer sb.deinit(gpa);

        const script_path = try std.fs.path.join(gpa, &.{ sb.root, "cancel_stderr_codex.sh" });
        defer gpa.free(script_path);
        const script_body =
            "#!/bin/sh\n" ++
            "printf '{\"type\":\"thread.started\",\"thread_id\":\"" ++ sample_uuid_str ++ "\"}\\n'\n" ++
            "printf '{\"type\":\"turn.started\"}\\n'\n" ++
            "printf 'teardown-stderr-on-cancel\\n' >&2\n" ++
            "exec /bin/sleep 30\n";
        {
            const f = try std.Io.Dir.cwd().createFile(io, script_path, .{
                .truncate = true,
                .permissions = .fromMode(0o755),
            });
            defer f.close(io);
            try f.writeStreamingAll(io, script_body);
        }

        var ring: [16]agent.EventEnvelope = undefined;
        var stream = agent.EventStream.init(gpa, &ring);
        defer stream.deinit(io);

        const CancelDiagTask = struct {
            fn run(
                alloc: std.mem.Allocator,
                task_io: std.Io,
                prog: []const u8,
                sbox: *const TestSandbox,
                ev_stream: *agent.EventStream,
            ) std.mem.Allocator.Error!codex.ProviderTurnResult {
                return codex.runTurn(alloc, task_io, .{
                    .program = prog,
                    .workdir = sbox.workdir,
                    .codex_home = sbox.codex_home,
                    .model = "gpt-6.2-sol",
                    .access = .full,
                    .prompt = "cancel with stderr",
                    .events = ev_stream,
                    .interrupt_grace_ms = 100,
                    .canceled_drain_ms = 50,
                });
            }
        };

        var fut = try io.concurrent(CancelDiagTask.run, .{ gpa, io, script_path, &sb, &stream });
        // Wait for step_started so stderr has been flushed before we cancel.
        while (stream.next(io)) |env_val| {
            var env = env_val;
            const is_started = env.event == .step_started;
            env.deinit(gpa);
            if (is_started) break;
        } else |_| {}
        try io.sleep(.fromMilliseconds(20), .awake);

        var r = try fut.cancel(io);
        defer r.deinit();
        try testing.expectEqual(@as(?proc.StopReason, .canceled), r.stop_reason);

        // Drain buffered teardown diagnostic via tryNext (uncancelable).
        var saw_stderr_diag = false;
        while (stream.tryNext(io)) |env_val| {
            var env = env_val;
            defer env.deinit(gpa);
            if (env.event == .diagnostic) {
                if (std.mem.indexOf(u8, env.event.diagnostic.message, "teardown-stderr-on-cancel") != null) {
                    saw_stderr_diag = true;
                }
            }
        }
        try testing.expect(saw_stderr_diag);
    }
}
