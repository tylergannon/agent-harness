//! An append-only swarm message bus. A Board borrows its root and name.
//! Returned paths, record slices, and snapshots belong to the caller's arena.
const std = @import("std");
const agent = @import("root.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Cancel = agent.Cancel;
const Codec = agent.codec.Codec;

const private_dir: Io.File.Permissions = .fromMode(0o700);
const private_file: Io.File.Permissions = .fromMode(0o600);
const scratch_limit = 64 * 1024;
const log_name = "log.jsonl";

pub const MessageKind = enum { brief, note, question, handoff, done };
pub const TurnOutcome = enum { not_started, refused, completed, unknown };

pub const Joined = struct {
    session_id: []const u8,
    provider: []const u8,
    model: ?[]const u8 = null,
    workdir: []const u8,
    role: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Message = struct {
    /// Null addresses everyone on the board.
    to: ?[]const u8 = null,
    kind: MessageKind = .note,
    reply_to: ?u64 = null,
    text: []const u8,
    run_path: ?[]const u8 = null,
    truncated: ?bool = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const TurnStarted = struct {
    run_id: []const u8,
    offered_through: u64,
    events_path: []const u8,
};

pub const TurnFinished = struct {
    run_id: []const u8,
    outcome: TurnOutcome,
    committed_through: ?u64 = null,
    run_path: []const u8,
    diagnostic: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Left = struct {
    reason: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Body = union(enum) {
    joined: Joined,
    message: Message,
    turn_started: TurnStarted,
    turn_finished: TurnFinished,
    left: Left,
};

pub const BoardRecord = struct {
    seq: u64,
    ts_ms: i64,
    from: []const u8,
    body: Body,
};

pub const CursorNotice = union(enum) {
    cursor: struct { seq: u64 },
};

fn nameStart(c: u8) bool {
    return std.ascii.isLower(c) or std.ascii.isDigit(c);
}

pub fn validateBoardName(name: []const u8) error{InvalidBoardName}!void {
    if (name.len == 0 or name.len > 48 or !nameStart(name[0])) return error.InvalidBoardName;
    for (name[1..]) |c| {
        if (!nameStart(c) and c != '_' and c != '-') return error.InvalidBoardName;
    }
}

pub fn validatePeerName(name: []const u8) error{InvalidPeerName}!void {
    if (std.mem.eql(u8, name, "all")) return error.InvalidPeerName;
    validateBoardName(name) catch return error.InvalidPeerName;
}

fn stripAt(raw: []const u8) []const u8 {
    return if (raw.len > 0 and raw[0] == '@') raw[1..] else raw;
}

pub fn normalizePeerName(raw: []const u8) error{InvalidPeerName}![]const u8 {
    const name = stripAt(raw);
    try validatePeerName(name);
    return name;
}

pub fn normalizeRecipient(raw: []const u8) error{InvalidPeerName}!?[]const u8 {
    const name = stripAt(raw);
    if (std.mem.eql(u8, name, "all")) return null;
    try validatePeerName(name);
    return name;
}

pub const ReadFilter = struct {
    after: u64 = 0,
    for_peer: ?[]const u8 = null,
    from: ?[]const u8 = null,
    kind: ?MessageKind = null,
    all_events: bool = false,
    limit: ?usize = null,

    fn normalized(self: ReadFilter) !ReadFilter {
        var result = self;
        if (self.for_peer) |peer| result.for_peer = try normalizePeerName(peer);
        if (self.from) |from| result.from = try normalizePeerName(from);
        return result;
    }

    fn matches(self: ReadFilter, record: BoardRecord) bool {
        if (record.seq <= self.after) return false;
        if (self.from) |from| if (!std.mem.eql(u8, record.from, from)) return false;
        if (record.body != .message) return self.all_events and self.kind == null and self.for_peer == null;

        const message = record.body.message;
        if (self.kind) |kind| if (message.kind != kind) return false;
        if (self.for_peer) |peer| {
            if (std.mem.eql(u8, record.from, peer)) return false;
            if (message.to) |to| return std.mem.eql(u8, to, peer);
        }
        return true;
    }
};

pub const ReadResult = struct { records: []const BoardRecord, head_seq: u64 };

pub const WaitOptions = struct {
    filter: ReadFilter,
    timeout: ?Io.Duration = null,
    poll_interval: Io.Duration = .fromMilliseconds(100),
};

pub const PeerSnapshot = struct {
    name: []const u8,
    active: bool,
    joined_seq: u64,
    session_id: []const u8,
    provider: []const u8,
    model: ?[]const u8 = null,
    workdir: []const u8,
    role: ?[]const u8 = null,
    active_run_id: ?[]const u8 = null,
    active_offered_through: ?u64 = null,
    active_events_path: ?[]const u8 = null,
    last_run_id: ?[]const u8 = null,
    last_outcome: ?TurnOutcome = null,
    last_run_path: ?[]const u8 = null,
    last_diagnostic: ?[]const u8 = null,
    last_failed_offer: ?u64 = null,
    last_failed_run_id: ?[]const u8 = null,
    committed_through: u64 = 0,
    left_seq: ?u64 = null,
    left_reason: ?[]const u8 = null,
    last_activity_ms: i64 = 0,

    fn clearActiveRun(self: *PeerSnapshot) void {
        self.active_run_id = null;
        self.active_offered_through = null;
        self.active_events_path = null;
    }

    fn apply(self: *PeerSnapshot, record: BoardRecord) void {
        switch (record.body) {
            .joined => unreachable,
            .message => {},
            .turn_started => |info| {
                if (!self.active) return;
                self.active_run_id = info.run_id;
                self.active_offered_through = info.offered_through;
                self.active_events_path = info.events_path;
            },
            .turn_finished => |info| {
                if (!self.active or !std.mem.eql(u8, self.active_run_id orelse return, info.run_id)) return;
                const offered = self.active_offered_through;
                self.clearActiveRun();
                self.last_run_id = info.run_id;
                self.last_outcome = info.outcome;
                self.last_run_path = info.run_path;
                self.last_diagnostic = info.diagnostic;
                if (info.outcome == .completed) {
                    if (info.committed_through) |seq| self.committed_through = @max(self.committed_through, seq);
                    self.last_failed_offer = null;
                    self.last_failed_run_id = null;
                } else {
                    self.last_failed_offer = offered;
                    self.last_failed_run_id = info.run_id;
                }
            },
            .left => |info| {
                self.active = false;
                self.left_seq = record.seq;
                self.left_reason = info.reason;
                self.clearActiveRun();
            },
        }
        self.last_activity_ms = record.ts_ms;
    }

    fn lessThan(_: void, a: PeerSnapshot, b: PeerSnapshot) bool {
        return nameLessThan({}, a.name, b.name);
    }
};

pub const FoldResult = struct {
    peers: []const PeerSnapshot,
    messages: []const BoardRecord,
    head_seq: u64,
};

pub const PostAnswer = union(enum) {
    broadcast,
    peer: []const u8,
};

pub const PreambleOptions = struct {
    peer_name: []const u8,
    access: agent.Access = .full,
    post_answer: ?PostAnswer = null,
    max_bytes: usize = 8 * 1024,
};

pub const PreambleResult = struct { text: []const u8, offered_through: u64 };

pub const Board = struct {
    boards_root: []const u8,
    name: []const u8,

    pub fn init(boards_root: []const u8, name: []const u8) !Board {
        try validateBoardName(name);
        return .{ .boards_root = boards_root, .name = name };
    }

    pub fn dirPath(self: Board, arena: Allocator) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.boards_root, self.name });
    }

    pub fn logPath(self: Board, arena: Allocator) ![]const u8 {
        return std.fs.path.join(arena, &.{ self.boards_root, self.name, log_name });
    }

    pub fn post(self: Board, io: Io, gpa: Allocator, from: []const u8, msg: Message) !u64 {
        if (msg.to) |to| try validatePeerName(to);
        return self.appendRecord(io, gpa, from, .{ .message = msg });
    }

    pub fn join(self: Board, io: Io, gpa: Allocator, peer: []const u8, info: Joined) !u64 {
        return self.appendRecord(io, gpa, peer, .{ .joined = info });
    }

    pub fn recordTurnStarted(self: Board, io: Io, gpa: Allocator, peer: []const u8, info: TurnStarted) !u64 {
        return self.appendRecord(io, gpa, peer, .{ .turn_started = info });
    }

    pub fn recordTurnFinished(self: Board, io: Io, gpa: Allocator, peer: []const u8, info: TurnFinished) !u64 {
        if (info.outcome != .completed and info.committed_through != null) {
            @panic("committed_through requires a completed turn");
        }
        return self.appendRecord(io, gpa, peer, .{ .turn_finished = info });
    }

    pub fn leave(self: Board, io: Io, gpa: Allocator, peer: []const u8, reason: ?[]const u8) !u64 {
        return self.appendRecord(io, gpa, peer, .{ .left = .{ .reason = reason } });
    }

    fn appendRecord(self: Board, io: Io, gpa: Allocator, from: []const u8, body: Body) !u64 {
        try validatePeerName(from);
        const path = try self.dirPath(gpa);
        defer gpa.free(path);

        const dir = try Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = private_dir });
        defer dir.close(io);
        const lock = try dir.createFile(io, "append.lock", .{
            .truncate = false,
            .read = true,
            .lock = .exclusive,
            .permissions = private_file,
        });
        defer lock.close(io);
        const log = try dir.createFile(io, log_name, .{ .truncate = false, .read = true, .permissions = private_file });
        defer log.close(io);

        const bytes = try readBytes(log, io, gpa, try log.length(io));
        defer gpa.free(bytes);
        const needs_leading_newline = bytes.len != 0 and bytes[bytes.len - 1] != '\n';

        var max_seq: u64 = 0;
        var active = false;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            _ = scratch.reset(.{ .retain_with_limit = scratch_limit });
            if (try decodeRecord(scratch.allocator(), line)) |record| {
                max_seq = @max(max_seq, record.seq);
                // Membership projects onto just the join and leave events for this seat.
                if (body == .joined and std.mem.eql(u8, record.from, from)) switch (record.body) {
                    .joined => active = true,
                    .left => active = false,
                    else => {},
                };
            } else {
                max_seq = @max(max_seq, fallbackSequence(line));
            }
        }
        if (active) return error.PeerAlreadyJoined;
        const seq = std.math.add(u64, max_seq, 1) catch return error.SequenceExhausted;

        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        if (needs_leading_newline) try out.writer.writeByte('\n');
        try Codec(BoardRecord).encode(&out.writer, .{
            .seq = seq,
            .ts_ms = Io.Timestamp.now(io, .real).toMilliseconds(),
            .from = from,
            .body = body,
        });
        try out.writer.writeByte('\n');
        try log.writePositionalAll(io, out.written(), try log.length(io));
        try log.sync(io);
        return seq;
    }

    pub fn read(self: Board, io: Io, arena: Allocator, gpa: Allocator, filter: ReadFilter) !ReadResult {
        const normalized = try filter.normalized();
        const bytes = try self.loadLog(io, gpa);
        defer gpa.free(bytes);
        return scanRead(arena, gpa, bytes, normalized);
    }

    fn loadLog(self: Board, io: Io, gpa: Allocator) ![]u8 {
        const path = try self.logPath(gpa);
        defer gpa.free(path);
        const file = (try openLog(io, path)) orelse return &.{};
        defer file.close(io);
        return readBytes(file, io, gpa, try file.length(io));
    }

    pub fn wait(self: Board, io: Io, arena: Allocator, gpa: Allocator, opts: WaitOptions, cancel: ?*const Cancel) !ReadResult {
        if (opts.poll_interval.nanoseconds <= 0) @panic("poll_interval must be positive");
        const filter = try opts.filter.normalized();
        const path = try self.logPath(gpa);
        defer gpa.free(path);
        const deadline: ?Io.Clock.Timestamp = if (opts.timeout) |timeout|
            .fromNow(io, .{ .raw = timeout, .clock = .awake })
        else
            null;
        var last_size: ?u64 = null;

        while (true) {
            if (cancel) |handle| try checkCancel(handle);
            try io.checkCancel();

            if (try openLog(io, path)) |file| {
                defer file.close(io);
                const size = try file.length(io);
                if (size != last_size) {
                    last_size = size;
                    if (size != 0) {
                        const bytes = try readBytes(file, io, gpa, size);
                        defer gpa.free(bytes);
                        const result = try scanRead(arena, gpa, bytes, filter);
                        if (result.records.len != 0) return result;
                    }
                }
            } else {
                last_size = 0;
            }

            var delay = opts.poll_interval;
            if (deadline) |at| {
                const remaining = at.durationFromNow(io).raw;
                if (remaining.nanoseconds <= 0) return error.WaitTimeout;
                delay.nanoseconds = @min(delay.nanoseconds, remaining.nanoseconds);
            }
            try io.sleep(delay, .awake);
        }
    }

    pub fn foldPeers(self: Board, io: Io, arena: Allocator, gpa: Allocator) !FoldResult {
        const bytes = try self.loadLog(io, gpa);
        defer gpa.free(bytes);
        var peers: std.StringArrayHashMapUnmanaged(PeerSnapshot) = .empty;
        defer peers.deinit(gpa);
        var messages: std.ArrayList(BoardRecord) = .empty;
        defer messages.deinit(gpa);

        var head: u64 = 0;
        var lines = completeLines(bytes);
        while (lines.next()) |line| {
            const record = (try decodeRecord(arena, line)) orelse continue;
            head = @max(head, record.seq);
            if (record.body == .joined) {
                const info = record.body.joined;
                try peers.put(gpa, record.from, .{
                    .name = record.from,
                    .active = true,
                    .joined_seq = record.seq,
                    .session_id = info.session_id,
                    .provider = info.provider,
                    .model = info.model,
                    .workdir = info.workdir,
                    .role = info.role,
                    .last_activity_ms = record.ts_ms,
                });
            } else {
                if (record.body == .message) try messages.append(gpa, record);
                if (peers.getPtr(record.from)) |peer| peer.apply(record);
            }
        }
        const sorted = try arena.dupe(PeerSnapshot, peers.values());
        std.mem.sort(PeerSnapshot, sorted, {}, PeerSnapshot.lessThan);
        return .{ .peers = sorted, .messages = try arena.dupe(BoardRecord, messages.items), .head_seq = head };
    }

    pub fn buildPreamble(self: Board, io: Io, arena: Allocator, gpa: Allocator, opts: PreambleOptions) !PreambleResult {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const fold = try self.foldPeers(io, tmp, gpa);
        var result = try formatPreamble(tmp, self.name, try self.logPath(tmp), fold, opts);
        result.text = try arena.dupe(u8, result.text);
        return result;
    }
};

