//! Collective waits: who has answered a message, judged from the board alone.
//!
//! Nothing is stored for a wait. The question "has everyone answered #N" is
//! put to the log each time it changes, so a wait that is killed and started
//! again, or started long after the replies arrived, sees the same answer.
const std = @import("std");
const agent = @import("agent");
const Allocator = std.mem.Allocator;
const Board = agent.Board;

/// Where one expected sender stands on the message being answered.
pub const Outcome = enum {
    replied,
    /// Its turn is running now.
    running,
    /// Nothing shows it has had the message, or it is an interactive seat,
    /// which answers when its own session gets round to it.
    pending,
    /// A harness seat that has had the message, is in no turn and did not reply.
    silent,
    /// A turn tried to deliver the message and did not complete.
    failed,
    left,

    /// No reply can come from here unless someone acts.
    fn settled(self: Outcome) bool {
        return switch (self) {
            .replied, .silent, .failed, .left => true,
            .running, .pending => false,
        };
    }
};

pub const Row = struct {
    peer: []const u8,
    outcome: Outcome,
    /// The reply, when there is one.
    seq: ?u64 = null,
};

pub const Ask = struct {
    reply_to: u64,
    /// Comma-separated senders that must each reply. Null takes the
    /// message's own primary recipients.
    all_of: ?[]const u8 = null,
    kind: ?Board.MessageKind = null,
    /// The waiter. Its own replies answer nothing when any one reply will do.
    self_name: ?[]const u8 = null,
};

pub const State = enum {
    /// Every expected reply is on the board.
    complete,
    waiting,
    /// Replies are missing and every sender still owing one is silent,
    /// failed or gone.
    unanswered,
};

pub const Settlement = struct {
    state: State,
    /// One per expected sender, in the order they were named. Empty when the
    /// message named nobody, so that any one reply answers it.
    rows: []const Row,
    /// The replies that count, oldest first.
    replies: []const Board.BoardRecord,

    pub fn replied(self: Settlement) usize {
        var n: usize = 0;
        for (self.rows) |row| {
            if (row.outcome == .replied) n += 1;
        }
        return n;
    }
};

fn named(names: []const []const u8, name: []const u8) bool {
    for (names) |each| {
        if (std.mem.eql(u8, each, name)) return true;
    }
    return false;
}

/// Null when `ask.reply_to` is not a message on the board. `busy` names the
/// seats whose turn is alive right now, which only the caller can know: the
/// log records that a turn started, not that its session still runs.
pub fn settle(arena: Allocator, fold: Board.FoldResult, ask: Ask, busy: []const []const u8) !?Settlement {
    const parent: Board.Message = for (fold.messages) |record| {
        if (record.seq == ask.reply_to) break record.body.message;
    } else return null;

    var replies: std.ArrayList(Board.BoardRecord) = .empty;
    for (fold.messages) |record| {
        const message = record.body.message;
        if (message.reply_to != ask.reply_to) continue;
        // A request for clarification interrupts a waiter. It is not the answer.
        if (message.kind == .question and ask.kind != .question) continue;
        if (ask.kind) |kind| if (message.kind != kind) continue;
        try replies.append(arena, record);
    }

    // A message filed to the log, or sent to everyone, names nobody to count.
    const expected = ask.all_of orelse if (parent.routing == .log) null else parent.to;
    const list = expected orelse {
        var counted: std.ArrayList(Board.BoardRecord) = .empty;
        for (replies.items) |record| {
            if (ask.self_name) |me| if (std.mem.eql(u8, record.from, me)) continue;
            try counted.append(arena, record);
        }
        return .{
            .state = if (counted.items.len == 0) .waiting else .complete,
            .rows = &.{},
            .replies = counted.items,
        };
    };

    var rows: std.ArrayList(Row) = .empty;
    var counted: std.ArrayList(Board.BoardRecord) = .empty;
    var missing = false;
    var open = false;
    var names = std.mem.splitScalar(u8, list, ',');
    while (names.next()) |name| {
        // Keep corrections, even after a previous answer has been read.
        var latest: ?u64 = null;
        for (replies.items) |record| {
            if (!std.mem.eql(u8, record.from, name)) continue;
            try counted.append(arena, record);
            latest = record.seq;
        }
        if (latest) |seq| {
            try rows.append(arena, .{ .peer = name, .outcome = .replied, .seq = seq });
            continue;
        }
        const outcome = standing(fold, name, ask.reply_to, named(busy, name));
        missing = true;
        if (!outcome.settled()) open = true;
        try rows.append(arena, .{ .peer = name, .outcome = outcome });
    }
    std.mem.sort(Board.BoardRecord, counted.items, {}, struct {
        fn older(_: void, a: Board.BoardRecord, b: Board.BoardRecord) bool {
            return a.seq < b.seq;
        }
    }.older);
    return .{
        .state = if (!missing) .complete else if (open) .waiting else .unanswered,
        .rows = rows.items,
        .replies = counted.items,
    };
}

