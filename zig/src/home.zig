//! The worktree-local dashboard printed when no turn or command is requested.
const std = @import("std");
const agent = @import("agent");
const Config = @import("config.zig");
const inspect = @import("inspect.zig");
const selection = @import("selection.zig");
const Store = @import("store.zig");
const Board = agent.Board;
const Identity = agent.worktree.Identity;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const eql = std.mem.eql;

const ModelGroups = agent.codec.Map([]const u8);
const Message = struct { board: []const u8, seq: u64, from: []const u8, age: []const u8, text: []const u8 };
const Running = struct { id: []const u8, who: []const u8, where: []const u8, asked: []const u8 };
const Resumable = struct { id: []const u8, model: []const u8, age: []const u8, asked: []const u8, ended: []const u8 };
const BoardRow = struct { name: []const u8, peers: usize };
const Help = struct { command: []const u8 };

const View = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    you: ?[]const u8 = null,
    messages: ?[]const Message = null,
    scope: ?[]const u8 = null,
    running: ?[]const Running = null,
    resumable: ?[]const Resumable = null,
    closed: ?usize = null,
    boards: ?[]const BoardRow = null,
    models: ModelGroups,
    access: agent.Access,
    help: []const Help,

    pub fn write(self: View, writer: *Io.Writer, json: bool) !void {
        if (json) return Store.line(writer, self);
        try agent.codec.Toon(View).encode(writer, self);
        try writer.writeByte('\n');
        try writer.flush();
    }
};

pub const Commands = struct {
    /// Shell-quoted executable and optional state-dir flag.
    exe: []const u8,
    state_flag: []const u8,

    fn add(self: Commands, arena: Allocator, help: *std.ArrayList(Help), comptime verb: []const u8, comptime fmt: []const u8, args: anytype) !void {
        try help.append(arena, .{ .command = try std.fmt.allocPrint(arena, "{s}" ++ verb ++ "{s}" ++ fmt, .{ self.exe, self.state_flag } ++ args) });
    }
};

pub fn collect(init: std.process.Init, state: []const u8, resolver: selection.Resolver, commands: Commands) !View {
    const arena = init.arena.allocator();
    const io = init.io;
    const scope = try agent.worktree.resolve(io, arena, ".");
    const defaults = try resolver.defaults(.detect(init.environ_map));
    const sessions = try inspect.homeSessions(io, init.gpa, arena, state, .{ .worktree = scope }, 5);
    const now = Store.now(io);
    var help: std.ArrayList(Help) = .empty;
    const boards = try collectBoards(io, init.gpa, arena, state, scope, .fromEnvironment(init.environ_map), now, commands, &help);

    const running = try arena.alloc(Running, sessions.running.len);
    for (running, sessions.running) |*row, session| {
        const provider = @tagName(session.provider);
        const model = session.model orelse "provider default";
        row.* = .{
            .id = session.id,
            .who = if (boards.peers.get(session.id)) |seat|
                try std.fmt.allocPrint(arena, "{s} ({s} {s})", .{ seat.peer, provider, model })
            else
                try std.fmt.allocPrint(arena, "{s} {s}", .{ provider, model }),
            .where = relativeWorkdir(scope.root, session.workdir),
            .asked = session.asked orelse "No saved prompt",
        };
    }
    if (running.len != 0) try commands.add(arena, &help, " status", " {s}", .{running[0].id});

    const resumable = try arena.alloc(Resumable, sessions.resumable.len);
    for (resumable, sessions.resumable) |*row, session| row.* = .{
        .id = session.id,
        .model = session.model orelse @tagName(session.provider),
        .age = try age(arena, now, session.active_ms),
        .asked = session.asked orelse "No saved prompt",
        .ended = session.ended orelse "No finished turn yet",
    };
    try appendResume(arena, &help, commands, boards, sessions.resumable);
    if (sessions.resumable_total > resumable.len) try commands.add(arena, &help, " sessions", "", .{});

    if (defaults.model != null) try commands.add(arena, &help, "", " 'PROMPT'", .{});
    if (defaults.model == null or help.items.len == 1) try commands.add(arena, &help, " models", "", .{});

    return .{
        .you = boards.you,
        .messages = present(boards.messages.items),
        .scope = if (scope.repo == null) try std.fmt.allocPrint(arena, "directory {s}", .{scope.root}) else null,
        .running = present(running),
        .resumable = present(resumable),
        .closed = if (sessions.closed == 0) null else sessions.closed,
        .boards = present(boards.rows.items),
        .models = try models(arena, resolver, defaults),
        .access = defaults.access,
        .help = help.items,
    };
}

