//! The Pi transcript: one `HistoryEntry` per JSONL line, private to its owner.
const std = @import("std");
const agent = @import("root.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Codec = agent.codec.Codec;

const private_dir: Io.File.Permissions = .fromMode(0o700);
const private_file: Io.File.Permissions = .fromMode(0o600);

pub const ToolCall = struct { id: []const u8, name: []const u8, arguments: []const u8 };
pub const UserEntry = struct { text: []const u8 };
pub const AssistantEntry = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    text: ?[]const u8 = null,
    reasoning: ?[]const u8 = null,
    tool_calls: []const ToolCall = &.{},
};
pub const ToolResultEntry = struct { call_id: []const u8, name: []const u8, ok: bool, output: []const u8 };
pub const HistoryEntry = union(enum) { user: UserEntry, assistant: AssistantEntry, tool_result: ToolResultEntry };

/// A missing file is an empty history. The entries belong to `arena`.
pub fn load(io: Io, gpa: Allocator, arena: Allocator, path: []const u8) ![]HistoryEntry {
    return loadRequired(io, gpa, arena, path) catch |err| switch (err) {
        error.MissingHistory => &.{},
        else => err,
    };
}

/// `load` for a conversation that already exists: a missing file is
/// `error.MissingHistory`.
pub fn loadRequired(io: Io, gpa: Allocator, arena: Allocator, path: []const u8) ![]HistoryEntry {
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited) catch |err| switch (err) {
        error.FileNotFound => return error.MissingHistory,
        else => return err,
    };
    defer gpa.free(bytes);

    const Workspace = Codec(HistoryEntry).Workspace;
    var ws: Workspace = if (@hasDecl(Workspace, "init")) .init(gpa) else .{};
    defer ws.deinit();
    var entries: std.ArrayList(HistoryEntry) = .empty;
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        try entries.append(arena, try Codec(HistoryEntry).decodeWithWorkspace(arena, &ws, line, null));
    }
    return entries.items;
}

pub fn append(io: Io, gpa: Allocator, path: []const u8, entry: HistoryEntry) !void {
    var line: Io.Writer.Allocating = .init(gpa);
    defer line.deinit();
    try encodeLine(&line.writer, entry);

    try createParent(io, path);
    const file = try Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .permissions = private_file });
    defer file.close(io);
    try file.writePositionalAll(io, line.written(), try file.length(io));
    try file.sync(io);
}

/// Atomically swaps in a whole new history.
pub fn replace(io: Io, gpa: Allocator, path: []const u8, entries: []const HistoryEntry) !void {
    var bytes: Io.Writer.Allocating = .init(gpa);
    defer bytes.deinit();
    for (entries) |entry| try encodeLine(&bytes.writer, entry);
    try writeAtomic(io, path, bytes.written());
}

/// Copies a history so parent and child can diverge. A missing source is an
/// error: there is nothing to fork.
pub fn forkHistory(io: Io, gpa: Allocator, src_path: []const u8, dst_path: []const u8) !void {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, src_path, gpa, .unlimited);
    defer gpa.free(bytes);
    try writeAtomic(io, dst_path, bytes);
}

fn encodeLine(writer: *Io.Writer, entry: HistoryEntry) !void {
    try Codec(HistoryEntry).encode(writer, entry);
    try writer.writeByte('\n');
}

fn createParent(io: Io, path: []const u8) !void {
    const parent = std.fs.path.dirname(path) orelse return;
    const dir = try Io.Dir.cwd().createDirPathOpen(io, parent, .{ .permissions = private_dir });
    dir.close(io);
}

fn writeAtomic(io: Io, path: []const u8, bytes: []const u8) !void {
    try createParent(io, path);
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true, .permissions = private_file });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
}

fn size(entry: HistoryEntry) usize {
    switch (entry) {
        .user => |user| return user.text.len,
        .assistant => |assistant| {
            var total = (if (assistant.text) |t| t.len else 0) + (if (assistant.reasoning) |r| r.len else 0);
            for (assistant.tool_calls) |call| total += call.id.len + call.name.len + call.arguments.len;
            return total;
        },
        .tool_result => |result| return result.call_id.len + result.name.len + result.output.len,
    }
}

/// The end of the segment starting at `start`. An assistant entry and the tool
/// results following it are indivisible.
fn segmentEnd(entries: []const HistoryEntry, start: usize) usize {
    var end = start + 1;
    if (entries[start] == .assistant) {
        while (end < entries.len and entries[end] == .tool_result) end += 1;
    }
    return end;
}

/// Drops the oldest middle segments until the history fits `max_chars` (counted
/// in bytes of content). Keeps the first segment and the longest recent suffix.
/// If the first and latest segments do not fit together, only the latest is
/// kept, even when it alone is over budget. The result borrows from `entries`
/// or belongs to `arena`.
pub fn trimToContextWindow(arena: Allocator, entries: []const HistoryEntry, max_chars: usize) ![]const HistoryEntry {
    var total: usize = 0;
    for (entries) |entry| total += size(entry);
    if (total <= max_chars or entries.len <= 1) return entries;

    const first_end = segmentEnd(entries, 0);
    if (first_end == entries.len) return entries;
    var first_size: usize = 0;
    for (entries[0..first_end]) |entry| first_size += size(entry);

    // Walk forward, dropping whole segments until the remaining suffix fits.
    var suffix = first_end;
    var suffix_size = total - first_size;
    while (true) {
        if (first_size +| suffix_size <= max_chars) break;
        const next = segmentEnd(entries, suffix);
        if (next == entries.len) return entries[suffix..];
        for (entries[suffix..next]) |entry| suffix_size -= size(entry);
        suffix = next;
    }
    return std.mem.concat(arena, HistoryEntry, &.{ entries[0..first_end], entries[suffix..] });
}

