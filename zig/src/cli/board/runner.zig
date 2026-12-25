//! `agent board run`: wakes a board's seated peers when mail is addressed to them.
//!
//! The runner keeps no queue. On every pass it folds the log and starts a
//! detached drain for each seat that is free and has unread mail of its own, so
//! the log is the queue and a restarted runner picks up where the last one
//! stopped. What it does remember, for as long as it lives, is which failures
//! it has already reported.
const std = @import("std");
const agent = @import("agent");
const inspect = @import("../inspect.zig");
const dispatch = @import("../dispatch.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;
const Board = agent.Board;

pub const lock_name = "runner.lock";
pub const info_name = "runner.json";
const log_name = "runner.log";

const CheckState = enum { scheduled, awaiting_read, busy, unavailable, awaiting_budget };

/// Saved in the board directory while a runner holds its lock.
pub const Info = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    pid: i64,
    started_ms: i64,
    max_turns: u32,
    notify: []const u8 = "coordinator",
    council: ?[]const u8 = null,
    check_in_seconds: ?i64 = null,
    check_in_state: ?CheckState = null,
    /// The next batch won't fit the remaining budget.
    paused: bool = false,
    waiting: usize = 0,
    since_seq: u64 = 0,
    turns_used: u32 = 0,
    turns_total: usize = 0,

    fn decode(arena: Allocator, bytes: []const u8) !Info {
        return Json(Info).decode(arena, bytes, null) catch |err| switch (err) {
            // A runner from before check-ins may still hold the lock after
            // upgrading the CLI. It must remain visible and stoppable.
            error.MissingKey => {
                const Old = struct { pid: i64, started_ms: i64, max_turns: u32, paused: bool };
                const old = try Json(Old).decode(arena, bytes, null);
                return .{ .pid = old.pid, .started_ms = old.started_ms, .max_turns = old.max_turns, .paused = old.paused };
            },
            else => return err,
        };
    }

    /// Use the very same snapshot as the status rows, even between passes.
    pub fn withUsage(self: Info, fold: Board.FoldResult) Info {
        var result = self;
        result.turns_used = autoTurnsSince(fold, fold.last_external);
        result.turns_total = fold.auto_starts.len;
        result.since_seq = fold.last_external;
        if (self.waiting > 0 and self.since_seq != fold.last_external) {
            result.paused = false;
            result.waiting = 0;
        }
        return result;
    }

    pub fn summary(self: Info, arena: Allocator) ![]const u8 {
        var out: Io.Writer.Allocating = .init(arena);
        if (self.paused and self.waiting > 0) {
            try out.writer.print("paused (next batch needs {d} turns, ", .{self.waiting});
        } else try out.writer.writeAll(if (self.paused) "paused (" else "active (");
        try out.writer.print("pid {d}, global auto turns {d}/{d} since #{d}, {d} total, notify {s}", .{ self.pid, self.turns_used, self.max_turns, self.since_seq, self.turns_total, self.notify });
        if (self.council) |council| if (self.check_in_seconds) |seconds| try out.writer.print(", council {s} every {d}s {t}", .{ council, seconds, self.check_in_state orelse .scheduled });
        try out.writer.writeByte(')');
        return out.toOwnedSlice();
    }
};

pub const Options = struct {
    board: Board.Board,
    state: []const u8,
    executable: []const u8,
    environ_map: *const std.process.Environ.Map,
    /// Turns the runner may start between two messages from outside the team.
    max_turns: u32 = 30,
    notify: []const u8 = "coordinator",
    /// Borrowed from the command for the runner's lifetime.
    check_in: ?struct { every: Io.Duration, council: []const u8, after: u64 } = null,
    /// How often the log is looked at.
    poll: Io.Duration = .fromMilliseconds(250),
    /// A pass happens at least this often, to notice turns that ended.
    idle_pass: Io.Duration = .fromSeconds(2),
    cancel: *const agent.Cancel,
    /// Progress lines for a person watching. Null when detached.
    echo: ?*Io.Writer = null,
};

/// What a pass decided for one seat.
pub const Verdict = union(enum) {
    /// Nothing to do: no mail, busy, or already reported.
    none,
    wake: u64,
    /// The seat cannot be woken until someone acts. Reported once per `seq`.
    blocked: struct { seq: u64, why: []const u8 },
};

pub const SeatState = enum { free, busy, dead, closed };

