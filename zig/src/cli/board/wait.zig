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
    /// The runner reported that it cannot wake this seat.
    blocked,
    /// The runner holds the message back until its turn budget is renewed.
    paused,
    /// It left, or the board was closed before it replied.
    left,

    /// No reply can come from here unless someone acts.
    fn settled(self: Outcome) bool {
        return switch (self) {
            .replied, .silent, .failed, .blocked, .paused, .left => true,
            .running, .pending => false,
        };
    }
};

pub const Row = struct {
    peer: []const u8,
    outcome: Outcome,
    /// The latest reply that counts, when there is one.
    seq: ?u64 = null,
    /// A message from this peer that reads like the answer and does not
    /// count: it is not linked to the request, or it went past the asker.
    unlinked: ?u64 = null,
    /// Delivered on this thread but not the requested kind. Keep it unread.
    wrong_kind: ?Board.MessageKind = null,
    wrong_seq: ?u64 = null,
};

pub const Ask = struct {
    reply_to: u64,
    /// Comma-separated senders that must each reply. Null takes what the
    /// request saved, and then its own primary recipients.
    all_of: ?[]const u8 = null,
    /// Null takes the kind the request said it expects, if it said.
    kind: ?Board.MessageKind = null,
    /// The waiter. Its own replies answer nothing when any one reply will do.
    self_name: ?[]const u8 = null,
};

/// What only a running process can know: the log records that a turn
/// started and that a runner once spoke, not that either is still there.
pub const Live = struct {
    /// Seats whose turn is alive right now.
    busy: []const []const u8 = &.{},
    /// A live runner is holding mail back for want of turn budget.
    paused: bool = false,
};

pub const State = enum {
    /// Every expected reply is on the board.
    complete,
    waiting,
    /// Replies are missing and no sender still owing one can send it
    /// unless someone acts.
    unanswered,
};