/// Where a sender that has not replied to `seq` stands.
fn standing(fold: Board.FoldResult, name: []const u8, seq: u64, busy: bool) Outcome {
    const seat = fold.seat(name) orelse {
        for (fold.peers) |peer| {
            if (std.mem.eql(u8, peer.name, name)) return .left;
        }
        // Never seated. A name can still post without a seat.
        return .pending;
    };
    if (seat.harness == null) return .pending;
    if (busy) return .running;
    // The log shows a turn that never finished and whose session is not alive.
    if (seat.active_run_id != null or seat.isHeld(seq)) return .failed;
    return if (seat.hasSeen(seq)) .silent else .pending;
}

const Io = std.Io;
const inspect = @import("inspect.zig");
const runner = @import("runner.zig");
pub const WaitEnd = enum { complete, timed_out, unanswered, question, idle, stopped };

pub const Options = struct {
    ask: Ask,
    joined_seq: ?u64,
    filter: Board.ReadFilter,
    until_idle: bool,
    timeout: ?Io.Duration,
    cancel: ?*const agent.Cancel = null,
};

pub const Result = struct {
    end: WaitEnd,
    start_head: u64,
};

/// The seats whose turn is alive now. The log only says a turn started.
pub fn busySeats(io: Io, arena: Allocator, gpa: Allocator, state: []const u8, fold: agent.Board.FoldResult) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (fold.peers) |peer| {
        const harness = peer.harness orelse continue;
        if (!peer.active) continue;
        if ((inspect.sessionStatus(io, gpa, state, harness.session_id) catch null) == .running) try out.append(arena, peer.name);
    }
    return out.items;
}

/// A live runner that is not paused has mail it would start a turn for.
fn turnDue(io: Io, arena: Allocator, gpa: Allocator, state: []const u8, board: agent.Board.Board, fold: agent.Board.FoldResult) !bool {
    const info = (try runner.probe(io, arena, board)) orelse return false;
    if (info.withUsage(fold).paused) return false;
    for (fold.peers) |peer| {
        const harness = peer.harness orelse continue;
        const seat_state: runner.SeatState = switch ((inspect.sessionStatus(io, gpa, state, harness.session_id) catch null) orelse .closed) {
            .idle => .free,
            .running => .busy,
            .interrupted => .dead,
            .closed => .closed,
        };
        if (runner.judge(fold, peer, seat_state) == .wake) return true;
    }
    return false;
}

/// Questions put to the waiting seat after `seq` that it has yet to see. A
/// peer that asks one is waiting too, so a reply wait must not sleep on it.
pub fn questionsFor(arena: Allocator, fold: agent.Board.FoldResult, seat: agent.Board.PeerSnapshot, seq: u64, kind: ?agent.Board.MessageKind) ![]const agent.Board.BoardRecord {
    var out: std.ArrayList(agent.Board.BoardRecord) = .empty;
    for (fold.messages) |record| {
        const message = record.body.message;
        if (record.seq <= seq or message.kind != .question or (kind == .question and message.reply_to == seq)) continue;
        if (message.named(seat.name) and seat.owes(record, false)) try out.append(arena, record);
    }
    return out.items;
}