const Viewer = struct {
    peer: ?[]const u8 = null,
    board: ?[]const u8 = null,
    session: ?[]const u8 = null,

    fn fromEnvironment(env: *const std.process.Environ.Map) Viewer {
        return .{
            .peer = if (Config.nonempty(env.get("AGENT_PEER"))) |raw| Board.normalizePeerName(raw) catch null else null,
            .board = Config.nonempty(env.get("AGENT_BOARD")),
            .session = Config.nonempty(env.get("AGENT_SESSION_ID")),
        };
    }

    fn watches(self: Viewer, name: []const u8) bool {
        return (self.peer != null or self.session != null) and eql(u8, self.board orelse name, name);
    }

    fn matches(self: Viewer, seat: Board.PeerSnapshot) bool {
        return eql(u8, self.peer orelse seat.name, seat.name) and eql(u8, self.session orelse seat.session_id, seat.session_id);
    }
};

const LocalBoards = struct {
    you: ?[]const u8 = null,
    messages: std.ArrayList(Message) = .empty,
    rows: std.ArrayList(BoardRow) = .empty,
    peers: std.StringHashMapUnmanaged(struct { board: []const u8, peer: []const u8, viewer: bool }) = .empty,
};

fn appendResume(arena: Allocator, help: *std.ArrayList(Help), commands: Commands, boards: LocalBoards, sessions: []const inspect.HomeSession) !void {
    for (sessions) |session| {
        if (boards.peers.get(session.id)) |seat| {
            if (seat.viewer) continue;
            return commands.add(arena, help, "", " --board {s} --to {s} --access {t} 'PROMPT'", .{ seat.board, seat.peer, session.access });
        }
        return commands.add(arena, help, "", " --resume {s} --access {t} 'PROMPT'", .{ session.id, session.access });
    }
}

fn collectBoards(io: Io, gpa: Allocator, arena: Allocator, state: []const u8, scope: Identity, viewer: Viewer, now: i64, commands: Commands, help: *std.ArrayList(Help)) !LocalBoards {
    const root = try std.fs.path.join(arena, &.{ state, "zig/boards" });
    const names = try Board.listBoards(io, arena, gpa, root);
    var result: LocalBoards = .{};
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (names) |name| {
        _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const temporary = scratch.allocator();
        const board = try Board.Board.init(root, name);
        const watched = viewer.watches(name);
        const snapshot = (readBoard(board, io, temporary, gpa, scope, watched) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => |fatal| return fatal,
            else => continue,
        }) orelse continue;

        var own_seat: ?Board.PeerSnapshot = null;
        var open: std.ArrayList(Board.PeerSnapshot) = .empty;
        for (snapshot.fold.peers) |peer| {
            if (!peer.active) continue;
            const session = Store.readSessionSnapshot(io, gpa, temporary, state, peer.session_id) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |fatal| return fatal,
                else => continue,
            };
            if (session.state != .open) continue;
            try open.append(temporary, peer);
            if (watched and viewer.matches(peer) and (snapshot.owned or sameScope(scope, session.scope))) own_seat = peer;
        }
        if (!snapshot.owned and own_seat == null) continue;

        for (open.items) |peer| {
            const is_viewer = if (own_seat) |seat| eql(u8, seat.session_id, peer.session_id) else false;
            const entry = try result.peers.getOrPut(arena, peer.session_id);
            if (!entry.found_existing) entry.key_ptr.* = try arena.dupe(u8, peer.session_id);
            if (!entry.found_existing or is_viewer)
                entry.value_ptr.* = .{ .board = name, .peer = try arena.dupe(u8, peer.name), .viewer = is_viewer };
        }
        if (own_seat) |peer| {
            if (result.you == null) result.you = try std.fmt.allocPrint(arena, "{s} peer {s} on {s}", .{ peer.provider, peer.name, name });
            try appendInbox(arena, &result.messages, help, commands, name, peer, snapshot.fold.messages, now);
        }
        try result.rows.append(arena, .{ .name = name, .peers = open.items.len });
    }
    if (result.rows.items.len != 0 and help.items.len == 0)
        try commands.add(arena, help, " board status", " --board {s}", .{result.rows.items[0].name});
    return result;
}