pub const Settlement = struct {
    /// A saved collection returns all its answers on every resume.
    saved: bool,
    state: State,
    /// The kind of reply that was counted, when one was asked for.
    kind: ?Board.MessageKind = null,
    /// One per expected sender, in the order they were named. Empty when the
    /// message named nobody, so that any one reply answers it.
    rows: []const Row,
    /// The replies that count, oldest first. A correction follows what it corrects.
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

const Weight = enum { counts, candidate, wrong_kind, neither };

/// Whether `record` answers `request`. A reply counts only when it is linked
/// to the request and delivered to whoever asked.
fn weigh(request: Board.BoardRecord, kind: ?Board.MessageKind, record: Board.BoardRecord) Weight {
    const message = record.body.message;
    if (record.seq <= request.seq or std.mem.eql(u8, record.from, Board.runner_name)) return .neither;
    // A request for clarification interrupts a waiter. It is not the answer.
    if (message.kind == .question and kind != .question) return .neither;
    const matches = kind == null or message.kind == kind.?;
    const direct = message.named(request.from) or message.copied(request.from);
    if (message.reply_to == request.seq) {
        const reaches = direct or (message.to == null and message.routing != .log);
        if (!matches) return if (reaches) .wrong_kind else .neither;
        return if (reaches) .counts else .candidate;
    }
    // Without a link, only a message of the kind asked for and sent to the
    // asker is worth pointing at.
    return if (message.reply_to == null and kind != null and matches and direct) .candidate else .neither;
}

/// Null when `ask.reply_to` is not a message on the board.
pub fn settle(arena: Allocator, fold: Board.FoldResult, ask: Ask, live: Live) !?Settlement {
    const request: Board.BoardRecord = for (fold.messages) |record| {
        if (record.seq == ask.reply_to) break record;
    } else return null;
    const parent = request.body.message;
    const kind = ask.kind orelse parent.expect;
    // A close ends the request. After a reopen a seat may reuse a name, and
    // whoever holds it then was never asked.
    const through: ?u64 = for (fold.boundaries) |seq| {
        if (seq > request.seq) break seq;
    } else null;

    var expected: std.ArrayList([]const u8) = .empty;
    if (ask.all_of) |list| {
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |name| try expected.append(arena, name);
    } else if (parent.respondents) |saved| {
        try expected.appendSlice(arena, saved);
    } else if (parent.routing != .log) if (parent.to) |list| {
        var it = std.mem.splitScalar(u8, list, ',');
        while (it.next()) |name| try expected.append(arena, name);
    };

    var counted: std.ArrayList(Board.BoardRecord) = .empty;
    // A message filed to the log, or sent to everyone, names nobody to count.
    if (expected.items.len == 0) {
        for (fold.messages) |record| {
            if (through) |seq| if (record.seq > seq) break;
            if (ask.self_name) |me| if (std.mem.eql(u8, record.from, me)) continue;
            if (weigh(request, kind, record) == .counts) try counted.append(arena, record);
        }
        return .{
            .saved = parent.expect != null,
            .state = if (counted.items.len != 0) .complete else if (through != null) .unanswered else .waiting,
            .kind = kind,
            .rows = &.{},
            .replies = counted.items,
        };
    }

    var rows: std.ArrayList(Row) = .empty;
    var missing = false;
    var open = false;
    for (expected.items) |name| {
        var row: Row = .{ .peer = name, .outcome = .pending };
        for (fold.messages) |record| {
            if (through) |seq| if (record.seq > seq) break;
            if (!std.mem.eql(u8, record.from, name)) continue;
            switch (weigh(request, kind, record)) {
                // Every counted reply is kept, so a correction is shown
                // beside the answer it replaces. The row names the latest.
                .counts => {
                    try counted.append(arena, record);
                    row.outcome = .replied;
                    row.seq = record.seq;
                },
                .candidate => row.unlinked = record.seq,
                .wrong_kind => {
                    row.wrong_kind = record.body.message.kind;
                    row.wrong_seq = record.seq;
                },
                .neither => {},
            }
        }
        if (row.outcome == .replied) {
            row.unlinked = null;
            row.wrong_kind = null;
            row.wrong_seq = null;
        } else {
            row.outcome = if (through != null) .left else standing(fold, name, request.seq, live);
            missing = true;
            if (!row.outcome.settled()) open = true;
        }
        try rows.append(arena, row);
    }
    std.mem.sort(Board.BoardRecord, counted.items, {}, struct {
        fn older(_: void, a: Board.BoardRecord, b: Board.BoardRecord) bool {
            return a.seq < b.seq;
        }
    }.older);
    return .{
        .saved = parent.expect != null,
        .state = if (!missing) .complete else if (open) .waiting else .unanswered,
        .kind = kind,
        .rows = rows.items,
        .replies = counted.items,
    };
}

/// Where a sender that has not replied to `seq` stands.
fn standing(fold: Board.FoldResult, name: []const u8, seq: u64, live: Live) Outcome {
    const seat = fold.seat(name) orelse {
        for (fold.peers) |peer| {
            if (std.mem.eql(u8, peer.name, name)) return .left;
        }
        // Never seated. A name can still post without a seat.
        return .pending;
    };
    if (seat.harness == null) return .pending;
    if (named(live.busy, name)) return .running;
    // The log shows a turn that never finished and whose session is not alive.
    if (seat.active_run_id != null or seat.isHeld(seq)) return .failed;
    if (seat.hasSeen(seq)) return .silent;
    for (fold.messages) |record| {
        if (record.seq <= seq or !std.mem.eql(u8, record.from, Board.runner_name)) continue;
        if (std.mem.eql(u8, record.body.message.blocked_peer orelse "", name)) return .blocked;
    }
    return if (live.paused) .paused else .pending;
}

const Io = std.Io;
const inspect = @import("../inspect.zig");
const runner = @import("runner.zig");
pub const WaitEnd = enum { complete, timed_out, unanswered, question, idle, stopped, no_runner };

pub const Options = struct {
    ask: Ask,
    joined_seq: ?u64,
    filter: Board.ReadFilter,
    until_idle: bool,
    /// Only a new post with the implicit wait should suggest starting a runner.
    stop_if_undelivered: bool = false,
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

/// What a settlement needs to know about the processes behind the board.
pub fn liveNow(io: Io, arena: Allocator, gpa: Allocator, state: []const u8, board: Board.Board, fold: Board.FoldResult) !Live {
    return .{
        .busy = try busySeats(io, arena, gpa, state, fold),
        .paused = if (try runner.probe(io, arena, board)) |info| info.withUsage(fold).paused else false,
    };
}

/// Some seat has mail a runner would start a turn for.
fn turnDue(io: Io, gpa: Allocator, state: []const u8, fold: agent.Board.FoldResult) bool {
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
        // A log that cannot be read whole cannot be judged.
        if (fold.corrupt) return error.IncompleteLog;
        if (fold.archived and ask.reply_to == 0) return error.BoardClosed;
        if (start_head == null) start_head = fold.head_seq;
        const has_runner = (try runner.probe(io, pass, board)) != null;
        const live = try liveNow(io, pass, gpa, state, board, fold);
        const busy = live.busy;
        // The seat that began the wait, not a later holder of its name.
        const seat: ?agent.Board.PeerSnapshot = if (ask.self_name) |name| fold.seat(name) else null;
        if (options.joined_seq) |joined| if (seat == null or seat.?.joined_seq != joined) return error.SeatChanged;

        var early: ?WaitEnd = null;
        if (ask.reply_to != 0) {
            const seq = ask.reply_to;
            const settlement = (try settle(pass, fold, ask, live)) orelse return error.UnknownMessage;
            if (seat) |held| if ((try questionsFor(pass, fold, held, seq, settlement.kind)).len != 0) break .question;
            if (settlement.state == .complete) break .complete;
            if (settlement.state == .unanswered) early = .unanswered;
            if (options.stop_if_undelivered and !has_runner) {
                for (settlement.rows) |row| {
                    if (row.outcome != .pending) continue;
                    const recipient = fold.seat(row.peer) orelse continue;
                    if (recipient.harness != null) {
                        early = .no_runner;
                        break;
                    }
                }
            }
        } else {
            filter.during_turn = filter.unread and named(busy, ask.self_name orelse "");
            if ((try board.read(io, pass, gpa, filter)).records.len != 0) break .complete;
        }
        if (early == null and options.until_idle and busy.len == 0 and !(has_runner and !live.paused and turnDue(io, gpa, state, fold))) early = .idle;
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
    var got = (try settle(arena, fold, .{ .reply_to = 5 }, .{})).?;
    try testing.expectEqual(State.waiting, got.state);
    try testing.expectEqual(@as(usize, 1), got.replied());
    try testing.expectEqual(@as(?u64, 6), got.rows[0].seq);
    try testing.expectEqual(Outcome.pending, got.rows[1].outcome);
    try testing.expectEqual(Outcome.pending, got.rows[2].outcome);

    // bob is working on it.
    got = (try settle(arena, fold, .{ .reply_to = 5 }, .{ .busy = &.{"bob"} })).?;
    try testing.expectEqual(Outcome.running, got.rows[1].outcome);

    // bob has seen #5 and his turn is over. cat, at a keyboard, may still answer.
    bob.seen = &.{5};
    fold.peers = &.{ amy, bob, cat };
    got = (try settle(arena, fold, .{ .reply_to = 5 }, .{})).?;
    try testing.expectEqual(Outcome.silent, got.rows[1].outcome);
    try testing.expectEqual(State.waiting, got.state);

    // Asking only the harness seats, nothing more can come.
    got = (try settle(arena, fold, .{ .reply_to = 5, .all_of = "amy,bob" }, .{})).?;
    try testing.expectEqual(State.unanswered, got.state);

    // A reply of another kind is not the review that was asked for.
    got = (try settle(arena, fold, .{ .reply_to = 5, .all_of = "amy", .kind = .review }, .{})).?;
    try testing.expectEqual(State.waiting, got.state);

    try testing.expectEqual(@as(?Settlement, null), try settle(arena, fold, .{ .reply_to = 4 }, .{}));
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
    var got = (try settle(arena, fold, .{ .reply_to = 2, .self_name = "lead" }, .{})).?;
    try testing.expectEqual(State.waiting, got.state);

    const more = records ++ [_]Board.BoardRecord{msg(4, "amy", "lead", 2, .answer)};
    fold.messages = &more;
    got = (try settle(arena, fold, .{ .reply_to = 2, .self_name = "lead" }, .{})).?;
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
    try testing.expectEqual(State.waiting, (try settle(arena.allocator(), fold, .{ .reply_to = 3 }, .{})).?.state);
    fold.messages = &records;
    fold.head_seq = 6;
    const result = (try settle(arena.allocator(), fold, .{ .reply_to = 3 }, .{})).?;
    try testing.expectEqual(State.complete, result.state);
    try testing.expectEqual(@as(usize, 2), result.replies.len);
    try testing.expectEqual(@as(?u64, 6), result.rows[0].seq);
}

test "a saved request, a misaddressed reply, an unlinked one and a close" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var request = msg(3, "lead", null, null, .brief);
    request.body.message.expect = .review;
    request.body.message.respondents = &.{ "amy", "bob", "cat" };
    var notice = msg(9, Board.runner_name, null, 3, .note);
    notice.body.message.routing = .log;
    notice.body.message.blocked_peer = "cat";
    const records = [_]Board.BoardRecord{
        request,
        // Linked, but sent past the asker.
        msg(4, "amy", "bob", 3, .review),
        // The right kind to the asker, with no link.
        msg(5, "bob", "lead", null, .review),
        // Linked and delivered, but not the review that was asked for.
        msg(6, "bob", "lead", 3, .done),
        notice,
    };
    const seats = [_]Board.PeerSnapshot{ harnessSeat("amy"), harnessSeat("bob"), harnessSeat("cat"), harnessSeat("dan") };
    var fold: Board.FoldResult = .{ .peers = &seats, .messages = &records, .head_seq = 9 };
    var got = (try settle(arena, fold, .{ .reply_to = 3 }, .{ .paused = true })).?;
    try testing.expectEqual(State.unanswered, got.state);
    try testing.expectEqual(@as(?Board.MessageKind, .review), got.kind);
    try testing.expectEqual(@as(usize, 0), got.replies.len);
    try testing.expectEqual(@as(?u64, 4), got.rows[0].unlinked);
    try testing.expectEqual(Outcome.paused, got.rows[0].outcome);
    try testing.expectEqual(@as(?u64, 5), got.rows[1].unlinked);
    try testing.expect(got.saved);
    try testing.expectEqual(@as(?u64, 6), got.rows[1].wrong_seq);
    try testing.expectEqual(@as(?Board.MessageKind, .done), got.rows[1].wrong_kind);
    try testing.expectEqual(Outcome.blocked, got.rows[2].outcome);
    // Without a pause the unseen brief is simply still to come.
    got = (try settle(arena, fold, .{ .reply_to = 3 }, .{})).?;
    try testing.expectEqual(State.waiting, got.state);

    // amy's proper review counts. One posted after the board was closed and
    // reopened is another generation's, whoever holds the name.
    const later = records ++ [_]Board.BoardRecord{
        msg(10, "amy", "lead", 3, .review),
        msg(12, "bob", "lead", 3, .review),
    };
    fold.messages = &later;
    fold.boundaries = &.{11};
    got = (try settle(arena, fold, .{ .reply_to = 3 }, .{})).?;
    try testing.expectEqual(State.unanswered, got.state);
    try testing.expectEqual(@as(?u64, 10), got.rows[0].seq);
    try testing.expectEqual(@as(?u64, null), got.rows[0].unlinked);
    try testing.expectEqual(Outcome.left, got.rows[1].outcome);
    try testing.expectEqual(Outcome.left, got.rows[2].outcome);
}

// ---------------------------------------------------------------------------
// CLI collective wait rendering and execution
// ---------------------------------------------------------------------------

const store = @import("../store.zig");
const output_mod = @import("../output.zig");
const board_args = @import("args.zig");
const board_views = @import("views.zig");
const board_status = @import("status.zig");
const Output = output_mod.Output;
const toonLine = output_mod.toonLine;
const isBrokenPipe = output_mod.isBrokenPipe;
const writeBoardUsageError = board_args.writeBoardUsageError;
const BoardCommand = board_args.BoardCommand;
const Caller = board_views.Caller;
const boardScene = board_views.boardScene;
const writeRecords = board_views.writeRecords;
const writeDetailRecord = board_views.writeDetailRecord;
const buildBoardMessageRow = board_views.buildBoardMessageRow;
const writeBoardWaitTimeout = board_views.writeBoardWaitTimeout;
const writePeerLine = board_status.writePeerLine;
const formatFilterFlags = board_views.formatFilterFlags;
const formatAfterFlag = board_views.formatAfterFlag;
const eql = std.mem.eql;

pub const BoardWaitToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    wait: []const u8,
    board: []const u8,
    reply_to: ?u64 = null,
    replies: ?[]const Row = null,
    /// Turns that ended while the wait ran.
    finished: ?[]const u8 = null,
    runner: ?[]const u8 = null,
    help: ?[]const u8 = null,
};

