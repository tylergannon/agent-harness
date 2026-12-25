//! A report describes the last observation of a native session. It confers
//! neither a harness lock nor permission to resume the native conversation.
const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Text = []const u8;
const Json = agent.codec.Json;

pub fn isLocal(io: Io, arena: Allocator, here: agent.worktree.Identity, workdir: Text) !bool {
    const other = agent.worktree.resolve(io, arena, workdir) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return false,
    };
    return (agent.worktree.Filter{ .worktree = here }).admits(other);
}

pub const App = struct { report: Report, linked: bool };

/// The handles of the native sessions that get this board's mail without a
/// seat: live ones working where the board was started. The command line and
/// a seated peer's board tools ask this same question before saying nobody
/// by that name is here.
pub fn receivers(io: Io, arena: Allocator, gpa: Allocator, state: Text, board: agent.Board.Board, fold: agent.Board.FoldResult) ![]const Text {
    const origin = try board.discoveryScope(io, arena, gpa) orelse
        try agent.worktree.resolve(io, arena, fold.first_join_workdir orelse return &.{});
    var handles: std.ArrayList(Text) = .empty;
    for (try (try Store.init(io, arena, state)).list()) |report| {
        if (report.status == .ended or !try isLocal(io, arena, origin, report.workdir)) continue;
        try handles.append(arena, try report.handle(arena));
    }
    return handles.toOwnedSlice(arena);
}

pub const Report = struct {
    provider: store.Provider,
    native_id: Text,
    workdir: Text,
    model: ?Text = null,
    status: enum { busy, idle, ended } = .idle,
    updated_ms: i64,
    asked: Text = "",
    ended: Text = "",
    turn_id: ?Text = null,
    inbox: []const Cursor = &.{},

    pub fn handle(self: Report, arena: Allocator) !Text {
        return std.fmt.allocPrint(arena, "{t}-{s}", .{ self.provider, self.native_id });
    }

    pub fn after(self: Report, board: Text) u64 {
        for (self.inbox) |cursor| if (std.mem.eql(u8, cursor.board, board)) return cursor.seq;
        return 0;
    }
};

pub const Cursor = struct { board: Text, seq: u64 };

pub fn excerpt(text: Text, limit: usize) Text {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    const line = std.mem.sliceTo(trimmed, '\n');
    return agent.Board.truncateUtf8Prefix(std.mem.trimEnd(u8, line, "\r"), limit);
}

// Ignore new upstream fields. Our own on-disk representation has a closed schema.
// Codex and Claude Code share this lifecycle envelope and context response.
pub const Lifecycle = struct {
    hook_event_name: enum { SessionStart, UserPromptSubmit, Stop, Interrupt, SessionEnd },
    session_id: Text,
    cwd: Text,
    model: ?Text = null,
    turn_id: ?Text = null,
    prompt: ?Text = null,
    last_assistant_message: ?Text = null,
    source: ?Text = null,

    pub fn parse(arena: Allocator, input: Text) !Lifecycle {
        const event = try std.json.parseFromSliceLeaky(Lifecycle, arena, input, .{ .ignore_unknown_fields = true });
        _ = try agent.nativeId(event.session_id);
        if (!std.fs.path.isAbsolute(event.cwd)) return error.InvalidWorkdir;
        return event;
    }

    pub fn apply(event: Lifecycle, provider: store.Provider, prior: ?Report, now: i64) Report {
        var report = prior orelse Report{
            .provider = provider,
            .native_id = event.session_id,
            .workdir = event.cwd,
            .updated_ms = now,
        };
        if (event.hook_event_name == .Stop or event.hook_event_name == .Interrupt) {
            if (report.turn_id) |current| if (event.turn_id) |turn| {
                if (!std.mem.eql(u8, current, turn)) return report;
            };
        }
        report.updated_ms = now;
        report.workdir = event.cwd;
        if (event.model) |model| report.model = model;
        switch (event.hook_event_name) {
            .SessionStart => if (!std.mem.eql(u8, event.source orelse "", "compact")) {
                report.status = .idle;
            },
            .UserPromptSubmit => {
                report.status = .busy;
                report.turn_id = event.turn_id;
                report.asked = excerpt(event.prompt orelse "", 180);
                report.ended = "";
            },
            .Stop, .Interrupt => {
                report.status = .idle;
                report.ended = excerpt(event.last_assistant_message orelse "", 180);
            },
            .SessionEnd => report.status = .ended,
        }
        return report;
    }
};

// Antigravity sends protojson and invokes PreInvocation for every model
// call. Only the first one represents a new prompt. Its Stop event carries
// the stop reason, not the assistant message.
pub const AgyInput = union(enum) { event: Lifecycle, skip_call, background_stop };

pub fn parseAgy(arena: Allocator, input: Text) !AgyInput {
    const Agy = struct {
        conversationId: Text,
        cwd: Text,
        hookEventName: enum { SessionStart, PreInvocation, Stop },
        invocationNum: usize = 0,
        fullyIdle: bool = false,
        modelName: ?Text = null,
        lastUserInput: ?Text = null,
        terminationReason: ?Text = null,
    };
    const event = try std.json.parseFromSliceLeaky(Agy, arena, input, .{ .ignore_unknown_fields = true });
    _ = try agent.nativeId(event.conversationId);
    if (!std.fs.path.isAbsolute(event.cwd)) return error.InvalidWorkdir;
    if (event.hookEventName == .PreInvocation and event.invocationNum != 0) return .skip_call;
    if (event.hookEventName == .Stop and !event.fullyIdle) return .background_stop;
    return .{ .event = .{
        .session_id = event.conversationId,
        .cwd = event.cwd,
        .hook_event_name = switch (event.hookEventName) {
            .SessionStart => .SessionStart,
            .PreInvocation => .UserPromptSubmit,
            .Stop => .Stop,
        },
        .model = event.modelName,
        .prompt = event.lastUserInput,
        .last_assistant_message = if (event.terminationReason) |reason| try std.fmt.allocPrint(arena, "Stop ({s})", .{reason}) else null,
    } };
}