const testing = std.testing;

fn testPath(tmp: *testing.TmpDir, arena: Allocator, name: []const u8) ![]const u8 {
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    return std.fs.path.join(arena, &.{ root, name });
}

const samples = [_]HistoryEntry{
    .{ .user = .{ .text = "héllo\n\"world\"" } },
    .{ .assistant = .{ .text = "plain" } },
    .{ .assistant = .{
        .reasoning = "think",
        .tool_calls = &.{ .{ .id = "c1", .name = "read", .arguments = "{\"path\":\"a\"}" }, .{ .id = "c2", .name = "ls", .arguments = "{}" } },
    } },
    .{ .tool_result = .{ .call_id = "c1", .name = "read", .ok = true, .output = "data" } },
    .{ .tool_result = .{ .call_id = "c2", .name = "ls", .ok = false, .output = "" } },
    .{ .assistant = .{} },
};

test "pi_history: append, replace and load round-trip every entry shape" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const path = try testPath(&tmp, arena, "a/b/history.jsonl");
    try testing.expectEqual(0, (try load(io, testing.allocator, arena, path)).len);

    for (samples) |entry| try append(io, testing.allocator, path, entry);
    try testing.expectEqualDeep(@as([]const HistoryEntry, &samples), try load(io, testing.allocator, arena, path));

    try replace(io, testing.allocator, path, samples[0..3]);
    try testing.expectEqualDeep(@as([]const HistoryEntry, samples[0..3]), try load(io, testing.allocator, arena, path));
    try replace(io, testing.allocator, path, &.{});
    try testing.expectEqual(0, (try load(io, testing.allocator, arena, path)).len);
}

test "pi_history: files are 0600 in 0700 directories" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const appended = try testPath(&tmp, arena, "new/appended.jsonl");
    const replaced = try testPath(&tmp, arena, "other/replaced.jsonl");
    const forked = try testPath(&tmp, arena, "third/forked.jsonl");
    try append(io, testing.allocator, appended, samples[0]);
    try replace(io, testing.allocator, replaced, samples[0..1]);
    try forkHistory(io, testing.allocator, appended, forked);
    for ([_][]const u8{ appended, replaced, forked }) |path| {
        const file = try Io.Dir.cwd().statFile(io, path, .{});
        try testing.expectEqual(0o600, file.permissions.toMode() & 0o777);
        const dir = try Io.Dir.cwd().statFile(io, std.fs.path.dirname(path).?, .{});
        try testing.expectEqual(0o700, dir.permissions.toMode() & 0o777);
    }
}

test "pi_history: a fork is independent of its parent" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const io = testing.io;

    const parent = try testPath(&tmp, arena, "parent/history.jsonl");
    const child = try testPath(&tmp, arena, "child/history.jsonl");
    try testing.expectError(error.FileNotFound, forkHistory(io, testing.allocator, parent, child));
    try append(io, testing.allocator, parent, samples[0]);
    try forkHistory(io, testing.allocator, parent, child);
    try append(io, testing.allocator, parent, samples[1]);
    try append(io, testing.allocator, child, samples[2]);

    try testing.expectEqualDeep(@as([]const HistoryEntry, &.{ samples[0], samples[1] }), try load(io, testing.allocator, arena, parent));
    try testing.expectEqualDeep(@as([]const HistoryEntry, &.{ samples[0], samples[2] }), try load(io, testing.allocator, arena, child));
}

test "pi_history: trimming keeps whole segments" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const call: []const ToolCall = &.{.{ .id = "i", .name = "n", .arguments = "aa" }}; // 4
    const entries = [_]HistoryEntry{
        .{ .user = .{ .text = "0123456789" } }, // 10
        .{ .assistant = .{ .tool_calls = call } }, // 4 + 10 = 14
        .{ .tool_result = .{ .call_id = "i", .name = "n", .ok = true, .output = "12345678" } },
        .{ .user = .{ .text = "middle" } }, // 6
        .{ .assistant = .{ .tool_calls = call } }, // 4 + 10 = 14
        .{ .tool_result = .{ .call_id = "i", .name = "n", .ok = true, .output = "12345678" } },
    };
    const all: []const HistoryEntry = &entries;
    const unchanged = try trimToContextWindow(arena, all, 44);
    try testing.expectEqual(all.ptr, unchanged.ptr);
    try testing.expectEqual(all.len, unchanged.len);

    // One byte over: the oldest middle segment goes, pair and all.
    try testing.expectEqualDeep(
        @as([]const HistoryEntry, &.{ entries[0], entries[3], entries[4], entries[5] }),
        try trimToContextWindow(arena, all, 43),
    );
    // The result alone would fit, but never without its call.
    try testing.expectEqualDeep(
        @as([]const HistoryEntry, &.{ entries[0], entries[4], entries[5] }),
        try trimToContextWindow(arena, all, 29),
    );
    for ([_]usize{ 23, 1, 0 }) |budget| {
        try testing.expectEqualDeep(all[4..], try trimToContextWindow(arena, all, budget));
    }
    // A single oversized segment has nothing to drop.
    try testing.expectEqual(2, (try trimToContextWindow(arena, all[1..3], 0)).len);
    try testing.expectEqual(1, (try trimToContextWindow(arena, all[0..1], 0)).len);
}
