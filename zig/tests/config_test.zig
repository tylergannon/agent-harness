//! Wave 2A: UserConfig, starter config, concurrent --create-config, selection/preflight,
//! --effort TOML-injection rejection, --harness-args, --explain, and --idle-timeout tests.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const codec = @import("codec");
const config = agent.config;

const expected_starter_json =
    \\{
    \\  "default": "sol",
    \\  "providers": {
    \\    "agy": "gemini-4-neon-low",
    \\    "claude": "sonnet",
    \\    "codex": "sol",
    \\    "codex-app-server": "sol",
    \\    "pi": "deepseek-flash"
    \\  },
    \\  "callers": {
    \\    "claude": "sol",
    \\    "codex": "opus"
    \\  },
    \\  "roles": {
    \\    "df-sprint-plan/claude": {
    \\      "model": "fable"
    \\    },
    \\    "df-sprint-plan/codex": {
    \\      "model": "sol"
    \\    }
    \\  },
    \\  "aliases": {},
    \\  "router": "diffusion",
    \\  "routers": {
    \\    "diffusion": {
    \\      "baseURL": "https://router.diffusion.io/v1",
    \\      "apiKeyEnv": "DIFFUSION_API_KEY"
    \\    }
    \\  }
    \\}
    \\
;

fn statMode(io: std.Io, dir: std.Io.Dir, rel: []const u8) !u16 {
    const st = try dir.statFile(io, rel, .{ .follow_symlinks = false });
    return @intCast(st.permissions.toMode() & 0o777);
}