fn openLog(io: Io, path: []const u8) !?Io.File {
    return Io.Dir.cwd().openFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => null,
        else => err,
    };
}

fn readBytes(file: Io.File, io: Io, gpa: Allocator, size: u64) ![]u8 {
    const bytes = try gpa.alloc(u8, std.math.cast(usize, size) orelse return error.FileTooBig);
    errdefer gpa.free(bytes);
    const len = try file.readPositionalAll(io, bytes, 0);
    return if (len == bytes.len) bytes else try gpa.realloc(bytes, len);
}

fn completeLines(bytes: []const u8) std.mem.SplitIterator(u8, .scalar) {
    const end = std.mem.lastIndexOfScalar(u8, bytes, '\n') orelse 0;
    return std.mem.splitScalar(u8, bytes[0..end], '\n');
}

fn decodeRecord(allocator: Allocator, line: []const u8) !?BoardRecord {
    if (line.len == 0) return null;
    return Codec(BoardRecord).decode(allocator, line, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
}

fn fallbackSequence(line: []const u8) u64 {
    var remaining = line;
    var max_seq: u64 = 0;
    const key = "\"seq\":";
    while (std.mem.indexOf(u8, remaining, key)) |pos| {
        remaining = std.mem.trimStart(u8, remaining[pos + key.len ..], " \t\r\n");
        const digit_end = for (remaining, 0..) |c, i| {
            if (!std.ascii.isDigit(c)) break i;
        } else remaining.len;
        const seq = std.fmt.parseInt(u64, remaining[0..digit_end], 10) catch continue;
        max_seq = @max(max_seq, seq);
    }
    return max_seq;
}

fn scanRead(arena: Allocator, gpa: Allocator, bytes: []const u8, filter: ReadFilter) !ReadResult {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var records: std.ArrayList(BoardRecord) = .empty;
    defer records.deinit(gpa);
    var head: u64 = 0;
    var lines = completeLines(bytes);
    while (lines.next()) |line| {
        _ = scratch.reset(.{ .retain_with_limit = scratch_limit });
        const record = (try decodeRecord(scratch.allocator(), line)) orelse continue;
        head = @max(head, record.seq);
        if (records.items.len >= (filter.limit orelse std.math.maxInt(usize))) continue;
        if (filter.matches(record)) {
            try records.append(gpa, try Codec(BoardRecord).decode(arena, line, null));
        }
    }
    return .{ .records = try arena.dupe(BoardRecord, records.items), .head_seq = head };
}

fn checkCancel(handle: *const Cancel) !void {
    if (try handle.isTriggered()) return error.Cancelled;
}

fn nameLessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

pub fn listBoards(io: Io, arena: Allocator, gpa: Allocator, boards_root: []const u8) ![]const []const u8 {
    const dir = Io.Dir.cwd().openDir(io, boards_root, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    defer dir.close(io);
    var names: std.ArrayList([]const u8) = .empty;
    defer names.deinit(gpa);
    var iterator = dir.iterate();
    while (try iterator.next(io)) |entry| {
        if (entry.kind != .directory) continue;
        validateBoardName(entry.name) catch continue;
        try names.append(gpa, try arena.dupe(u8, entry.name));
    }
    std.mem.sort([]const u8, names.items, {}, nameLessThan);
    return arena.dupe([]const u8, names.items);
}

pub fn truncateUtf8Prefix(text: []const u8, max_bytes: usize) []const u8 {
    if (text.len <= max_bytes) return text;
    if (max_bytes == 0) return "";
    var lead = max_bytes - 1;
    while (lead > 0 and (text[lead] & 0xc0) == 0x80) lead -= 1;
    const seq_len = std.unicode.utf8ByteSequenceLength(text[lead]) catch return text[0..lead];
    return text[0..if (seq_len <= max_bytes - lead) max_bytes else lead];
}

const PreambleLine = struct {
    seq: u64,
    prefix: []const u8,
    text: []const u8,
    preferred: bool,
    selected: bool = false,

    fn len(self: PreambleLine) usize {
        return self.prefix.len + self.text.len;
    }

    fn lessThan(_: void, a: PreambleLine, b: PreambleLine) bool {
        return a.seq < b.seq;
    }
};

/// Formats an existing snapshot without reading the board.
pub fn formatPreamble(arena: Allocator, board_name: []const u8, log_path: []const u8, fold: FoldResult, opts: PreambleOptions) !PreambleResult {
    const peer_name = try normalizePeerName(opts.peer_name);
    var out: Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    const peer = try writePreambleIntro(&out.writer, board_name, log_path, fold.peers, peer_name, opts);
    const committed = if (peer) |p| p.committed_through else 0;

    var lines: std.ArrayList(PreambleLine) = .empty;
    defer lines.deinit(arena);
    for (fold.messages) |record| {
        if (record.body != .message or record.seq <= committed or std.mem.eql(u8, record.from, peer_name)) continue;
        const message = record.body.message;
        const direct = if (message.to) |to| std.mem.eql(u8, to, peer_name) else false;
        const label = if (direct) "you" else message.to orelse "all";
        const mark = if (direct) "" else "@";
        const failed_run = if (peer) |p|
            if (record.seq <= (p.last_failed_offer orelse 0)) p.last_failed_run_id else null
        else
            null;
        const prefix = if (failed_run) |run|
            try std.fmt.allocPrint(arena, "\nseq {d} @{s} [to {s}{s}] [re-offered from run {s}] ", .{ record.seq, record.from, mark, label, run })
        else
            try std.fmt.allocPrint(arena, "\nseq {d} @{s} [to {s}{s}] ", .{ record.seq, record.from, mark, label });
        try lines.append(arena, .{
            .seq = record.seq,
            .prefix = prefix,
            .text = message.text,
            .preferred = direct or message.to == null,
        });
    }
    std.mem.sort(PreambleLine, lines.items, {}, PreambleLine.lessThan);

    if (lines.items.len == 0) {
        out.writer.end = truncateUtf8Prefix(out.written(), opts.max_bytes).len;
        return .{ .text = try out.toOwnedSlice(), .offered_through = committed };
    }

    try out.writer.writeAll("\nUnread board messages:");
    var remaining = opts.max_bytes -| out.written().len;
    const first = lines.items[0];
    if (first.len() > remaining) {
        const included = try writeTruncatedFirst(arena, &out, first, log_path, opts.max_bytes);
        return .{ .text = try out.toOwnedSlice(), .offered_through = if (included) first.seq else committed };
    }

    for ([_]bool{ true, false }) |preferred| {
        for (lines.items) |*line| {
            if (line.preferred != preferred or line.len() > remaining) continue;
            line.selected = true;
            remaining -= line.len();
        }
    }

    var offered = committed;
    var contiguous = true;
    for (lines.items) |line| {
        if (!line.selected) {
            contiguous = false;
            continue;
        }
        try out.writer.writeAll(line.prefix);
        try out.writer.writeAll(line.text);
        if (contiguous) offered = line.seq;
    }
    return .{ .text = try out.toOwnedSlice(), .offered_through = offered };
}

fn writePreambleIntro(
    writer: *Io.Writer,
    board_name: []const u8,
    log_path: []const u8,
    peers: []const PeerSnapshot,
    peer_name: []const u8,
    opts: PreambleOptions,
) !?PeerSnapshot {
    try writer.print("Swarm board \"{s}\" — you are @{s} (access: {s}). Log: {s}", .{ board_name, peer_name, @tagName(opts.access), log_path });
    try writer.writeAll("\nActive teammates:");
    var self: ?PeerSnapshot = null;
    var teammates = false;
    for (peers) |peer| {
        if (std.mem.eql(u8, peer.name, peer_name)) {
            self = peer;
            continue;
        }
        if (!peer.active) continue;
        try writer.writeAll(if (teammates) ", " else " ");
        try writer.print("@{s} ({s}", .{ peer.name, peer.provider });
        if (peer.model) |model| try writer.print("/{s}", .{model});
        if (peer.role) |role| try writer.print(", {s}", .{role});
        try writer.writeByte(')');
        teammates = true;
    }
    if (!teammates) try writer.writeAll(" none");
    if (opts.post_answer) |answer| {
        const target = switch (answer) {
            .broadcast => "all",
            .peer => |peer| try normalizePeerName(peer),
        };
        if (opts.access != .@"read-only") {
            try writer.print("\nYour final output will be auto-posted to @{s}; avoid duplicate board post calls.", .{target});
        } else switch (answer) {
            .peer => try writer.print("\nDo NOT run agent board post (read-only sandbox); your final answer will be auto-posted to @{s} by the harness.", .{target}),
            .broadcast => try writer.writeAll("\nDo NOT run agent board post (read-only sandbox); your final answer will be auto-posted to the board (@all) by the harness."),
        }
    }
    if (opts.access != .@"read-only") {
        try writer.print("\nRead/post: $AGENT_BIN board read --board {s} | $AGENT_BIN board post --board {s} --to <peer|all> \"...\"", .{ board_name, board_name });
    }
    return self;
}

fn writeTruncatedFirst(arena: Allocator, out: *Io.Writer.Allocating, first: PreambleLine, log_path: []const u8, max_bytes: usize) !bool {
    const full_suffix = try std.fmt.allocPrint(arena, "\n[truncated — see seq {d} in {s}]", .{ first.seq, log_path });
    const suffix = if (full_suffix.len <= max_bytes) full_suffix else try std.fmt.allocPrint(arena, "\n[truncated — see seq {d} in log.jsonl]", .{first.seq});
    if (suffix.len > max_bytes) {
        out.writer.end = truncateUtf8Prefix(out.written(), max_bytes).len;
        return false;
    }

    const available = max_bytes - suffix.len;
    const prefix = if (first.prefix.len <= available) first.prefix else "";
    // Keep space for the first codepoint even when metadata fills the budget.
    const first_codepoint = if (first.text.len == 0) 0 else std.unicode.utf8ByteSequenceLength(first.text[0]) catch 0;
    const header_limit = available - prefix.len -| first_codepoint;
    out.writer.end = truncateUtf8Prefix(out.written(), header_limit).len;
    if (prefix.len != 0) try out.writer.writeAll(prefix);
    try out.writer.writeAll(truncateUtf8Prefix(first.text, available - out.written().len));
    try out.writer.writeAll(suffix);
    return true;
}

const testing = std.testing;

test "board and peer names validate ASCII and normalize mentions" {
    const longest = @as([48]u8, @splat('a'));
    for ([_][]const u8{ "a", "9", "team-7_a", &longest }) |name| {
        try validateBoardName(name);
        try validatePeerName(name);
        try testing.expectEqualStrings(name, try normalizePeerName(name));
        try testing.expectEqualStrings(name, (try normalizeRecipient(name)).?);
    }
    for ([_][]const u8{ "", "-", "_a", "A", "a/B", "a.b", "a b", "aé", "@a", &(longest ++ [1]u8{'a'}) }) |name| {
        try testing.expectError(error.InvalidBoardName, validateBoardName(name));
        try testing.expectError(error.InvalidPeerName, validatePeerName(name));
    }
    try validateBoardName("all");
    try testing.expectError(error.InvalidPeerName, validatePeerName("all"));
    try testing.expectError(error.InvalidPeerName, normalizePeerName("@all"));
    try testing.expectError(error.InvalidPeerName, normalizePeerName("@@a"));
    try testing.expectError(error.InvalidPeerName, normalizeRecipient("@"));
    try testing.expectError(error.InvalidPeerName, normalizeRecipient("@@all"));
    try testing.expectEqualStrings("team-7_a", try normalizePeerName("@team-7_a"));
    try testing.expectEqualStrings("team-7_a", (try normalizeRecipient("@team-7_a")).?);
    try testing.expectEqual(@as(?[]const u8, null), try normalizeRecipient("all"));
    try testing.expectEqual(@as(?[]const u8, null), try normalizeRecipient("@all"));
    try testing.expectError(error.InvalidBoardName, Board.init(".", "../bad"));
}

const test_join: Joined = .{ .session_id = "session-a", .provider = "pi", .workdir = "/work" };

test "board record and cursor codecs round trip in wire order" {
    const RecordCodec = comptime Codec(BoardRecord);
    const NoticeCodec = comptime Codec(CursorNotice);
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    const rows = [_]struct { body: Body, json: []const u8 }{
        .{
            .body = .{ .joined = test_join },
            .json = "{\"type\":\"joined\",\"session_id\":\"session-a\",\"provider\":\"pi\",\"workdir\":\"/work\"}",
        },
        .{
            .body = .{ .joined = .{ .session_id = "s", .provider = "agy", .model = "m", .workdir = "/w", .role = "reviewer" } },
            .json = "{\"type\":\"joined\",\"session_id\":\"s\",\"provider\":\"agy\",\"model\":\"m\",\"workdir\":\"/w\",\"role\":\"reviewer\"}",
        },
        .{
            .body = .{ .message = .{ .text = "hello" } },
            .json = "{\"type\":\"message\",\"kind\":\"note\",\"text\":\"hello\"}",
        },
        .{
            .body = .{ .message = .{ .to = "reviewer", .kind = .question, .reply_to = 1, .text = "why?", .run_path = "/r", .truncated = false } },
            .json = "{\"type\":\"message\",\"to\":\"reviewer\",\"kind\":\"question\",\"reply_to\":1,\"text\":\"why?\",\"run_path\":\"/r\",\"truncated\":false}",
        },
        .{
            .body = .{ .turn_started = .{ .run_id = "r", .offered_through = 2, .events_path = "/e" } },
            .json = "{\"type\":\"turn_started\",\"run_id\":\"r\",\"offered_through\":2,\"events_path\":\"/e\"}",
        },
        .{
            .body = .{ .turn_finished = .{ .run_id = "r", .outcome = .refused, .run_path = "/r" } },
            .json = "{\"type\":\"turn_finished\",\"run_id\":\"r\",\"outcome\":\"refused\",\"run_path\":\"/r\"}",
        },
        .{
            .body = .{ .turn_finished = .{ .run_id = "r", .outcome = .completed, .committed_through = 2, .run_path = "/r", .diagnostic = "ok" } },
            .json = "{\"type\":\"turn_finished\",\"run_id\":\"r\",\"outcome\":\"completed\",\"committed_through\":2,\"run_path\":\"/r\",\"diagnostic\":\"ok\"}",
        },
        .{ .body = .{ .left = .{} }, .json = "{\"type\":\"left\"}" },
        .{ .body = .{ .left = .{ .reason = "done" } }, .json = "{\"type\":\"left\",\"reason\":\"done\"}" },
    };
    for (rows) |row| {
        const value: BoardRecord = .{ .seq = 7, .ts_ms = -4, .from = "alice", .body = row.body };
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        try RecordCodec.encode(&out.writer, value);
        const wire = try std.fmt.allocPrint(a, "{{\"seq\":7,\"ts_ms\":-4,\"from\":\"alice\",\"body\":{s}}}", .{row.json});
        try testing.expectEqualStrings(wire, out.written());
        try testing.expectEqualDeep(value, try RecordCodec.decode(a, out.written(), null));
    }
    const explicit_null = try RecordCodec.decode(a,
        \\{"seq":7,"ts_ms":0,"from":"alice","body":{"type":"message","to":null,"kind":"note","text":"broadcast"}}
    , null);
    try testing.expectEqual(@as(?[]const u8, null), explicit_null.body.message.to);

    const cursor: CursorNotice = .{ .cursor = .{ .seq = 19 } };
    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    try NoticeCodec.encode(&out.writer, cursor);
    try testing.expectEqualStrings("{\"type\":\"cursor\",\"seq\":19}", out.written());
    try testing.expectEqualDeep(cursor, try NoticeCodec.decode(a, out.written(), null));
}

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

test "append preserves and reserves sequences in unterminated records" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    const examples = [_][]const u8{
        \\{"seq":42,"ts_ms":1,"from":"alice","body":{"type":"message","kind":"note","text":"complete JSON"}}
        ,
        \\{"seq":   42,"ts_ms":1,"from":"alice","body":{"type":"future_arm"}}
        ,
    };
    for ([_][]const u8{ "valid-tail", "future-tail" }, examples, 0..) |name, tail, i| {
        const board = try Board.init(root, name);
        const dir = try tmp.dir.createDirPathOpen(io, name, .{ .permissions = private_dir });
        defer dir.close(io);
        const prefix = try std.fmt.allocPrint(a, "\n{s}", .{tail});
        try dir.writeFile(io, .{ .sub_path = log_name, .data = prefix, .flags = .{ .permissions = private_file } });
        const before = try board.read(io, a, gpa, .{ .all_events = true });
        try testing.expectEqual(@as(u64, 0), before.head_seq);
        try testing.expectEqual(@as(usize, 0), before.records.len);
        try testing.expectError(error.FileNotFound, dir.access(io, "append.lock", .{}));

        try testing.expectEqual(@as(u64, 43), try board.post(io, gpa, "bob", .{ .text = "next" }));
        const written = try dir.readFileAlloc(io, log_name, gpa, .unlimited);
        defer gpa.free(written);
        try testing.expectEqualStrings(prefix, written[0..prefix.len]);
        const appended = written[prefix.len..];
        try testing.expect(std.mem.startsWith(u8, appended, "\n{\"seq\":43,"));
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, appended, "\n"));

        const after = try board.read(io, a, gpa, .{});
        try testing.expectEqual(@as(u64, 43), after.head_seq);
        try testing.expectEqual(2 - i, after.records.len);
    }
}