pub const Store = struct {
    io: Io,
    arena: Allocator,
    path: Text,

    pub fn init(io: Io, arena: Allocator, state: Text) !Store {
        return .{ .io = io, .arena = arena, .path = try std.fs.path.join(arena, &.{ state, "zig/presence" }) };
    }

    fn filename(self: Store, provider: store.Provider, id: Text) !Text {
        _ = try agent.nativeId(id);
        return std.fmt.allocPrint(self.arena, "{t}-{s}.json", .{ provider, id });
    }

    pub fn save(self: Store, report: Report) !void {
        const name = try self.filename(report.provider, report.native_id);
        const dir = try Io.Dir.cwd().createDirPathOpen(self.io, self.path, .{ .permissions = .fromMode(0o700) });
        defer dir.close(self.io);
        try store.save(self.io, dir, name, report);
    }

    fn read(self: Store, dir: Io.Dir, name: Text) !Report {
        const bytes = try dir.readFileAlloc(self.io, name, self.arena, .unlimited);
        const Codec = Json(Report);
        const report = try Codec.decode(self.arena, bytes, null);
        if (!std.mem.eql(u8, name, try self.filename(report.provider, report.native_id))) return error.InvalidReport;
        return report;
    }

    pub fn get(self: Store, provider: store.Provider, id: Text) !?Report {
        const dir = Io.Dir.cwd().openDir(self.io, self.path, .{}) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer dir.close(self.io);
        return self.read(dir, try self.filename(provider, id)) catch |err| switch (err) {
            error.FileNotFound => null,
            else => err,
        };
    }

    pub fn list(self: Store) ![]Report {
        const dir = Io.Dir.cwd().openDir(self.io, self.path, .{ .iterate = true }) catch |err| switch (err) {
            error.FileNotFound => return &.{},
            else => return err,
        };
        defer dir.close(self.io);
        var reports: std.ArrayList(Report) = .empty;
        var iter = dir.iterate();
        while (try iter.next(self.io)) |item| {
            if (item.kind != .file or !std.mem.endsWith(u8, item.name, ".json")) continue;
            const report = self.read(dir, item.name) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => continue,
            };
            try reports.append(self.arena, report);
        }
        std.mem.sort(Report, reports.items, {}, struct {
            fn newer(_: void, a: Report, b: Report) bool {
                return a.updated_ms > b.updated_ms;
            }
        }.newer);
        return reports.items;
    }
};

test "a stale stop cannot settle a newer prompt, compaction preserves activity and mail" {
    const t = std.testing;
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const start = try Lifecycle.parse(arena,
        \\{"hook_event_name":"UserPromptSubmit","session_id":"12345678-1234-1234-1234-123456789abc","cwd":"/project","turn_id":"new","prompt":"Check 🍏\nDetails","extra":true}
    );
    var report = start.apply(.codex, null, 10);
    report.inbox = &.{.{ .board = "topic", .seq = 8 }};
    try t.expectEqualStrings("Check 🍏", report.asked);
    try t.expectEqualStrings("Check ", excerpt(report.asked, 7));
    var event = start;
    event.hook_event_name = .Stop;
    event.turn_id = "old";
    report = event.apply(.codex, report, 11);
    try t.expectEqual(10, report.updated_ms);
    event.hook_event_name = .SessionStart;
    event.source = "compact";
    report = event.apply(.codex, report, 12);
    try t.expectEqual(.busy, report.status);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const reports = try Store.init(t.io, arena, try tmp.dir.realPathFileAlloc(t.io, ".", arena));
    try reports.save(report);
    const saved = (try reports.get(.codex, report.native_id)).?;
    try t.expectEqual(8, saved.after("topic"));
    try t.expectEqualStrings(report.asked, saved.asked);
}

test "Antigravity injects once per user turn and waits for full idle" {
    const t = std.testing;
    var memory = std.heap.ArenaAllocator.init(t.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    const input =
        \\{"conversationId":"12345678-1234-1234-1234-123456789abc","cwd":"/project","hookEventName":
    ;
    const first = try parseAgy(arena, input ++ "\"PreInvocation\",\"lastUserInput\":\"Review\"}");
    const busy = first.event.apply(.agy, null, 12);
    try t.expectEqualStrings("Review", busy.asked);
    try t.expectEqual(.busy, busy.status);
    const tool = try parseAgy(arena, input ++ "\"PreInvocation\",\"invocationNum\":1}");
    try t.expect(tool == .skip_call);
    const background = try parseAgy(arena, input ++ "\"Stop\",\"fullyIdle\":false}");
    try t.expect(background == .background_stop);
    const stop = try parseAgy(arena, input ++ "\"Stop\",\"fullyIdle\":true,\"terminationReason\":\"NO_TOOL_CALL\"}");
    const idle = stop.event.apply(.agy, busy, 18);
    try t.expectEqual(.idle, idle.status);
    try t.expectEqualStrings("Stop (NO_TOOL_CALL)", idle.ended);
}