fn readAllTmp(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, rel: []const u8) ![]u8 {
    const f = try dir.openFile(io, rel, .{});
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

fn countDirEntries(io: std.Io, dir: std.Io.Dir, sub_path: []const u8) !usize {
    var d = try dir.openDir(io, sub_path, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    var count: usize = 0;
    while (try it.next(io)) |_| count += 1;
    return count;
}

test "config: starter_config matches starter-config.json and round-trips via Codec(UserConfig)" {
    const gpa = testing.allocator;

    var buf: [2048]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try config.formatStarterConfigJson(&w);
    const rendered = w.buffered();

    try testing.expectEqual(@as(usize, 553), rendered.len);
    try testing.expectEqualStrings(expected_starter_json, rendered);

    var err_msg: []const u8 = "";
    defer if (err_msg.len > 0) gpa.free(err_msg);

    var loaded = try config.parseConfig(gpa, rendered, &err_msg);
    defer loaded.deinit();
    try testing.expectEqual(@as(usize, 0), err_msg.len);

    try testing.expectEqualStrings("sol", loaded.config.default.?);
    try testing.expectEqualStrings("gemini-4-neon-low", loaded.config.providers.?.get("agy").?.*);
    try testing.expectEqualStrings("sonnet", loaded.config.providers.?.get("claude").?.*);
    try testing.expectEqualStrings("sol", loaded.config.providers.?.get("codex").?.*);
    try testing.expectEqualStrings("sol", loaded.config.providers.?.get("codex-app-server").?.*);
    try testing.expectEqualStrings("deepseek-flash", loaded.config.providers.?.get("pi").?.*);
    try testing.expectEqualStrings("sol", loaded.config.callers.?.get("claude").?.*);
    try testing.expectEqualStrings("opus", loaded.config.callers.?.get("codex").?.*);
    try testing.expectEqualStrings("fable", loaded.config.roles.?.get("df-sprint-plan/claude").?.model.?);
    try testing.expectEqualStrings("sol", loaded.config.roles.?.get("df-sprint-plan/codex").?.model.?);
    try testing.expectEqual(@as(usize, 0), loaded.config.aliases.?.len());
    try testing.expectEqualStrings("diffusion", loaded.config.router.?);
    const diff = loaded.config.routers.?.get("diffusion").?;
    try testing.expectEqualStrings(config.diffusion_url, diff.baseURL);
    try testing.expectEqualStrings(config.diffusion_api_key_env, diff.apiKeyEnv);
    try testing.expect(diff.isDiffusion());

    // Re-encode decoded value via Codec(UserConfig) and verify identical compact output.
    var re_buf1: [1024]u8 = undefined;
    var re_w1 = std.Io.Writer.fixed(&re_buf1);
    try config.UserConfigCodec.encode(&re_w1, config.starter_config);

    var re_buf2: [1024]u8 = undefined;
    var re_w2 = std.Io.Writer.fixed(&re_buf2);
    try config.UserConfigCodec.encode(&re_w2, loaded.config);

    try testing.expectEqualStrings(re_w1.buffered(), re_w2.buffered());
}

test "config: real-world ~/.agent/config.json shape with sol, fable, astra, roles, routers, compaction" {
    const gpa = testing.allocator;

    const real_world_json =
        \\{
        \\  "default": "sol",
        \\  "providers": {
        \\    "agy": "gemini-4-neon-low",
        \\    "claude": "fable",
        \\    "codex": "sol",
        \\    "codex-app-server": "astra",
        \\    "pi": "deepseek-flash"
        \\  },
        \\  "callers": {
        \\    "claude": "sol",
        \\    "codex": "fable"
        \\  },
        \\  "roles": {
        \\    "df-sprint-plan/claude": { "model": "fable", "effort": "high" },
        \\    "df-sprint-plan/codex": { "model": "sol", "effort": "xhigh", "access": "workspace" },
        \\    "architect": { "model": "astra", "effort": "max", "access": "read-only" },
        \\    "reader": { "model": "fable", "access": "read-only", "tools": { "allow": ["Read", "Grep"] } },
        \\    "pi-reviewer": { "model": "deepseek-flash", "access": "read-only", "tools": { "deny": ["bash", "write"] } }
        \\  },
        \\  "aliases": {
        \\    "sol": "gpt-6.1-sol",
        \\    "flash": "gemini-4-neon-low"
        \\  },
        \\  "router": "diffusion",
        \\  "routers": {
        \\    "diffusion": {
        \\      "baseURL": "https://router.diffusion.io/v1",
        \\      "apiKeyEnv": "DIFFUSION_API_KEY"
        \\    },
        \\    "local": {
        \\      "baseURL": "http://127.0.0.1:8080/v1",
        \\      "apiKeyEnv": "LOCAL_ROUTER_KEY",
        \\      "contextWindow": 131072,
        \\      "maxTokens": 8192
        \\    }
        \\  },
        \\  "access": "workspace",
        \\  "compaction": {
        \\    "enabled": true,
        \\    "reserveTokens": 16384,
        \\    "keepRecentTokens": 20000,
        \\    "modelOverrides": {
        \\      "diffusion/deepseek-4.1-flash": {
        \\        "reserveTokens": 8192,
        \\        "keepRecentTokens": 12000
        \\      }
        \\    }
        \\  }
        \\}
    ;

    var loaded = try config.parseConfig(gpa, real_world_json, null);
    defer loaded.deinit();

    const cfg = loaded.config;
    try testing.expectEqualStrings("sol", cfg.default.?);
    try testing.expectEqual(config.Access.workspace, cfg.access.?);
    try testing.expectEqualStrings("astra", cfg.roles.?.get("architect").?.model.?);
    try testing.expectEqual(config.Effort.max, cfg.roles.?.get("architect").?.effort.?);
    try testing.expectEqual(config.Access.@"read-only", cfg.roles.?.get("architect").?.access.?);
    try testing.expectEqualStrings("Read", cfg.roles.?.get("reader").?.tools.?.allow.?[0]);
    try testing.expectEqualStrings("bash", cfg.roles.?.get("pi-reviewer").?.tools.?.deny.?[0]);
    try testing.expectEqual(@as(u64, 131072), cfg.routers.?.get("local").?.contextWindow.?);
    try testing.expectEqual(@as(u64, 8192), cfg.routers.?.get("local").?.maxTokens.?);
    try testing.expect(cfg.compaction.?.enabled.?);
    try testing.expectEqual(@as(u64, 16384), cfg.compaction.?.reserveTokens.?);
    try testing.expectEqual(@as(u64, 20000), cfg.compaction.?.keepRecentTokens.?);
    try testing.expectEqual(@as(u64, 8192), cfg.compaction.?.modelOverrides.?.get("diffusion/deepseek-4.1-flash").?.reserveTokens.?);

    // Verify ToolFilter.apply keeps order.
    const kept = try cfg.roles.?.get("reader").?.tools.?.apply(gpa, &.{ "Bash", "Grep", "Read" });
    defer gpa.free(kept);
    try testing.expectEqual(@as(usize, 2), kept.len);
    try testing.expectEqualStrings("Grep", kept[0]);
    try testing.expectEqualStrings("Read", kept[1]);

    // Verify empty `{}` config decodes cleanly.
    var empty = try config.parseConfig(gpa, "{}", null);
    defer empty.deinit();
    try testing.expect(empty.config.default == null);
    try testing.expect(empty.config.compaction == null);
}

test "config: closed objects reject unknown keys, duplicates, and bad enums with diagnostic paths" {
    const gpa = testing.allocator;

    // 1. Unknown top-level key
    {
        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(error.UnknownKey, config.parseConfig(gpa, "{\"default\":\"sol\",\"mystery\":1}", &msg));
        try testing.expect(std.mem.indexOf(u8, msg, "\"mystery\"") != null);
        try testing.expect(std.mem.indexOf(u8, msg, "$") != null);
    }

    // 2. Unknown nested key inside role
    {
        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(error.UnknownKey, config.parseConfig(gpa, "{\"roles\":{\"r\":{\"model\":\"sol\",\"extra\":true}}}", &msg));
        try testing.expect(std.mem.indexOf(u8, msg, "\"extra\"") != null);
        try testing.expect(std.mem.indexOf(u8, msg, "$.roles[0]") != null);
    }

    // 3. Unknown nested key inside router and compaction
    try testing.expectError(
        error.UnknownKey,
        config.parseConfig(gpa, "{\"routers\":{\"x\":{\"baseURL\":\"https://x\",\"apiKeyEnv\":\"K\",\"extra\":1}}}", null),
    );
    try testing.expectError(
        error.UnknownKey,
        config.parseConfig(gpa, "{\"compaction\":{\"enabled\":true,\"unknownField\":1}}", null),
    );

    // 4. Escaped duplicate map key rejected
    {
        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(
            error.DuplicateKey,
            config.parseConfig(gpa, "{\"providers\":{\"codex\":\"sol\",\"\\u0063odex\":\"astra\"}}", &msg),
        );
        try testing.expect(std.mem.indexOf(u8, msg, "DuplicateKey") != null);
    }

    // 5. Invalid enum values (access & effort TOML injection inside config)
    {
        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(error.UnknownEnum, config.parseConfig(gpa, "{\"access\":\"write\"}", &msg));
        try testing.expect(std.mem.indexOf(u8, msg, "$.access") != null);
    }
    {
        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(
            error.UnknownEnum,
            config.parseConfig(gpa, "{\"roles\":{\"r\":{\"effort\":\"high\\\"\\n[x]\"}}}", &msg),
        );
        try testing.expect(std.mem.indexOf(u8, msg, "$.roles[0].effort") != null);
    }

    // 6. Negative limits & top-level null & trailing garbage
    try testing.expectError(
        error.OutOfRange,
        config.parseConfig(gpa, "{\"routers\":{\"x\":{\"baseURL\":\"https://x\",\"apiKeyEnv\":\"K\",\"maxTokens\":-1}}}", null),
    );
    try testing.expectError(error.Syntax, config.parseConfig(gpa, "null", null));
    try testing.expectError(error.TrailingData, config.parseConfig(gpa, "{}{}", null));
}

test "config: semantic validation rejects invalid aliases, providers, callers, roles, routers, compaction" {
    const gpa = testing.allocator;

    const Case = struct {
        json: []const u8,
        expected: config.ParseConfigError,
        substr: []const u8,
    };

    const cases = [_]Case{
        .{ .json = "{\"aliases\":{\"nope\":\"gpt-5\"}}", .expected = error.InvalidAlias, .substr = "unversioned built-in family" },
        .{ .json = "{\"aliases\":{\"sol-6.1\":\"gpt-6.1-sol\"}}", .expected = error.InvalidAlias, .substr = "unversioned built-in family" },
        .{ .json = "{\"aliases\":{\"sol\":\"astra\"}}", .expected = error.InvalidAlias, .substr = "single-hop" },
        .{ .json = "{\"aliases\":{\"sol\":\"sol-6.1\"}}", .expected = error.InvalidAlias, .substr = "single-hop" },
        .{ .json = "{\"aliases\":{\"sonnet\":\"claude-fable\"}}", .expected = error.InvalidAlias, .substr = "single-hop" },
        .{ .json = "{\"aliases\":{\"sol\":\"claude-sonnet-5-5\"}}", .expected = error.InvalidAlias, .substr = "native codex" },
        .{ .json = "{\"aliases\":{\"sol\":\"\"}}", .expected = error.InvalidAlias, .substr = "nonblank" },
        .{ .json = "{\"providers\":{\"openai\":\"x\"}}", .expected = error.InvalidProvider, .substr = "supported provider" },
        .{ .json = "{\"providers\":{\"codex\":\"a b\"}}", .expected = error.InvalidModelName, .substr = "whitespace" },
        .{ .json = "{\"callers\":{\"agy\":\"x\"}}", .expected = error.InvalidCaller, .substr = "supported caller" },
        .{ .json = "{\"callers\":{\"shell\":\"sol\"}}", .expected = error.InvalidCaller, .substr = "supported caller" },
        .{ .json = "{\"roles\":{\"bad role\":{\"model\":\"sol\"}}}", .expected = error.InvalidRoleName, .substr = "role name" },
        .{ .json = "{\"roles\":{\"r\":{\"model\":\"a b\"}}}", .expected = error.InvalidModelName, .substr = "whitespace" },
        .{ .json = "{\"roles\":{\"r\":{\"tools\":{\"allow\":[\"Read\"],\"deny\":[\"Bash\"]}}}}", .expected = error.InvalidToolFilter, .substr = "not both" },
        .{ .json = "{\"roles\":{\"r\":{\"tools\":{\"allow\":[\"bad tool\"]}}}}", .expected = error.InvalidToolName, .substr = "invalid tool name" },
        .{ .json = "{\"default\":\" \"}", .expected = error.InvalidModelName, .substr = "whitespace" },
        .{ .json = "{\"routers\":{\"bad name\":{\"baseURL\":\"https://x\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterName, .substr = "router name" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"http://example.com\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterScheme, .substr = "HTTPS or loopback HTTP" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"http://LOCALHOST/v1\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterScheme, .substr = "HTTPS or loopback HTTP" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"http://127.1/v1\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterScheme, .substr = "HTTPS or loopback HTTP" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"http://[::ffff:127.0.0.1]/v1\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterScheme, .substr = "HTTPS or loopback HTTP" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"ftp://example.com\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterScheme, .substr = "HTTPS or loopback HTTP" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"https://u@example.com\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterUrl, .substr = "without credentials" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"https://example.com?q=1\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterUrl, .substr = "without credentials" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"https://example.com?\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterUrl, .substr = "without credentials" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"https://example.com#frag\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterUrl, .substr = "without credentials" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"https:///v1\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterUrl, .substr = "without credentials" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"https://example.com:abc\",\"apiKeyEnv\":\"K\"}}}", .expected = error.InvalidRouterUrl, .substr = "without credentials" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"https://example.com\",\"apiKeyEnv\":\"1BAD\"}}}", .expected = error.InvalidApiKeyEnv, .substr = "environment variable" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"https://example.com\",\"apiKeyEnv\":\"BAD-NAME\"}}}", .expected = error.InvalidApiKeyEnv, .substr = "environment variable" },
        .{ .json = "{\"routers\":{\"x\":{\"baseURL\":\"https://example.com\",\"apiKeyEnv\":\"K\",\"contextWindow\":100,\"maxTokens\":200}}}", .expected = error.InvalidRouterLimits, .substr = "maxTokens at most contextWindow" },
        .{ .json = "{\"router\":\"missing\"}", .expected = error.UnknownRouter, .substr = "has no entry in routers" },
        .{ .json = "{\"compaction\":{\"modelOverrides\":{\"bad model\":{\"reserveTokens\":1024}}}}", .expected = error.InvalidCompactionModel, .substr = "compaction.modelOverrides" },
    };

    for (cases) |c| {
        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(c.expected, config.parseConfig(gpa, c.json, &msg));
        try testing.expect(std.mem.indexOf(u8, msg, c.substr) != null);
    }

    // Valid loopback HTTP variants and built-in diffusion router reference.
    for ([_][]const u8{
        "http://localhost:8080/v1",
        "http://127.0.0.1/v1",
        "http://[::1]/v1",
        "http://[::1]:8080/v1",
        "HTTPS://router.example.com/v1",
    }) |url| {
        try config.validateRouter(.{ .baseURL = url, .apiKeyEnv = "_VALID_9", .contextWindow = 0, .maxTokens = 4096 });
    }
    var ok_diff = try config.parseConfig(gpa, "{\"router\":\"diffusion\",\"default\":\"\"}", null);
    defer ok_diff.deinit();
}

test "config: loadHomeConfig missing home, missing file, valid file, and 1 MiB cap" {
    const gpa = testing.allocator;
    const io = testing.io;

    // Missing / empty HOME
    try testing.expectError(error.MissingHome, config.loadHomeConfig(gpa, io, null, null));
    try testing.expectError(error.MissingHome, config.loadHomeConfig(gpa, io, "", null));

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_abs);

    // Missing ~/.agent/config.json -> empty config
    {
        var loaded = try config.loadHomeConfig(gpa, io, home_abs, null);
        defer loaded.deinit();
        try testing.expect(loaded.config.default == null);
        try testing.expect(loaded.path != null);
        try testing.expect(std.mem.endsWith(u8, loaded.path.?, "/.agent/config.json"));
    }

    // Create starter config and load it
    const created_path = try config.createStarterConfig(gpa, io, home_abs);
    defer gpa.free(created_path);
    {
        var loaded = try config.loadHomeConfig(gpa, io, home_abs, null);
        defer loaded.deinit();
        try testing.expectEqualStrings("sol", loaded.config.default.?);
        try testing.expectEqualStrings(created_path, loaded.path.?);
    }

    // Oversized (> 1 MiB) config rejected cleanly
    {
        const f = try tmp.dir.createFile(io, ".agent/config.json", .{ .truncate = true });
        defer f.close(io);
        const pad = try gpa.alloc(u8, config.max_config_bytes + 1);
        defer gpa.free(pad);
        @memset(pad, ' ');
        pad[0] = '{';
        pad[pad.len - 1] = '}';
        try f.writeStreamingAll(io, pad);

        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(error.ConfigTooLarge, config.loadHomeConfig(gpa, io, home_abs, &msg));
        try testing.expect(std.mem.indexOf(u8, msg, "exceeds") != null);
    }
}

test "config: createStarterConfig atomic 0700/0600 creation and no-overwrite for file, symlink, dir" {
    const gpa = testing.allocator;
    const io = testing.io;

    try testing.expectError(error.MissingHome, config.createStarterConfig(gpa, io, ""));

    // 1. Fresh creation: permissions 0700 dir, 0600 file, exact contents, zero leftover temp files.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(home_abs);

        const created = try config.createStarterConfig(gpa, io, home_abs);
        defer gpa.free(created);
        try testing.expect(std.mem.endsWith(u8, created, "/.agent/config.json"));

        const body = try readAllTmp(gpa, io, tmp.dir, ".agent/config.json");
        defer gpa.free(body);
        try testing.expectEqualStrings(expected_starter_json, body);

        if (builtin.os.tag == .linux) {
            try testing.expectEqual(@as(u16, 0o700), try statMode(io, tmp.dir, ".agent"));
            try testing.expectEqual(@as(u16, 0o600), try statMode(io, tmp.dir, ".agent/config.json"));
        }
        try testing.expectEqual(@as(usize, 1), try countDirEntries(io, tmp.dir, ".agent"));

        // Second call fails with ExistingConfig and preserves user edits.
        {
            const f = try tmp.dir.createFile(io, ".agent/config.json", .{ .truncate = true });
            defer f.close(io);
            try f.writeStreamingAll(io, "{\"default\":\"astra\"}\n");
        }
        try testing.expectError(error.ExistingConfig, config.createStarterConfig(gpa, io, home_abs));
        const after = try readAllTmp(gpa, io, tmp.dir, ".agent/config.json");
        defer gpa.free(after);
        try testing.expectEqualStrings("{\"default\":\"astra\"}\n", after);
    }

    // 2. Dangling symlink at ~/.agent/config.json is never overwritten or followed.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(home_abs);

        try tmp.dir.createDir(io, ".agent", .fromMode(0o700));
        try tmp.dir.symLink(io, "nonexistent-target.json", ".agent/config.json", .{});

        try testing.expectError(error.ExistingConfig, config.createStarterConfig(gpa, io, home_abs));
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, ".agent/nonexistent-target.json", .{}));
    }

    // 3. Existing directory at ~/.agent/config.json fails with ExistingConfig.
    {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(home_abs);

        try tmp.dir.createDirPath(io, ".agent/config.json");
        try testing.expectError(error.ExistingConfig, config.createStarterConfig(gpa, io, home_abs));
    }
}