const JoinAttempt = struct {
    board: Board,
    result: anyerror!u64 = undefined,

    fn run(self: *JoinAttempt) void {
        self.result = self.board.join(testing.io, std.heap.page_allocator, "alice", test_join);
    }
};

test "join reserves a seat atomically and rejoin resets its run state" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const board = try Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "swarm");

    var contender: JoinAttempt = .{ .board = board };
    const main_result = blk: {
        const worker = try std.Thread.spawn(.{}, JoinAttempt.run, .{&contender});
        defer worker.join();
        break :blk board.join(io, gpa, "alice", test_join);
    };
    if (main_result) |seq| {
        try testing.expectEqual(@as(u64, 1), seq);
        try testing.expectError(error.PeerAlreadyJoined, contender.result);
    } else |err| {
        try testing.expectEqual(error.PeerAlreadyJoined, err);
        try testing.expectEqual(@as(u64, 1), try contender.result);
    }
    try testing.expectError(error.PeerAlreadyJoined, board.join(io, gpa, "alice", .{
        .session_id = "other",
        .provider = "claude",
        .workdir = "/elsewhere",
    }));

    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "first", .offered_through = 1, .events_path = "/e1" });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "first", .outcome = .completed, .committed_through = 1, .run_path = "/r1" });
    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "failed", .offered_through = 3, .events_path = "/e2" });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "failed", .outcome = .unknown, .run_path = "/r2", .diagnostic = "interrupted" });
    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "unfinished", .offered_through = 4, .events_path = "/e3" });
    const left_seq = try board.leave(io, gpa, "alice", "switching sessions");
    const left_peer = (try board.foldPeers(io, a, gpa)).peers[0];
    try testing.expect(!left_peer.active);
    try testing.expectEqual(left_seq, left_peer.left_seq.?);
    try testing.expectEqualStrings("switching sessions", left_peer.left_reason.?);
    try testing.expectEqual(@as(?[]const u8, null), left_peer.active_run_id);
    try testing.expectEqual(@as(u64, 1), left_peer.committed_through);
    try testing.expectEqual(@as(u64, 3), left_peer.last_failed_offer.?);

    const joined_seq = try board.join(io, gpa, "alice", .{ .session_id = "session-b", .provider = "codex", .workdir = "/b" });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "unfinished", .outcome = .completed, .committed_through = 4, .run_path = "/old" });
    const peer = (try board.foldPeers(io, a, gpa)).peers[0];
    try testing.expectEqualDeep(PeerSnapshot{
        .name = "alice",
        .active = true,
        .joined_seq = joined_seq,
        .session_id = "session-b",
        .provider = "codex",
        .workdir = "/b",
        .last_activity_ms = peer.last_activity_ms,
    }, peer);

    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "new", .offered_through = 8, .events_path = "/new-events" });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "unfinished", .outcome = .completed, .committed_through = 4, .run_path = "/old" });
    const running = (try board.foldPeers(io, a, gpa)).peers[0];
    try testing.expectEqualStrings("new", running.active_run_id.?);
    try testing.expectEqual(@as(u64, 8), running.active_offered_through.?);
    try testing.expectEqualStrings("/new-events", running.active_events_path.?);
    try testing.expectEqual(@as(u64, 0), running.committed_through);
}