/// Pure: what to do for `peer` given the fold and its session's state.
pub fn judge(fold: Board.FoldResult, peer: Board.PeerSnapshot, state: SeatState) Verdict {
    // An interactive seat has no session a runner could give a turn to.
    if (!peer.active or peer.harness == null) return .none;
    // Unread mail that no turn has already tried and failed to deliver.
    const newest = fold.wakes(peer) orelse return .none;
    return switch (state) {
        .busy => .none,
        .dead => .{ .blocked = .{ .seq = newest, .why = "its last turn was stopped or died, so its session cannot continue" } },
        .closed => .{ .blocked = .{ .seq = newest, .why = "its session is closed or missing" } },
        .free => if (peer.access == null)
            .{ .blocked = .{ .seq = newest, .why = "it was seated before seats recorded their access" } }
        else
            .{ .wake = newest },
    };
}

/// ` (seq 5, 9)`: the mail the peer's failed turn was shown and still has not
/// seen. Empty when it has since read all of it.
fn unhandled(arena: Allocator, fold: Board.FoldResult, peer: Board.PeerSnapshot) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    for (fold.messages) |record| {
        const shown = record.seq <= (peer.last_failed_offer orelse 0) or std.mem.indexOfScalar(u64, peer.last_failed_seqs, record.seq) != null;
        if (!shown or !peer.owes(record, false)) continue;
        try out.writer.print("{s}{d}", .{ if (out.written().len == 0) " (seq " else ", ", record.seq });
    }
    if (out.written().len != 0) try out.writer.writeByte(')');
    return out.written();
}

pub fn autoTurnsSince(fold: Board.FoldResult, seq: u64) u32 {
    var count: u32 = 0;
    for (fold.auto_starts) |started| {
        if (started > seq) count += 1;
    }
    return count;
}

/// Ignore the council's own discussion, runner mail and read receipts. A
/// completed turn counts even if the worker had nothing to say.
fn newWork(fold: Board.FoldResult, council: []const u8, after: u64) bool {
    for (fold.peers) |peer| {
        if ((peer.last_finished_seq orelse 0) > after and !Board.inList(council, peer.name)) return true;
    }
    for (fold.messages) |record| {
        if (record.seq <= after or std.mem.eql(u8, record.from, Board.runner_name)) continue;
        if (!Board.inList(council, record.from)) return true;
    }
    return false;
}

