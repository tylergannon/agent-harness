//! Claude Code publishes a registry independently of the optional mail hooks.
//! On Linux a record outliving its process must not resurrect a conversation.
const std = @import("std");
const agent = @import("agent");
const presence = @import("presence.zig");
const Text = []const u8;
const Io = std.Io;

const Session = struct {
    sessionId: Text,
    pid: u32,
    procStart: Text,
    cwd: Text,
    name: ?Text = null,
    status: enum { busy, idle },
    statusUpdatedAt: i64,
    entrypoint: Text,
};

fn startTime(stat: Text) ?Text {
    // /proc/PID/stat field 2 can contain spaces and closing parentheses.
    const close = std.mem.findScalarLast(u8, stat, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, stat[close + 1 ..], ' ');
    for (3..22) |_| _ = fields.next() orelse return null;
    return fields.next();
}

fn live(io: Io, session: Session) !bool {
    if (@import("builtin").os.tag != .linux) return false;
    var path: [48]u8 = undefined;
    const stat = try std.fmt.bufPrint(&path, "/proc/{d}/stat", .{session.pid});
    var buf: [1024]u8 = undefined;
    const bytes = Io.Dir.cwd().readFile(io, stat, &buf) catch |err| switch (err) {
        error.Canceled => return err,
        else => return false,
    };
    return std.mem.eql(u8, session.procStart, startTime(bytes) orelse return false);
}

pub fn list(init: std.process.Init, here: agent.worktree.Identity, reports: presence.Store) ![]const presence.App {
    if (@import("builtin").os.tag != .linux) return &.{};
    const arena = init.arena.allocator();
    const home = init.environ_map.get("CLAUDE_CONFIG_DIR") orelse
        try std.fs.path.join(arena, &.{ init.environ_map.get("HOME") orelse return &.{}, ".claude" });
    const path = try std.fs.path.join(arena, &.{ home, "sessions" });
    const dir = Io.Dir.cwd().openDir(init.io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.Canceled => return err,
        else => return &.{},
    };
    defer dir.close(init.io);
    var apps: std.ArrayList(presence.App) = .empty;
    var iter = dir.iterate();
    while (try iter.next(init.io)) |entry| {
        if (entry.kind != .file or !std.mem.endsWith(u8, entry.name, ".json")) continue;
        const bytes = dir.readFileAlloc(init.io, entry.name, arena, .limited(64 * 1024)) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => continue,
        };
        const session = std.json.parseFromSliceLeaky(Session, arena, bytes, .{ .ignore_unknown_fields = true }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => continue,
        };
        if (std.mem.startsWith(u8, session.entrypoint, "sdk-")) continue;
        _ = agent.nativeId(session.sessionId) catch continue;
        if (!try live(init.io, session) or !try presence.isLocal(init.io, arena, here, session.cwd)) continue;
        const hook = reports.get(.claude, session.sessionId) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => null,
        };
        var report = hook orelse presence.Report{
            .provider = .claude,
            .native_id = session.sessionId,
            .workdir = session.cwd,
            .updated_ms = session.statusUpdatedAt,
        };
        const linked = hook != null and report.status != .ended;
        report.workdir = session.cwd;
        report.status = switch (session.status) {
            .busy => .busy,
            .idle => .idle,
        };
        report.updated_ms = session.statusUpdatedAt;
        if (!linked or report.asked.len == 0) report.asked = presence.excerpt(session.name orelse "", 180);
        if (!linked or session.status == .busy) report.ended = "";
        try apps.append(arena, .{ .report = report, .linked = linked });
    }
    return apps.items;
}

test "Linux process start time follows a parenthesized name that may include spaces" {
    try std.testing.expectEqualStrings("9071", startTime("41 (a) b) S 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 9071 23").?);
    try std.testing.expect(startTime("41 (a) S") == null);
}