fn readBoard(board: Board.Board, io: Io, arena: Allocator, gpa: Allocator, scope: Identity, watched: bool) !?struct { fold: Board.FoldResult, owned: bool } {
    const saved = try board.discoveryScope(io, arena, gpa);
    if (saved) |origin| if (!watched and !sameScope(scope, origin)) return null;
    const fold = try board.foldPeers(io, arena, gpa);
    if (fold.head_seq == 0 or fold.corrupt) return null;
    const origin: ?Identity = if (saved) |identity| identity else if (fold.first_join_workdir) |workdir|
        agent.worktree.resolve(io, arena, workdir) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => null,
            else => return err,
        }
    else
        null;
    const owned = if (origin) |identity| sameScope(scope, identity) else false;
    return if (owned or watched) .{ .fold = fold, .owned = owned } else null;
}

fn sameScope(a: Identity, b: Identity) bool {
    return eql(u8, a.root, b.root) and if (a.repo) |repo| eql(u8, repo, b.repo orelse return false) else b.repo == null;
}

fn appendInbox(arena: Allocator, messages: *std.ArrayList(Message), help: *std.ArrayList(Help), commands: Commands, board: []const u8, peer: Board.PeerSnapshot, records: []const Board.BoardRecord, now: i64) !void {
    const limit = 20;
    const start = messages.items.len;
    var truncated = false;
    for (records) |record| {
        if (record.seq <= peer.committed_through or eql(u8, record.from, peer.name)) continue;
        const message = record.body.message;
        if (message.to) |target| if (!eql(u8, target, peer.name)) continue;
        if (messages.items.len - start == limit) {
            try commands.add(arena, help, " board read", " --board {s} --for {s} --after {d}", .{ board, peer.name, messages.items[messages.items.len - 1].seq });
            break;
        }
        const preview = Board.truncateUtf8Prefix(message.text, 1200);
        const clipped = preview.len != message.text.len;
        try messages.append(arena, .{
            .board = board,
            .seq = record.seq,
            .from = try arena.dupe(u8, record.from),
            .age = try age(arena, now, record.ts_ms),
            .text = if (clipped) try std.fmt.allocPrint(arena, "{s}… ({d} bytes total)", .{ preview, message.text.len }) else try arena.dupe(u8, preview),
        });
        if (clipped and !truncated) {
            try commands.add(arena, help, " board read", " --board {s} --for {s} --after {d} --full", .{ board, peer.name, peer.committed_through });
            truncated = true;
        }
    }
    if (messages.items.len != start) {
        const latest = messages.items[messages.items.len - 1];
        try commands.add(arena, help, " board post", " --board {s} --as {s} --to {s} --reply-to {d} 'TEXT'", .{ board, peer.name, latest.from, latest.seq });
    }
}

fn models(arena: Allocator, resolver: selection.Resolver, defaults: selection.Resolver.Defaults) !ModelGroups {
    var grouped: std.EnumArray(Store.Provider, Io.Writer.Allocating) = undefined;
    for (&grouped.values) |*group| group.* = .init(arena);
    const name = if (defaults.model) |model| model.name else "";
    var marked = false;
    for (resolver.catalog.families) |family| {
        const short = resolver.catalog.shorthand(family.name) orelse continue;
        const provider: Store.Provider = switch (short.member.provider) {
            .codex, .@"codex-app-server" => .codex,
            .claude => .claude,
            .agy => .agy,
            .pi => .pi,
        };
        const pin = Config.map(resolver.config.aliases).get(family.name);
        const is_default = eql(u8, name, family.name);
        try appendModel(grouped.getPtr(provider), family.name, if (pin) |id| id.* else short.member.id, is_default);
        marked = marked or is_default;
    }
    if (defaults.model) |model| if (!marked) try appendModel(grouped.getPtr(model.provider), model.name, model.id, true);
    var entries: std.ArrayList(ModelGroups.Entry) = .empty;
    for (std.enums.values(Store.Provider)) |provider| {
        const text = grouped.getPtr(provider).written();
        if (text.len != 0) try entries.append(arena, .{ .key = @tagName(provider), .value = text });
    }
    return .{ .entries = entries.items };
}

