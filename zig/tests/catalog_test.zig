//! Wave 1C: 16-family offline catalog resolution & go-catalog parity tests.

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const codec = @import("codec");
const build_options = @import("build_options");
const catalog = agent.catalog;

fn expectResolved(
    name: []const u8,
    provider: ?catalog.Provider,
    pins: ?codec.Map([]const u8),
    expected_id: []const u8,
    expected_provider: catalog.Provider,
) !void {
    const m = try catalog.resolve(name, provider, pins);
    try testing.expectEqualStrings(expected_id, m.id);
    try testing.expectEqual(expected_provider, m.provider);
}

test "catalog: provenance and all 16 sorted families match go-catalog.json" {
    try testing.expectEqualStrings("https://github.com/tylergannon/agent-harness-go", catalog.provenance.repository);
    try testing.expectEqualStrings("ba037125f8fc0b9edf81c5d40245c9078fce58b8", catalog.provenance.commit);
    try testing.expectEqualStrings("modelcatalog", catalog.provenance.package);

    const expected_names = [_][]const u8{
        "astra",
        "deepseek-flash",
        "fable",
        "flash",
        "glm",
        "glm-flash",
        "glm-vision",
        "gpt",
        "haiku",
        "luna",
        "neon",
        "opus",
        "pro",
        "sol",
        "sonnet",
        "terra",
    };
    try testing.expectEqual(expected_names.len, catalog.families.len);
    for (expected_names, catalog.families) |expected_name, fam| {
        try testing.expectEqualStrings(expected_name, fam.name);
        try testing.expect(catalog.findFamily(expected_name) != null);
    }
    try testing.expect(catalog.findFamily("nonexistent") == null);
    try testing.expectEqual(@as(usize, 0), catalog.members("nonexistent").len);
}