const Runner = struct {
    io: Io,
    gpa: Allocator,
    opts: Options,
    dir: Io.Dir,
    info: Info,
    /// Per peer, the newest mail already answered with a notice.
    noticed: std.StringHashMapUnmanaged(u64) = .empty,
    /// Failed runs already reported.
    reported_runs: std.StringHashMapUnmanaged(void) = .empty,
    next_check: Io.Timestamp = .zero,
    checked_through: u64 = 0,
    last_check: ?u64 = null,
    warned_at: ?u64 = null,
    low_budget_at: ?u64 = null,

    fn deinit(self: *Runner) void {
        var names = self.noticed.keyIterator();
        while (names.next()) |name| self.gpa.free(name.*);
        self.noticed.deinit(self.gpa);
        var runs = self.reported_runs.keyIterator();
        while (runs.next()) |run| self.gpa.free(run.*);
        self.reported_runs.deinit(self.gpa);
    }

    fn say(self: *Runner, comptime fmt: []const u8, args: anytype) void {
        var buf: [1024]u8 = undefined;
        const text = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch return;
        if (self.opts.echo) |writer| {
            writer.writeAll(text) catch {};
            writer.flush() catch {};
        }
        const file = self.dir.createFile(self.io, log_name, .{ .truncate = false, .permissions = .fromMode(0o600) }) catch return;
        defer file.close(self.io);
        file.writePositionalAll(self.io, text, file.length(self.io) catch return) catch {};
    }

    fn saveInfo(self: *Runner) void {
        var file = self.dir.createFileAtomic(self.io, info_name, .{ .replace = true, .permissions = .fromMode(0o600) }) catch return;
        defer file.deinit(self.io);
        var buf: [256]u8 = undefined;
        var writer = file.file.writer(self.io, &buf);
        Json(Info).encode(&writer.interface, self.info) catch return;
        writer.interface.flush() catch return;
        file.replace(self.io) catch {};
    }

    /// A diagnostic is inbox mail only. Even a failed observer can't start
    /// another turn by receiving its own failure report.
    fn notify(self: *Runner, arena: Allocator, comptime fmt: []const u8, args: anytype) void {
        self.report(arena, null, null, fmt, args);
    }

    /// `blocked` names a seat that cannot be woken for `mail`, so that a
    /// wait on that mail can say why no reply is coming.
    fn report(self: *Runner, arena: Allocator, blocked: ?[]const u8, mail: ?u64, comptime fmt: []const u8, args: anytype) void {
        const text = std.fmt.allocPrint(arena, fmt, args) catch return;
        self.say("notice: {s}", .{text});
        _ = self.opts.board.post(self.io, self.gpa, Board.runner_name, .{ .routing = .log, .cc = self.opts.notify, .blocked_peer = blocked, .reply_to = mail, .text = text }) catch |err|
            self.say("could not post the notice ({s})", .{@errorName(err)});
    }

    fn noticedThrough(self: *Runner, peer: []const u8) u64 {
        return self.noticed.get(peer) orelse 0;
    }

    fn markNoticed(self: *Runner, peer: []const u8, seq: u64) !void {
        if (self.noticed.getPtr(peer)) |slot| {
            slot.* = seq;
            return;
        }
        const name = try self.gpa.dupe(u8, peer);
        errdefer self.gpa.free(name);
        try self.noticed.put(self.gpa, name, seq);
    }

    fn seatState(self: *Runner, arena: Allocator, peer: Board.PeerSnapshot) SeatState {
        const harness = peer.harness orelse return .closed;
        const info = inspect.inspectSession(self.io, self.gpa, arena, self.opts.state, harness.session_id) catch return .closed;
        return switch (info.status) {
            .idle => .free,
            .running => .busy,
            .interrupted => .dead,
            .closed => .closed,
        };
    }

    fn wake(self: *Runner, arena: Allocator, peer: []const u8) !dispatch.Admission {
        const argv = [_][]const u8{
            self.opts.executable, "--state-dir", self.opts.state, "--board",  self.opts.board.name,
            "--to",               peer,          "--auto",        "--detach", "--json",
        };
        const result = try std.process.run(arena, self.io, .{ .argv = &argv, .environ_map = self.opts.environ_map });
        const line = std.mem.trim(u8, result.stdout, &std.ascii.whitespace);
        const first = line[0 .. std.mem.indexOfScalar(u8, line, '\n') orelse line.len];
        return Json(dispatch.Admission).decode(arena, first, null) catch .{
            .peer = peer,
            .state = .failed,
            .detail = if (result.stderr.len != 0) std.mem.trim(u8, result.stderr, &std.ascii.whitespace) else "the launcher printed no receipt",
        };
    }

    /// Failed runs that happened before this runner started are not news.
    fn rememberOldFailures(self: *Runner, arena: Allocator) !void {
        const fold = try self.opts.board.foldPeers(self.io, arena, self.gpa);
        for (fold.peers) |peer| {
            if (peer.last_failed_run_id) |run| try self.reported_runs.put(self.gpa, try self.gpa.dupe(u8, run), {});
        }
    }

    /// One ordinary message for the whole council. Its recipients go through
    /// the same admission and budget checks as any other mail on the next pass.
    fn checkIn(self: *Runner, arena: Allocator, fold: Board.FoldResult, remaining: usize) !CheckState {
        const check = self.opts.check_in.?;
        const now = Io.Timestamp.now(self.io, .awake);
        if (now.compare(.lt, self.next_check)) return .scheduled;
        if (!newWork(fold, check.council, self.checked_through)) {
            self.next_check = now.addDuration(check.every);
            return .scheduled;
        }
        var turns: usize = 0;
        var members = std.mem.splitScalar(u8, check.council, ',');
        while (members.next()) |name| {
            const peer = fold.seat(name) orelse return .unavailable;
            if (self.last_check) |seq| {
                if (peer.joined_seq < seq and !peer.hasSeen(seq)) return .awaiting_read;
            }
            if (peer.harness == null) continue;
            if (fold.wakes(peer) != null) return .busy;
            switch (self.seatState(arena, peer)) {
                .busy => return .busy,
                .closed, .dead => return .unavailable,
                .free => {},
            }
            turns += 1;
        }
        if (turns > remaining) {
            if (self.warned_at != fold.last_external) {
                self.warned_at = fold.last_external;
                self.notify(arena, "Council check-in deferred. It needs {d} automatic turns, with {d} left after pending mail. An interactive or unseated post renews the budget.", .{ turns, remaining });
            }
            return .awaiting_budget;
        }
        const text = try std.fmt.allocPrint(arena, "Council check-in. Review board activity after seq {d} through {d}. Gaps include turn and seat events. Flag blockers or decisions for {s} if needed. No acknowledgement required.", .{ self.checked_through, fold.head_seq, self.opts.notify });
        self.last_check = try self.opts.board.post(self.io, self.gpa, Board.runner_name, Board.Message.direct(check.council, null, .brief, null, text));
        self.checked_through = fold.head_seq;
        self.next_check = now.addDuration(check.every);
        return .scheduled;
    }

    fn pass(self: *Runner, arena: Allocator) !void {
        const fold = try self.opts.board.foldPeers(self.io, arena, self.gpa);
        // Nothing is started or posted from a log that cannot be read whole,
        // or on a board that has been closed.
        if (fold.corrupt) {
            self.say("stopping: the board log has records this build cannot read", .{});
            return error.IncompleteLog;
        }
        if (fold.archived) {
            self.say("stopping: the board was closed", .{});
            return error.BoardClosed;
        }
        const external = fold.last_external;
        var wakes: std.ArrayList(struct { name: []const u8, seq: u64 }) = .empty;
        for (fold.peers) |peer| {
            if (!peer.active or peer.harness == null) continue;
            if (peer.last_failed_run_id) |run| if (!self.reported_runs.contains(run)) {
                try self.reported_runs.put(self.gpa, try self.gpa.dupe(u8, run), {});
                self.notify(arena, "{s}'s turn {s} did not complete ({t}). Mail to {s}{s} was not handled and will not be offered again automatically. {s}", .{
                    peer.name, run, peer.last_outcome orelse .unknown, peer.name, try unhandled(arena, fold, peer), peer.last_diagnostic orelse "",
                });
            };
            switch (judge(fold, peer, self.seatState(arena, peer))) {
                .none => {},
                .blocked => |b| if (b.seq > self.noticedThrough(peer.name)) {
                    try self.markNoticed(peer.name, b.seq);
                    self.report(arena, peer.name, b.seq, "{s} has unread mail (seq {d}) but cannot be woken: {s}. Free the name with: agent board leave --board {s} --as {s}, then seat it again with --as.", .{
                        peer.name, b.seq, b.why, self.opts.board.name, peer.name,
                    });
                },
                .wake => |seq| if (seq > self.noticedThrough(peer.name)) try wakes.append(arena, .{ .name = peer.name, .seq = seq }),
            }
        }
        const used = autoTurnsSince(fold, external);
        const remaining = self.opts.max_turns -| used;
        const paused = wakes.items.len > remaining;
        const waiting = if (paused) wakes.items.len else 0;
        if (paused and (!self.info.paused or self.info.since_seq != external)) {
            self.notify(arena, "Paused. Global automatic turns {d}/{d} since seq {d}, next batch needs {d}. An interactive or unseated post renews the budget. To raise the cap, restart the runner with --max-turns N.", .{ used, self.opts.max_turns, external, waiting });
        }
        // Warn once per window as a batch uses the last 15% of the cap.
        // Notices are passive and do not renew the budget.
        if (!paused and wakes.items.len > 0 and self.low_budget_at != external and
            (used + wakes.items.len) * 100 >= @as(u64, self.opts.max_turns) * 85)
        {
            self.low_budget_at = external;
            self.notify(arena, "Low turn budget. Used {d}/{d} automatic turns since #{d}, starting {d} more. To raise the cap, stop scheduling and restart with --max-turns N. Active turns can finish.", .{ used, self.opts.max_turns, external, wakes.items.len });
        }
        if (paused) self.info.check_in_state = if (self.opts.check_in != null) .awaiting_budget else null;
        if (self.info.waiting != waiting or self.info.since_seq != external or self.info.turns_total != fold.auto_starts.len) {
            self.info = self.info.withUsage(fold);
            self.info.paused = paused;
            self.info.waiting = waiting;
            self.saveInfo();
        }
        if (paused) return;
        for (wakes.items) |target| {
            if (try self.opts.cancel.isTriggered()) return;
            const admission = self.wake(arena, target.name) catch |err| {
                self.say("could not start a turn for {s} ({s})", .{ target.name, @errorName(err) });
                continue;
            };
            switch (admission.state) {
                .running => self.say("woke {s} for seq {d}: {s}", .{ target.name, target.seq, admission.run orelse "" }),
                // Busy is the gap between a turn's last record and its exit. The next pass retries.
                .idle, .busy => {},
                .failed => {
                    try self.markNoticed(target.name, target.seq);
                    self.report(arena, target.name, target.seq, "Could not start a turn for {s} on its mail through seq {d}: {s} It will not be retried until newer mail arrives for {s}.", .{
                        target.name, target.seq, admission.detail orelse "no reason given.", target.name,
                    });
                },
            }
        }
        if (self.opts.check_in != null and !try self.opts.cancel.isTriggered()) {
            const state = try self.checkIn(arena, fold, remaining - wakes.items.len);
            if (self.info.check_in_state != state) {
                self.info.check_in_state = state;
                self.saveInfo();
            }
        }
    }
};