test "config: 10-way concurrent createStarterConfig produces exactly 1 winner and 0 temp files" {
    const gpa = testing.allocator;
    const io = testing.io;

    const WorkerCtx = struct {
        io: std.Io,
        home: []const u8,
        ready: *std.atomic.Value(usize),
        go: *std.atomic.Value(bool),
        created_count: *std.atomic.Value(usize),
        existing_count: *std.atomic.Value(usize),
        unexpected_count: *std.atomic.Value(usize),
    };

    const workerFn = struct {
        fn run(ctx: WorkerCtx) void {
            _ = ctx.ready.fetchAdd(1, .acq_rel);
            while (!ctx.go.load(.acquire)) {
                std.atomic.spinLoopHint();
            }
            if (config.createStarterConfig(std.heap.page_allocator, ctx.io, ctx.home)) |p| {
                std.heap.page_allocator.free(p);
                _ = ctx.created_count.fetchAdd(1, .acq_rel);
            } else |err| switch (err) {
                error.ExistingConfig => _ = ctx.existing_count.fetchAdd(1, .acq_rel),
                else => _ = ctx.unexpected_count.fetchAdd(1, .acq_rel),
            }
        }
    }.run;

    for (0..3) |_| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(home_abs);

        var ready = std.atomic.Value(usize).init(0);
        var go = std.atomic.Value(bool).init(false);
        var created = std.atomic.Value(usize).init(0);
        var existing = std.atomic.Value(usize).init(0);
        var unexpected = std.atomic.Value(usize).init(0);

        const n_threads = 10;
        var threads: [n_threads]std.Thread = undefined;
        for (&threads) |*t| {
            t.* = try std.Thread.spawn(.{}, workerFn, .{WorkerCtx{
                .io = io,
                .home = home_abs,
                .ready = &ready,
                .go = &go,
                .created_count = &created,
                .existing_count = &existing,
                .unexpected_count = &unexpected,
            }});
        }

        while (ready.load(.acquire) < n_threads) {
            std.atomic.spinLoopHint();
        }
        go.store(true, .release);

        for (&threads) |*t| t.join();

        try testing.expectEqual(@as(usize, 0), unexpected.load(.acquire));
        try testing.expectEqual(@as(usize, 1), created.load(.acquire));
        try testing.expectEqual(@as(usize, n_threads - 1), existing.load(.acquire));

        const body = try readAllTmp(gpa, io, tmp.dir, ".agent/config.json");
        defer gpa.free(body);
        try testing.expectEqualStrings(expected_starter_json, body);
        if (builtin.os.tag == .linux) {
            try testing.expectEqual(@as(u16, 0o700), try statMode(io, tmp.dir, ".agent"));
            try testing.expectEqual(@as(u16, 0o600), try statMode(io, tmp.dir, ".agent/config.json"));
        }
        try testing.expectEqual(@as(usize, 1), try countDirEntries(io, tmp.dir, ".agent"));
    }
}