fn appendModel(group: *Io.Writer.Allocating, name: []const u8, id: []const u8, is_default: bool) !void {
    if (group.written().len != 0) try group.writer.writeAll(", ");
    try group.writer.print("{s}→{s}{s}", .{ name, id, if (is_default) " *" else "" });
}

fn present(rows: anytype) ?@TypeOf(rows) {
    return if (rows.len == 0) null else rows;
}

fn relativeWorkdir(root: []const u8, workdir: []const u8) []const u8 {
    if (eql(u8, root, workdir)) return ".";
    const parent = std.mem.trimEnd(u8, root, std.fs.path.sep_str);
    if (workdir.len > parent.len and workdir[parent.len] == std.fs.path.sep and std.mem.startsWith(u8, workdir, parent))
        return workdir[parent.len + 1 ..];
    return workdir;
}

fn age(arena: Allocator, now: i64, timestamp: ?i64) ![]const u8 {
    const seconds = @divTrunc(@max(0, now -| (timestamp orelse return "unknown")), 1000);
    const divisor: i64, const unit: u8 = if (seconds >= 86400) .{ 86400, 'd' } else if (seconds >= 3600) .{ 3600, 'h' } else if (seconds >= 60) .{ 60, 'm' } else .{ 1, 's' };
    return std.fmt.allocPrint(arena, "{d}{c}", .{ @divTrunc(seconds, divisor), unit });
}

const testing = std.testing;
const test_commands: Commands = .{ .exe = "agent", .state_flag = "" };

const Fixture = struct {
    tmp: testing.TmpDir,
    memory: std.heap.ArenaAllocator,
    root: []const u8,

    fn init() !Fixture {
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        var memory: std.heap.ArenaAllocator = .init(testing.allocator);
        errdefer memory.deinit();
        const root = try tmp.dir.realPathFileAlloc(io, ".", memory.allocator());
        try tmp.dir.createDirPath(io, "repo/.git/worktrees/side");
        try tmp.dir.createDirPath(io, "side");
        try tmp.dir.writeFile(io, .{ .sub_path = "side/.git", .data = "gitdir: ../repo/.git/worktrees/side\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/worktrees/side/commondir", .data = "../..\n" });
        return .{ .tmp = tmp, .memory = memory, .root = root };
    }

    fn deinit(self: *Fixture) void {
        self.memory.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *Fixture, sub: []const u8) ![]const u8 {
        return std.fs.path.join(self.memory.allocator(), &.{ self.root, sub });
    }

    fn board(self: *Fixture, name: []const u8) !Board.Board {
        const arena = self.memory.allocator();
        const owner = try agent.worktree.resolve(testing.io, arena, try self.path("repo"));
        return (try Board.Board.init(try self.path("zig/boards"), name)).withCreationScope(owner);
    }

    fn join(self: *Fixture, board_handle: Board.Board, name: []const u8, dir: []const u8) !Store.Owner {
        const io = testing.io;
        const arena = self.memory.allocator();
        var owner = try Store.Owner.create(io, arena, try self.path("zig/sessions"), .{
            .provider = .claude,
            .transport = .claude,
            .provider_home = self.root,
            .workdir = try self.path(dir),
            .model = null,
            .effort = null,
        });
        errdefer owner.deinit();
        try owner.checkpoint();
        _ = try board_handle.join(io, testing.allocator, name, .{
            .session_id = owner.session.id,
            .provider = "claude",
            .workdir = owner.session.selection.workdir,
        });
        return owner;
    }

    fn boards(self: *Fixture, dir: []const u8, viewer: Viewer) !LocalBoards {
        const io = testing.io;
        const arena = self.memory.allocator();
        const scope = try agent.worktree.resolve(io, arena, try self.path(dir));
        var help: std.ArrayList(Help) = .empty;
        return collectBoards(io, testing.allocator, arena, self.root, scope, viewer, Store.now(io), test_commands, &help);
    }
};

