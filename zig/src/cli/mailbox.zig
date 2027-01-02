//! Read the collab inbox at a native hook boundary. The host writes complete
//! files and takes over reading again only after the provider turn ends.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const Target = @import("plugin.zig").Target;
const eql = std.mem.eql;
const Text = []const u8;

const suffix = ".msg";

fn before(_: void, a: Text, b: Text) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Everything waiting in `own`, oldest first, or null when there is nothing.
/// What is returned is gone from the mailbox.
fn drain(io: Io, arena: Allocator, own: Text) !?Text {
    const dir = Io.Dir.openDirAbsolute(io, own, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    defer dir.close(io);
    var names: std.ArrayList(Text) = .empty;
    var iter = dir.iterate();
    while (try iter.next(io)) |item| {
        if (item.kind == .file and std.mem.endsWith(u8, item.name, suffix)) try names.append(arena, try arena.dupe(u8, item.name));
    }
    std.mem.sort(Text, names.items, {}, before);
    var mail: Io.Writer.Allocating = .init(arena);
    for (names.items) |name| {
        const body = dir.readFileAlloc(io, name, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        // Hooks of one turn can run side by side. Whoever removes the file delivers it.
        dir.deleteFile(io, name) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (mail.written().len != 0 and !std.mem.endsWith(u8, mail.written(), "\n")) try mail.writer.writeByte('\n');
        try mail.writer.writeAll(body);
    }
    return if (mail.written().len == 0) null else mail.written();
}

pub const Member = struct { run: Text, name: Text };

pub fn memberFromEnv(env: *const std.process.Environ.Map) ?Member {
    const run = env.get("AGENT_COLLAB") orelse return null;
    const name = env.get("AGENT_COLLAB_MEMBER") orelse return null;
    if (!std.fs.path.isAbsolute(run) or name.len == 0) return null;
    return .{ .run = run, .name = name };
}

/// Delivery events run before the presence hook's headless-session filter.
pub fn handle(io: Io, arena: Allocator, writer: *Io.Writer, target: Target, input: Text, member: ?Member) !bool {
    const Envelope = struct { hook_event_name: ?Text = null, hookEventName: ?Text = null, agent_id: ?Text = null };
    const envelope = try std.json.parseFromSliceLeaky(Envelope, arena, input, .{ .ignore_unknown_fields = true });
    const event = envelope.hook_event_name orelse envelope.hookEventName orelse return false;
    const post_tool = eql(u8, event, "PostToolUse");
    // Claude Code names the subagent a hook fires in. A message handed to a
    // subagent never reaches the member, so it waits for the member's own next command.
    if (member) |who| if (envelope.agent_id == null) {
        const boundary = if (target == .agy) eql(u8, event, "PreInvocation") else post_tool;
        if (boundary or eql(u8, event, "Stop")) {
            const dir = try std.fs.path.join(arena, &.{ who.run, "members", who.name, "inbox" });
            try reply(writer, target, event, try drain(io, arena, dir));
            return true;
        }
    };
    if (post_tool) {
        try store.line(writer, struct {}{});
        return true;
    }
    return false;
}

/// Answers a hook in the target harness's own words: hand `mail` to the model
/// now, or keep a turn that is about to end going so it reads the mail.
fn reply(writer: *Io.Writer, target: Target, event: Text, mail: ?Text) !void {
    const stopping = eql(u8, event, "Stop");
    const text = mail orelse {
        // Antigravity wants to be told that a turn may end.
        if (target == .agy and stopping) return store.line(writer, struct { decision: Text }{ .decision = "stop" });
        return store.line(writer, struct {}{});
    };
    if (stopping) return store.line(writer, struct { decision: Text, reason: Text }{
        .decision = if (target == .agy) "continue" else "block",
        .reason = text,
    });
    if (target == .agy) {
        const Inject = struct { injectSteps: [1]struct { systemMessage: struct { systemMessage: Text } } };
        return store.line(writer, Inject{ .injectSteps = .{.{ .systemMessage = .{ .systemMessage = text } }} });
    }
    const Context = struct { hookSpecificOutput: struct { hookEventName: Text, additionalContext: Text } };
    return store.line(writer, Context{ .hookSpecificOutput = .{ .hookEventName = event, .additionalContext = text } });
}

test "collab hook delivers inbox text in filename order, once" {
    const test_io = std.testing.io;
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = "members/writer/inbox";
    try tmp.dir.createDirPath(test_io, path);
    try tmp.dir.writeFile(test_io, .{ .sub_path = path ++ "/003.pending", .data = "still being written" });
    try tmp.dir.writeFile(test_io, .{ .sub_path = path ++ "/002.msg", .data = "  second  " });
    try tmp.dir.writeFile(test_io, .{ .sub_path = path ++ "/001.msg", .data = "  first\n" });
    const run = try tmp.dir.realPathFileAlloc(test_io, ".", arena);
    const who: Member = .{ .run = run, .name = "writer" };
    const input = "{\"hook_event_name\":\"PostToolUse\"}";
    var out: Io.Writer.Allocating = .init(arena);
    try std.testing.expect(try handle(test_io, arena, &out.writer, .codex, input, who));
    try std.testing.expectEqualStrings("{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"  first\\n  second  \"}}\n", out.written());
    out.clearRetainingCapacity();
    try std.testing.expect(try handle(test_io, arena, &out.writer, .codex, input, who));
    try std.testing.expectEqualStrings("{}\n", out.written());
}