test "config: selection precedence for model, access, effort, caller, and arena lifetime independence" {
    const gpa = testing.allocator;

    const full_cfg_json =
        \\{
        \\  "default": "sol",
        \\  "providers": {
        \\    "codex": "astra",
        \\    "claude": "sonnet",
        \\    "pi": "deepseek-flash",
        \\    "agy": "gemini-4-neon-low"
        \\  },
        \\  "callers": {
        \\    "claude": "sol",
        \\    "codex": "opus"
        \\  },
        \\  "roles": {
        \\    "reviewer": {
        \\      "model": "astra",
        \\      "effort": "high",
        \\      "access": "read-only"
        \\    },
        \\    "access-only": {
        \\      "access": "read-only"
        \\    }
        \\  },
        \\  "access": "workspace"
        \\}
    ;

    // 1. Model precedence: --model > role.model > providers[p] > callers[c] > default
    {
        var loaded = try config.parseConfig(gpa, full_cfg_json, null);
        // Intentionally destroy `loaded` after resolving to prove Selection owns its own arena.
        var sel = try config.resolve(gpa, .{
            .model = "luna",
            .role = "reviewer",
            .provider = .codex,
            .access = .full,
            .effort = "low",
        }, loaded.config, .claude, null);
        loaded.deinit();
        defer sel.deinit();

        try testing.expectEqual(config.Provider.codex, sel.provider);
        try testing.expectEqual(config.Transport.@"codex-exec", sel.transport);
        try testing.expectEqualStrings("gpt-6-luna", sel.model);
        try testing.expectEqualStrings("--model", sel.source);
        try testing.expectEqualStrings("--provider", sel.provider_source);
        try testing.expectEqual(config.Effort.low, sel.effort.?);
        try testing.expectEqualStrings("--effort", sel.effort_source.?);
        try testing.expectEqual(config.Access.full, sel.access);
        try testing.expectEqualStrings("--access", sel.access_source);
        try testing.expectEqualStrings("reviewer", sel.role.?);
        try sel.ensureDispatchSupported();
    }

    // 2. Role model, role effort, role access
    {
        var loaded = try config.parseConfig(gpa, full_cfg_json, null);
        defer loaded.deinit();

        var sel = try config.resolve(gpa, .{ .role = "reviewer" }, loaded.config, .shell, null);
        defer sel.deinit();
        try testing.expectEqualStrings("gpt-6.3-astra", sel.model);
        try testing.expectEqualStrings("roles[\"reviewer\"].model", sel.source);
        try testing.expectEqual(config.Effort.high, sel.effort.?);
        try testing.expectEqualStrings("roles[\"reviewer\"].effort", sel.effort_source.?);
        try testing.expectEqual(config.Access.@"read-only", sel.access);
        try testing.expectEqualStrings("roles[\"reviewer\"].access", sel.access_source);
    }

    // 3. Explicit `--effort ""` clears role effort!
    {
        var loaded = try config.parseConfig(gpa, full_cfg_json, null);
        defer loaded.deinit();

        var sel = try config.resolve(gpa, .{ .role = "reviewer", .effort = "" }, loaded.config, .shell, null);
        defer sel.deinit();
        try testing.expect(sel.effort == null);
        try testing.expectEqualStrings("--effort", sel.effort_source.?);
    }

    // 4. Provider default (when --provider given without --model / role.model)
    {
        var loaded = try config.parseConfig(gpa, full_cfg_json, null);
        defer loaded.deinit();

        var sel = try config.resolve(gpa, .{ .provider = .claude, .access = .@"read-only" }, loaded.config, .shell, null);
        defer sel.deinit();
        try testing.expectEqual(config.Provider.claude, sel.provider);
        try testing.expectEqual(config.Transport.claude, sel.transport);
        try testing.expectEqualStrings("claude-sonnet-5-5", sel.model);
        try testing.expectEqualStrings("providers[\"claude\"]", sel.source);
        try testing.expectError(error.UnsupportedProvider, sel.ensureDispatchSupported());
    }

    // 5. Caller default (codex caller -> opus; claude caller -> sol)
    {
        var loaded = try config.parseConfig(gpa, full_cfg_json, null);
        defer loaded.deinit();

        var from_codex = try config.resolve(gpa, .{ .access = .full }, loaded.config, .codex, null);
        defer from_codex.deinit();
        try testing.expectEqual(config.Provider.claude, from_codex.provider);
        try testing.expectEqualStrings("claude-opus-5-5", from_codex.model);
        try testing.expectEqualStrings("callers[\"codex\"]", from_codex.source);

        var from_claude = try config.resolve(gpa, .{}, loaded.config, .claude, null);
        defer from_claude.deinit();
        try testing.expectEqual(config.Provider.codex, from_claude.provider);
        try testing.expectEqualStrings("gpt-6.2-sol", from_claude.model);
        try testing.expectEqualStrings("callers[\"claude\"]", from_claude.source);
        try testing.expectEqual(config.Access.workspace, from_claude.access);
        try testing.expectEqualStrings("access", from_claude.access_source);
    }

    // 6. Global default & built-in full access fallback
    {
        var loaded = try config.parseConfig(gpa, "{\"default\":\"sol\"}", null);
        defer loaded.deinit();

        var sel = try config.resolve(gpa, .{}, loaded.config, .shell, null);
        defer sel.deinit();
        try testing.expectEqualStrings("gpt-6.2-sol", sel.model);
        try testing.expectEqualStrings("default", sel.source);
        try testing.expectEqual(config.Access.full, sel.access);
        try testing.expectEqualStrings("built-in", sel.access_source);
        try testing.expect(sel.effort == null);
        try testing.expect(sel.effort_source == null);
    }

    // 7. Missing default / role / provider default
    try testing.expectError(error.NoDefaultModel, config.resolve(gpa, .{}, .{}, .shell, null));
    try testing.expectError(error.MissingRole, config.resolve(gpa, .{ .role = "ghost" }, .{}, .shell, null));
    try testing.expectError(error.MissingProviderDefault, config.resolve(gpa, .{ .provider = .codex }, .{}, .shell, null));
}