/// A runner that holds its board. Deinit it to give the board up.
pub const Active = struct {
    runner: Runner,
    lock: Io.File,

    pub fn deinit(self: *Active) void {
        const io = self.runner.io;
        self.runner.say("runner stopped on board {s}", .{self.runner.opts.board.name});
        self.runner.dir.deleteFile(io, info_name) catch {};
        self.lock.close(io);
        self.runner.dir.close(io);
        self.runner.deinit();
    }

    /// Returns when `cancel` triggers.
    pub fn loop(self: *Active) !void {
        const r = &self.runner;
        const io = r.io;
        const opts = r.opts;
        var scratch: std.heap.ArenaAllocator = .init(r.gpa);
        defer scratch.deinit();
        try r.rememberOldFailures(scratch.allocator());

        var last_size: ?u64 = null;
        var since_pass: i96 = opts.idle_pass.nanoseconds;
        while (!(opts.cancel.isTriggered() catch true)) {
            const size: u64 = if (r.dir.statFile(io, "log.jsonl", .{})) |stat| stat.size else |_| 0;
            const idle_ns = if (opts.check_in) |check| @min(check.every.nanoseconds, opts.idle_pass.nanoseconds) else opts.idle_pass.nanoseconds;
            if (last_size == null or size != last_size.? or since_pass >= idle_ns) {
                last_size = size;
                since_pass = 0;
                _ = scratch.reset(.{ .retain_with_limit = 1024 * 1024 });
                r.pass(scratch.allocator()) catch |err| switch (err) {
                    // Looking again cannot make such a board safe to schedule on.
                    error.IncompleteLog, error.BoardClosed => return err,
                    else => r.say("pass failed ({s})", .{@errorName(err)}),
                };
            }
            io.sleep(opts.poll, .awake) catch break;
            since_pass += opts.poll.nanoseconds;
        }
    }
};

