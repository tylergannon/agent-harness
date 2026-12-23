const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");

/// Split shell-quoted words into arena-owned arguments, without expansion.
pub fn split(arena: std.mem.Allocator, raw: []const u8, diagnostic: *?[]const u8) ![]const []const u8 {
    if (std.mem.findScalar(u8, raw, 0) != null) {
        diagnostic.* = "--harness-args: cannot contain a NUL byte";
        return error.InvalidHarnessArgs;
    }

    const bytes = try arena.alloc(u8, raw.len);
    var args: std.ArrayList([]const u8) = .empty;
    var quote: ?u8 = null;
    var started = false;
    var start: usize = 0;
    var end: usize = 0;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        var byte = raw[i];
        if (byte == quote) {
            quote = null;
            continue;
        }
        if (byte == '\\' and quote != '\'') {
            if (i + 1 == raw.len) {
                diagnostic.* = "--harness-args: trailing backslash escape";
                return error.InvalidHarnessArgs;
            }
            const next = raw[i + 1];
            if (next == '\n') {
                i += 1;
                continue;
            }
            if (quote == null or std.mem.findScalar(u8, "\"\\$`", next) != null) {
                i += 1;
                byte = next;
            }
        } else if (quote == null) switch (byte) {
            '\'', '"' => {
                quote = byte;
                started = true;
                continue;
            },
            ' ', '\t', '\n' => {
                if (started) try args.append(arena, bytes[start..end]);
                start = end;
                started = false;
                continue;
            },
            else => {},
        };
        started = true;
        bytes[end] = byte;
        end += 1;
    }
    if (quote) |q| {
        diagnostic.* = if (q == '\'')
            "--harness-args: unclosed single quote"
        else
            "--harness-args: unclosed double quote";
        return error.InvalidHarnessArgs;
    }
    if (started) try args.append(arena, bytes[start..end]);
    if (args.items.len == 0) {
        diagnostic.* = "--harness-args: expected at least one provider flag";
        return error.InvalidHarnessArgs;
    }
    return args.items;
}

const codex_reserved = std.StaticStringMap(void).initComptime(.{
    .{"json"},                                   .{"skip-git-repo-check"}, .{"C"},       .{"cd"},
    .{"sandbox"},                                .{"s"},                   .{"a"},       .{"ask-for-approval"},
    .{"dangerously-bypass-approvals-and-sandbox"}, .{"model"},             .{"m"},       .{"output-schema"},
});

const agy_reserved = std.StaticStringMap(void).initComptime(.{
    .{"conversation"},  .{"new-project"},     .{"resume"},                       .{"r"},
    .{"continue"},      .{"c"},               .{"output-format"},                .{"input-format"},
    .{"sandbox"},       .{"permission-mode"}, .{"dangerously-skip-permissions"}, .{"model"},
    .{"m"},             .{"effort"},          .{"json-schema"},                  .{"print"},
    .{"p"},             .{"prompt"},          .{"print-timeout"},                .{"settings"},
    .{"agent"},
});

pub fn validate(arena: std.mem.Allocator, transport: store.Transport, access: agent.Access, args: []const []const u8, diagnostic: *?[]const u8) !void {
    if (access != .full or (transport != .codex_exec and transport != .agy)) return error.UnsupportedHarnessArgs;
    const reserved = switch (transport) {
        .codex_exec => &codex_reserved,
        .agy => &agy_reserved,
        else => unreachable,
    };
    for (args) |arg| {
        // It would end the provider's options, including the harness's own.
        if (std.mem.eql(u8, arg, "--")) {
            diagnostic.* = "--harness-args: -- is not allowed because it ends the harness's provider options";
            return error.InvalidHarnessArgs;
        }
        if (std.mem.startsWith(u8, arg, "-")) {
            const start: usize = if (std.mem.startsWith(u8, arg, "--")) 2 else 1;
            const flag_end = std.mem.findScalar(u8, arg, '=') orelse arg.len;
            const name = arg[start..flag_end];
            if (reserved.has(name)) {
                diagnostic.* = try std.fmt.allocPrint(arena, "--harness-args: {s} is set by the harness", .{arg[0..flag_end]});
                return error.InvalidHarnessArgs;
            }
        } else if (transport == .codex_exec and (std.mem.eql(u8, arg, "resume") or std.mem.eql(u8, arg, "fork"))) {
            diagnostic.* = try std.fmt.allocPrint(arena, "--harness-args: '{s}' is a codex subcommand controlled by the harness", .{arg});
            return error.InvalidHarnessArgs;
        }
    }
}

const testing = std.testing;

