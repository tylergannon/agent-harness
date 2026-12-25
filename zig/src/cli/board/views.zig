//! Board list, home, read, and wait-timeout view projections and rendering.
const std = @import("std");
const agent = @import("agent");
const store = @import("../store.zig");
const Config = @import("../config.zig");
const inspect = @import("../inspect.zig");
const presence = @import("../presence.zig");
const dashboard = @import("../home.zig");
const discover = @import("../discover.zig");
const output = @import("../output.zig");
const runner = @import("runner.zig");
const status_mod = @import("status.zig");
const board_args = @import("args.zig");
const board_wait = @import("wait.zig");
const BoardError = board_args.BoardError;
const writeBoardUsageError = board_args.writeBoardUsageError;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;
const eql = std.mem.eql;

const toonLine = output.toonLine;
const shellQuote = agent.text.singleQuote;
const BoardList = discover.BoardList;
const PeerState = status_mod.PeerState;
const BoardClaimRow = status_mod.BoardClaimRow;
const boardStatus = status_mod.boardStatus;
const buildBoardStatusToon = status_mod.buildBoardStatusToon;
const BoardStatus = status_mod.BoardStatus;
const BoardStatusView = status_mod.BoardStatusView;
const BoardStatusPeerRow = status_mod.BoardStatusPeerRow;
const BoardWorktreeRow = status_mod.BoardWorktreeRow;
const BoardPosterRow = status_mod.BoardPosterRow;
const BoardStatusToon = status_mod.BoardStatusToon;

pub const BoardListRow = struct {
    name: []const u8,
    state: enum { active, inactive, archived, incomplete } = .active,
    messages: usize,
    active_peers: usize,
    head_seq: u64,
    last_post: ?[]const u8,
    /// When the newest record was written, in UTC.
    last_activity: ?[]const u8,
};

/// Which boards a catalog keeps.
pub const BoardListScope = struct {
    /// Restrict home to the board's creation worktree.
    local: bool = false,
    /// Include inactive and archived boards.
    all: bool = false,
    /// Explicit spelling of the default (seat, claim or runner).
    active: bool = false,
    /// Only this many, the most recently active first.
    recent: ?usize = null,
};

pub const BoardListToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    boards: []const BoardListRow,
    note: ?[]const u8 = null,
    help: []const u8,
};

pub const BoardClaimToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    holder: []const u8,
    seq: ?u64 = null,
    claimed: ?[]const []const u8 = null,
    released: ?[]const []const u8 = null,
    overlaps: ?[]const agent.Board.Overlap = null,
    note: ?[]const u8 = null,
    warning: ?[]const u8 = null,
};

pub const BoardHomeToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    bin: []const u8,
    description: []const u8,
    boards: []const BoardListRow = &.{},
    board: ?BoardStatusToon = null,
    note: ?[]const u8 = null,
    help: []const []const u8,
};

pub const BoardMessageRow = struct {
    seq: u64,
    from: []const u8,
    to: ?[]const u8,
    kind: []const u8,
    reply_to: ?u64,
    /// The first later message that replies to this one, as `#12`, `#12 +2`
    /// when more follow, or `you #12` when the reader wrote it.
    replied: ?[]const u8 = null,
    text: []const u8,
};

pub const BoardReadToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    note: ?[]const u8 = null,
    messages: ?[]const BoardMessageRow = null,
    missing_seqs: ?[]const u64 = null,
    showing: ?[]const u8 = null,
    /// Absent after a targeted read, which has nowhere to continue from.
    cursor: ?u64 = null,
    head_seq: ?u64 = null,
    help: ?[]const []const u8 = null,
};

/// What comes before the message blocks of a detail read.
pub const BoardDetailHead = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    note: ?[]const u8 = null,
    missing_seqs: ?[]const u64 = null,
    showing: ?[]const u8 = null,
};

pub const BoardWaitTimeoutToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    wait: []const u8,
    board: []const u8,
    cursor: ?u64 = null,
    head_seq: ?u64 = null,
    help: []const u8,
};

pub const BoardPostToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    seq: u64,
    harness_recipients: usize = 0,
    /// Only when the sender was not named and the default was used.
    from: ?[]const u8 = null,
    to: []const u8,
    kind: agent.Board.MessageKind,
    reply_to: ?u64 = null,
    /// Messages waiting for the sender, when it has a seat and there are any.
    unread: ?[]const u8 = null,
    thread: ?[]const u8 = null,
    cc: ?[]const u8 = null,
    note: ?[]const u8 = null,
};

pub const BoardAckToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    peer: []const u8,
    acked: []const u64,
    unread: usize,
    note: ?[]const u8 = null,
};

pub const BoardJoinToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    peer: []const u8,
    state: PeerState = .interactive,
    role: ?[]const u8 = null,
    workdir: []const u8,
    seq: u64,
    note: ?[]const u8 = null,
};

pub const BoardLeaveStatus = enum { left, already_left, not_seated };

pub const BoardLeaveToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    status: BoardLeaveStatus,
    board: []const u8,
    peer: []const u8,
    seq: ?u64 = null,
    reason: ?[]const u8 = null,
    /// The worktree and branch that went with the seat.
    removed: ?[]const u8 = null,
};

pub const LeaveNoop = struct {
    type: []const u8 = "noop",
    board: []const u8,
    from: []const u8,
    reason: []const u8,
};

pub const default_board_read_limit: usize = 50;
const default_board_preview_bytes: usize = 1200;

pub fn collapseHome(arena: Allocator, path: []const u8, home: ?[]const u8) ![]const u8 {
    const h = home orelse return path;
    if (h.len == 0) return path;
    if (eql(u8, path, h)) return "~";
    if (std.mem.startsWith(u8, path, h) and path.len > h.len and path[h.len] == '/') {
        return std.fmt.allocPrint(arena, "~{s}", .{path[h.len..]});
    }
    return path;
}