test "catalog: every family latest and versioned member matches go-catalog.json" {
    const Case = struct {
        family: []const u8,
        version: []const u8,
        provider: catalog.Provider,
        id: []const u8,
        historical: bool = false,
    };

    const all_members = [_]Case{
        // astra (latest 6.3)
        .{ .family = "astra", .version = "6", .provider = .codex, .id = "gpt-6-astra" },
        .{ .family = "astra", .version = "6.2", .provider = .codex, .id = "gpt-6.2-astra" },
        .{ .family = "astra", .version = "6.3", .provider = .codex, .id = "gpt-6.3-astra" },
        // deepseek-flash (latest 4.1)
        .{ .family = "deepseek-flash", .version = "4.1", .provider = .pi, .id = "diffusion/deepseek-4.1-flash" },
        // fable (latest 5.2)
        .{ .family = "fable", .version = "5", .provider = .claude, .id = "claude-fable-5" },
        .{ .family = "fable", .version = "5.1", .provider = .claude, .id = "claude-fable-5-1" },
        .{ .family = "fable", .version = "5.2", .provider = .claude, .id = "claude-fable-5-2" },
        // flash (latest 3.8, all historical)
        .{ .family = "flash", .version = "3.6", .provider = .agy, .id = "gemini-3.6-flash-medium", .historical = true },
        .{ .family = "flash", .version = "3.7", .provider = .agy, .id = "gemini-3.7-flash-medium", .historical = true },
        .{ .family = "flash", .version = "3.8", .provider = .agy, .id = "gemini-3.8-flash-medium", .historical = true },
        // glm (latest 5.3)
        .{ .family = "glm", .version = "5.3", .provider = .pi, .id = "diffusion/glm-5.3" },
        // glm-flash (latest 5.3)
        .{ .family = "glm-flash", .version = "5.3", .provider = .pi, .id = "diffusion/glm-5.3-flash" },
        // glm-vision (latest 5.3)
        .{ .family = "glm-vision", .version = "5.3", .provider = .pi, .id = "diffusion/glm-5.3-vision" },
        // gpt (latest 6.2)
        .{ .family = "gpt", .version = "5.6", .provider = .codex, .id = "gpt-5.6-sol" },
        .{ .family = "gpt", .version = "6", .provider = .codex, .id = "gpt-6-sol" },
        .{ .family = "gpt", .version = "6.1", .provider = .codex, .id = "gpt-6.1-sol" },
        .{ .family = "gpt", .version = "6.2", .provider = .codex, .id = "gpt-6.2-sol" },
        // haiku (latest 5.5)
        .{ .family = "haiku", .version = "4.5", .provider = .claude, .id = "claude-haiku-4-5" },
        .{ .family = "haiku", .version = "5.5", .provider = .claude, .id = "claude-haiku-5-5" },
        // luna (latest 6)
        .{ .family = "luna", .version = "5.6", .provider = .codex, .id = "gpt-5.6-luna" },
        .{ .family = "luna", .version = "6", .provider = .codex, .id = "gpt-6-luna" },
        // neon (latest 4)
        .{ .family = "neon", .version = "4", .provider = .agy, .id = "gemini-4-neon-low" },
        // opus (latest 5.5)
        .{ .family = "opus", .version = "4.5", .provider = .claude, .id = "claude-opus-4-5" },
        .{ .family = "opus", .version = "4.6", .provider = .claude, .id = "claude-opus-4-6" },
        .{ .family = "opus", .version = "4.7", .provider = .claude, .id = "claude-opus-4-7" },
        .{ .family = "opus", .version = "4.8", .provider = .claude, .id = "claude-opus-4-8" },
        .{ .family = "opus", .version = "5", .provider = .claude, .id = "claude-opus-5" },
        .{ .family = "opus", .version = "5.5", .provider = .claude, .id = "claude-opus-5-5" },
        // pro (latest 3.1, historical)
        .{ .family = "pro", .version = "3.1", .provider = .agy, .id = "gemini-3.1-pro-high", .historical = true },
        // sol (latest 6.2)
        .{ .family = "sol", .version = "5.6", .provider = .codex, .id = "gpt-5.6-sol" },
        .{ .family = "sol", .version = "6", .provider = .codex, .id = "gpt-6-sol" },
        .{ .family = "sol", .version = "6.1", .provider = .codex, .id = "gpt-6.1-sol" },
        .{ .family = "sol", .version = "6.2", .provider = .codex, .id = "gpt-6.2-sol" },
        // sonnet (latest 5.5)
        .{ .family = "sonnet", .version = "4.6", .provider = .claude, .id = "claude-sonnet-4-6" },
        .{ .family = "sonnet", .version = "5", .provider = .claude, .id = "claude-sonnet-5" },
        .{ .family = "sonnet", .version = "5.5", .provider = .claude, .id = "claude-sonnet-5-5" },
        // terra (latest 6.1)
        .{ .family = "terra", .version = "5.6", .provider = .codex, .id = "gpt-5.6-terra" },
        .{ .family = "terra", .version = "6.1", .provider = .codex, .id = "gpt-6.1-terra" },
    };

    var total_catalog_members: usize = 0;
    for (catalog.families) |fam| total_catalog_members += fam.members.len;
    try testing.expectEqual(all_members.len, total_catalog_members);

    for (all_members) |c| {
        const m = catalog.family(c.family, c.version).?;
        try testing.expectEqualStrings(c.family, m.family);
        try testing.expectEqualStrings(c.version, m.version);
        try testing.expectEqual(c.provider, m.provider);
        try testing.expectEqualStrings(c.id, m.id);
        try testing.expectEqual(c.historical, m.historical);
    }

    // Verify each family's latest member.
    const latest_cases = [_]struct { []const u8, []const u8, catalog.Provider, []const u8, bool }{
        .{ "astra", "6.3", .codex, "gpt-6.3-astra", false },
        .{ "deepseek-flash", "4.1", .pi, "diffusion/deepseek-4.1-flash", false },
        .{ "fable", "5.2", .claude, "claude-fable-5-2", false },
        .{ "flash", "3.8", .agy, "gemini-3.8-flash-medium", true },
        .{ "glm", "5.3", .pi, "diffusion/glm-5.3", false },
        .{ "glm-flash", "5.3", .pi, "diffusion/glm-5.3-flash", false },
        .{ "glm-vision", "5.3", .pi, "diffusion/glm-5.3-vision", false },
        .{ "gpt", "6.2", .codex, "gpt-6.2-sol", false },
        .{ "haiku", "5.5", .claude, "claude-haiku-5-5", false },
        .{ "luna", "6", .codex, "gpt-6-luna", false },
        .{ "neon", "4", .agy, "gemini-4-neon-low", false },
        .{ "opus", "5.5", .claude, "claude-opus-5-5", false },
        .{ "pro", "3.1", .agy, "gemini-3.1-pro-high", true },
        .{ "sol", "6.2", .codex, "gpt-6.2-sol", false },
        .{ "sonnet", "5.5", .claude, "claude-sonnet-5-5", false },
        .{ "terra", "6.1", .codex, "gpt-6.1-terra", false },
    };
    for (latest_cases) |lc| {
        const m = catalog.family(lc[0], "").?;
        try testing.expectEqualStrings(lc[1], m.version);
        try testing.expectEqual(lc[2], m.provider);
        try testing.expectEqualStrings(lc[3], m.id);
        try testing.expectEqual(lc[4], m.historical);
    }
}