test "refused turns re-offer messages and completed turns commit them" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const board = try Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "swarm");
    _ = try board.join(io, gpa, "alice", test_join);
    _ = try board.join(io, gpa, "bob", .{
        .session_id = "session-b",
        .provider = "claude",
        .model = "fable",
        .workdir = "/b",
        .role = "reviewer",
    });
    _ = try board.post(io, gpa, "bob", .{ .to = "alice", .text = "A direct handoff." });
    const offered = try board.post(io, gpa, "coordinator", .{ .text = "A broadcast." });
    const opts: PreambleOptions = .{ .peer_name = "@alice", .access = .@"read-only", .post_answer = .{ .peer = "bob" } };

    const first = try board.buildPreamble(io, a, gpa, opts);
    try testing.expectEqual(offered, first.offered_through);
    try testing.expect(std.mem.indexOf(u8, first.text, "@bob (claude/fable, reviewer)") != null);
    try testing.expect(std.mem.indexOf(u8, first.text, "\nDo NOT run agent board post (read-only sandbox); your final answer will be auto-posted to @bob by the harness.") != null);
    try testing.expect(std.mem.indexOf(u8, first.text, "$AGENT_BIN") == null);
    try testing.expect(std.mem.indexOf(u8, first.text, "[to you] A direct handoff.") != null);
    try testing.expect(std.mem.indexOf(u8, first.text, "[to @all] A broadcast.") != null);

    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "refused-run", .offered_through = offered, .events_path = "/e1" });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "refused-run", .outcome = .refused, .run_path = "/r1" });
    const refused_fold = try board.foldPeers(io, a, gpa);
    try testing.expectEqualStrings("alice", refused_fold.peers[0].name);
    try testing.expectEqual(@as(u64, 0), refused_fold.peers[0].committed_through);
    try testing.expectEqual(offered, refused_fold.peers[0].last_failed_offer.?);
    const refused = try board.buildPreamble(io, a, gpa, opts);
    try testing.expectEqual(offered, refused.offered_through);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, refused.text, "[re-offered from run refused-run]"));

    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "retry", .offered_through = offered, .events_path = "/e2" });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "retry", .outcome = .completed, .committed_through = offered, .run_path = "/r2" });
    const completed = (try board.foldPeers(io, a, gpa)).peers[0];
    try testing.expectEqual(offered, completed.committed_through);
    try testing.expectEqual(@as(?u64, null), completed.last_failed_offer);
    try testing.expectEqualStrings("retry", completed.last_run_id.?);
    const committed = try board.buildPreamble(io, a, gpa, opts);
    try testing.expectEqual(offered, committed.offered_through);
    try testing.expect(std.mem.indexOf(u8, committed.text, "Unread board messages:") == null);

    const oversized = try a.alloc(u8, 10 * 1024);
    var offset: usize = 0;
    while (offset < oversized.len) : (offset += "😀".len) {
        @memcpy(oversized[offset..][0.."😀".len], "😀");
    }
    const big_seq = try board.post(io, gpa, "bob", .{ .text = oversized });
    const big = try board.buildPreamble(io, a, gpa, opts);
    try testing.expectEqual(big_seq, big.offered_through);
    try testing.expect(big.text.len <= opts.max_bytes);
    try testing.expect(std.unicode.utf8ValidateSlice(big.text));
    const pointer = try std.fmt.allocPrint(a, "[truncated — see seq {d} in {s}]", .{ big_seq, try board.logPath(a) });
    try testing.expect(std.mem.endsWith(u8, big.text, pointer));
    try testing.expect(std.mem.count(u8, big.text, "😀") > 1000);
}