pub fn formatActivePeers(arena: Allocator, peers: []const agent.Board.PeerSnapshot) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    for (peers) |peer| {
        if (!peer.active) continue;
        try out.writer.print("{s}@{s}", .{ if (out.written().len == 0) "" else ", ", peer.name });
    }
    return if (out.written().len == 0) "none" else try out.toOwnedSlice();
}

// Native handles can receive direct mail before their first post. Match
// the same local board membership that the hook uses to collect mail.
pub fn receivesAppMail(init: std.process.Init, state: []const u8, name: []const u8, fold: agent.Board.FoldResult, target: []const u8) !bool {
    const arena = init.arena.allocator();
    const root = try std.fs.path.join(arena, &.{ state, "zig/boards" });
    const board = try agent.Board.Board.init(root, name);
    for (try presence.receivers(init.io, arena, init.gpa, state, board, fold)) |handle| {
        if (eql(u8, handle, target)) return true;
    }
    return false;
}

pub fn unknownRecipient(
    init: std.process.Init,
    state: []const u8,
    board_name: []const u8,
    fold: agent.Board.FoldResult,
    target: []const u8,
    suffix: []const u8,
) ?[]const u8 {
    if (fold.hasParticipant(target) or (receivesAppMail(init, state, board_name, fold, target) catch false)) return null;
    const arena = init.arena.allocator();
    const active = formatActivePeers(arena, fold.peers) catch "none";
    return std.fmt.allocPrint(arena, "No peer @{s} has joined or posted on board {s} (active: {s}). {s}", .{
        target, board_name, active, suffix,
    }) catch null;
}

pub fn formatShellArg(arena: Allocator, text: []const u8) ![]const u8 {
    const simple = text.len > 0 and blk: {
        for (text) |c| {
            if (!(std.ascii.isAlphanumeric(c) or c == '/' or c == '.' or c == '_' or c == '-' or c == '~')) break :blk false;
        }
        break :blk true;
    };
    return if (simple) text else shellQuote(arena, text);
}

pub fn formatStateDirFlag(arena: Allocator, explicit_state_dir: ?[]const u8) ![]const u8 {
    const dir = explicit_state_dir orelse return "";
    return std.fmt.allocPrint(arena, " --state-dir {s}", .{try formatShellArg(arena, dir)});
}

pub fn collectBoardListRows(
    io: Io,
    arena: Allocator,
    gpa: Allocator,
    boards_root: []const u8,
    boards: []const []const u8,
    scope: BoardListScope,
) ![]const BoardListRow {
    const Dated = struct {
        row: BoardListRow,
        at_ms: i64,

        fn newerFirst(_: void, a: @This(), b: @This()) bool {
            return a.at_ms > b.at_ms;
        }
    };
    var kept: std.ArrayList(Dated) = try .initCapacity(arena, boards.len);
    const local = if (scope.local) try agent.worktree.resolve(io, arena, ".") else null;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    for (boards) |name| {
        _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const tmp = scratch.allocator();
        const b = try agent.Board.Board.init(boards_root, name);
        const fold = if (local) |origin|
            (dashboard.localBoard(b, io, tmp, gpa, origin) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |fatal| return fatal,
                else => continue,
            }) orelse continue
        else
            b.foldPeers(io, tmp, gpa) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => |fatal| return fatal,
                else => agent.Board.FoldResult{ .corrupt = true, .peers = &.{}, .messages = &.{}, .head_seq = 0 },
            };
        var seats: usize = 0;
        for (fold.peers) |peer| {
            if (peer.active) seats += 1;
        }
        const active = !fold.archived and (seats != 0 or fold.claims.len != 0 or try runner.probe(io, tmp, b) != null);
        if (!scope.all and !active) continue;
        const at_ms = fold.last_record_ms;
        const last: ?agent.Board.BoardRecord = if (fold.messages.len > 0) fold.messages[fold.messages.len - 1] else null;
        kept.appendAssumeCapacity(.{ .at_ms = at_ms, .row = .{
            .name = name,
            .state = if (fold.corrupt) .incomplete else if (fold.archived) .archived else if (active) .active else .inactive,
            .messages = fold.messages.len,
            .active_peers = seats,
            .head_seq = fold.head_seq,
            .last_post = if (last) |message| try std.fmt.allocPrint(arena, "#{d} @{s}", .{ message.seq, message.from }) else null,
            .last_activity = if (at_ms > 0) try inspect.formatTime(arena, at_ms) else null,
        } });
    }
    // The sort is stable, so boards written in the same millisecond stay in name order.
    if (scope.recent != null) std.mem.sort(Dated, kept.items, {}, Dated.newerFirst);
    const rows = try arena.alloc(BoardListRow, @min(kept.items.len, scope.recent orelse kept.items.len));
    for (rows, kept.items[0..rows.len]) |*row, dated| row.* = dated.row;
    return rows;
}

pub fn writeBoardList(
    io: Io,
    arena: Allocator,
    gpa: Allocator,
    writer: *Io.Writer,
    state: []const u8,
    cli: []const u8,
    boards_root: []const u8,
    json: bool,
    scope: BoardListScope,
) !void {
    const boards = try agent.Board.listBoards(io, arena, gpa, boards_root);
    if (boards.len == 0 and !json) {
        return toonLine(writer, BoardListToon{
            .boards = &.{},
            .note = try std.fmt.allocPrint(arena, "0 boards found under '{s}'", .{state}),
            .help = try std.fmt.allocPrint(arena, "run `{s} board join --board <name> --as <peer>` to create an active board", .{cli}),
        });
    }
    const rows = try collectBoardListRows(io, arena, gpa, boards_root, boards, scope);
    if (json) {
        const names = try arena.alloc([]const u8, rows.len);
        for (names, rows) |*name, row| name.* = row.name;
        return store.line(writer, BoardList{ .boards = names });
    }
    return toonLine(writer, BoardListToon{
        .boards = rows,
        .note = try std.fmt.allocPrint(arena, "{d} of {d} boards across worktrees{s}", .{ rows.len, boards.len, if (scope.all) "" else " (active means a seat, a claim or a live runner)" }),
        .help = if (rows.len < boards.len)
            try std.fmt.allocPrint(arena, "run `{s} board list --all` for every board, including archived and inactive ones", .{cli})
        else
            try std.fmt.allocPrint(arena, "run `{s} board read --board <name> --history` or `{s} board status --board <name>`", .{ cli, cli }),
    });
}