test "harness args split quoted words without expansion" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    var diagnostic: ?[]const u8 = null;
    const Case = struct { input: []const u8, args: []const []const u8 };
    for ([_]Case{
        .{ .input = "--profile 'my profile' --color\tnever\n", .args = &.{ "--profile", "my profile", "--color", "never" } },
        .{ .input = "\"\" a'b'\"c\" ''", .args = &.{ "", "abc", "" } },
        .{ .input = "\"$USER\" '*' $(echo); | >", .args = &.{ "$USER", "*", "$(echo);", "|", ">" } },
        .{ .input = "a\\ b \\# 'a\\b'", .args = &.{ "a b", "#", "a\\b" } },
        .{ .input = "\"\\\" \\\\ \\$ \\` \\q\"", .args = &.{"\" \\ $ ` \\q"} },
        .{ .input = "\\\n a\\\nb \"c\\\nd\" 'e\\\nf'", .args = &.{ "ab", "cd", "e\\\nf" } },
    }) |case| {
        try testing.expectEqualDeep(case.args, try split(scratch.allocator(), case.input, &diagnostic));
    }
}

test "harness args reject malformed and missing words with clear diagnostics" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const Case = struct { input: []const u8, needle: []const u8 };
    for ([_]Case{
        .{ .input = "'open", .needle = "unclosed single quote" },
        .{ .input = "\"open", .needle = "unclosed double quote" },
        .{ .input = "trailing\\", .needle = "trailing backslash" },
        .{ .input = "\"trailing\\", .needle = "trailing backslash" },
        .{ .input = "a\x00b", .needle = "NUL" },
        .{ .input = "a\\\x00b", .needle = "NUL" },
        .{ .input = "", .needle = "at least one" },
        .{ .input = " \t\n", .needle = "at least one" },
        .{ .input = " \\\n ", .needle = "at least one" },
    }) |case| {
        var diagnostic: ?[]const u8 = null;
        try testing.expectError(error.InvalidHarnessArgs, split(scratch.allocator(), case.input, &diagnostic));
        try testing.expect(std.mem.find(u8, diagnostic.?, case.needle) != null);
    }
}

test "harness args require full access on Codex exec or agy" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    const args = &.{ "--color", "never", "--profile=dev", "--model-name", "model", "--add-dir", "/extra" };
    try validate(arena, .codex_exec, .full, args, &diagnostic);
    try validate(arena, .agy, .full, args, &diagnostic);
    try validate(arena, .codex_exec, .full, &.{ "-c", "model_verbosity=\"low\"", "--config", "a=1", "-p", "dev" }, &diagnostic);
    try testing.expectError(error.UnsupportedHarnessArgs, validate(arena, .claude, .full, args, &diagnostic));
    try testing.expectError(error.UnsupportedHarnessArgs, validate(arena, .codex_app_server, .full, args, &diagnostic));
    for ([_]store.Transport{ .codex_exec, .agy }) |transport| {
        try testing.expectError(error.UnsupportedHarnessArgs, validate(arena, transport, .@"read-only", args, &diagnostic));
        try testing.expectError(error.UnsupportedHarnessArgs, validate(arena, transport, .workspace, args, &diagnostic));
    }
}

test "harness args split reserved flags by transport and name the offending flag" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    for ([_][]const u8{ "--json=1", "--model", "-m", "-m=value", "--sandbox=read-only", "-s", "-C", "-C=/project", "--cd=/project", "--output-schema=s.json", "--skip-git-repo-check", "--" }) |flag| {
        var diagnostic: ?[]const u8 = null;
        try testing.expectError(error.InvalidHarnessArgs, validate(arena, .codex_exec, .full, &.{ "--profile", "dev", flag }, &diagnostic));
        const expected_flag = flag[0 .. std.mem.findScalar(u8, flag, '=') orelse flag.len];
        try testing.expect(std.mem.find(u8, diagnostic.?, expected_flag) != null);
    }
    for ([_][]const u8{ "--conversation", "--output-format=json", "--model", "-m", "--effort=high", "--sandbox", "-r", "-c", "--print", "-p", "--settings={}", "--agent", "--" }) |flag| {
        var diagnostic: ?[]const u8 = null;
        try testing.expectError(error.InvalidHarnessArgs, validate(arena, .agy, .full, &.{ "--add-dir", "/tmp", flag }, &diagnostic));
        const expected_flag = flag[0 .. std.mem.findScalar(u8, flag, '=') orelse flag.len];
        try testing.expect(std.mem.find(u8, diagnostic.?, expected_flag) != null);
    }
    for ([_][]const u8{ "resume", "fork" }) |subcommand| {
        var diagnostic: ?[]const u8 = null;
        try testing.expectError(error.InvalidHarnessArgs, validate(arena, .codex_exec, .full, &.{subcommand}, &diagnostic));
        try testing.expect(std.mem.find(u8, diagnostic.?, subcommand) != null);
        try validate(arena, .agy, .full, &.{subcommand}, &diagnostic);
    }
}