test "preamble prioritizes direct and broadcast messages without acknowledging gaps" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const records = [_]BoardRecord{
        .{ .seq = 6, .ts_ms = 1, .from = "bob", .body = .{ .message = .{ .text = "broadcast" } } },
        .{ .seq = 3, .ts_ms = 1, .from = "bob", .body = .{ .message = .{ .text = "before" } } },
        .{ .seq = 4, .ts_ms = 1, .from = "bob", .body = .{ .message = .{ .to = "charlie", .text = "other-only text that does not fit after selection" } } },
        .{ .seq = 5, .ts_ms = 1, .from = "bob", .body = .{ .message = .{ .to = "alice", .text = "direct" } } },
        .{ .seq = 7, .ts_ms = 1, .from = "alice", .body = .{ .message = .{ .text = "my own text" } } },
    };
    const fold: FoldResult = .{ .peers = &.{}, .messages = &records, .head_seq = 7 };
    const header = try formatPreamble(a, "swarm", "/boards/swarm/log.jsonl", .{
        .peers = &.{},
        .messages = &.{},
        .head_seq = 0,
    }, .{ .peer_name = "alice", .post_answer = .broadcast });
    const max = header.text.len + "\nUnread board messages:".len +
        "\nseq 3 @bob [to @all] before\nseq 5 @bob [to you] direct\nseq 6 @bob [to @all] broadcast".len;
    const brief = try formatPreamble(a, "swarm", "/boards/swarm/log.jsonl", fold, .{
        .peer_name = "alice",
        .post_answer = .broadcast,
        .max_bytes = max,
    });
    try testing.expect(brief.text.len <= max);
    try testing.expectEqual(@as(u64, 3), brief.offered_through);
    try testing.expect(std.mem.endsWith(u8, brief.text, "\nseq 3 @bob [to @all] before\nseq 5 @bob [to you] direct\nseq 6 @bob [to @all] broadcast"));
    try testing.expect(std.mem.indexOf(u8, brief.text, "auto-posted to @all") != null);
    try testing.expect(std.mem.indexOf(u8, brief.text, "$AGENT_BIN") != null);

    const read_only = try formatPreamble(a, "swarm", "/boards/swarm/log.jsonl", fold, .{
        .peer_name = "alice",
        .access = .@"read-only",
        .post_answer = .broadcast,
    });
    try testing.expect(std.mem.indexOf(u8, read_only.text, "\nDo NOT run agent board post (read-only sandbox); your final answer will be auto-posted to the board (@all) by the harness.") != null);
    try testing.expect(std.mem.indexOf(u8, read_only.text, "$AGENT_BIN") == null);

    const full = try formatPreamble(a, "swarm", "/boards/swarm/log.jsonl", fold, .{ .peer_name = "alice" });
    try testing.expectEqual(@as(u64, 6), full.offered_through);
    try testing.expect(std.mem.indexOf(u8, full.text, "[to @charlie] other-only") != null);
}