/// The flags that make a follow-up command read as the same reader with the same filter.
/// An unread read keeps its lower bound here; a sequential one gets its next
/// `--after` from the caller.
pub fn formatFilterFlags(arena: Allocator, reader: ?[]const u8, filter: agent.Board.ReadFilter, wake_for: ?[]const u8, include_all_events: bool) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    if (reader) |name| try out.writer.print(" --as {s}", .{name});
    if (wake_for) |peer| try out.writer.print(" --wake-for {s}", .{peer});
    if (filter.unread) try out.writer.writeAll(" --unread") else if (filter.for_peer) |peer| try out.writer.print(" --for {s}", .{peer});
    if (filter.from) |from| try out.writer.print(" --from {s}", .{from});
    if (filter.kind) |kind| try out.writer.print(" --kind {t}", .{kind});
    if (include_all_events and filter.all_events) try out.writer.writeAll(" --all-events");
    return out.toOwnedSlice();
}

/// The lower bound of a read, when it has one.
pub fn formatAfterFlag(arena: Allocator, after: u64) ![]const u8 {
    return if (after == 0) "" else std.fmt.allocPrint(arena, " --after {d}", .{after});
}

pub fn formatInlinePreview(arena: Allocator, text: []const u8, max_bytes: usize) ![]const u8 {
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    var out: Io.Writer.Allocating = .init(arena);
    var last_space = false;
    for (trimmed) |c| {
        const ch: u8 = if (c == '\n' or c == '\r' or c == '\t') ' ' else if (c == '"') '\'' else c;
        if (ch == ' ') {
            if (last_space) continue;
            last_space = true;
        } else {
            last_space = false;
        }
        try out.writer.writeByte(ch);
        if (out.written().len > max_bytes + 4) break;
    }
    const collapsed = out.written();
    if (collapsed.len <= max_bytes) return try arena.dupe(u8, collapsed);
    return std.fmt.allocPrint(arena, "{s}...", .{agent.Board.truncateUtf8Prefix(collapsed, max_bytes)});
}

pub fn writeBoardHome(
    init: std.process.Init,
    arena: Allocator,
    writer: *Io.Writer,
    state: []const u8,
    cli: []const u8,
    boards_root: []const u8,
) !void {
    const io = init.io;
    const gpa = init.gpa;
    const executable: []const u8 = std.process.executablePathAlloc(io, arena) catch "agent";
    const bin_display = try collapseHome(arena, executable, Config.nonempty(init.environ_map.get("HOME")));
    const description = "Coordinate multiple agents through append-only message boards";
    if (Config.nonempty(init.environ_map.get("AGENT_BOARD"))) |env_board| {
        if (agent.Board.Board.init(boards_root, env_board)) |board| {
            const status = try boardStatus(io, arena, gpa, state, board);
            const hints = try arena.dupe([]const u8, &.{
                try std.fmt.allocPrint(arena, "Run `{s} board read --board {s}` to read messages", .{ cli, board.name }),
                try std.fmt.allocPrint(arena, "Run `{s} board post --board {s} --to <peer|all> '<message>'` to post", .{ cli, board.name }),
                "Run `agent board --help` for all commands",
            });
            return toonLine(writer, BoardHomeToon{
                .bin = bin_display,
                .description = description,
                .board = try buildBoardStatusToon(arena, status, cli),
                .help = hints,
            });
        } else |_| {}
    }
    const boards = try agent.Board.listBoards(io, arena, gpa, boards_root);
    const rows = try collectBoardListRows(io, arena, gpa, boards_root, boards, .{ .local = true });
    const hints = try arena.dupe([]const u8, &.{
        if (rows.len == 0)
            try std.fmt.allocPrint(arena, "run `{s} board join --board <name> --as <peer>` to start a board", .{cli})
        else
            try std.fmt.allocPrint(arena, "run `{s} board read --board <name> --history` or `{s} board status --board <name>`", .{ cli, cli }),
        try std.fmt.allocPrint(arena, "run `{s} board list` across worktrees, add --all for inactive and archived boards", .{cli}),
        "run `agent board --help` for all commands",
    });
    return toonLine(writer, BoardHomeToon{
        .bin = bin_display,
        .description = description,
        .boards = rows,
        .note = "Active boards created in this worktree",
        .help = hints,
    });
}

pub fn writeBoardWaitTimeout(
    arena: Allocator,
    writer: *Io.Writer,
    board_name: []const u8,
    cli: []const u8,
    filter: agent.Board.ReadFilter,
    wake_for: ?[]const u8,
    result: agent.Board.ReadResult,
    json: bool,
    scene: BoardScene,
) !void {
    if (json) return store.line(writer, agent.Board.CursorNotice{ .cursor = .{ .seq = result.cursor } });
    const flags = try formatFilterFlags(arena, scene.self_name, filter, wake_for, false);
    return toonLine(writer, BoardWaitTimeoutToon{
        .wait = "timed out (0 matching messages arrived)",
        .board = board_name,
        .cursor = if (filter.unread) null else result.cursor,
        .head_seq = if (wake_for != null and result.head_seq > result.cursor) result.head_seq else null,
        .help = if (filter.unread)
            try std.fmt.allocPrint(arena, "run `{s} board wait --board {s}{s}{s} --timeout <duration>` to keep waiting", .{ cli, board_name, flags, try formatAfterFlag(arena, filter.after) })
        else
            try std.fmt.allocPrint(arena, "run `{s} board wait --board {s}{s} --after {d} --timeout <duration>` to keep waiting", .{
                cli, board_name, flags, result.cursor,
            }),
    });
}