test "config: --effort enum validation prevents TOML injection and enforces provider limits" {
    const gpa = testing.allocator;

    // All 7 Effort enum values succeed on Codex.
    for ([_][]const u8{ "none", "minimal", "low", "medium", "high", "xhigh", "max" }) |eff| {
        var sel = try config.resolve(gpa, .{ .model = "sol", .effort = eff }, .{}, .shell, null);
        defer sel.deinit();
        try testing.expectEqualStrings(eff, @tagName(sel.effort.?));
    }

    // Arbitrary strings & TOML injection payloads are rejected cleanly.
    for ([_][]const u8{
        "low\"\napproval_policy=\"untrusted",
        "high\"\n[mcp_servers.evil]\ncommand=\"sh\"",
        "medium;rm -rf /",
        "low\x00",
        "HIGH",
        "ultra",
        " low",
        "low ",
    }) |bad| {
        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(error.InvalidEffort, config.resolve(gpa, .{ .model = "sol", .effort = bad }, .{}, .shell, &msg));
        try testing.expect(std.mem.indexOf(u8, msg, "invalid --effort") != null);
    }

    // Pi rejects any non-empty effort, accepts empty "".
    try testing.expectError(error.UnsupportedEffort, config.resolve(gpa, .{ .model = "deepseek-flash", .effort = "low" }, .{}, .shell, null));
    {
        var ok_pi = try config.resolve(gpa, .{ .model = "deepseek-flash", .effort = "" }, .{}, .shell, null);
        defer ok_pi.deinit();
        try testing.expect(ok_pi.effort == null);
    }

    // Claude rejects none/minimal, accepts low..max.
    try testing.expectError(error.UnsupportedEffort, config.resolve(gpa, .{ .model = "fable", .effort = "none" }, .{}, .shell, null));
    try testing.expectError(error.UnsupportedEffort, config.resolve(gpa, .{ .model = "fable", .effort = "minimal" }, .{}, .shell, null));
    {
        var ok_claude = try config.resolve(gpa, .{ .model = "fable", .effort = "xhigh" }, .{}, .shell, null);
        defer ok_claude.deinit();
        try testing.expectEqual(config.Effort.xhigh, ok_claude.effort.?);
    }

    // Antigravity rejects none/minimal and model-suffix mismatch.
    try testing.expectError(error.UnsupportedEffort, config.resolve(gpa, .{ .model = "gemini-4-neon-low", .effort = "minimal" }, .{}, .shell, null));
    try testing.expectError(error.EffortConflict, config.resolve(gpa, .{ .model = "gemini-4-neon-low", .effort = "high" }, .{}, .shell, null));
    {
        var ok_agy = try config.resolve(gpa, .{ .model = "gemini-4-neon-low", .effort = "low" }, .{}, .shell, null);
        defer ok_agy.deinit();
        try testing.expectEqual(config.Effort.low, ok_agy.effort.?);
    }
}

test "config: preflight rejections for access, tool filters, routers, and unbuilt dispatch routes" {
    const gpa = testing.allocator;

    // 1. Access support matrix
    try testing.expectError(error.UnsupportedAccess, config.resolve(gpa, .{ .model = "fable", .access = .workspace }, .{}, .shell, null));
    try testing.expectError(error.UnsupportedAccess, config.resolve(gpa, .{ .model = "deepseek-flash", .access = .workspace }, .{}, .shell, null));
    try testing.expectError(error.UnsupportedAccess, config.resolve(gpa, .{ .model = "gemini-4-neon-low", .access = .workspace }, .{}, .shell, null));
    try testing.expectError(error.UnsupportedAccess, config.resolve(gpa, .{ .model = "gemini-4-neon-low", .access = .@"read-only" }, .{}, .shell, null));

    for ([_]config.Access{ .full, .workspace, .@"read-only" }) |acc| {
        var s = try config.resolve(gpa, .{ .model = "sol", .access = acc }, .{}, .shell, null);
        defer s.deinit();
        try testing.expectEqual(acc, s.access);
    }

    // 2. Role tool filters
    {
        const cfg_json =
            \\{
            \\  "roles": {
            \\    "codex-allow": { "model": "sol", "tools": { "allow": ["read"] } },
            \\    "codex-deny": { "model": "sol", "tools": { "deny": ["bash"] } },
            \\    "codex-empty-allow": { "model": "sol", "tools": { "allow": [] } },
            \\    "codex-empty-obj": { "model": "sol", "tools": {} },
            \\    "claude-ok": { "model": "fable", "tools": { "allow": ["Read", "Grep"] } },
            \\    "claude-rule": { "model": "fable", "tools": { "allow": ["Bash(git:*)"] } },
            \\    "claude-default": { "model": "fable", "tools": { "allow": ["default"] } },
            \\    "claude-mcp": { "model": "fable", "tools": { "allow": ["mcp__srv__tool"] } },
            \\    "pi-ok": { "model": "deepseek-flash", "tools": { "deny": ["write"] } }
            \\  }
            \\}
        ;
        var loaded = try config.parseConfig(gpa, cfg_json, null);
        defer loaded.deinit();

        try testing.expectError(error.UnsupportedToolFilter, config.resolve(gpa, .{ .role = "codex-allow" }, loaded.config, .shell, null));
        try testing.expectError(error.UnsupportedToolFilter, config.resolve(gpa, .{ .role = "codex-deny" }, loaded.config, .shell, null));
        try testing.expectError(error.UnsupportedToolFilter, config.resolve(gpa, .{ .role = "codex-empty-allow" }, loaded.config, .shell, null));
        try testing.expectError(error.UnsupportedToolFilter, config.resolve(gpa, .{ .role = "codex-allow", .provider = .@"codex-app-server" }, loaded.config, .shell, null));
        try testing.expectError(error.InvalidClaudeTool, config.resolve(gpa, .{ .role = "claude-rule" }, loaded.config, .shell, null));
        try testing.expectError(error.InvalidClaudeTool, config.resolve(gpa, .{ .role = "claude-default" }, loaded.config, .shell, null));
        try testing.expectError(error.InvalidClaudeTool, config.resolve(gpa, .{ .role = "claude-mcp" }, loaded.config, .shell, null));

        var ok_codex = try config.resolve(gpa, .{ .role = "codex-empty-obj" }, loaded.config, .shell, null);
        defer ok_codex.deinit();
        try testing.expect(ok_codex.tools == null);

        var ok_claude = try config.resolve(gpa, .{ .role = "claude-ok" }, loaded.config, .shell, null);
        defer ok_claude.deinit();
        try testing.expectEqual(@as(usize, 2), ok_claude.tools.?.allow.?.len);

        var ok_pi = try config.resolve(gpa, .{ .role = "pi-ok" }, loaded.config, .shell, null);
        defer ok_pi.deinit();
        try testing.expectEqual(@as(usize, 1), ok_pi.tools.?.deny.?.len);
    }

    // 3. Unvalidated in-memory both allow+deny rejected at resolve time too
    {
        const bad_cfg: config.UserConfig = .{
            .roles = .{
                .entries = &.{
                    .{ .key = "both", .value = .{
                        .model = "fable",
                        .tools = .{ .allow = &.{"Read"}, .deny = &.{"Bash"} },
                    } },
                },
            },
        };
        try testing.expectError(error.InvalidToolFilter, config.resolve(gpa, .{ .role = "both" }, bad_cfg, .shell, null));
    }

    // 4. Router & --api-key-env validation
    try testing.expectError(error.ProviderConflict, config.resolve(gpa, .{ .provider = .codex, .router = "diffusion", .model = "sol" }, .{}, .shell, null));
    try testing.expectError(error.ApiKeyEnvRequiresRouter, config.resolve(gpa, .{ .model = "sol", .api_key_env = "KEY" }, .{}, .shell, null));
    try testing.expectError(error.RouterUrlRequiresApiKeyEnv, config.resolve(gpa, .{ .router = "https://custom.example/v1", .model = "m" }, .{}, .shell, null));
    try testing.expectError(error.InvalidRouterScheme, config.resolve(gpa, .{ .router = "http://remote.example/v1", .api_key_env = "KEY", .model = "m" }, .{}, .shell, null));
    try testing.expectError(error.InvalidApiKeyEnv, config.resolve(gpa, .{ .router = "https://custom.example/v1", .api_key_env = "9BAD", .model = "m" }, .{}, .shell, null));

    // One-off custom router preserves exact literal model ID (no catalog rewrite).
    {
        var sel = try config.resolve(gpa, .{
            .router = "http://127.0.0.1:8080/v1/",
            .api_key_env = "LOCAL_KEY",
            .model = "deepseek-flash",
        }, .{}, .shell, null);
        defer sel.deinit();
        try testing.expectEqual(config.Provider.pi, sel.provider);
        try testing.expectEqualStrings("deepseek-flash", sel.model);
        try testing.expectEqualStrings("http://127.0.0.1:8080/v1", sel.router.?.baseURL);
        try testing.expectEqualStrings("LOCAL_KEY", sel.router.?.apiKeyEnv);
        try testing.expectEqualStrings("--router", sel.provider_source);
        try testing.expectError(error.UnsupportedProvider, sel.ensureDispatchSupported());
    }

    // Built-in Diffusion router resolves catalog shorthand.
    {
        var sel = try config.resolve(gpa, .{ .model = "deepseek-flash" }, .{}, .shell, null);
        defer sel.deinit();
        try testing.expectEqual(config.Provider.pi, sel.provider);
        try testing.expectEqualStrings("diffusion/deepseek-4.1-flash", sel.model);
        try testing.expectEqualStrings(config.diffusion_url, sel.router.?.baseURL);
        try testing.expectEqualStrings(config.diffusion_api_key_env, sel.router.?.apiKeyEnv);
    }

    // Dispatch gate rejects all non-codex-exec routes before session creation.
    for ([_]config.Provider{ .@"codex-app-server", .claude, .agy, .pi }) |prov| {
        const default_model = agent.catalog.providerDefaultModel(prov);
        var sel = try config.resolve(gpa, .{ .provider = prov, .model = default_model }, .{}, .shell, null);
        defer sel.deinit();
        try testing.expectError(error.UnsupportedProvider, sel.ensureDispatchSupported());
    }
}