test "catalog: real ~/.agent/config.json and starter-config.json entries resolve cleanly" {
    try expectResolved("sol", null, null, "gpt-6.2-sol", .codex);
    try expectResolved("fable", null, null, "claude-fable-5-2", .claude);
    try expectResolved("astra", null, null, "gpt-6.3-astra", .codex);
    try expectResolved("sonnet", null, null, "claude-sonnet-5-5", .claude);
    try expectResolved("opus", null, null, "claude-opus-5-5", .claude);
    try expectResolved("deepseek-flash", null, null, "diffusion/deepseek-4.1-flash", .pi);
    try expectResolved("gemini-4-neon-low", null, null, "gemini-4-neon-low", .agy);
    try expectResolved("luna", null, null, "gpt-6-luna", .codex);
    try expectResolved("terra", null, null, "gpt-6.1-terra", .codex);
    try expectResolved("haiku", null, null, "claude-haiku-5-5", .claude);
    try expectResolved("glm", null, null, "diffusion/glm-5.3", .pi);
    try expectResolved("glm-flash", null, null, "diffusion/glm-5.3-flash", .pi);
    try expectResolved("glm-vision", null, null, "diffusion/glm-5.3-vision", .pi);
    try expectResolved("neon", null, null, "gemini-4-neon-low", .agy);

    // Starter provider defaults all resolve cleanly under their own provider.
    try testing.expectEqualStrings("sol", catalog.default_model);
    for (std.enums.values(catalog.Provider)) |prov| {
        const default_name = catalog.providerDefaultModel(prov);
        const resolved = try catalog.resolve(default_name, prov, null);
        try testing.expectEqual(prov, resolved.provider);
        try testing.expect(resolved.id.len > 0);
    }
}

test "catalog: provider helpers, transport mapping, and findById" {
    try testing.expectEqual(catalog.Provider.codex, catalog.parseProvider("codex").?);
    try testing.expectEqual(catalog.Provider.@"codex-app-server", catalog.parseProvider("codex-app-server").?);
    try testing.expectEqual(catalog.Provider.claude, catalog.parseProvider("claude").?);
    try testing.expectEqual(catalog.Provider.agy, catalog.parseProvider("agy").?);
    try testing.expectEqual(catalog.Provider.pi, catalog.parseProvider("pi").?);
    try testing.expect(catalog.parseProvider("unknown") == null);

    try testing.expectEqual(catalog.Transport.@"codex-exec", catalog.defaultTransport(.codex));
    try testing.expectEqual(catalog.Transport.@"codex-app-server", catalog.defaultTransport(.@"codex-app-server"));
    try testing.expectEqual(catalog.Transport.claude, catalog.defaultTransport(.claude));
    try testing.expectEqual(catalog.Transport.agy, catalog.defaultTransport(.agy));
    try testing.expectEqual(catalog.Transport.pi, catalog.defaultTransport(.pi));

    const fable_m = catalog.findById("claude-fable-5-2").?;
    try testing.expectEqualStrings("fable", fable_m.family);
    try testing.expectEqualStrings("5.2", fable_m.version);
    try testing.expectEqual(catalog.Provider.claude, fable_m.provider);

    const sol_m = catalog.findById("gpt-6.2-sol").?;
    try testing.expectEqualStrings("gpt", sol_m.family); // first in alphabetical order
    try testing.expectEqual(catalog.Provider.codex, sol_m.provider);

    try testing.expect(catalog.findById("does-not-exist") == null);
}

test "catalog: shorthands, claude- prefix, pins, versioned splits, and native pass-through" {
    const pins: codec.Map([]const u8) = .{
        .entries = &.{
            .{ .key = "sonnet", .value = "claude-sonnet-4-5" },
            .{ .key = "flash", .value = "gemini-x" },
            .{ .key = "empty", .value = "" },
        },
    };

    // Pin applies to unversioned family and claude- prefixed shorthand, not versioned.
    const pinned_sonnet = try catalog.resolve("sonnet", null, pins);
    try testing.expectEqualStrings("claude-sonnet-4-5", pinned_sonnet.id);
    try testing.expectEqualStrings("", pinned_sonnet.version);
    try testing.expectEqual(catalog.Provider.claude, pinned_sonnet.provider);

    try expectResolved("claude-sonnet", null, pins, "claude-sonnet-4-5", .claude);
    try expectResolved("claude-fable", null, null, "claude-fable-5-2", .claude);
    try expectResolved("sonnet-4.6", null, pins, "claude-sonnet-4-6", .claude);

    // Trailing dash selects latest.
    try expectResolved("sonnet-", null, null, "claude-sonnet-5-5", .claude);
    try expectResolved("sol-", null, null, "gpt-6.2-sol", .codex);

    // Multi-dash family version splits.
    try expectResolved("deepseek-flash-4.1", null, null, "diffusion/deepseek-4.1-flash", .pi);
    try expectResolved("glm-flash-5.3", null, null, "diffusion/glm-5.3-flash", .pi);
    try expectResolved("glm-vision-5.3", null, null, "diffusion/glm-5.3-vision", .pi);

    // Versioned codex shorthands & codex-app-server compatibility.
    try expectResolved("sol-6.1", null, null, "gpt-6.1-sol", .codex);
    try expectResolved("astra-6.2", null, null, "gpt-6.2-astra", .codex);
    try expectResolved("astra-6.3", .@"codex-app-server", null, "gpt-6.3-astra", .@"codex-app-server");
    try expectResolved("sol", .@"codex-app-server", null, "gpt-6.2-sol", .@"codex-app-server");
    try expectResolved("gpt-6-sol", .@"codex-app-server", null, "gpt-6-sol", .@"codex-app-server");

    // Native ID prefix inference and explicit-provider pass-through.
    try expectResolved("claude-sonnet-5-5", null, null, "claude-sonnet-5-5", .claude);
    try expectResolved("claude-neon", null, null, "claude-neon", .claude);
    try expectResolved("o1", null, null, "o1", .codex);
    try expectResolved("o3-mini", null, null, "o3-mini", .codex);
    try expectResolved("o4-mini", null, null, "o4-mini", .codex);
    try expectResolved("claude-custom", .pi, null, "claude-custom", .pi);
    try expectResolved("custom/router-model", .pi, null, "custom/router-model", .pi);

    // Historical families: versioned succeeds; unversioned succeeds when pinned to non-historical ID.
    try expectResolved("flash-3.8", null, null, "gemini-3.8-flash-medium", .agy);
    try expectResolved("pro-3.1", null, null, "gemini-3.1-pro-high", .agy);
    try expectResolved("flash", null, pins, "gemini-x", .agy);

    // Pin matching a non-historical catalog member recovers its version metadata.
    const catalog_pin: codec.Map([]const u8) = .{
        .entries = &.{.{ .key = "sol", .value = "gpt-6.1-sol" }},
    };
    const pinned_sol = try catalog.resolve("sol", null, catalog_pin);
    try testing.expectEqualStrings("gpt-6.1-sol", pinned_sol.id);
    try testing.expectEqualStrings("6.1", pinned_sol.version);
    try testing.expect(!pinned_sol.historical);
}