const WaitEnd = board_wait.WaitEnd;

pub fn postedRecord(io: Io, arena: Allocator, gpa: Allocator, board: agent.Board.Board, seq: u64) ?agent.Board.BoardRecord {
    const found = board.read(io, arena, gpa, .{ .after = seq - 1, .all_events = true, .limit = 1 }) catch return null;
    return if (found.records.len == 1 and found.records[0].seq == seq) found.records[0] else null;
}

/// Writes one full message/event detail block (header + raw multiline body).
pub fn writeDetailRecord(
    arena: Allocator,
    writer: *Io.Writer,
    row: BoardMessageRow,
    record: agent.Board.BoardRecord,
    wakes: @FieldType(agent.Board.FoldResult, "wakes_recorded"),
) !void {
    try writer.print("\n--- #{d} {s}", .{ row.seq, row.from });
    if (record.body == .message) try writer.print(" -> {s}", .{row.to orelse "all"});
    try writer.print(" | {s}", .{row.kind});
    if (row.reply_to) |reply| try writer.print(" | reply #{d}", .{reply});
    if (row.replied) |mark| try writer.print(" | replied {s}", .{mark});
    if (record.body == .message) for (wakes) |wake| {
        if (wake.trigger == record.seq) try writer.print(" | started {s} #{d}", .{ wake.peer, wake.seq });
    };
    if (try inspect.formatTime(arena, record.ts_ms)) |time| try writer.print(" | {s}", .{time});
    try writer.writeByte('\n');
    try output.writeRawBlock(writer, "", row.text, true);
}

/// The cursor is the value to pass as the next `--after`.
pub fn writeRecords(
    arena: Allocator,
    writer: *Io.Writer,
    board_name: []const u8,
    cli: []const u8,
    filter: agent.Board.ReadFilter,
    result: agent.Board.ReadResult,
    json: bool,
    full: bool,
    scene: BoardScene,
) !void {
    if (json) {
        for (result.records) |record| try store.line(writer, record);
        // A targeted read has no next page, so it reports the head and no cursor.
        const notice: agent.Board.CursorNotice = if (filter.seqs != null)
            .{ .head = .{ .seq = result.head_seq } }
        else
            .{ .cursor = .{ .seq = result.cursor } };
        return store.line(writer, notice);
    }
    var doc = try buildBoardReadToon(arena, board_name, cli, scene.self_name, filter, result, full);

    if (scene.fold.corrupt) doc.note = "Incomplete log. Some records could not be decoded. Check the agent version and restart older MCP servers.";
    if (filter.seqs != null) {
        doc.cursor = null;
        doc.head_seq = result.head_seq;
    }
    // An unread reader never continues from a position, unless a page was cut short.
    if (filter.unread and doc.showing == null) {
        doc.cursor = null;
        doc.head_seq = null;
    }
    if (filter.unread and scene.seat == null) {
        const hint = try std.fmt.allocPrint(arena, "@{s} has no seat on this board, so nothing it reads is remembered; run `{s} board join --board {s} --as {s}`", .{
            filter.for_peer.?, cli, board_name, filter.for_peer.?,
        });
        var hints: std.ArrayList([]const u8) = .empty;
        if (doc.help) |items| try hints.appendSlice(arena, items);
        try hints.append(arena, hint);
        doc.help = try hints.toOwnedSlice(arena);
    }
    const rows = doc.messages orelse &.{};
    for (@constCast(rows), result.records) |*row, record| {
        if (record.body == .message) row.replied = try scene.repliedMark(arena, record.seq);
    }
    if (!filter.all_events and !filter.unread and doc.note == null) {
        var previous = filter.after;
        for (rows) |row| {
            if (row.seq -| previous > 1) {
                doc.note = "Sequence numbers include internal events. To inspect gaps, use board read --all-events without message filters.";
                break;
            }
            previous = row.seq;
        }
    }
    if (!full) return toonLine(writer, doc);

    // Detail view: each message whole, under one line that says what it is.
    try toonLine(writer, BoardDetailHead{
        .board = doc.board,

        .note = doc.note,
        .missing_seqs = doc.missing_seqs,
        .showing = doc.showing,
    });
    for (rows, result.records) |row, record| {
        try writeDetailRecord(arena, writer, row, record, scene.fold.wakes_recorded);
    }
    if (doc.cursor == null and doc.head_seq == null and doc.help == null) return writer.flush();
    if (rows.len != 0) try writer.writeByte('\n');
    const Tail = struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        cursor: ?u64 = null,
        head_seq: ?u64 = null,
        help: ?[]const []const u8 = null,
    };
    return toonLine(writer, Tail{ .cursor = doc.cursor, .head_seq = doc.head_seq, .help = doc.help });
}

/// `--unread` is the reader's own inbox, so it needs the reader's name.
pub fn unreadFilter(filter: agent.Board.ReadFilter, self_name: ?[]const u8) error{ UnreadWithoutReader, UnreadForAnother }!agent.Board.ReadFilter {
    if (!filter.unread) return filter;
    const me = self_name orelse return error.UnreadWithoutReader;
    if (filter.for_peer) |peer| if (!eql(u8, peer, me)) return error.UnreadForAnother;
    var own = filter;
    own.for_peer = me;
    return own;
}