test "read filters messages without hiding the head and never needs the append lock" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const board = try Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "swarm");

    try testing.expectEqual(@as(u64, 0), (try board.read(io, a, gpa, .{})).head_seq);
    try testing.expectEqual(@as(u64, 0), (try board.foldPeers(io, a, gpa)).head_seq);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "swarm", .{}));
    try testing.expectError(error.InvalidPeerName, board.post(io, gpa, "all", .{ .text = "invalid" }));
    try testing.expectError(error.InvalidPeerName, board.post(io, gpa, "alice", .{ .to = "@bob", .text = "invalid" }));

    const joined = try board.join(io, gpa, "alice", test_join);
    _ = try board.post(io, gpa, "alice", .{ .text = "self broadcast" });
    _ = try board.post(io, gpa, "alice", .{ .to = "alice", .text = "self direct" });
    const broadcast = try board.post(io, gpa, "bob", .{ .text = "other broadcast" });
    const direct = try board.post(io, gpa, "bob", .{ .to = "alice", .kind = .brief, .text = "direct to alice" });
    _ = try board.post(io, gpa, "bob", .{ .to = "charlie", .text = "direct to charlie" });
    const head = try board.leave(io, gpa, "alice", null);
    const dir = try tmp.dir.openDir(io, "swarm", .{});
    defer dir.close(io);
    try testing.expectEqual(private_dir.toMode(), (try dir.stat(io)).permissions.toMode() & 0o777);
    try testing.expectEqual(private_file.toMode(), (try dir.statFile(io, log_name, .{})).permissions.toMode() & 0o777);
    try testing.expectEqual(private_file.toMode(), (try dir.statFile(io, "append.lock", .{})).permissions.toMode() & 0o777);

    try dir.deleteFile(io, "append.lock");
    const inbox = try board.read(io, a, gpa, .{ .for_peer = "@alice", .all_events = true });
    try testing.expectEqual(@as(usize, 2), inbox.records.len);
    try testing.expectEqual(broadcast, inbox.records[0].seq);
    try testing.expectEqual(direct, inbox.records[1].seq);
    try testing.expectEqual(head, inbox.head_seq);
    const full = try board.read(io, a, gpa, .{});
    try testing.expectEqual(@as(usize, 5), full.records.len);
    try testing.expectEqual(head, full.head_seq);
    const limited = try board.read(io, a, gpa, .{ .after = broadcast, .from = "@bob", .kind = .brief, .limit = 1 });
    try testing.expectEqual(@as(usize, 1), limited.records.len);
    try testing.expectEqual(direct, limited.records[0].seq);
    try testing.expectEqual(head, limited.head_seq);
    const lifecycle = try board.read(io, a, gpa, .{ .from = "@alice", .all_events = true });
    try testing.expectEqual(@as(usize, 4), lifecycle.records.len);
    try testing.expectEqual(joined, lifecycle.records[0].seq);
    try testing.expectEqual(head, lifecycle.records[3].seq);
    try testing.expectError(error.InvalidPeerName, board.read(io, a, gpa, .{ .for_peer = "@all" }));
    try testing.expectEqual(head, (try board.foldPeers(io, a, gpa)).head_seq);

    const ready = try board.wait(io, a, gpa, .{ .filter = .{ .for_peer = "alice", .after = broadcast }, .timeout = .zero }, null);
    try testing.expectEqual(direct, ready.records[0].seq);
    try testing.expectError(error.FileNotFound, dir.access(io, "append.lock", .{}));
}