test "the named peer in a sibling worktree sees its own board inbox" {
    var f = try Fixture.init();
    defer f.deinit();
    const board = try f.board("shared");
    var worker = try f.join(board, "worker", "side");
    defer worker.deinit();
    _ = try board.post(testing.io, testing.allocator, "planner", .{ .to = "worker", .text = "Review fib.py" });

    const home = try f.boards("side", .{ .board = "shared", .peer = "worker" });
    try testing.expectEqualStrings("claude peer worker on shared", home.you.?);
    try testing.expectEqualStrings("Review fib.py", home.messages.items[0].text);
    try testing.expectEqualStrings("shared", home.rows.items[0].name);
    try testing.expectEqual(0, (try f.boards("side", .{})).rows.items.len);
    try testing.expectEqual(0, (try f.boards("side", .{ .board = "shared", .peer = "other" })).messages.items.len);
    try testing.expectEqual(0, (try f.boards(".", .{ .board = "shared", .peer = "worker" })).rows.items.len);
}

test "damaged board metadata and logs do not hide a healthy board" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const gpa = testing.allocator;
    for ([_][]const u8{ "good", "bad-scope", "bad-log", "unreadable-log" }) |name| {
        _ = try (try f.board(name)).post(io, gpa, "planner", .{ .text = "A post" });
    }
    try f.tmp.dir.writeFile(io, .{ .sub_path = "zig/boards/bad-scope/scope.json", .data = "{" });
    const log = try f.tmp.dir.openFile(io, "zig/boards/bad-log/log.jsonl", .{ .mode = .write_only });
    defer log.close(io);
    try log.writePositionalAll(io, "{\n", try log.length(io));
    try f.tmp.dir.deleteFile(io, "zig/boards/unreadable-log/log.jsonl");
    try f.tmp.dir.createDirPath(io, "zig/boards/unreadable-log/log.jsonl");

    const home = try f.boards("repo", .{});
    try testing.expectEqual(1, home.rows.items.len);
    try testing.expectEqualStrings("good", home.rows.items[0].name);
}

test "the running table exposes the prompt without a prior answer column" {
    var output: Io.Writer.Allocating = .init(testing.allocator);
    defer output.deinit();
    try (View{
        .running = &.{.{ .id = "session_a", .who = "worker", .where = ".", .asked = "Run fib.py" }},
        .models = .{},
        .access = .full,
        .help = &.{},
    }).write(&output.writer, false);
    try testing.expect(std.mem.find(u8, output.written(), "running[1]{id,who,where,asked}:\n  session_a,worker,.,Run fib.py\n") != null);
}

test "a seated peer's resume hint targets another session" {
    var memory: std.heap.ArenaAllocator = .init(testing.allocator);
    defer memory.deinit();
    const arena = memory.allocator();
    var boards: LocalBoards = .{};
    try boards.peers.put(arena, "own", .{ .board = "shared", .peer = "worker", .viewer = true });
    try boards.peers.put(arena, "other", .{ .board = "shared", .peer = "reviewer", .viewer = false });
    var sessions: [2]inspect.HomeSession = @splat(.{
        .id = "own",
        .provider = .claude,
        .model = null,
        .workdir = "/work",
        .status = .idle,
        .access = .full,
        .asked = null,
        .ended = null,
        .active_ms = null,
        .resumable = true,
    });
    sessions[1].id = "other";
    var help: std.ArrayList(Help) = .empty;
    try appendResume(arena, &help, test_commands, boards, sessions[0..1]);
    try testing.expectEqual(0, help.items.len);
    try appendResume(arena, &help, test_commands, boards, &sessions);
    try testing.expectEqualStrings("agent --board shared --to reviewer --access full 'PROMPT'", help.items[0].command);
}

test "board peer counts exclude seats whose sessions were closed" {
    var f = try Fixture.init();
    defer f.deinit();
    const board = try f.board("shared");
    var open = try f.join(board, "worker", "repo");
    defer open.deinit();
    var closed = try f.join(board, "reviewer", "repo");
    defer closed.deinit();
    try closed.retire(testing.allocator, null);

    const home = try f.boards("repo", .{ .board = "shared", .peer = "reviewer" });
    try testing.expectEqual(1, home.rows.items[0].peers);
    try testing.expect(home.you == null);
    try testing.expect(home.peers.contains(open.session.id));
    try testing.expect(!home.peers.contains(closed.session.id));
}
