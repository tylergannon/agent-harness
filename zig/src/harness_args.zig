const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");

/// Split shell-quoted words into arena-owned arguments, without expansion.
pub fn split(arena: std.mem.Allocator, raw: []const u8) ![]const []const u8 {
    if (std.mem.findScalar(u8, raw, 0) != null) return error.InvalidHarnessArgs;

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
            if (i + 1 == raw.len) return error.InvalidHarnessArgs;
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
    if (quote != null) return error.InvalidHarnessArgs;
    if (started) try args.append(arena, bytes[start..end]);
    if (args.items.len == 0) return error.InvalidHarnessArgs;
    return args.items;
}

const reserved = std.StaticStringMap(void).initComptime(.{
    .{"conversation"},  .{"new-project"},     .{"resume"},                       .{"r"},                                        .{"continue"}, .{"c"},
    .{"output-format"}, .{"json"},            .{"input-format"},                 .{"sandbox"},                                  .{"s"},        .{"ask-for-approval"},
    .{"a"},             .{"permission-mode"}, .{"dangerously-skip-permissions"}, .{"dangerously-bypass-approvals-and-sandbox"}, .{"model"},    .{"m"},
    .{"effort"},        .{"json-schema"},     .{"output-schema"},                .{"print"},                                    .{"p"},        .{"print-timeout"},
    .{"add-dir"},       .{"C"},               .{"cd"},                           .{"settings"},                                 .{"agent"},    .{"skip-git-repo-check"},
});

pub fn validate(transport: store.Transport, access: agent.Access, args: []const []const u8) !void {
    if (access != .full or (transport != .codex_exec and transport != .agy)) return error.UnsupportedHarnessArgs;
    for (args) |arg| {
        // It would end the provider's options, including the harness's own.
        if (std.mem.eql(u8, arg, "--")) return error.InvalidHarnessArgs;
        if (std.mem.startsWith(u8, arg, "-")) {
            const start: usize = if (std.mem.startsWith(u8, arg, "--")) 2 else 1;
            const name = arg[start .. std.mem.findScalar(u8, arg, '=') orelse arg.len];
            if (reserved.has(name)) return error.InvalidHarnessArgs;
        } else if (transport == .codex_exec and (std.mem.eql(u8, arg, "resume") or std.mem.eql(u8, arg, "fork"))) {
            return error.InvalidHarnessArgs;
        }
    }
}

const testing = std.testing;

test "harness args split quoted words without expansion" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const Case = struct { input: []const u8, args: []const []const u8 };
    for ([_]Case{
        .{ .input = "--profile 'my profile' --color\tnever\n", .args = &.{ "--profile", "my profile", "--color", "never" } },
        .{ .input = "\"\" a'b'\"c\" ''", .args = &.{ "", "abc", "" } },
        .{ .input = "\"$USER\" '*' $(echo); | >", .args = &.{ "$USER", "*", "$(echo);", "|", ">" } },
        .{ .input = "a\\ b \\# 'a\\b'", .args = &.{ "a b", "#", "a\\b" } },
        .{ .input = "\"\\\" \\\\ \\$ \\` \\q\"", .args = &.{"\" \\ $ ` \\q"} },
        .{ .input = "\\\n a\\\nb \"c\\\nd\" 'e\\\nf'", .args = &.{ "ab", "cd", "e\\\nf" } },
    }) |case| {
        try testing.expectEqualDeep(case.args, try split(scratch.allocator(), case.input));
    }
}

test "harness args reject malformed and missing words" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    for ([_][]const u8{ "'open", "\"open", "trailing\\", "\"trailing\\", "a\x00b", "a\\\x00b", "", " \t\n", " \\\n " }) |input| {
        try testing.expectError(error.InvalidHarnessArgs, split(scratch.allocator(), input));
    }
}

test "harness args require full access on Codex exec or agy" {
    const args = &.{ "--color", "never", "--profile=dev", "--model-name", "model" };
    try validate(.codex_exec, .full, args);
    try validate(.agy, .full, args);
    try testing.expectError(error.UnsupportedHarnessArgs, validate(.claude, .full, args));
    try testing.expectError(error.UnsupportedHarnessArgs, validate(.codex_app_server, .full, args));
    for ([_]store.Transport{ .codex_exec, .agy }) |transport| {
        try testing.expectError(error.UnsupportedHarnessArgs, validate(transport, .@"read-only", args));
        try testing.expectError(error.UnsupportedHarnessArgs, validate(transport, .workspace, args));
    }
}

test "harness args reject reserved flags and Codex exec subcommands" {
    for ([_]store.Transport{ .codex_exec, .agy }) |transport| {
        for ([_][]const u8{ "--conversation", "--output-format=json", "--json=1", "--model", "--sandbox=read-only", "-r", "-c", "-m", "-C", "-m=value", "-C=/project", "--" }) |flag| {
            try testing.expectError(error.InvalidHarnessArgs, validate(transport, .full, &.{ "--profile", "dev", flag }));
        }
    }
    for ([_][]const u8{ "resume", "fork" }) |subcommand| {
        try testing.expectError(error.InvalidHarnessArgs, validate(.codex_exec, .full, &.{subcommand}));
        try validate(.agy, .full, &.{subcommand});
    }
}