test "catalog: rejections and zero-allocation failure diagnostics" {
    // Ambiguous names without explicit provider.
    for ([_][]const u8{ "o300", "o1x", "router/model", "unknown-model" }) |name| {
        try testing.expect(catalog.nativeProvider(name) == null);
        var failure: catalog.ResolveFailure = undefined;
        try testing.expectError(error.AmbiguousModel, catalog.resolveDetailed(name, null, null, &failure));
        try testing.expectEqual(catalog.ResolveFailure.Kind.ambiguous_model, failure.kind);
    }

    // Historical aliases rejected unversioned, including when pinned to a historical member.
    for ([_][]const u8{ "flash", "pro" }) |name| {
        var failure: catalog.ResolveFailure = undefined;
        try testing.expectError(error.HistoricalAlias, catalog.resolveDetailed(name, null, null, &failure));
        try testing.expectEqual(catalog.ResolveFailure.Kind.historical_alias, failure.kind);
    }
    {
        const hist_pin: codec.Map([]const u8) = .{
            .entries = &.{.{ .key = "flash", .value = "gemini-3.8-flash-medium" }},
        };
        var failure: catalog.ResolveFailure = undefined;
        try testing.expectError(error.HistoricalAlias, catalog.resolveDetailed("flash", null, hist_pin, &failure));
        var buf: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try failure.formatMessage(&w);
        try testing.expectEqualStrings(
            "Antigravity alias \"flash\" has no verified current target; choose an exact ID from agy models or pin the family in aliases",
            w.buffered(),
        );
    }

    // Provider conflict.
    {
        var failure: catalog.ResolveFailure = undefined;
        try testing.expectError(error.ProviderConflict, catalog.resolveDetailed("sonnet", .agy, null, &failure));
        try testing.expectEqual(catalog.ResolveFailure.Kind.provider_conflict, failure.kind);
        try testing.expectEqual(catalog.Provider.claude, failure.selected_provider.?);
        try testing.expectEqual(catalog.Provider.agy, failure.requested_provider.?);

        var buf: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try failure.formatMessage(&w);
        try testing.expectEqualStrings(
            "model alias \"sonnet\" selects claude, conflicting with --provider agy",
            w.buffered(),
        );
    }
    try testing.expectError(error.ProviderConflict, catalog.resolve("sol", .claude, null));
    try testing.expectError(error.ProviderConflict, catalog.resolve("deepseek-flash", .codex, null));

    // Invalid names (empty, whitespace, NUL).
    for ([_][]const u8{ "", "a b", "sol\t", "sol\n", "sol\r", "sol\x00x" }) |bad| {
        var failure: catalog.ResolveFailure = undefined;
        try testing.expectError(error.InvalidName, catalog.resolveDetailed(bad, null, null, &failure));
        try testing.expectEqual(catalog.ResolveFailure.Kind.invalid_name, failure.kind);
        var buf: [128]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try failure.formatMessage(&w);
        try testing.expectEqualStrings("expected a model name without whitespace", w.buffered());
    }
}

// ---------------------------------------------------------------------------
// fake-codex standalone helper verification (Wave 1C)
// ---------------------------------------------------------------------------

const FakeRunResult = struct {
    stdout: []u8,
    stderr: []u8,
    term: std.process.Child.Term,

    fn deinit(self: FakeRunResult, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
    }
};