/// Takes the board. `error.RunnerActive` when it has a runner already.
pub fn start(io: Io, gpa: Allocator, opts: Options) !Active {
    const dir_path = try opts.board.dirPath(gpa);
    defer gpa.free(dir_path);
    const dir = try Io.Dir.cwd().createDirPathOpen(io, dir_path, .{ .permissions = .fromMode(0o700) });
    errdefer dir.close(io);
    const lock = try dir.createFile(io, lock_name, .{ .truncate = false, .read = true, .permissions = .fromMode(0o600) });
    errdefer lock.close(io);
    if (!try lock.tryLock(io, .exclusive)) return error.RunnerActive;
    {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const fold = try opts.board.foldPeers(io, scratch.allocator(), gpa);
        if (fold.corrupt) return error.IncompleteLog;
        if (fold.archived) return error.BoardClosed;
    }
    var active: Active = .{ .lock = lock, .runner = .{
        .io = io,
        .gpa = gpa,
        .opts = opts,
        .dir = dir,
        .next_check = if (opts.check_in) |c| Io.Timestamp.now(io, .awake).addDuration(c.every) else .zero,
        .checked_through = if (opts.check_in) |c| c.after else 0,
        .info = .{
            .pid = @intCast(std.posix.system.getpid()),
            .started_ms = Io.Timestamp.now(io, .real).toMilliseconds(),
            .max_turns = opts.max_turns,
            .notify = opts.notify,
            .council = if (opts.check_in) |c| c.council else null,
            .check_in_seconds = if (opts.check_in) |c| c.every.toSeconds() else null,
            .check_in_state = if (opts.check_in != null) .scheduled else null,
        },
    } };
    active.runner.saveInfo();
    active.runner.say("runner started on board {s} (pid {d}, max-turns {d})", .{ opts.board.name, active.runner.info.pid, opts.max_turns });
    return active;
}

/// Null when no runner holds the board. Never waits for the lock.
pub fn probe(io: Io, arena: Allocator, board: Board.Board) !?Info {
    const dir_path = try board.dirPath(arena);
    const dir = Io.Dir.cwd().openDir(io, dir_path, .{}) catch return null;
    defer dir.close(io);
    const lock = dir.openFile(io, lock_name, .{ .mode = .read_only }) catch return null;
    defer lock.close(io);
    if (try lock.tryLock(io, .shared)) return null;
    const bytes = dir.readFileAlloc(io, info_name, arena, .unlimited) catch return null;
    return Info.decode(arena, bytes) catch null;
}