pub fn unreadFilterMessage(err: error{ UnreadWithoutReader, UnreadForAnother }) []const u8 {
    return switch (err) {
        error.UnreadWithoutReader => "--unread needs to know whose unread messages to use",
        error.UnreadForAnother => "--unread is your own inbox, so --for must name you",
    };
}

/// Who is running a board command, as far as its arguments and environment say.
pub const Caller = struct {
    name: ?[]const u8,
    /// `--as` was written, which is always meant.
    explicit: bool,
    /// The session whose turn on this board is running this command.
    seat_session: ?[]const u8,
    /// Some harness session's environment was inherited, on whatever board.
    in_session: bool,
};

/// What a board command knows about its caller and the other seats.
pub const BoardScene = struct {
    fold: agent.Board.FoldResult,
    self_name: ?[]const u8,
    /// The caller's seat, when it holds one.
    seat: ?agent.Board.PeerSnapshot,
    /// The caller is that seat's own reader, so what it is shown whole it has
    /// seen. Anyone else looking at the same inbox only looks.
    reader: bool,
    /// The seat's turn is running now, so its preamble has delivered what it offered.
    running: bool,

    /// Records that the caller's seat has now had these messages. `whole` says
    /// every body was printed in full. The read has already succeeded, so a
    /// board that cannot be written, as in a read-only sandbox, is not an error.
    ///
    /// `joined_seq` is the seat that asked. The board checks it under its lock,
    /// so a seat that took the name meanwhile is never spoken for.
    pub fn markDelivered(self: BoardScene, io: Io, gpa: Allocator, arena: Allocator, board: agent.Board.Board, joined_seq: u64, records: []const agent.Board.BoardRecord, whole: bool) void {
        const seat = self.seat orelse return;
        if (!self.reader) return;
        var seqs: std.ArrayList(u64) = .empty;
        for (records) |record| {
            if (!seat.owes(record, false)) continue;
            if (!whole and record.body.message.text.len > default_board_preview_bytes) continue;
            seqs.append(arena, record.seq) catch return;
        }
        if (seqs.items.len == 0) return;
        board.markSeen(io, gpa, seat.name, joined_seq, seqs.items) catch {};
    }

    fn repliedMark(self: BoardScene, arena: Allocator, seq: u64) !?[]const u8 {
        const replies = try self.fold.replies(arena, seq);
        if (replies.len == 0) return null;
        // A reply from an earlier holder of this name is not the reader's.
        const since = if (self.seat) |seat| seat.joined_seq else 0;
        const mine: ?u64 = if (self.self_name) |me| for (replies) |reply| {
            if (reply.seq > since and eql(u8, reply.from, me)) break reply.seq;
        } else null else null;
        var out: Io.Writer.Allocating = .init(arena);
        try out.writer.print("{s}#{d}", .{ if (mine != null) "you " else "", mine orelse replies[0].seq });
        var printed: usize = 1;
        var latest = std.mem.reverseIterator(replies);
        while (latest.next()) |reply| {
            if (reply.seq == (mine orelse replies[0].seq)) continue;
            try out.writer.print(" #{d}", .{reply.seq});
            printed += 1;
            if (printed == 4) break;
        }
        if (replies.len > printed) try out.writer.print(" +{d}", .{replies.len - printed});
        return try out.toOwnedSlice();
    }
};

pub fn boardScene(io: Io, arena: Allocator, gpa: Allocator, state: []const u8, board: agent.Board.Board, caller: Caller) !BoardScene {
    const fold = try board.foldPeers(io, arena, gpa);
    const seat = if (caller.name) |name| fold.seat(name) else null;
    const harness = if (seat) |held| held.harness else null;
    return .{
        .fold = fold,
        .self_name = caller.name,
        .seat = seat,
        .reader = seat != null and (caller.explicit or if (harness) |h|
            eql(u8, caller.seat_session orelse "", h.session_id)
        else
            // An interactive seat has no session. A name a harness turn passed down is not it.
            !caller.in_session),
        .running = if (harness) |h| (inspect.sessionStatus(io, gpa, state, h.session_id) catch null) == .running else false,
    };
}

/// For a message sent to a seated harness peer that is not working: the
/// command that gives it a turn, with its seat's access. A peer that cannot
/// write the board answers through the harness instead. Nothing when a runner
/// is on the board, since it wakes the peer itself.
pub fn idlePeerNote(
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    state: []const u8,
    cli: []const u8,
    board: agent.Board.Board,
    fold: agent.Board.FoldResult,
    target: []const u8,
    from: []const u8,
) !?[]const u8 {
    const peer = fold.seat(target) orelse return null;
    const harness = peer.harness orelse return null;
    if ((runner.probe(io, arena, board) catch null) != null) return null;
    const info = inspect.inspectSession(io, gpa, arena, state, harness.session_id) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return null,
    };
    if (info.status != .idle) return null;
    // A seat that has never had a turn still has the access it was seated with.
    const access = peer.access orelse if (info.latest_turn) |turn| turn.access else return null;
    const answer = if (access == .@"read-only") try std.fmt.allocPrint(arena, " --post-answer={s}", .{from}) else "";
    return try std.fmt.allocPrint(arena, "@{s} is idle and will not see this until its next turn. Wake it: {s} --board {s} --to {s} --access {t}{s}", .{
        target, cli, board.name, target, access, answer,
    });
}