fn runFakeCodex(
    gpa: std.mem.Allocator,
    io: std.Io,
    args: []const []const u8,
    env: *const std.process.Environ.Map,
    stdin_data: ?[]const u8,
) !FakeRunResult {
    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, build_options.fake_codex_bin);
    try argv.appendSlice(gpa, args);

    var child = try std.process.spawn(io, .{
        .argv = argv.items,
        .environ_map = env,
        .stdin = if (stdin_data != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
    });
    errdefer child.kill(io);

    if (stdin_data) |data| {
        if (child.stdin) |f| {
            f.writeStreamingAll(io, data) catch {};
            f.close(io);
            child.stdin = null;
        }
    }

    var stdout_buf: std.ArrayList(u8) = .empty;
    errdefer stdout_buf.deinit(gpa);
    var stderr_buf: std.ArrayList(u8) = .empty;
    errdefer stderr_buf.deinit(gpa);

    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        var out_open = child.stdout != null;
        var err_open = child.stderr != null;
        var tmp: [4096]u8 = undefined;
        while (out_open or err_open) {
            var pfds: [2]linux.pollfd = undefined;
            var n_pfds: usize = 0;
            var out_idx: ?usize = null;
            var err_idx: ?usize = null;
            if (out_open) {
                out_idx = n_pfds;
                pfds[n_pfds] = .{ .fd = child.stdout.?.handle, .events = linux.POLL.IN, .revents = 0 };
                n_pfds += 1;
            }
            if (err_open) {
                err_idx = n_pfds;
                pfds[n_pfds] = .{ .fd = child.stderr.?.handle, .events = linux.POLL.IN, .revents = 0 };
                n_pfds += 1;
            }
            const rc = linux.poll(&pfds, n_pfds, -1);
            if (linux.errno(rc) == .INTR) continue;
            if (out_idx) |idx| {
                if (pfds[idx].revents != 0) {
                    const n = child.stdout.?.readStreaming(io, &.{&tmp}) catch |e| switch (e) {
                        error.EndOfStream => 0,
                        else => return e,
                    };
                    if (n == 0) {
                        child.stdout.?.close(io);
                        child.stdout = null;
                        out_open = false;
                    } else {
                        try stdout_buf.appendSlice(gpa, tmp[0..n]);
                    }
                }
            }
            if (err_idx) |idx| {
                if (pfds[idx].revents != 0) {
                    const n = child.stderr.?.readStreaming(io, &.{&tmp}) catch |e| switch (e) {
                        error.EndOfStream => 0,
                        else => return e,
                    };
                    if (n == 0) {
                        child.stderr.?.close(io);
                        child.stderr = null;
                        err_open = false;
                    } else {
                        try stderr_buf.appendSlice(gpa, tmp[0..n]);
                    }
                }
            }
        }
    } else {
        if (child.stdout) |f| {
            var tmp: [4096]u8 = undefined;
            while (true) {
                const n = f.readStreaming(io, &.{&tmp}) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                if (n == 0) break;
                try stdout_buf.appendSlice(gpa, tmp[0..n]);
            }
            f.close(io);
            child.stdout = null;
        }
        if (child.stderr) |f| {
            var tmp: [4096]u8 = undefined;
            while (true) {
                const n = f.readStreaming(io, &.{&tmp}) catch |err| switch (err) {
                    error.EndOfStream => break,
                    else => return err,
                };
                if (n == 0) break;
                try stderr_buf.appendSlice(gpa, tmp[0..n]);
            }
            f.close(io);
            child.stderr = null;
        }
    }

    const term = try child.wait(io);
    return .{
        .stdout = try stdout_buf.toOwnedSlice(gpa),
        .stderr = try stderr_buf.toOwnedSlice(gpa),
        .term = term,
    };
}

