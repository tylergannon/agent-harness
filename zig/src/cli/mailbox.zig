//! A seat's mailbox: a directory that teammates drop short messages into.
//!
//! A turn started with `--mailbox DIR` owns DIR while it runs. The directories
//! beside it are its teammates' mailboxes, so a team's names are those
//! directories' names and `agent tell NAME 'text'` writes into `../NAME`.
//! Nothing else holds team state.
//!
//! The native harness empties the mailbox through hooks that the launcher
//! switches on for that one run: after each tool call (before each model call
//! on Antigravity) and when the turn is about to end. A message therefore
//! reaches a working seat at its next tool boundary, and a turn does not end
//! with mail unread.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const store = @import("store.zig");
const errors = @import("errors.zig");
const Output = @import("output.zig").Output;
const Target = @import("plugin.zig").Target;
const fail = errors.fail;
const eql = std.mem.eql;
const Text = []const u8;

/// Names the mailbox of the turn a process runs inside. The launcher sets it
/// for the harness and drops an inherited one, so a turn that a seat starts on
/// its own is not that seat.
pub const variable = "AGENT_MAILBOX";
const suffix = ".msg";
const heading = "Messages from your team, delivered by the agent harness:";

fn before(_: void, a: Text, b: Text) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// The other mailboxes of the team that `own` belongs to, by name.
pub fn teammates(io: Io, arena: Allocator, own: Text) ![]const Text {
    const team = std.fs.path.dirname(own) orelse return &.{};
    const dir = try Io.Dir.cwd().openDir(io, team, .{ .iterate = true });
    defer dir.close(io);
    var names: std.ArrayList(Text) = .empty;
    var iter = dir.iterate();
    while (try iter.next(io)) |item| {
        if (item.kind != .directory or eql(u8, item.name, std.fs.path.basename(own))) continue;
        try names.append(arena, try arena.dupe(u8, item.name));
    }
    std.mem.sort(Text, names.items, {}, before);
    return names.items;
}

/// Leaves one message from the seat that owns `own` in teammate `to`'s
/// mailbox. The file appears whole or not at all.
pub fn send(io: Io, arena: Allocator, own: Text, to: Text, text: Text) !void {
    const dir = try Io.Dir.cwd().openDir(io, try std.fs.path.join(arena, &.{ std.fs.path.dirname(own).?, to }), .{});
    defer dir.close(io);
    var random: [4]u8 = undefined;
    io.random(&random);
    // Names sort by the time sent.
    const name = try std.fmt.allocPrint(arena, "{d:0>15}-{s}" ++ suffix, .{ @as(u64, @intCast(store.now(io))), &std.fmt.bytesToHex(random, .lower) });
    var file = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, try std.fmt.allocPrint(arena, "{s} tells you: {s}\n", .{ std.fs.path.basename(own), text }));
    try file.replace(io);
}

/// Everything waiting in `own`, oldest first, or null when there is nothing.
/// What is returned is gone from the mailbox.
pub fn drain(io: Io, arena: Allocator, own: Text) !?Text {
    const dir = Io.Dir.cwd().openDir(io, own, .{ .iterate = true }) catch |err| switch (err) {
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
        const body = dir.readFileAlloc(io, name, arena, .limited(64 * 1024)) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        // Hooks of one turn can run side by side. Whoever removes the file delivers it.
        dir.deleteFile(io, name) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        try mail.writer.writeAll(if (mail.written().len == 0) heading ++ "\n" else "\n");
        try mail.writer.writeAll(std.mem.trim(u8, body, &std.ascii.whitespace));
    }
    return if (mail.written().len == 0) null else mail.written();
}

/// The shell command a harness runs as its hook.
pub fn hookCommand(arena: Allocator, executable: Text, target: Target) !Text {
    return std.fmt.allocPrint(arena, "'{s}' plugin mail {t}", .{ try std.mem.replaceOwned(u8, arena, executable, "'", "'\\''"), target });
}