/// The CLI and interactive MCP use the same conditions. Only the caller
/// that prints the result records receipts, fenced to the original seat.
pub fn wait(io: Io, gpa: Allocator, state: []const u8, board: Board.Board, options: Options) !Result {
    // A turn that dies appends nothing, so the board is looked at this often
    // even when its log stands still.
    const look: Io.Duration = .fromSeconds(2);
    const deadline: ?Io.Clock.Timestamp = if (options.timeout) |timeout| .fromNow(io, .{ .raw = timeout, .clock = .awake }) else null;
    const ask = options.ask;
    var filter = options.filter;
    var start_head: ?u64 = null;
    // An ending read off a board at rest is believed once it has held for a
    // whole look: a turn is recorded as started a moment before its session runs.
    var suspect: ?WaitEnd = null;
    var still = false;
    const end: WaitEnd = while (true) {
        var pass_state: std.heap.ArenaAllocator = .init(gpa);
        defer pass_state.deinit();
        const pass = pass_state.allocator();
        const fold = try board.foldPeers(io, pass, gpa);
        if (start_head == null) start_head = fold.head_seq;
        const busy = try busySeats(io, pass, gpa, state, fold);
        // The seat that began the wait, not a later holder of its name.
        const seat: ?agent.Board.PeerSnapshot = if (ask.self_name) |name| fold.seat(name) else null;
        if (options.joined_seq) |joined| if (seat == null or seat.?.joined_seq != joined) return error.SeatChanged;

        var early: ?WaitEnd = null;
        if (ask.reply_to != 0) {
            const seq = ask.reply_to;
            const settlement = (try settle(pass, fold, ask, busy)) orelse return error.UnknownMessage;
            if (seat) |held| if ((try questionsFor(pass, fold, held, seq, ask.kind)).len != 0) break .question;
            if (settlement.state == .complete) break .complete;
            if (settlement.state == .unanswered) early = .unanswered;
        } else {
            filter.during_turn = filter.unread and named(busy, ask.self_name orelse "");
            if ((try board.read(io, pass, gpa, filter)).records.len != 0) break .complete;
        }
        if (early == null and options.until_idle and busy.len == 0 and !(try turnDue(io, pass, gpa, state, board, fold))) early = .idle;
        if (early) |ending| if (still and suspect == ending) break ending;
        suspect = early;

        var slice = look;
        if (deadline) |at| {
            const remaining = at.durationFromNow(io).raw;
            if (remaining.nanoseconds <= 0) break .timed_out;
            slice.nanoseconds = @min(slice.nanoseconds, remaining.nanoseconds);
        }
        const change = board.wait(io, pass, gpa, .{
            .filter = .{ .after = fold.head_seq, .all_events = true },
            .timeout = slice,
        }, options.cancel) catch |err| switch (err) {
            error.Cancelled => break .stopped,
            else => return err,
        };
        still = change.timed_out and slice.nanoseconds == look.nanoseconds;
    };

    return .{ .end = end, .start_head = start_head.? };
}

const testing = std.testing;

fn msg(seq: u64, from: []const u8, to: ?[]const u8, reply_to: ?u64, kind: Board.MessageKind) Board.BoardRecord {
    return .{ .seq = seq, .ts_ms = 1, .from = from, .body = .{ .message = .{ .to = to, .routing = .explicit, .kind = kind, .reply_to = reply_to, .text = "t" } } };
}

fn harnessSeat(name: []const u8) Board.PeerSnapshot {
    return .{ .name = name, .active = true, .joined_seq = 1, .harness = .{ .session_id = "s", .provider = "claude" }, .workdir = "/" };
}