fn readTmpFile(gpa: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, rel: []const u8) ![]u8 {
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

fn writeTmpFile(io: std.Io, dir: std.Io.Dir, rel: []const u8, data: []const u8) !void {
    const f = try dir.createFile(io, rel, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, data);
}

fn sleepTestMs(ms: u64) void {
    if (builtin.os.tag == .linux) {
        const req: std.os.linux.timespec = .{
            .sec = @intCast(ms / 1000),
            .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
        };
        _ = std.os.linux.nanosleep(&req, null);
    }
}

test "fake-codex: fresh turn, nested rollout, resume mutation, trace recording, and archive" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const home_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_abs);
    const trace_path = try std.fs.path.join(gpa, &.{ home_abs, "extra-trace.jsonl" });
    defer gpa.free(trace_path);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CODEX_HOME", home_abs);
    try env.put("FAKE_CODEX_TRACE_FILE", trace_path);

    // Turn 1: fresh turn with full Codex argv flags.
    const t1 = try runFakeCodex(gpa, io, &.{
        "exec",
        "--skip-git-repo-check",
        "-C",
        home_abs,
        "--sandbox",
        "danger-full-access",
        "--json",
        "--model",
        "gpt-6.2-sol",
        "-c",
        "approval_policy=never",
        "-c",
        "model_reasoning_effort=\"low\"",
        "--",
        "-",
    }, &env, "hello turn one");
    defer t1.deinit(gpa);

    try testing.expect(t1.term.success());
    const expected_tid = "00000000-0000-4000-8000-000000000001";
    try testing.expect(std.mem.indexOf(u8, t1.stdout, "\"type\":\"thread.started\",\"thread_id\":\"" ++ expected_tid ++ "\"") != null);
    try testing.expect(std.mem.indexOf(u8, t1.stdout, "\"type\":\"turn.started\"") != null);
    try testing.expect(std.mem.indexOf(u8, t1.stdout, "\"text\":\"answer 1\"") != null);
    try testing.expect(std.mem.indexOf(u8, t1.stdout, "\"type\":\"turn.completed\"") != null);

    // Nested rollout file exists under sessions/2026/12/09/.
    const rollout_rel = "sessions/2026/12/09/rollout-2026-12-09T00-00-00-" ++ expected_tid ++ ".jsonl";
    const stat1 = try tmp.dir.statFile(io, rollout_rel, .{});
    try testing.expect(stat1.size > 0);

    // Turn 2: resume mutates rollout size and preserves thread_id.
    const t2 = try runFakeCodex(gpa, io, &.{
        "exec",
        "--skip-git-repo-check",
        "-C",
        home_abs,
        "--json",
        "--model",
        "gpt-6.2-sol",
        "resume",
        "--",
        expected_tid,
        "-",
    }, &env, "hello turn two");
    defer t2.deinit(gpa);

    try testing.expect(t2.term.success());
    try testing.expect(std.mem.indexOf(u8, t2.stdout, expected_tid) != null);
    try testing.expect(std.mem.indexOf(u8, t2.stdout, "\"text\":\"answer 2\"") != null);

    const stat2 = try tmp.dir.statFile(io, rollout_rel, .{});
    try testing.expect(stat2.size > stat1.size);

    // Trace file recorded exact argv and stdin for both turns as valid JSON lines.
    const trace = try readTmpFile(gpa, io, tmp.dir, "extra-trace.jsonl");
    defer gpa.free(trace);
    var line_count: usize = 0;
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, trace, "\n"), '\n');
    while (lines.next()) |line| {
        const parsed = try std.json.parseFromSlice(std.json.Value, gpa, line, .{});
        defer parsed.deinit();
        try testing.expect(parsed.value == .object);
        line_count += 1;
    }
    try testing.expectEqual(@as(usize, 2), line_count);
    try testing.expect(std.mem.indexOf(u8, trace, "approval_policy=never") != null);
    try testing.expect(std.mem.indexOf(u8, trace, "hello turn one") != null);
    try testing.expect(std.mem.indexOf(u8, trace, "hello turn two") != null);

    // Archive failure mode leaves rollout in place.
    try env.put("FAKE_CODEX_MODE", "archive-fail");
    const arch_fail = try runFakeCodex(gpa, io, &.{ "archive", expected_tid }, &env, null);
    defer arch_fail.deinit(gpa);
    try testing.expect(!arch_fail.term.success());
    try testing.expect(std.mem.indexOf(u8, arch_fail.stderr, "simulated archive failure") != null);
    _ = try tmp.dir.statFile(io, rollout_rel, .{});

    // Archive success moves rollout into archived_sessions/.
    _ = env.swapRemove("FAKE_CODEX_MODE");
    const arch_ok = try runFakeCodex(gpa, io, &.{ "archive", expected_tid }, &env, null);
    defer arch_ok.deinit(gpa);
    try testing.expect(arch_ok.term.success());
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, rollout_rel, .{}));
    const archived_rel = "archived_sessions/rollout-2026-12-09T00-00-00-" ++ expected_tid ++ ".jsonl";
    const arch_stat = try tmp.dir.statFile(io, archived_rel, .{});
    try testing.expectEqual(stat2.size, arch_stat.size);
}