const testing = std.testing;

fn message(seq: u64, from: []const u8, to: ?[]const u8, text: []const u8) Board.BoardRecord {
    return .{ .seq = seq, .ts_ms = 1, .from = from, .body = .{ .message = .{ .to = to, .text = text } } };
}

test "a seat is woken for its own unread mail and never for mail that failed" {
    const base: Board.PeerSnapshot = .{ .name = "amy", .active = true, .joined_seq = 1, .harness = .{ .session_id = "s", .provider = "claude" }, .workdir = "/", .access = .full };
    const records = [_]Board.BoardRecord{
        message(2, "coordinator", "bob", "for bob, about amy"),
        message(3, "coordinator", "bob", "ask @amy"),
        message(4, "amy", null, "amy's own broadcast"),
    };
    const fold: Board.FoldResult = .{ .peers = &.{base}, .messages = &records, .head_seq = 4 };
    try testing.expectEqual(@as(u64, 3), judge(fold, base, .free).wake);
    try testing.expect(judge(fold, base, .busy) == .none);
    try testing.expectEqual(@as(u64, 3), judge(fold, base, .dead).blocked.seq);

    var done = base;
    done.committed_through = 3;
    try testing.expect(judge(fold, done, .free) == .none);
    var failed = base;
    failed.last_failed_offer = 3;
    try testing.expect(judge(fold, failed, .free) == .none);
    var held = base;
    held.held = &.{3};
    try testing.expect(judge(fold, held, .free) == .none);
    var interactive = base;
    interactive.harness = null;
    try testing.expect(judge(fold, interactive, .free) == .none);
    var old = base;
    old.access = null;
    try testing.expect(judge(fold, old, .free) == .blocked);
    var gone = base;
    gone.active = false;
    try testing.expect(judge(fold, gone, .free) == .none);
}

test "the budget counts runner turns since the last message from outside the team" {
    const amy: Board.PeerSnapshot = .{ .name = "amy", .active = true, .joined_seq = 1, .harness = .{ .session_id = "s", .provider = "claude" }, .workdir = "/" };
    const records = [_]Board.BoardRecord{
        message(2, "coordinator", "amy", "go"),
        message(5, "amy", "coordinator", "done"),
        message(6, "runner", "coordinator", "a notice"),
    };
    const fold: Board.FoldResult = .{ .peers = &.{amy}, .messages = &records, .head_seq = 9, .auto_starts = &.{ 1, 3, 7, 8 }, .last_external = 2 };
    try testing.expectEqual(@as(u32, 3), autoTurnsSince(fold, 2));
    const info: Info = .{ .pid = 1, .started_ms = 1, .max_turns = 4, .paused = true, .waiting = 1 };
    const status = info.withUsage(fold);
    try testing.expectEqual(4, status.turns_total);
    try testing.expectEqual(3, status.turns_used);
    try testing.expectEqual(2, status.since_seq);
    try testing.expect(!status.paused and status.waiting == 0);
}

test "council discussion and runner notices never schedule their own follow-up" {
    const records = [_]Board.BoardRecord{
        message(2, "worker", "lead", "ready"),
        message(3, "runner", "lead", "review"),
        message(4, "lead", "qa", "looks good"),
    };
    var fold: Board.FoldResult = .{
        .peers = &.{.{ .name = "qa", .active = true, .joined_seq = 1, .workdir = "/", .last_finished_seq = 5 }},
        .messages = &records,
        .head_seq = 5,
    };
    try testing.expect(newWork(fold, "qa,lead", 1));
    try testing.expect(!newWork(fold, "qa,lead", 2));
    fold.peers = &.{.{ .name = "worker", .active = true, .joined_seq = 1, .workdir = "/", .last_finished_seq = 6 }};
    fold.head_seq = 6;
    try testing.expect(newWork(fold, "qa,lead", 5));
    try testing.expect(!newWork(fold, "qa,lead", 6));
}

test "a runner started before council support is still visible to status and stop" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const info = try Info.decode(arena.allocator(),
        \\{"pid":123,"started_ms":1,"max_turns":30,"paused":false}
    );
    try testing.expectEqual(123, info.pid);
    try testing.expect(info.council == null);
}