/// The event a harness named in the JSON it gave the hook on stdin.
pub fn eventName(arena: Allocator, input: Text) !Text {
    // Claude Code and Codex share one spelling, Antigravity has its own.
    const Envelope = struct { hook_event_name: ?Text = null, hookEventName: ?Text = null };
    const envelope = try std.json.parseFromSliceLeaky(Envelope, arena, input, .{ .ignore_unknown_fields = true });
    return envelope.hook_event_name orelse envelope.hookEventName orelse error.InvalidPrompt;
}

/// Answers a hook in the target harness's own words: hand `mail` to the model
/// now, or keep a turn that is about to end going so it reads the mail.
pub fn reply(writer: *Io.Writer, target: Target, event: Text, mail: ?Text) !void {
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

/// `agent tell`, run from inside a turn that has a mailbox.
pub fn tell(init: std.process.Init, output: *Output, own: Text, args: []const [:0]const u8, diagnostic: *?Text) !void {
    const arena = init.arena.allocator();
    output.layout = .plain;
    const names = try teammates(init.io, arena, own);
    const team = if (names.len == 0) "nobody yet" else try std.mem.join(arena, ", ", names);
    if (args.len == 0)
        return fail(arena, diagnostic, error.UnexpectedArgument, "Say who and what: agent tell NAME 'text'. To tell everyone, give only the text. Your teammates: {s}.", .{team});
    if (names.len == 0)
        return fail(arena, diagnostic, error.UnexpectedArgument, "Nobody else is on your team yet, so there is no one to tell.", .{});
    // One argument is for everyone. With more, the first names a teammate.
    const everyone = args.len == 1;
    if (!everyone) {
        for (names) |name| {
            if (eql(u8, name, args[0])) break;
        } else return fail(arena, diagnostic, error.UnexpectedArgument, "No teammate is called '{s}'. Your teammates: {s}. To tell everyone, give the text as one argument.", .{ args[0], team });
    }
    var words: std.ArrayList(Text) = .empty;
    for (args[if (everyone) 0 else 1..]) |word| try words.append(arena, word);
    const text = std.mem.trim(u8, try std.mem.join(arena, " ", words.items), &std.ascii.whitespace);
    if (text.len == 0)
        return fail(arena, diagnostic, error.UnexpectedArgument, "The message is empty. Say what to tell them: agent tell NAME 'text'.", .{});
    const to: []const Text = if (everyone) names else &.{args[0]};
    for (to) |name| try send(init.io, arena, own, name, text);
    try output.stdout.print("told {s}\n", .{try std.mem.join(arena, ", ", to)});
    try output.stdout.flush();
}

test "a teammate's message is drained once, oldest first, and answered in each harness's words" {
    const testing = std.testing;
    const io = testing.io;
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "team/writer");
    try tmp.dir.createDirPath(io, "team/reader");
    const team = try tmp.dir.realPathFileAlloc(io, "team", arena);
    const writer = try std.fs.path.join(arena, &.{ team, "writer" });
    const reader = try std.fs.path.join(arena, &.{ team, "reader" });

    try testing.expectEqualDeep(@as([]const Text, &.{"reader"}), try teammates(io, arena, writer));
    try testing.expectEqual(null, try drain(io, arena, writer));
    try send(io, arena, reader, "writer", "the limit is in the README");
    try testing.expectEqualStrings(heading ++ "\nreader tells you: the limit is in the README", (try drain(io, arena, writer)).?);
    try testing.expectEqual(null, try drain(io, arena, writer));

    inline for (.{
        .{ Target.claude, "PostToolUse", "{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"m\"}}\n" },
        .{ Target.codex, "Stop", "{\"decision\":\"block\",\"reason\":\"m\"}\n" },
        .{ Target.agy, "PreInvocation", "{\"injectSteps\":[{\"systemMessage\":{\"systemMessage\":\"m\"}}]}\n" },
        .{ Target.agy, "Stop", "{\"decision\":\"continue\",\"reason\":\"m\"}\n" },
    }) |case| {
        var out: Io.Writer.Allocating = .init(arena);
        try reply(&out.writer, case[0], case[1], "m");
        try testing.expectEqualStrings(case[2], out.written());
    }
    try testing.expectEqualStrings("Stop", try eventName(arena, "{\"hookEventName\":\"Stop\",\"cwd\":\"/p\"}"));
}