test "fake-codex: schema, invalid-answer, chunked, partial-line, error-then-complete, crash, norollout, unchanged, flood, env-probe" {
    const gpa = testing.allocator;
    const io = testing.io;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_abs);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CODEX_HOME", home_abs);

    // --output-schema defaults to valid JSON string content.
    {
        const res = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--output-schema", "/tmp/s.json", "--", "-" }, &env, "schema prompt");
        defer res.deinit(gpa);
        try testing.expect(res.term.success());
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"text\":\"{\\\"ok\\\":true}\"") != null);
    }

    // invalid-answer emits non-JSON text.
    {
        try env.put("FAKE_CODEX_MODE", "invalid-answer");
        const res = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--output-schema", "/tmp/s.json", "--", "-" }, &env, "p");
        defer res.deinit(gpa);
        try testing.expect(res.term.success());
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"text\":\"not valid json {\"") != null);
    }

    // chunked-stream completes with valid JSONL lines.
    {
        try env.put("FAKE_CODEX_MODE", "chunked-stream");
        const res = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--", "-" }, &env, "p");
        defer res.deinit(gpa);
        try testing.expect(res.term.success());
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"type\":\"turn.completed\"") != null);
    }

    // partial-line ends without trailing newline.
    {
        try env.put("FAKE_CODEX_MODE", "partial-line");
        const res = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--", "-" }, &env, "p");
        defer res.deinit(gpa);
        try testing.expect(res.term.success());
        try testing.expect(res.stdout.len > 0 and res.stdout[res.stdout.len - 1] != '\n');
    }

    // error-then-complete emits diagnostic error event then completes cleanly.
    {
        try env.put("FAKE_CODEX_MODE", "error-then-complete");
        const res = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--", "-" }, &env, "p");
        defer res.deinit(gpa);
        try testing.expect(res.term.success());
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"type\":\"error\"") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"type\":\"turn.completed\"") != null);
    }

    // crash-before-thread exits 1 with no thread.started.
    {
        try env.put("FAKE_CODEX_MODE", "crash-before-thread");
        const res = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--", "-" }, &env, "p");
        defer res.deinit(gpa);
        try testing.expect(!res.term.success());
        try testing.expectEqual(@as(usize, 0), res.stdout.len);
        try testing.expect(std.mem.indexOf(u8, res.stderr, "simulated pre-thread crash") != null);
    }

    // uncertain / crash-after-thread emits thread.started + turn.started then exits 1.
    {
        try env.put("FAKE_CODEX_MODE", "uncertain");
        const res = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--", "-" }, &env, "p");
        defer res.deinit(gpa);
        try testing.expect(!res.term.success());
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"type\":\"thread.started\"") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"type\":\"turn.started\"") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"type\":\"turn.completed\"") == null);
    }

    // norollout creates no rollout for its thread id.
    {
        try env.put("FAKE_CODEX_MODE", "norollout");
        try env.put("FAKE_CODEX_THREAD_ID", "11111111-1111-4111-8111-111111111111");
        const res = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--", "-" }, &env, "p");
        defer res.deinit(gpa);
        try testing.expect(res.term.success());
        try testing.expectError(
            error.FileNotFound,
            tmp.dir.statFile(io, "sessions/2026/12/09/rollout-2026-12-09T00-00-00-11111111-1111-4111-8111-111111111111.jsonl", .{}),
        );
        _ = env.swapRemove("FAKE_CODEX_THREAD_ID");
    }

    // unchanged-rollout does not modify existing rollout on resume.
    {
        try env.put("FAKE_CODEX_MODE", "ok");
        try env.put("FAKE_CODEX_THREAD_ID", "22222222-2222-4222-8222-222222222222");
        const first = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--", "-" }, &env, "p1");
        defer first.deinit(gpa);
        try testing.expect(first.term.success());
        _ = env.swapRemove("FAKE_CODEX_THREAD_ID");

        const rel = "sessions/2026/12/09/rollout-2026-12-09T00-00-00-22222222-2222-4222-8222-222222222222.jsonl";
        const before = try tmp.dir.statFile(io, rel, .{});

        try env.put("FAKE_CODEX_MODE", "unchanged-rollout");
        const second = try runFakeCodex(gpa, io, &.{ "exec", "--json", "resume", "--", "22222222-2222-4222-8222-222222222222", "-" }, &env, "p2");
        defer second.deinit(gpa);
        try testing.expect(second.term.success());
        const after = try tmp.dir.statFile(io, rel, .{});
        try testing.expectEqual(before.size, after.size);
    }

    // stderr-flood emits > 64 KiB stderr and still completes cleanly.
    {
        try env.put("FAKE_CODEX_MODE", "stderr-flood");
        const res = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--", "-" }, &env, "p");
        defer res.deinit(gpa);
        try testing.expect(res.term.success());
        try testing.expect(res.stderr.len > 64 * 1024);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"type\":\"turn.completed\"") != null);
    }

    // env-probe dumps sorted env and detects planted secrets in `leaks`.
    {
        try env.put("FAKE_CODEX_MODE", "env-probe");
        try env.put("PLANTED_SECRET", "hunter2");
        const res = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--", "-" }, &env, "p");
        defer res.deinit(gpa);
        try testing.expect(res.term.success());

        const env_dump = try readTmpFile(gpa, io, tmp.dir, "env");
        defer gpa.free(env_dump);
        try testing.expect(std.mem.indexOf(u8, env_dump, "PLANTED_SECRET=hunter2\n") != null);

        const leaks = try readTmpFile(gpa, io, tmp.dir, "leaks");
        defer gpa.free(leaks);
        try testing.expect(leaks.len > 0);
    }
}