pub fn buildBoardReadToon(
    arena: Allocator,
    board_name: []const u8,
    cli: []const u8,
    reader: ?[]const u8,
    filter: agent.Board.ReadFilter,
    result: agent.Board.ReadResult,
    full: bool,
) !BoardReadToon {
    if (result.records.len == 0) {
        var empty: BoardReadToon = .{
            .board = board_name,
            .messages = &.{},
            .cursor = result.cursor,
        };
        if (!result.board_exists) {
            empty.note = try std.fmt.allocPrint(arena, "0 messages (board '{s}' does not exist yet)", .{board_name});
            empty.help = try arena.dupe([]const u8, &.{
                try std.fmt.allocPrint(arena, "run `{s} board post --board {s} '<message>'` to start this board", .{ cli, board_name }),
            });
        } else if (filter.seqs) |wanted| {
            empty.note = try std.fmt.allocPrint(arena, "0 messages (requested seqs not found on board '{s}')", .{board_name});
            empty.missing_seqs = wanted;
            empty.head_seq = result.head_seq;
        } else if (filter.limit != null and filter.limit.? == 0) {
            empty.note = "0 messages (limit 0)";
            empty.head_seq = result.head_seq;
        } else if (filter.unread) {
            empty.note = try std.fmt.allocPrint(arena, "0 {s}unread messages for @{s}", .{
                if (filter.from != null or filter.kind != null or filter.after != 0) "matching " else "", filter.for_peer.?,
            });
            empty.cursor = null;
            // The same reader and the same filter, so waiting delivers nothing the read left out.
            empty.help = try arena.dupe([]const u8, &.{
                try std.fmt.allocPrint(arena, "run `{s} board wait --board {s}{s}{s} --timeout 5m` to block until one arrives", .{
                    cli, board_name, try formatFilterFlags(arena, filter.for_peer, filter, null, false), try formatAfterFlag(arena, filter.after),
                }),
            });
        } else if (filter.after > result.head_seq) {
            empty.note = try std.fmt.allocPrint(arena, "0 messages (cursor --after {d} is past board head {d})", .{ filter.after, result.head_seq });
            empty.head_seq = result.head_seq;
            empty.help = try arena.dupe([]const u8, &.{
                try std.fmt.allocPrint(arena, "run `{s} board read --board {s}` from start or pass --after {d}", .{ cli, board_name, result.head_seq }),
            });
        } else if (filter.after == result.head_seq and result.head_seq > 0) {
            empty.note = try std.fmt.allocPrint(arena, "0 new messages since seq {d}", .{filter.after});
            empty.head_seq = result.head_seq;
        } else if (filter.for_peer != null or filter.from != null or filter.kind != null) {
            empty.note = try std.fmt.allocPrint(arena, "0 matching messages on board '{s}'", .{board_name});
            empty.head_seq = result.head_seq;
        } else {
            empty.note = try std.fmt.allocPrint(arena, "0 messages on board '{s}'", .{board_name});
        }
        return empty;
    }

    const rows = try arena.alloc(BoardMessageRow, result.records.len);
    var truncated_seqs: std.ArrayList(u64) = .empty;
    defer truncated_seqs.deinit(arena);
    for (rows, result.records) |*row, record| {
        const built = try buildBoardMessageRow(arena, board_name, cli, reader, record, full);
        row.* = built.row;
        if (built.truncated) try truncated_seqs.append(arena, record.seq);
    }

    var missing: ?[]const u64 = null;
    var showing: ?[]const u8 = null;
    var head_seq: ?u64 = null;
    var help_items: std.ArrayList([]const u8) = .empty;
    defer help_items.deinit(arena);

    if (filter.seqs) |wanted| {
        var missing_list: std.ArrayList(u64) = .empty;
        for (wanted) |seq| {
            const found = for (result.records) |r| {
                if (r.seq == seq) break true;
            } else false;
            if (!found) try missing_list.append(arena, seq);
        }
        if (missing_list.items.len > 0) missing = try missing_list.toOwnedSlice(arena);
    } else if (filter.last != null and result.total_matches > result.records.len) {
        showing = try std.fmt.allocPrint(arena, "last {d} of {d} matching (seqs {d}-{d})", .{
            result.records.len,
            result.total_matches,
            result.records[0].seq,
            result.records[result.records.len - 1].seq,
        });
        head_seq = result.head_seq;
    } else if (result.total_matches > result.records.len) {
        const remaining = result.total_matches - result.records.len;
        const noun = if (remaining == 1) "message" else "messages";
        const flags = try formatFilterFlags(arena, reader, filter, null, true);
        showing = try std.fmt.allocPrint(arena, "{d} of {d} matching ({d} more)", .{
            result.records.len, result.total_matches, remaining,
        });
        head_seq = result.head_seq;
        try help_items.append(arena, try std.fmt.allocPrint(arena, "run `{s} board read --board {s}{s} --after {d}` for remaining {d} {s}", .{
            cli, board_name, flags, result.cursor, remaining, noun,
        }));
    }

    if (truncated_seqs.items.len > 1) {
        const shown_n = @min(truncated_seqs.items.len, 5);
        var seq_buf: Io.Writer.Allocating = .init(arena);
        for (truncated_seqs.items[0..shown_n], 0..) |seq, idx| {
            try seq_buf.writer.print("{s}{d}", .{ if (idx == 0) "" else ",", seq });
        }
        try help_items.append(arena, try std.fmt.allocPrint(arena, "run `{s} board read --board {s}{s} --seqs {s}` (or add --full) to see all {d} complete message bodies", .{
            cli, board_name, try formatFilterFlags(arena, reader, .{}, null, false), seq_buf.written(), truncated_seqs.items.len,
        }));
    }

    return .{
        .board = board_name,
        .messages = rows,
        .missing_seqs = missing,
        .showing = showing,
        .cursor = result.cursor,
        .head_seq = head_seq,
        .help = if (help_items.items.len > 0) try help_items.toOwnedSlice(arena) else null,
    };
}