pub const BoardWaitNotice = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    type: []const u8 = "wait",
    result: WaitEnd,
    help: ?[]const u8 = null,
    reply_to: ?u64 = null,
    replies: ?[]const Row = null,
};

/// `board wait --reply-to` and `--until-idle`: waits that judge where the
/// board stands instead of matching one message. Prints its own result.
/// Every ending but `.complete` means what was waited for did not come.
pub fn boardWaitCollective(
    io: Io,
    arena: Allocator,
    gpa: Allocator,
    writer: *Io.Writer,
    state: []const u8,
    cli: []const u8,
    board: agent.Board.Board,
    cmd: BoardCommand,
    wanted: agent.Board.ReadFilter,
    caller: Caller,
    waiting_seat: ?u64,
    json: bool,
    cancel: *const agent.Cancel,
) !WaitEnd {
    const ask: Ask = .{ .reply_to = cmd.reply_to orelse 0, .all_of = cmd.all_of, .kind = cmd.filter.kind, .self_name = caller.name };
    var filter = wanted;
    const waited = wait(io, gpa, state, board, .{
        .ask = ask,
        .filter = wanted,
        .joined_seq = waiting_seat,
        .until_idle = cmd.until_idle,
        .timeout = if (cmd.verb == .post) cmd.timeout orelse .fromSeconds(300) else cmd.timeout,
        .stop_if_undelivered = cmd.verb == .post and cmd.timeout == null,
        .cancel = cancel,
    }) catch |err| switch (err) {
        error.UnknownMessage => {
            const err_msg = try std.fmt.allocPrint(arena, "#{d} is not a message on board {s}", .{ cmd.reply_to.?, board.name });
            try writeBoardUsageError(writer, json, err_msg, "wait on the sequence number printed by board post");
            return error.BoardUsage;
        },
        error.SeatChanged => {
            try writeBoardUsageError(writer, json, "your seat changed while waiting", "check board status before waiting again");
            return error.BoardUsage;
        },
        else => return err,
    };
    const end = waited.end;
    // Taken after the wait, so the seat is the one the reader acts as.
    const scene = try boardScene(io, arena, gpa, state, board, caller);
    const fold = scene.fold;
    if (cmd.reply_to == null and end == .complete) {
        filter.during_turn = filter.unread and scene.running;
        const result = try board.read(io, arena, gpa, filter);
        try writeRecords(arena, writer, board.name, cli, filter, result, json, true, scene);
        if (waiting_seat) |joined_seq| scene.markDelivered(io, gpa, arena, board, joined_seq, result.records, true);
        return end;
    }

    var doc: BoardWaitToon = .{ .wait = "", .board = board.name, .reply_to = cmd.reply_to };
    var shown: std.ArrayList(agent.Board.BoardRecord) = .empty;
    var tally: []const u8 = "0 matching messages arrived";
    var flags: Io.Writer.Allocating = .init(arena);
    if (scene.self_name) |name| try flags.writer.print(" --as {s}", .{name});
    const identity = try arena.dupe(u8, flags.written());
    var question_seq: ?u64 = null;
    if (cmd.reply_to) |seq| {
        const settlement = (try settle(arena, fold, ask, try liveNow(io, arena, gpa, state, board, fold))).?;
        if (settlement.rows.len != 0) doc.replies = settlement.rows;
        tally = if (settlement.rows.len != 0)
            try std.fmt.allocPrint(arena, "{d} of {d} replied to #{d}", .{ settlement.replied(), settlement.rows.len, seq })
        else
            try std.fmt.allocPrint(arena, "{d} {s} to #{d}", .{ settlement.replies.len, if (settlement.replies.len == 1) "reply" else "replies", seq });
        // Saved collections must stand alone, even after a partial read.
        for (settlement.replies) |record| {
            if (scene.seat) |held| if (!settlement.saved and !cmd.full and scene.reader and held.hasSeen(record.seq)) continue;
            try shown.append(arena, record);
        }
        if (scene.seat) |held| {
            const questions = try questionsFor(arena, fold, held, seq, settlement.kind);
            if (questions.len != 0) question_seq = questions[0].seq;
            try shown.appendSlice(arena, questions);
        }
        try flags.writer.print(" --reply-to {d}", .{seq});
        if (cmd.all_of) |list| try flags.writer.print(" --all-of {s}", .{list});
        if (cmd.filter.kind) |kind| try flags.writer.print(" --kind {t}", .{kind});
    } else {
        try flags.writer.writeAll(try formatFilterFlags(arena, null, filter, null, false));
        if (!filter.unread) try flags.writer.print(" --after {d}", .{fold.head_seq});
    }
    if (cmd.until_idle) try flags.writer.writeAll(" --until-idle");
    if (cmd.full) try flags.writer.writeAll(" --full");
    if (json) try flags.writer.writeAll(" --json");
    const again = try std.fmt.allocPrint(arena, "`{s} board wait --board {s}{s} --timeout 5m`", .{ cli, board.name, flags.written() });

    doc.wait = switch (end) {
        .complete => tally,
        .no_runner => try std.fmt.allocPrint(arena, "no runner to deliver the request ({s})", .{tally}),
        .timed_out => try std.fmt.allocPrint(arena, "timed out ({s})", .{tally}),
        .stopped => try std.fmt.allocPrint(arena, "stopped ({s})", .{tally}),
        .unanswered => try std.fmt.allocPrint(arena, "unanswered ({s}; no turn is left that could send the rest)", .{tally}),
        .question => try std.fmt.allocPrint(arena, "interrupted by a question for you ({s})", .{tally}),
        .idle => try std.fmt.allocPrint(arena, "idle ({s}; no turn is running and none is due)", .{tally}),
    };
    doc.help = switch (end) {
        .complete => null,
        .no_runner => try std.fmt.allocPrint(arena, "Have the operator start `{s} board run --board {s} --detach` or deliver a manual turn, then run {s}", .{ cli, board.name, again }),
        .timed_out, .stopped => try std.fmt.allocPrint(arena, "run {s} to keep waiting", .{again}),
        .unanswered => try std.fmt.allocPrint(arena, "Ask the missing peer with `{s} board post --board {s}{s} --to <peer> --reply-to {d} '<message>'`, then run {s}", .{ cli, board.name, identity, cmd.reply_to.?, again }),
        .question => if (question_seq) |q| try std.fmt.allocPrint(arena, "answer with `{s} board post --board {s}{s} --kind answer --reply-to {d} '<message>'`, then run {s}", .{ cli, board.name, identity, q, again }) else again,
        .idle => try std.fmt.allocPrint(arena, "Interactive peers can still reply. Check the results or run {s} to wait again", .{again}),
    };
    if (end == .unanswered and cmd.reply_to.? <= fold.history_through) {
        doc.help = "This request ended when the board closed. Start a new request on an open board.";
    } else if (doc.replies) |rows| {
        for (rows) |row| {
            if (end == .question) break;
            if (row.outcome == .paused or row.outcome == .blocked) {
                const action = if (row.outcome == .paused) "Ask the operator to raise the turn budget by restarting the runner" else "Resolve the seat blocker reported by the runner";
                doc.help = try std.fmt.allocPrint(arena, "{s}. Check `{s} board status --board {s}`, then resume with {s}", .{ action, cli, board.name, again });
                break;
            }
            if (rows.len == 1 and row.outcome == .pending and eql(u8, row.peer, scene.self_name orelse "")) {
                doc.help = "This request waits for your own reply. Check the original request number.";
            }
        }
    }
    if (doc.replies) |rows| {
        var inspect_seqs: Io.Writer.Allocating = .init(arena);
        for (rows) |row| {
            for ([_]?u64{ row.wrong_seq, row.unlinked }) |candidate| {
                const seq = candidate orelse continue;
                if (inspect_seqs.written().len != 0) try inspect_seqs.writer.writeByte(',');
                try inspect_seqs.writer.print("{d}", .{seq});
            }
        }
        if (inspect_seqs.written().len != 0) {
            doc.help = try std.fmt.allocPrint(arena, "Inspect responses that did not count with `{s} board read --board {s} --seqs {s}`. {s}", .{ cli, board.name, inspect_seqs.written(), doc.help orelse "" });
        }
    }
    if (end == .idle) {
        var ended: Io.Writer.Allocating = .init(arena);
        const since = try board.read(io, arena, gpa, .{ .after = waited.start_head, .all_events = true });
        for (since.records) |record| {
            if (record.body != .turn_finished) continue;
            try ended.writer.print("{s}{s}({t})", .{ if (ended.written().len == 0) "" else ", ", record.from, record.body.turn_finished.outcome });
        }
        if (ended.written().len != 0) doc.finished = ended.written();
        doc.runner = if (try runner.probe(io, arena, board)) |info| (if (info.withUsage(fold).paused) "paused at its turn budget" else null) else "none";
    }

    if (json) {
        for (shown.items) |record| try store.line(writer, record);
        try store.line(writer, BoardWaitNotice{ .result = end, .help = doc.help, .reply_to = cmd.reply_to, .replies = doc.replies });
        try store.line(writer, agent.Board.CursorNotice{ .cursor = .{ .seq = fold.head_seq } });
    } else {
        const hint = doc.help;
        doc.help = null;
        try toonLine(writer, doc);
        for (shown.items) |record| {
            const built = try buildBoardMessageRow(arena, board.name, cli, scene.self_name, record, true);
            try writeDetailRecord(arena, writer, built.row, record, &.{});
        }
        if (shown.items.len != 0 and hint != null) try writer.writeByte('\n');
        if (hint) |text| try toonLine(writer, struct { help: []const u8 }{ .help = text });
        try writer.flush();
    }
    if (waiting_seat) |joined_seq| scene.markDelivered(io, gpa, arena, board, joined_seq, shown.items, true);
    return end;
}

pub fn collectAndReport(init: std.process.Init, output: *Output, stdout: *Io.File.Writer, state: []const u8, cli: []const u8, board: agent.Board.Board, cmd: BoardCommand, filter: agent.Board.ReadFilter, caller: Caller, waiting_seat: ?u64, json: bool, cancel: *const agent.Cancel) !void {
    const io = init.io;
    const arena = init.arena.allocator();
    const gpa = init.gpa;
    const writer = &stdout.interface;
    const end = boardWaitCollective(io, arena, gpa, writer, state, cli, board, cmd, filter, caller, waiting_seat, json, cancel) catch |err| {
        if (err == error.BoardUsage) output.reported = true;
        if (isBrokenPipe(stdout, err)) return;
        return err;
    };
    if (!json) writePeerLine(io, arena, gpa, writer, state, board);
    switch (end) {
        .complete => return,
        .stopped => {},
        .timed_out, .unanswered, .question, .idle, .no_runner => {
            output.reported = true;
            return error.WaitTimeout;
        },
    }
    output.reported = true;
    return error.Cancelled;
}