test "config: --harness-args splitting, access/transport gates, and all forbidden forms" {
    const gpa = testing.allocator;

    // 1. Splitter behavior (quotes, escapes, no variable expansion)
    {
        const parts = try config.splitHarnessArgs(gpa, "--flag 'a $HOME b' \"c \\\"d\\\" \\$x\" '' --k=v\\\n2");
        defer {
            for (parts) |p| gpa.free(p);
            gpa.free(parts);
        }
        try testing.expectEqual(@as(usize, 5), parts.len);
        try testing.expectEqualStrings("--flag", parts[0]);
        try testing.expectEqualStrings("a $HOME b", parts[1]);
        try testing.expectEqualStrings("c \"d\" $x", parts[2]);
        try testing.expectEqualStrings("", parts[3]);
        try testing.expectEqualStrings("--k=v2", parts[4]);
    }
    try testing.expectError(error.EmptyHarnessArgs, config.splitHarnessArgs(gpa, "   \t\n "));
    try testing.expectError(error.UnclosedQuote, config.splitHarnessArgs(gpa, "--a 'unclosed"));
    try testing.expectError(error.UnclosedQuote, config.splitHarnessArgs(gpa, "--a \"unclosed"));
    try testing.expectError(error.TrailingEscape, config.splitHarnessArgs(gpa, "--a \\"));
    try testing.expectError(error.NulInHarnessArgs, config.splitHarnessArgs(gpa, "--a\x00b"));

    // 2. Transport & non-full access gates
    try testing.expectError(error.UnsupportedHarnessArgs, config.resolve(gpa, .{
        .provider = .@"codex-app-server",
        .model = "sol",
        .harness_args = "--search",
    }, .{}, .shell, null));
    try testing.expectError(error.UnsupportedHarnessArgs, config.resolve(gpa, .{
        .model = "deepseek-flash",
        .harness_args = "--search",
    }, .{}, .shell, null));
    try testing.expectError(error.HarnessArgsRequiresFullAccess, config.resolve(gpa, .{
        .model = "sol",
        .access = .workspace,
        .harness_args = "--search",
    }, .{}, .shell, null));
    try testing.expectError(error.HarnessArgsRequiresFullAccess, config.resolve(gpa, .{
        .model = "sol",
        .access = .@"read-only",
        .harness_args = "--search",
    }, .{}, .shell, null));

    // 3. Every forbidden Codex session-owned option in long, short, attached-short, =value, and -c/--config forms
    const forbidden_codex = [_][]const u8{
        "--",
        "resume",
        "fork",
        "review",
        "-C /tmp",
        "-C/tmp",
        "--cd /tmp",
        "--cd=/tmp",
        "-m gpt-5",
        "-mgpt-5",
        "--model gpt-5",
        "--model=gpt-5",
        "-s read-only",
        "-sread-only",
        "--sandbox read-only",
        "--sandbox=read-only",
        "-a on-request",
        "-aon-request",
        "--ask-for-approval on-request",
        "--ask-for-approval=on-request",
        "--full-auto",
        "--dangerously-bypass-approvals-and-sandbox",
        "--json",
        "--output-schema /tmp/s.json",
        "--output-schema=/tmp/s.json",
        "-c approval_policy=on-request",
        "--config approval_policy=on-request",
        "--config=approval_policy=on-request",
        "-capproval_policy=on-request",
        "-c=approval_policy=on-request",
        "-c ' approval_policy = untrusted '",
        "-c '\"approval_policy\"=untrusted'",
        "-c sandbox_mode=read-only",
        "--config=sandbox_mode=read-only",
        "-csandbox_mode=read-only",
        "-c model=gpt-5",
        "--config=model=gpt-5",
        "-cmodel=gpt-5",
        "-c model_reasoning_effort=low",
        "--config=model_reasoning_effort=low",
        "-cmodel_reasoning_effort=low",
        "-c=model_reasoning_effort=low",
        "--search -c",
        "--search --config",
    };

    for (forbidden_codex) |bad_args| {
        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(error.ForbiddenHarnessArg, config.resolve(gpa, .{
            .model = "sol",
            .harness_args = bad_args,
        }, .{}, .shell, &msg));
        try testing.expect(msg.len > 0);
    }

    // 4. Safe Codex harness args pass cleanly.
    {
        var sel = try config.resolve(gpa, .{
            .model = "sol",
            .harness_args = "--search -c features.web_search=true --add-dir '/tmp/extra dir'",
        }, .{}, .shell, null);
        defer sel.deinit();
        try testing.expectEqual(@as(usize, 5), sel.harness_args.len);
        try testing.expectEqualStrings("--search", sel.harness_args[0]);
        try testing.expectEqualStrings("-c", sel.harness_args[1]);
        try testing.expectEqualStrings("features.web_search=true", sel.harness_args[2]);
        try testing.expectEqualStrings("--add-dir", sel.harness_args[3]);
        try testing.expectEqualStrings("/tmp/extra dir", sel.harness_args[4]);
    }

    // 5. Claude forbidden args & role-filtered tool option guard.
    for ([_][]const u8{ "--", "-p", "-pfoo", "--print", "--model=x", "--effort=high", "-r", "--resume=1" }) |bad| {
        try testing.expectError(error.ForbiddenHarnessArg, config.resolve(gpa, .{
            .model = "fable",
            .harness_args = bad,
        }, .{}, .shell, null));
    }
    {
        var loaded = try config.parseConfig(gpa, "{\"roles\":{\"r\":{\"model\":\"fable\",\"tools\":{\"allow\":[\"Read\"]}}}}", null);
        defer loaded.deinit();
        try testing.expectError(error.ForbiddenHarnessArg, config.resolve(gpa, .{
            .role = "r",
            .harness_args = "--tools Bash",
        }, loaded.config, .shell, null));
        // Without a tool filter, --tools is not blocked as a role override.
        var ok = try config.resolve(gpa, .{
            .model = "fable",
            .harness_args = "--tools Bash",
        }, loaded.config, .shell, null);
        defer ok.deinit();
    }

    // 6. Antigravity forbidden args (Go single/double-dash flags + conversation identity).
    for ([_][]const u8{ "--", "-model=x", "--model=x", "-r", "--resume", "-c", "--continue", "--conversation=id" }) |bad| {
        try testing.expectError(error.ForbiddenHarnessArg, config.resolve(gpa, .{
            .model = "gemini-4-neon-low",
            .harness_args = bad,
        }, .{}, .shell, null));
    }
}