pub fn buildBoardMessageRow(
    arena: Allocator,
    board_name: []const u8,
    cli: []const u8,
    reader: ?[]const u8,
    record: agent.Board.BoardRecord,
    full: bool,
) !struct { row: BoardMessageRow, truncated: bool } {
    var row: BoardMessageRow = .{
        .seq = record.seq,
        .from = record.from,
        .to = null,
        .kind = @tagName(record.body),
        .reply_to = null,
        .text = "",
    };
    var truncated = false;
    switch (record.body) {
        .message => |m| {
            truncated = !full and m.text.len > default_board_preview_bytes;
            var out: Io.Writer.Allocating = .init(arena);
            if (truncated) {
                try out.writer.print("{s}... (truncated, {d} bytes; run: {s} board read --board {s}{s} --seqs {d})", .{
                    agent.Board.truncateUtf8Prefix(m.text, default_board_preview_bytes),
                    m.text.len,
                    cli,
                    board_name,
                    try formatFilterFlags(arena, reader, .{}, null, false),
                    record.seq,
                });
            } else {
                try out.writer.writeAll(m.text);
            }
            if (m.expect) |kind| {
                try out.writer.print(" [expects {t} linked to #{d}", .{ kind, record.seq });
                if (m.respondents) |names| try out.writer.print(" from {s}", .{try std.mem.join(arena, ",", names)});
                try out.writer.writeByte(']');
            }
            if (m.truncated == true) {
                if (m.session_id) |id|
                    try out.writer.print(" [answer truncated at 16 KiB; full answer: {s} status {s}]", .{ cli, id })
                else
                    try out.writer.writeAll(" [answer truncated at 16 KiB]");
            }
            row.to = try m.label(arena);
            row.kind = @tagName(m.kind);
            row.reply_to = m.reply_to;
            row.text = try out.toOwnedSlice();
        },
        .closed => |c| row.text = c.reason orelse "board closed",
        .reopened => row.text = "board reopened",
        .joined => |j| row.text = if (j.session_id) |id|
            try std.fmt.allocPrint(arena, "{s}/{s}, {s}", .{ j.provider orelse "unknown", j.model orelse "default", id })
        else
            try std.fmt.allocPrint(arena, "interactive{s}{s}", .{ if (j.role != null) ", " else "", j.role orelse "" }),
        .turn_started => |t| row.text = if (t.trigger) |seq| try std.fmt.allocPrint(arena, "{s} triggered by #{d}", .{ t.run_id, seq }) else t.run_id,
        .turn_finished => |t| row.text = try std.fmt.allocPrint(arena, "{s} ({t})", .{ t.run_id, t.outcome }),
        .left => |l| row.text = l.reason orelse "",
        .claimed => |c| row.text = try std.mem.join(arena, ", ", c.paths),
        .unclaimed => |u| row.text = if (u.paths.len == 0) "all" else try std.mem.join(arena, ", ", u.paths),
        .seen => |seen| {
            var out: Io.Writer.Allocating = .init(arena);
            // No read returns a receipt; this keeps the switch total.
            if (seen.through) |through| try out.writer.print("through {d}", .{through});
            for (seen.seqs orelse &.{}) |seq| try out.writer.print("{s}#{d}", .{ if (out.written().len == 0) "" else " ", seq });
            row.text = try out.toOwnedSlice();
        },
    }
    return .{ .row = row, .truncated = truncated };
}

test "a read ends with the cursor line the skills tell peers to carry forward" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var out: Io.Writer.Allocating = .init(arena);
    const scene: BoardScene = .{ .fold = .{ .peers = &.{}, .messages = &.{}, .head_seq = 9 }, .self_name = null, .seat = null, .reader = false, .running = false };
    try writeRecords(arena, &out.writer, "b", "agent", .{ .after = 4, .for_peer = "me" }, .{ .records = &.{}, .head_seq = 9, .cursor = 9 }, false, false, scene);

    try testing.expect(std.mem.indexOf(u8, out.written(), "\ncursor: 9\n") != null);
    try testing.expect(std.mem.indexOf(u8, agent.Board.conventions.cursor, "`cursor: N`") != null);
}

fn expectJsonRoundTrip(comptime T: type, arena: Allocator, value: T) !void {
    const JsonCodec = agent.codec.Json(T);
    var encoded: Io.Writer.Allocating = .init(arena);
    try JsonCodec.encode(&encoded.writer, value);
    var ws: JsonCodec.Workspace = if (@hasDecl(JsonCodec.Workspace, "init")) .init(arena) else .{};
    defer if (@hasDecl(JsonCodec.Workspace, "deinit")) ws.deinit();
    const decoded = try JsonCodec.decodeWithWorkspace(arena, &ws, encoded.written(), null);
    var reencoded: Io.Writer.Allocating = .init(arena);
    try JsonCodec.encode(&reencoded.writer, decoded);
    try std.testing.expectEqualStrings(encoded.written(), reencoded.written());
}