test "a reply wait counts each named recipient, and tells silence from a turn still to come" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const amy = harnessSeat("amy");
    var bob = harnessSeat("bob");
    const cat: Board.PeerSnapshot = .{ .name = "cat", .active = true, .joined_seq = 1, .workdir = "/" };
    const records = [_]Board.BoardRecord{
        msg(5, "lead", "amy,bob,cat", null, .question),
        msg(6, "amy", "lead", 5, .answer),
        msg(7, "bob", "lead", null, .note),
    };

    // bob has not had #5 yet: nothing says he will stay quiet.
    var fold: Board.FoldResult = .{ .peers = &.{ amy, bob, cat }, .messages = &records, .head_seq = 7 };
    var got = (try settle(arena, fold, .{ .reply_to = 5 }, &.{})).?;
    try testing.expectEqual(State.waiting, got.state);
    try testing.expectEqual(@as(usize, 1), got.replied());
    try testing.expectEqual(@as(?u64, 6), got.rows[0].seq);
    try testing.expectEqual(Outcome.pending, got.rows[1].outcome);
    try testing.expectEqual(Outcome.pending, got.rows[2].outcome);

    // bob is working on it.
    got = (try settle(arena, fold, .{ .reply_to = 5 }, &.{"bob"})).?;
    try testing.expectEqual(Outcome.running, got.rows[1].outcome);

    // bob has seen #5 and his turn is over. cat, at a keyboard, may still answer.
    bob.seen = &.{5};
    fold.peers = &.{ amy, bob, cat };
    got = (try settle(arena, fold, .{ .reply_to = 5 }, &.{})).?;
    try testing.expectEqual(Outcome.silent, got.rows[1].outcome);
    try testing.expectEqual(State.waiting, got.state);

    // Asking only the harness seats, nothing more can come.
    got = (try settle(arena, fold, .{ .reply_to = 5, .all_of = "amy,bob" }, &.{})).?;
    try testing.expectEqual(State.unanswered, got.state);

    // A reply of another kind is not the review that was asked for.
    got = (try settle(arena, fold, .{ .reply_to = 5, .all_of = "amy", .kind = .review }, &.{})).?;
    try testing.expectEqual(State.waiting, got.state);

    try testing.expectEqual(@as(?Settlement, null), try settle(arena, fold, .{ .reply_to = 4 }, &.{}));
}

test "a broadcast is answered by any one reply that is not the waiter's own" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const records = [_]Board.BoardRecord{
        msg(2, "lead", null, null, .question),
        msg(3, "lead", null, 2, .note),
    };
    var fold: Board.FoldResult = .{ .peers = &.{}, .messages = &records, .head_seq = 3 };
    var got = (try settle(arena, fold, .{ .reply_to = 2, .self_name = "lead" }, &.{})).?;
    try testing.expectEqual(State.waiting, got.state);

    const more = records ++ [_]Board.BoardRecord{msg(4, "amy", "lead", 2, .answer)};
    fold.messages = &more;
    got = (try settle(arena, fold, .{ .reply_to = 2, .self_name = "lead" }, &.{})).?;
    try testing.expectEqual(State.complete, got.state);
    try testing.expectEqual(@as(u64, 4), got.replies[0].seq);
}

test "a clarification is not an answer and a second answer supersedes the first without hiding it" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const records = [_]Board.BoardRecord{
        msg(3, "lead", "qa", null, .brief),
        msg(4, "qa", "lead", 3, .question),
        msg(5, "qa", "lead", 3, .review),
        msg(6, "qa", "lead", 3, .review),
    };
    var fold: Board.FoldResult = .{ .peers = &.{}, .messages = records[0..2], .head_seq = 4 };
    try testing.expectEqual(State.waiting, (try settle(arena.allocator(), fold, .{ .reply_to = 3 }, &.{})).?.state);
    fold.messages = &records;
    fold.head_seq = 6;
    const result = (try settle(arena.allocator(), fold, .{ .reply_to = 3 }, &.{})).?;
    try testing.expectEqual(State.complete, result.state);
    try testing.expectEqual(@as(usize, 2), result.replies.len);
    try testing.expectEqual(@as(?u64, 6), result.rows[0].seq);
}
