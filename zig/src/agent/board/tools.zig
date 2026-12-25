//! Seated peer board tools (`board_post`, `board_read`) and history paging.
const std = @import("std");
const agent = @import("../root.zig");
const text = @import("../text.zig");
const core = @import("core.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;

const Board = core.Board;
const BoardRecord = core.BoardRecord;
const FoldResult = core.FoldResult;
const MessageKind = core.MessageKind;

/// What a board tool answered. `failed` tells the model the call did nothing.
pub const ToolReply = struct { text: []const u8, failed: bool = false };

pub const PostArgs = struct {
    pub const json_schema = .{
        .require_nullable_fields = false,
        .fields = .{
            .to = .{ .description = "Request attention from comma-separated peer names, or use all to broadcast." },
            .cc = .{ .description = "Comma-separated peer names to copy without starting a turn." },
            .kind = .{ .description = "Default note. Use answer with reply_to for a reply, review for findings and done for a final result." },
            .reply_to = .{ .description = "The seq this answers" },
        },
    };

    text: []const u8,
    to: ?[]const u8 = null,
    cc: ?[]const u8 = null,
    kind: ?MessageKind = null,
    reply_to: ?u64 = null,
};

pub const ReadArgs = struct {
    pub const json_schema = .{
        .require_nullable_fields = false,
        .fields = .{
            .after = .{ .description = "Skip unread messages at or below this seq." },
        },
    };

    history: ?bool = null,
    limit: ?usize = null,
    before: ?u64 = null,
    after: ?u64 = null,
    seqs: ?[]const u64 = null,
};

/// The board as one seated peer's two tools. Who posts and where is fixed
/// here, never by an argument of the model's.
pub const SeatTools = struct {
    io: Io,
    gpa: Allocator,
    board: Board,
    peer: []const u8,
    /// Names that get mail without a seat: native apps linked to this worktree.
    apps: []const []const u8 = &.{},

    pub const post_name = "board_post";
    pub const read_name = "board_read";
    pub const post_description = "Post once to the board. Replies go to the author unless to redirects them. cc only adds passive copies. Plain posts with no recipients stay in the log. @mentions in text never deliver mail or wake peers.";
    pub const read_description = "Read and acknowledge your unread mail including cc, oldest first, in full. Pass seqs for full messages or events. Browse all messages without acknowledging using history:true and optional before and limit.";
    pub const kinds = "brief, note, question, answer, review, handoff, done";
    const read_budget = 24 * 1024;

    fn usage(msg: []const u8) ToolReply {
        return .{ .text = msg, .failed = true };
    }

    /// Null when `name` is not a board tool. `args_json` is the model's argument object.
    pub fn call(self: SeatTools, arena: Allocator, name: []const u8, args_json: []const u8) !?ToolReply {
        const json = if (std.mem.trim(u8, args_json, &std.ascii.whitespace).len == 0) "{}" else args_json;
        if (std.mem.eql(u8, name, post_name)) {
            const args = Json(PostArgs).decode(arena, json, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return usage("board_post needs text. Optional to and cc are comma-separated names. kind is one of " ++ kinds ++ " and reply_to a positive seq."),
            };
            return try self.post(arena, args);
        }
        if (std.mem.eql(u8, name, read_name)) {
            const args = Json(ReadArgs).decode(arena, json, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return usage("Use after for unread mail, seqs for details, or history:true with optional before and limit."),
            };
            return try self.read(arena, args);
        }
        return null;
    }

    pub fn post(self: SeatTools, arena: Allocator, args: PostArgs) !ToolReply {
        if (std.mem.trim(u8, args.text, &std.ascii.whitespace).len == 0) return usage("`text` is empty.");
        const to = if (args.to) |raw| core.primaryList(arena, raw) catch return usage("Use to: a peer name, comma-separated names, or all.") else null;
        const cc = if (args.cc) |raw| core.recipientList(arena, raw) catch return usage("Use cc: comma-separated peer names.") else null;
        const kind: MessageKind = args.kind orelse .note;
        if (args.reply_to) |seq| if (seq == 0) return usage("`reply_to` is a positive seq.");

        const parent = if (args.reply_to) |seq| (try self.board.foldPeers(self.io, arena, self.gpa)).author(seq) orelse return usage("reply_to must name a message on this board.") else null;
        const msg = core.routed(to, args.to != null, cc, parent, kind, args.reply_to, args.text);
        if (msg.routing == .explicit and core.overlap(msg.to, cc)) return usage("A peer cannot be both recipient and copy. Remove the author from cc on a reply.");
        const seq = try self.board.post(self.io, self.gpa, self.peer, msg);
        var out: Io.Writer.Allocating = .init(arena);
        try out.writer.print("Posted seq {d} to {s} ({t}).", .{ seq, try msg.label(arena), kind });
        if (msg.routing == .log) try out.writer.writeAll(" No turn requested. Use to for action.");
        const fold = try self.board.foldPeers(self.io, arena, self.gpa);
        for ([_]?[]const u8{ msg.to, msg.cc }) |list| {
            var it = std.mem.splitScalar(u8, list orelse continue, ',');
            while (it.next()) |name| {
                const app = for (self.apps) |handle| {
                    if (std.mem.eql(u8, handle, name)) break true;
                } else false;
                if (!app and !fold.hasParticipant(name)) {
                    try out.writer.print(" Nobody named {s} has joined or posted on this board, so it may go unread. Teammates:", .{name});
                    for (fold.peers) |peer| {
                        if (peer.active) try out.writer.print(" {s}", .{peer.name});
                    }
                    for (fold.unseated_posters) |poster| try out.writer.print(" {s}", .{poster.name});
                    try out.writer.writeByte('.');
                }
            }
        }
        if (try fold.siblingSummary(arena, self.peer, msg.reply_to)) |summary| try out.writer.print(" Thread: {s}.", .{summary});
        if (try fold.pendingSummary(arena, self.peer)) |summary| try out.writer.print(" Unread: {s}. Use board_read.", .{summary});
        return .{ .text = try out.toOwnedSlice() };
    }

    /// A tool call comes from the seat's own running turn, so what the
    /// preamble delivered is left out, and every body returned here is whole.
    pub fn read(self: SeatTools, arena: Allocator, args: ReadArgs) !ToolReply {
        const fold = try self.board.foldPeers(self.io, arena, self.gpa);
        const me = fold.seat(self.peer);
        var out: Io.Writer.Allocating = .init(arena);
        if (fold.corrupt) try out.writer.writeAll("Incomplete log. Some records could not be decoded. Check the agent version and restart older MCP servers.\n");
        var shown: std.ArrayList(u64) = .empty;
        defer if (me) |seat| if (shown.items.len != 0) {
            // The answer is already written; a board that cannot be appended to is not its failure.
            self.board.markSeen(self.io, self.gpa, self.peer, seat.joined_seq, shown.items) catch {};
        };

        if (args.history == true) {
            if (args.seqs != null or args.after != null or args.before == 0 or args.limit == 0) return usage("Use history:true with optional positive before and limit.");
            const view = try historyPage(arena, fold, self.board.name, args.before, args.limit orelse 12, null);
            try agent.codec.Toon(HistoryPage).encode(&out.writer, view);
            return .{ .text = try out.toOwnedSlice() };
        }
        if (args.before != null or args.limit != null or (args.after != null and args.seqs != null)) return usage("Use before and limit with history:true. Use seqs without after.");
        if (args.seqs) |wanted| {
            const lookup = try self.board.read(self.io, arena, self.gpa, .{ .seqs = wanted });
            for (lookup.records) |record| {
                if (record.body != .message) {
                    try out.writer.print("seq {d}: {t} by {s}", .{ record.seq, record.body, record.from });
                    if (record.body == .turn_started) if (record.body.turn_started.trigger) |trigger| try out.writer.print(" triggered by #{d}", .{trigger});
                    try out.writer.writeByte('\n');
                    continue;
                }
                try shown.append(arena, record.seq);
                try writeToolMessage(&out.writer, record, self.peer, fold);
            }
            for (wanted) |seq| {
                for (lookup.records) |r| {
                    if (r.seq == seq) break;
                } else try out.writer.print("seq {d}: absent.\n", .{seq});
            }
            return .{ .text = try out.toOwnedSlice() };
        }

        const seat = me orelse return .{ .text = "You hold no seat on this board, so nothing is addressed to you yet." };
        const after = args.after orelse 0;
        var left: usize = 0;
        for (try fold.unread(arena, seat, true)) |record| {
            if (record.seq <= after) continue;
            if (left != 0 or (shown.items.len != 0 and out.written().len + record.body.message.text.len > read_budget)) {
                left += 1;
                continue;
            }
            try writeToolMessage(&out.writer, record, self.peer, fold);
            try shown.append(arena, record.seq);
        }
        if (shown.items.len == 0) {
            try out.writer.writeAll("Nothing unread for you.");
            if (fold.messages.len != 0) try out.writer.print(" {d} messages in shared history. Call board_read(history:true).", .{fold.messages.len});
        } else if (left != 0) {
            try out.writer.print("{d} more unread for you. Call board_read again.", .{left});
        } else try out.writer.writeAll("That is everything unread for you.");
        return .{ .text = try out.toOwnedSlice() };
    }
};

pub fn writeToolMessage(writer: *Io.Writer, record: BoardRecord, me: []const u8, fold: FoldResult) !void {
    const message = record.body.message;
    try writer.print("seq {d} from {s} to {s} ({t}", .{ record.seq, record.from, if (message.named(me)) "you" else message.audience(), message.kind });
    if (message.cc) |cc| try writer.print(", cc {s}", .{if (message.copied(me)) "you (FYI)" else cc});
    if (message.reply_to) |reply| try writer.print(", reply to {d}", .{reply});
    try fold.writeLinks(writer, record.seq);
    try writer.print(")\n{s}\n\n", .{message.text});
}

const Preview = struct { seq: u64, from: []const u8, kind: MessageKind, preview: []const u8 };
pub const HistoryPage = struct {
    pub const json_schema = .{ .require_nullable_fields = false };
    board: []const u8,
    total: usize,
    incomplete: ?bool = null,
    messages: []const Preview,
    detail: ?[]const u8 = null,
    older: ?[]const u8 = null,
};

/// Page backwards over messages only. New appends cannot shift the next page.
pub fn historyPage(arena: Allocator, fold: FoldResult, name: []const u8, before: ?u64, limit: usize, cli: ?[]const u8) !HistoryPage {
    var end = fold.messages.len;
    if (before) |bound| while (end > 0 and fold.messages[end - 1].seq >= bound) {
        end -= 1;
    };
    const start = end -| limit;
    const rows = try arena.alloc(Preview, end - start);
    for (rows, fold.messages[start..end]) |*row, r| {
        const m = r.body.message;
        const preview = try text.previewLine(arena, m.text, 180);
        row.* = .{ .seq = r.seq, .from = r.from, .kind = m.kind, .preview = if (m.text.len > 180) try std.fmt.allocPrint(arena, "{s} ({d} bytes)", .{ preview, m.text.len }) else preview };
    }
    var page: HistoryPage = .{ .board = name, .total = fold.messages.len, .incomplete = if (fold.corrupt) true else null, .messages = rows };
    if (rows.len > 0) {
        page.detail = if (cli) |exe| try std.fmt.allocPrint(arena, "{s} board read --board {s} --seqs <seq>", .{ exe, name }) else "board_read(seqs:[<seq>]) for full text, replies or events";
        if (start > 0) page.older = if (cli) |exe| try std.fmt.allocPrint(arena, "{s} board read --board {s} --history --before {d} --limit {d}", .{ exe, name, rows[0].seq, limit }) else try std.fmt.allocPrint(arena, "board_read(history:true,before:{d},limit:{d})", .{ rows[0].seq, limit });
    }
    return page;
}