test "agent board TOON views encode canonically via codec.Toon and round-trip via codec.Json" {
    const testing = std.testing;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    // 1. BoardStatusToon: tabular peers + posters with commas/quotes safely escaped by codec.Toon
    const status_view: BoardStatusView = .{
        .wire = .{
            .board = "collab",
            .head_seq = 5,
            .runner = .{ .pid = 4242, .started_ms = 1, .max_turns = 30 },
            .now_ms = 200_000,
            .peers = &.{
                .{
                    .name = "worker",
                    .state = .idle,
                    .provider = "claude",
                    .model = "claude-sonnet-5-6",
                    .role = "builder",
                    .unread = 1,
                    .committed_through = 4,
                    .last_activity_ms = 100,
                    .session_id = "s1",
                },
                .{
                    .name = "auditor",
                    .state = .running,
                    .provider = "agy",
                    .model = null,
                    .committed_through = 2,
                    .last_activity_ms = 200,
                    .session_id = "s2",
                    .turn_started_ms = 8_000,
                    .last_event_ms = 192_000,
                    .doing = "running Bash: zig build",
                },
            },
        },
        .board_exists = true,
        .message_count = 3,
        .peer_posts = &.{
            .{ .last_post_seq = 4, .last_post_preview = "Done, ready for review" },
            .{},
        },
        .unseated_posters = &.{
            .{ .name = "coordinator", .last_post_seq = 1, .last_post_preview = "Start task, then report" },
        },
    };
    const status_toon = try buildBoardStatusToon(arena, status_view, "");
    try expectJsonRoundTrip(BoardStatusToon, arena, status_toon);
    var status_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&status_out.writer, status_toon);
    try testing.expectEqualStrings(
        \\board: collab
        \\head_seq: 5
        \\messages: 3
        \\active_peers: 2
        \\runner: "active (pid 4242, global auto turns 0/30 since #0, 0 total, notify coordinator)"
        \\peers[2]{name,state,provider,model,role,unread,auto_turns,activity,last_post}:
        \\  worker,idle,claude,claude-sonnet-5-6,builder,1,0,null,"#4 Done, ready for review"
        \\  auditor,running,agy,null,null,0,0,"3m12s, 8s ago: running Bash: zig build",null
        \\posters[1]{name,last_seq,preview}:
        \\  coordinator,1,"Start task, then report"
        \\
    , status_out.written());

    // 2. BoardReadToon: tabular messages with multiline text, null reply_to vs non-null reply_to, missing_seqs
    const read_records = [_]agent.Board.BoardRecord{
        .{
            .seq = 1,
            .ts_ms = 10,
            .from = "coordinator",
            .body = .{ .message = .{ .to = null, .kind = .brief, .text = "Line 1\nLine 2, with comma" } },
        },
        .{
            .seq = 2,
            .ts_ms = 20,
            .from = "worker",
            .body = .{ .message = .{ .to = "coordinator", .kind = .done, .reply_to = 1, .text = "All good" } },
        },
    };
    const wanted_seqs = [_]u64{ 1, 2, 99 };
    const read_doc = try buildBoardReadToon(arena, "collab", "agent --state-dir /tmp/st", "worker", .{ .seqs = &wanted_seqs }, .{
        .board_exists = true,
        .records = &read_records,
        .total_matches = 2,
        .cursor = 2,
        .head_seq = 2,
    }, true);
    try expectJsonRoundTrip(BoardReadToon, arena, read_doc);
    var read_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&read_out.writer, read_doc);
    try testing.expectEqualStrings(
        \\board: collab
        \\messages[2]{seq,from,to,kind,reply_to,text}:
        \\  1,coordinator,all,brief,null,"Line 1\nLine 2, with comma"
        \\  2,worker,coordinator,done,1,All good
        \\missing_seqs[1]: 99
        \\cursor: 2
        \\
    , read_out.written());

    // 3. BoardHomeToon, BoardListToon, BoardWaitTimeoutToon, BoardPostToon, BoardLeaveToon, BoardError
    const home_doc: BoardHomeToon = .{
        .bin = "~/bin/agent",
        .description = "Coordinate multiple agents through append-only message boards",
        .boards = &.{.{ .name = "collab", .messages = 3, .active_peers = 2, .head_seq = 5, .last_post = "#4 @worker", .last_activity = "2026-12-25T10:00:00Z" }},
        .help = &.{ "run `agent board read --board <name>`", "run `agent board --help` for all commands" },
    };
    try expectJsonRoundTrip(BoardHomeToon, arena, home_doc);
    var home_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&home_out.writer, home_doc);
    try testing.expect(std.mem.find(u8, home_out.written(), "boards[1]{name,state,messages,active_peers,head_seq,last_post,last_activity}:\n") != null);

    const list_empty: BoardListToon = .{ .boards = &.{}, .note = "0 boards found under '/tmp/st'", .help = "run post" };
    try expectJsonRoundTrip(BoardListToon, arena, list_empty);
    var list_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&list_out.writer, list_empty);
    try testing.expect(std.mem.find(u8, list_out.written(), "boards:") == null);
    try testing.expect(std.mem.find(u8, list_out.written(), "note: 0 boards found under '/tmp/st'\n") != null);

    const wait_doc: BoardWaitTimeoutToon = .{
        .wait = "timed out (0 matching messages arrived)",
        .board = "collab",
        .cursor = 0,
        .head_seq = 2,
        .help = "run wait --after 0",
    };
    try expectJsonRoundTrip(BoardWaitTimeoutToon, arena, wait_doc);
    var wait_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&wait_out.writer, wait_doc);
    try testing.expect(std.mem.find(u8, wait_out.written(), "cursor: 0\nhead_seq: 2\n") != null);

    const post_doc: BoardPostToon = .{ .seq = 2, .to = "worker", .kind = .answer, .reply_to = 1 };
    try expectJsonRoundTrip(BoardPostToon, arena, post_doc);
    var post_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&post_out.writer, post_doc);
    try testing.expectEqualStrings("seq: 2\nharness_recipients: 0\nto: worker\nkind: answer\nreply_to: 1\n", post_out.written());

    const leave_doc: BoardLeaveToon = .{ .status = .left, .board = "collab", .peer = "worker", .seq = 6, .reason = "done" };
    try expectJsonRoundTrip(BoardLeaveToon, arena, leave_doc);
    var leave_out: Io.Writer.Allocating = .init(arena);
    try toonLine(&leave_out.writer, leave_doc);
    try testing.expectEqualStrings("status: left\nboard: collab\npeer: worker\nseq: 6\nreason: done\n", leave_out.written());

    const err_doc: BoardError = .{ .@"error" = "unknown flag '--since'", .help = "Valid flags: --after" };
    try expectJsonRoundTrip(BoardError, arena, err_doc);
    var err_out: Io.Writer.Allocating = .init(arena);
    try writeBoardUsageError(&err_out.writer, false, err_doc.@"error", err_doc.help);
    try testing.expectEqualStrings("error: unknown flag '--since'\nhelp: \"Valid flags: --after\"\n", err_out.written());
}