const DelayedPost = struct {
    board: Board,
    result: anyerror!u64 = undefined,

    fn run(self: *DelayedPost) void {
        const io = testing.io;
        io.sleep(.fromMilliseconds(25), .awake) catch unreachable;
        self.result = self.board.post(io, std.heap.page_allocator, "bob", .{ .to = "alice", .text = "wake" });
    }
};

test "wait times out, wakes for an appended match and honors cancellation" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const board = try Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "swarm");

    var reject_alloc: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    try testing.expectError(error.WaitTimeout, board.wait(io, reject_alloc.allocator(), gpa, .{
        .filter = .{ .for_peer = "alice" },
        .timeout = .fromMilliseconds(8),
        .poll_interval = .fromMilliseconds(2),
    }, null));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "swarm", .{}));
    _ = try board.post(io, gpa, "alice", .{ .text = "do not wake" });
    try testing.expectError(error.WaitTimeout, board.wait(io, reject_alloc.allocator(), gpa, .{
        .filter = .{ .for_peer = "alice" },
        .timeout = .fromMilliseconds(8),
        .poll_interval = .fromMilliseconds(2),
    }, null));

    var writer: DelayedPost = .{ .board = board };
    const ready = blk: {
        const worker = try std.Thread.spawn(.{}, DelayedPost.run, .{&writer});
        defer worker.join();
        break :blk try board.wait(io, a, gpa, .{
            .filter = .{ .for_peer = "@alice" },
            .timeout = .fromSeconds(2),
            .poll_interval = .fromMilliseconds(2),
        }, null);
    };
    try testing.expectEqual(@as(usize, 1), ready.records.len);
    try testing.expectEqual(try writer.result, ready.records[0].seq);
    try testing.expectEqualStrings("wake", ready.records[0].body.message.text);

    var cancel = try Cancel.init();
    defer cancel.deinit();
    cancel.trigger();
    try testing.expectError(error.Cancelled, board.wait(io, a, gpa, .{ .filter = .{} }, &cancel));
}

test "listBoards is read-only, sorts valid directories and ignores files" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const missing = try std.fs.path.join(a, &.{ root, "missing" });
    try testing.expectEqual(@as(usize, 0), (try listBoards(io, a, gpa, missing)).len);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "missing", .{}));

    for ([_][]const u8{ "zebra", "alpha", "Invalid", "0", "-invalid" }) |name| {
        try tmp.dir.createDir(io, name, private_dir);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "valid-file", .data = "" });
    const found = try listBoards(io, a, gpa, root);
    try testing.expectEqualDeep(@as([]const []const u8, &.{ "0", "alpha", "zebra" }), found);
    const board = try Board.init(root, "alpha");
    try testing.expectEqual(@as(u64, 0), (try board.read(io, a, gpa, .{})).head_seq);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "alpha/log.jsonl", .{}));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "alpha/append.lock", .{}));
}