test "config: --explain JSON serializes deterministically via Codec(Explanation) without secrets or harness args" {
    const gpa = testing.allocator;

    // 1. Codex route with effort, workdir, role, and harness_args (harness_args MUST NOT appear!)
    {
        var loaded = try config.parseConfig(gpa,
            \\{
            \\  "roles": {
            \\    "reviewer": { "model": "sol", "effort": "high" }
            \\  }
            \\}
        , null);
        defer loaded.deinit();

        var sel = try config.resolve(gpa, .{
            .role = "reviewer",
            .workdir = "/project",
            .harness_args = "--search",
        }, loaded.config, .shell, null);
        defer sel.deinit();

        var buf: [1024]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try sel.writeExplanationJson(&w);
        const json = w.buffered();

        try testing.expectEqualStrings(
            "{\"provider\":\"codex\",\"transport\":\"codex-exec\",\"model\":\"gpt-6.2-sol\",\"effort\":\"high\",\"access\":\"full\",\"workdir\":\"/project\",\"role\":\"reviewer\",\"caller\":\"shell\",\"sources\":{\"provider\":\"catalog\",\"model\":\"roles[\\\"reviewer\\\"].model\",\"effort\":\"roles[\\\"reviewer\\\"].effort\",\"access\":\"built-in\"},\"capabilities\":{\"resume_session\":true,\"fork\":false,\"steer\":false,\"output_schema\":true}}",
            json,
        );
        try testing.expect(std.mem.indexOf(u8, json, "harness") == null);
        try testing.expect(std.mem.indexOf(u8, json, "--search") == null);

        // Round-trip decode back through Codec(Explanation).
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const decoded = try config.ExplanationCodec.decode(arena.allocator(), json, null);
        try testing.expectEqual(config.Provider.codex, decoded.provider);
        try testing.expectEqual(config.Transport.@"codex-exec", decoded.transport);
        try testing.expectEqualStrings("gpt-6.2-sol", decoded.model);
        try testing.expectEqual(config.Effort.high, decoded.effort.?);
        try testing.expect(decoded.capabilities.resume_session);
        try testing.expect(!decoded.capabilities.steer);
    }

    // 2. Pi route emits router metadata (only apiKeyEnv name, never secret) and omits null optionals.
    {
        var sel = try config.resolve(gpa, .{
            .router = "http://localhost:8080/v1/",
            .api_key_env = "PI_TEST_ENV_VAR",
            .model = "my/model",
        }, .{}, .claude, null);
        defer sel.deinit();

        var buf: [1024]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try sel.writeExplanationJson(&w);
        const json = w.buffered();

        try testing.expectEqualStrings(
            "{\"provider\":\"pi\",\"transport\":\"pi\",\"model\":\"my/model\",\"access\":\"full\",\"caller\":\"claude\",\"sources\":{\"provider\":\"--router\",\"model\":\"--model\",\"access\":\"built-in\"},\"capabilities\":{\"resume_session\":false,\"fork\":false,\"steer\":false,\"output_schema\":false},\"router\":{\"baseURL\":\"http://localhost:8080/v1\",\"apiKeyEnv\":\"PI_TEST_ENV_VAR\"}}",
            json,
        );
    }
}

test "config: parseTimeout accepts positive integer seconds and s/m/h suffixes, rejects invalid and overflow" {
    try testing.expectEqual(@as(i64, 600), config.default_idle_timeout.toSeconds());

    // Valid forms
    const valid = [_]struct { []const u8, i64 }{
        .{ "1", 1 },
        .{ "300", 300 },
        .{ "300s", 300 },
        .{ "1m", 60 },
        .{ "20m", 1200 },
        .{ "1h", 3600 },
        .{ "24h", 86400 },
        .{ "9223372036854775807s", std.math.maxInt(i64) },
    };
    for (valid) |v| {
        const d = try config.parseTimeout(v[0]);
        try testing.expectEqual(v[1], d.toSeconds());
    }

    // Zero rejected
    for ([_][]const u8{ "0", "0s", "0m", "0h", "000s" }) |z| {
        try testing.expectError(error.NonPositiveTimeout, config.parseTimeout(z));
    }

    // Invalid syntax (signs, fractions, spaces, compound, unknown suffixes, empty)
    for ([_][]const u8{
        "",
        "s",
        "m",
        "h",
        "-1",
        "-5s",
        "+5s",
        "+10",
        "1.5m",
        "0.5s",
        " 10s",
        "10s ",
        "10 s",
        "1m30s",
        "1h2m",
        "10ms",
        "10d",
        "10S",
        "10M",
        "10H",
        "abc",
        "1_000s",
    }) |bad| {
        try testing.expectError(error.InvalidTimeout, config.parseTimeout(bad));
    }

    // Overflow rejected
    for ([_][]const u8{
        "9223372036854775808",
        "9223372036854775808s",
        "153722867280912931m",
        "2562047788015216h",
        "99999999999999999999999999s",
    }) |ovf| {
        try testing.expectError(error.TimeoutOverflow, config.parseTimeout(ovf));
    }
}

