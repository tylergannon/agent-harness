//! Shared UTF-8, shell-quoting, duration, and atomic-file utilities.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// The longest valid UTF-8 prefix of `text` of at most `max_bytes` bytes.
pub fn truncateUtf8Prefix(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    if (max_bytes == 0) return "";
    var lead = max_bytes - 1;
    while (lead > 0 and (text[lead] & 0xc0) == 0x80) lead -= 1;
    const seq_len = std.unicode.utf8ByteSequenceLength(text[lead]) catch return text[0..lead];
    return text[0..if (seq_len <= max_bytes - lead) max_bytes else lead];
}

/// One line with no line breaks, at most `max_bytes` of `text`, appending `…` when truncated.
pub fn previewLine(arena: Allocator, text: []const u8, max_bytes: usize) ![]const u8 {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    const prefix = truncateUtf8Prefix(trimmed, max_bytes);
    const out = try arena.dupe(u8, prefix);
    for (out) |*c| {
        if (c.* == '\n' or c.* == '\r' or c.* == '\t') c.* = ' ';
    }
    return if (prefix.len < trimmed.len) std.fmt.allocPrint(arena, "{s}…", .{out}) else out;
}

pub fn shellSafe(text: []const u8) bool {
    if (text.len == 0) return false;
    for (text) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '/', '.', '_', '-', '+', ':', '@', '%', ',' => {},
        else => return false,
    };
    return true;
}

/// Single-quotes `text` unconditionally, escaping embedded single quotes.
pub fn singleQuote(arena: Allocator, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "'{s}'", .{try std.mem.replaceOwned(u8, arena, text, "'", "'\\''")});
}

/// Returns `text` unquoted when shell-safe, otherwise single-quoted.
pub fn shellQuote(arena: Allocator, text: []const u8) ![]const u8 {
    if (shellSafe(text)) return text;
    return singleQuote(arena, text);
}

/// Writes one shell word, omitting quotes when every byte is shell-safe (including `=`).
pub fn writeShellWord(writer: *Io.Writer, word: []const u8) !void {
    const plain = word.len > 0 and for (word) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '_', '-', '.', '/', '=', ':', ',', '@', '+' => {},
        else => break false,
    } else true;
    if (plain) return writer.writeAll(word);
    try writer.writeByte('\'');
    for (word) |c| {
        if (c == '\'') try writer.writeAll("'\\''") else try writer.writeByte(c);
    }
    try writer.writeByte('\'');
}

/// Formats an elapsed millisecond duration to at most two units (`42s`, `4m12s`, `2h05m`),
/// optionally followed by `suffix` (for example `" ago"`).
pub fn formatDuration(arena: Allocator, elapsed_ms: i64, suffix: []const u8) ![]const u8 {
    const seconds: u64 = @intCast(@max(0, @divTrunc(elapsed_ms, 1000)));
    if (seconds < 60) return std.fmt.allocPrint(arena, "{d}s{s}", .{ seconds, suffix });
    if (seconds < 3600) return std.fmt.allocPrint(arena, "{d}m{d:0>2}s{s}", .{ seconds / 60, seconds % 60, suffix });
    return std.fmt.allocPrint(arena, "{d}h{d:0>2}m{s}", .{ seconds / 3600, seconds % 3600 / 60, suffix });
}

/// Writes `bytes` to `path` under `dir` atomically via temp file + fsync + rename.
pub fn writeAtomic(io: Io, dir: Io.Dir, path: []const u8, permissions: Io.File.Permissions, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{ .replace = true, .permissions = permissions });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
}

const testing = std.testing;

test "UTF-8 prefixes end at every possible byte boundary" {
    for ([_][]const u8{ "é", "€", "😀" }) |codepoint| {
        var storage: [6]u8 = undefined;
        const value = try std.fmt.bufPrint(&storage, "a{s}x", .{codepoint});
        for (0..value.len + 1) |limit| {
            const end = if (limit > 1 and limit <= codepoint.len) 1 else limit;
            const prefix = truncateUtf8Prefix(value, limit);
            try testing.expect(std.unicode.utf8ValidateSlice(prefix));
            try testing.expectEqualStrings(value[0..end], prefix);
        }
    }
}

test "formatDuration keeps two units at most" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    for ([_]struct { i64, []const u8 }{
        .{ -5, "0s ago" },
        .{ 42_999, "42s ago" },
        .{ 252_000, "4m12s ago" },
        .{ 7_500_000, "2h05m ago" },
    }) |case| {
        try testing.expectEqualStrings(case[1], try formatDuration(scratch.allocator(), case[0], " ago"));
    }
    try testing.expectEqualStrings("4m12s", try formatDuration(scratch.allocator(), 252_000, ""));
}