test "fake-codex: hang, hang-ignore-term grandchild, retained-output, retained-input, and stream" {
    if (builtin.os.tag != .linux) return;

    const gpa = testing.allocator;
    const io = testing.io;
    const linux = std.os.linux;

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const home_abs = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home_abs);

    // 1. hang mode: responds to SIGTERM, records interrupts, exits 130.
    {
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        try env.put("CODEX_HOME", home_abs);
        try env.put("FAKE_CODEX_MODE", "hang");

        var child = try std.process.spawn(io, .{
            .argv = &.{ build_options.fake_codex_bin, "exec", "--json", "--", "-" },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        errdefer child.kill(io);

        var attempts: usize = 0;
        while (attempts < 100) : (attempts += 1) {
            if (tmp.dir.access(io, "pids", .{})) |_| break else |_| sleepTestMs(10);
        }
        try tmp.dir.access(io, "pids", .{});

        const pid: linux.pid_t = @intCast(child.id.?);
        _ = linux.kill(pid, .TERM);
        if (child.stdout) |f| {
            f.close(io);
            child.stdout = null;
        }
        if (child.stderr) |f| {
            f.close(io);
            child.stderr = null;
        }
        const term = try child.wait(io);
        try testing.expectEqual(std.process.Child.Term{ .exited = 130 }, term);

        const interrupts = try readTmpFile(gpa, io, tmp.dir, "interrupts");
        defer gpa.free(interrupts);
        try testing.expect(std.mem.indexOf(u8, interrupts, "interrupted") != null);
    }

    // 2. hang-ignore-term: grandchild ignores SIGTERM while leader exits 143; SIGKILL terminates grandchild.
    {
        tmp.dir.deleteFile(io, "pids") catch {};
        tmp.dir.deleteFile(io, "retained") catch {};
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        try env.put("CODEX_HOME", home_abs);
        try env.put("FAKE_CODEX_MODE", "hang-ignore-term");
        try env.put("FAKE_CODEX_RETAIN_MS", "5000");

        var child = try std.process.spawn(io, .{
            .argv = &.{ build_options.fake_codex_bin, "exec", "--json", "--", "-" },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
            .pgid = 0,
        });
        errdefer child.kill(io);

        var attempts: usize = 0;
        while (attempts < 100) : (attempts += 1) {
            if (tmp.dir.access(io, "retained", .{})) |_| break else |_| sleepTestMs(10);
        }
        const ret_text = try readTmpFile(gpa, io, tmp.dir, "retained");
        defer gpa.free(ret_text);
        const gc_pid = try std.fmt.parseInt(linux.pid_t, std.mem.trimEnd(u8, ret_text, " \t\r\n"), 10);
        defer _ = linux.kill(gc_pid, .KILL);

        const leader_pid: linux.pid_t = @intCast(child.id.?);
        // Send SIGTERM to process group: leader exits 143, grandchild ignores SIGTERM!
        _ = linux.kill(-leader_pid, .TERM);
        if (child.stdout) |f| {
            f.close(io);
            child.stdout = null;
        }
        if (child.stderr) |f| {
            f.close(io);
            child.stderr = null;
        }
        const term = try child.wait(io);
        try testing.expectEqual(std.process.Child.Term{ .exited = 143 }, term);

        // Grandchild must still be alive (kill 0 succeeds) until SIGKILL.
        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(gc_pid, @fromBackingInt(@intCast(0)))));
        _ = linux.kill(gc_pid, .KILL);
    }

    // 3. retained-output & retained-input with short retain_ms complete cleanly.
    for ([_][]const u8{ "retained-output", "retained-input" }) |mode| {
        tmp.dir.deleteFile(io, "retained") catch {};
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        try env.put("CODEX_HOME", home_abs);
        try env.put("FAKE_CODEX_MODE", mode);
        try env.put("FAKE_CODEX_RETAIN_MS", "40");

        const res = try runFakeCodex(gpa, io, &.{ "exec", "--json", "--", "-" }, &env, "retain test");
        defer res.deinit(gpa);
        try testing.expect(res.term.success());
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"type\":\"turn.completed\"") != null);
        const ret_text = try readTmpFile(gpa, io, tmp.dir, "retained");
        defer gpa.free(ret_text);
        const pid = try std.fmt.parseInt(linux.pid_t, std.mem.trimEnd(u8, ret_text, " \t\r\n"), 10);
        try testing.expect(pid > 0);
    }

    // 4. stream mode waits for `observed` file created mid-turn and writes `streamed = yes`.
    {
        var env: std.process.Environ.Map = .init(gpa);
        defer env.deinit();
        try env.put("CODEX_HOME", home_abs);
        try env.put("FAKE_CODEX_MODE", "stream");

        var child = try std.process.spawn(io, .{
            .argv = &.{ build_options.fake_codex_bin, "exec", "--json", "--", "-" },
            .environ_map = &env,
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        errdefer child.kill(io);

        // Read first bytes (thread.started / turn.started), then drop `observed`.
        var buf: [512]u8 = undefined;
        const first_n = try child.stdout.?.readStreaming(io, &.{&buf});
        try testing.expect(first_n > 0);
        try writeTmpFile(io, tmp.dir, "observed", "1\n");

        // Drain rest of stdout and wait.
        while (true) {
            const n = child.stdout.?.readStreaming(io, &.{&buf}) catch |err| switch (err) {
                error.EndOfStream => break,
                else => return err,
            };
            if (n == 0) break;
        }
        if (child.stdout) |f| {
            f.close(io);
            child.stdout = null;
        }
        if (child.stderr) |f| {
            f.close(io);
            child.stderr = null;
        }
        const term = try child.wait(io);
        try testing.expect(term.success());

        const streamed = try readTmpFile(gpa, io, tmp.dir, "streamed");
        defer gpa.free(streamed);
        try testing.expectEqualStrings("yes\n", streamed);
    }
}