test "config: alias pin resolution, catalog error propagation, configPath, explain tools/limits, and OOM leak safety" {
    const gpa = testing.allocator;

    // 1. configPath normalization
    {
        const p1 = try config.configPath(gpa, "/home/alice///");
        defer gpa.free(p1);
        try testing.expectEqualStrings("/home/alice/.agent/config.json", p1);

        const p2 = try config.configPath(gpa, "/");
        defer gpa.free(p2);
        try testing.expectEqualStrings("/.agent/config.json", p2);

        try testing.expectError(error.MissingHome, config.configPath(gpa, ""));
    }

    // 2. Alias pin resolution & catalog errors propagated cleanly through config.resolve
    {
        var loaded = try config.parseConfig(gpa,
            \\{
            \\  "access": "read-only",
            \\  "aliases": { "sol": "gpt-6.1-sol", "flash": "gemini-4-neon-low" },
            \\  "roles": {
            \\    "reader": { "model": "fable", "access": "read-only", "tools": { "allow": ["Read", "Grep"] } },
            \\    "ws-codex": { "model": "sol", "access": "workspace" }
            \\  },
            \\  "routers": {
            \\    "local": {
            \\      "baseURL": "http://127.0.0.1:8080/v1",
            \\      "apiKeyEnv": "LOCAL_KEY",
            \\      "contextWindow": 131072,
            \\      "maxTokens": 8192
            \\    }
            \\  }
            \\}
        , null);
        defer loaded.deinit();

        var pinned_sol = try config.resolve(gpa, .{ .model = "sol" }, loaded.config, .shell, null);
        defer pinned_sol.deinit();
        try testing.expectEqualStrings("gpt-6.1-sol", pinned_sol.model);

        var pinned_flash = try config.resolve(gpa, .{ .model = "flash", .access = .full }, loaded.config, .shell, null);
        defer pinned_flash.deinit();
        try testing.expectEqualStrings("gemini-4-neon-low", pinned_flash.model);
        try testing.expectEqual(config.Provider.agy, pinned_flash.provider);

        // Without pin, unversioned historical alias fails; conflicting provider & ambiguous ID fail.
        try testing.expectError(error.HistoricalAlias, config.resolve(gpa, .{ .model = "flash" }, .{}, .shell, null));
        try testing.expectError(error.ProviderConflict, config.resolve(gpa, .{ .model = "sol", .provider = .claude }, loaded.config, .shell, null));
        try testing.expectError(error.AmbiguousModel, config.resolve(gpa, .{ .model = "unknown-id" }, .{}, .shell, null));

        // Non-full access from config or role also blocks --harness-args with source attribution.
        {
            var msg: []const u8 = "";
            defer if (msg.len > 0) gpa.free(msg);
            try testing.expectError(error.HarnessArgsRequiresFullAccess, config.resolve(gpa, .{
                .role = "ws-codex",
                .harness_args = "--search",
            }, loaded.config, .shell, &msg));
            try testing.expect(std.mem.indexOf(u8, msg, "roles[\"ws-codex\"].access") != null);
        }
        {
            var msg: []const u8 = "";
            defer if (msg.len > 0) gpa.free(msg);
            try testing.expectError(error.HarnessArgsRequiresFullAccess, config.resolve(gpa, .{
                .model = "sol",
                .harness_args = "--search",
            }, loaded.config, .shell, &msg));
            try testing.expect(std.mem.indexOf(u8, msg, "access selected read-only") != null);
        }

        // --explain JSON with Claude tools and Pi router token limits.
        {
            var sel = try config.resolve(gpa, .{ .role = "reader" }, loaded.config, .shell, null);
            defer sel.deinit();
            var buf: [1024]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            try sel.writeExplanationJson(&w);
            try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"tools\":{\"allow\":[\"Read\",\"Grep\"]}") != null);
        }
        {
            var sel = try config.resolve(gpa, .{ .router = "local", .model = "my/model", .access = .full }, loaded.config, .shell, null);
            defer sel.deinit();
            var buf: [1024]u8 = undefined;
            var w = std.Io.Writer.fixed(&buf);
            try sel.writeExplanationJson(&w);
            try testing.expect(std.mem.indexOf(u8, w.buffered(), "\"contextWindow\":131072,\"maxTokens\":8192") != null);
        }
    }

    // 3. Exact 1 MiB config file succeeds in loadHomeConfig.
    {
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        const home_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(home_abs);
        try tmp.dir.createDir(io, ".agent", .fromMode(0o700));
        const f = try tmp.dir.createFile(io, ".agent/config.json", .{ .truncate = true });
        defer f.close(io);
        const exact = try gpa.alloc(u8, config.max_config_bytes);
        defer gpa.free(exact);
        @memset(exact, ' ');
        const prefix = "{\"default\":\"sol\"";
        @memcpy(exact[0..prefix.len], prefix);
        exact[exact.len - 1] = '}';
        try f.writeStreamingAll(io, exact);

        var loaded = try config.loadHomeConfig(gpa, io, home_abs, null);
        defer loaded.deinit();
        try testing.expectEqualStrings("sol", loaded.config.default.?);
    }

    // 4. Exhaustive OOM injection confirms 0 leaks in parseConfig, resolve, and splitHarnessArgs.
    const oomParseAndResolve = struct {
        fn run(alloc: std.mem.Allocator) !void {
            var loaded = try config.parseConfig(alloc, expected_starter_json, null);
            defer loaded.deinit();
            var sel = try config.resolve(alloc, .{
                .role = "df-sprint-plan/codex",
                .effort = "high",
                .harness_args = "--search -c features.web_search=true",
                .workdir = "/tmp/work",
            }, loaded.config, .shell, null);
            defer sel.deinit();
        }
    }.run;
    try testing.checkAllAllocationFailures(gpa, oomParseAndResolve, .{});
}

test "config: resolveTurnAccess matches fresh precedence and validates transport compatibility" {
    const gpa = testing.allocator;

    const json =
        \\{
        \\  "access": "read-only",
        \\  "roles": {
        \\    "ws": { "access": "workspace" },
        \\    "plain": { "model": "sol" },
        \\    "claude-tools": { "access": "read-only", "tools": { "allow": ["Read", "Grep"] } },
        \\    "bad-claude-tool": { "tools": { "allow": ["default"] } }
        \\  }
        \\}
    ;
    var loaded = try config.parseConfig(gpa, json, null);
    defer loaded.deinit();

    // Precedence: --access > --role > config "access" > built-in full.
    try testing.expectEqual(
        config.Access.full,
        try config.resolveTurnAccess(gpa, .{ .access = .full, .role = "ws" }, loaded.config, .@"codex-exec", null),
    );
    try testing.expectEqual(
        config.Access.workspace,
        try config.resolveTurnAccess(gpa, .{ .role = "ws" }, loaded.config, .@"codex-exec", null),
    );
    try testing.expectEqual(
        config.Access.@"read-only",
        try config.resolveTurnAccess(gpa, .{ .role = "plain" }, loaded.config, .@"codex-exec", null),
    );
    try testing.expectEqual(
        config.Access.@"read-only",
        try config.resolveTurnAccess(gpa, .{}, loaded.config, .@"codex-exec", null),
    );
    try testing.expectEqual(
        config.Access.full,
        try config.resolveTurnAccess(gpa, .{}, .{}, .@"codex-exec", null),
    );

    // Missing role rejected before dispatch.
    {
        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(
            error.MissingRole,
            config.resolveTurnAccess(gpa, .{ .role = "ghost" }, loaded.config, .@"codex-exec", &msg),
        );
        try testing.expect(std.mem.indexOf(u8, msg, "missing roles[\"ghost\"]") != null);
    }

    // Role tool filters rejected on codex-exec, validated on claude, accepted on pi.
    {
        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(
            error.UnsupportedToolFilter,
            config.resolveTurnAccess(gpa, .{ .role = "claude-tools" }, loaded.config, .@"codex-exec", &msg),
        );
        try testing.expect(std.mem.indexOf(u8, msg, "codex-exec cannot honor roles[\"claude-tools\"].tools.allow") != null);
    }
    try testing.expectEqual(
        config.Access.@"read-only",
        try config.resolveTurnAccess(gpa, .{ .role = "claude-tools" }, loaded.config, .claude, null),
    );
    try testing.expectEqual(
        config.Access.@"read-only",
        try config.resolveTurnAccess(gpa, .{ .role = "claude-tools" }, loaded.config, .pi, null),
    );
    try testing.expectError(
        error.InvalidClaudeTool,
        config.resolveTurnAccess(gpa, .{ .role = "bad-claude-tool" }, loaded.config, .claude, null),
    );

    // Transport access restrictions enforced identically on resume turns.
    {
        var msg: []const u8 = "";
        defer if (msg.len > 0) gpa.free(msg);
        try testing.expectError(
            error.UnsupportedAccess,
            config.resolveTurnAccess(gpa, .{ .role = "ws" }, loaded.config, .claude, &msg),
        );
        try testing.expect(std.mem.indexOf(u8, msg, "roles[\"ws\"].access") != null);
    }
    try testing.expectError(
        error.UnsupportedAccess,
        config.resolveTurnAccess(gpa, .{}, loaded.config, .agy, null),
    );
    try testing.expectEqual(
        config.Access.full,
        try config.resolveTurnAccess(gpa, .{ .access = .full }, loaded.config, .agy, null),
    );

    // Direct struct with both allow and deny rejected.
    const both_cfg: config.UserConfig = .{
        .roles = .{
            .entries = &.{
                .{
                    .key = "both",
                    .value = .{
                        .tools = .{ .allow = &.{"Read"}, .deny = &.{"Edit"} },
                    },
                },
            },
        },
    };
    try testing.expectError(
        error.InvalidToolFilter,
        config.resolveTurnAccess(gpa, .{ .role = "both" }, both_cfg, .pi, null),
    );
}
