//! Board operator and lifecycle commands (join, leave, status, close, reopen, list, home, run, mcp).
const std = @import("std");
const agent = @import("agent");
const store = @import("../store.zig");
const Config = @import("../config.zig");
const inspect = @import("../inspect.zig");
const dispatch = @import("../dispatch.zig");
const output_mod = @import("../output.zig");
const errors = @import("../errors.zig");
const main_mod = @import("../main.zig");
const board_args = @import("args.zig");
const board_views = @import("views.zig");
const board_status = @import("status.zig");
const board_mcp = @import("mcp.zig");
const runner = @import("runner.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const Output = output_mod.Output;
const toonLine = output_mod.toonLine;
const isBrokenPipe = output_mod.isBrokenPipe;
const explainError = errors.explainError;
const fail = errors.fail;
const BoardCommand = board_args.BoardCommand;
const writeBoardUsageError = board_args.writeBoardUsageError;
const usage = board_args.usage;
const BoardJoinToon = board_views.BoardJoinToon;
const BoardLeaveToon = board_views.BoardLeaveToon;
const LeaveNoop = board_views.LeaveNoop;
const postedRecord = board_views.postedRecord;
const writeBoardList = board_views.writeBoardList;
const writeBoardHome = board_views.writeBoardHome;
const boardStatus = board_status.boardStatus;
const formatStatus = board_status.formatStatus;
const writePeerLine = board_status.writePeerLine;
const shellQuote = agent.text.singleQuote;
const canonicalDir = main_mod.canonicalDir;
const resolvePath = main_mod.resolvePath;
const checkProviderHome = main_mod.checkProviderHome;
const closeSession = main_mod.closeSession;
const invokedPath = main_mod.invokedPath;
const childEnv = main_mod.childEnv;
const Signals = main_mod.Signals;

pub fn handleHome(init: std.process.Init, arena: Allocator, writer: *Io.Writer, state: []const u8, cli: []const u8, boards_root: []const u8, json: bool) !void {
    if (json) return writeBoardList(init.io, arena, init.gpa, writer, state, cli, boards_root, true, .{ .local = true });
    return writeBoardHome(init, arena, writer, state, cli, boards_root);
}

pub fn handleList(init: std.process.Init, arena: Allocator, writer: *Io.Writer, state: []const u8, cli: []const u8, boards_root: []const u8, cmd: BoardCommand, json: bool) !void {
    return writeBoardList(init.io, arena, init.gpa, writer, state, cli, boards_root, json, .{ .all = cmd.all, .active = cmd.active, .recent = cmd.recent });
}

pub fn handleJoin(init: std.process.Init, out: *Output, writer: *Io.Writer, state: []const u8, board: agent.Board.Board, cmd: BoardCommand, self_name: ?[]const u8, cli: []const u8, json: bool) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const name = self_name orelse return usage(out, writer, json, "board join requires a seat name", "pass --as <name> or set AGENT_PEER");
    const fold = try board.foldPeers(io, arena, gpa);
    var note: ?[]const u8 = null;
    const record: agent.Board.BoardRecord = if (fold.seat(name)) |held| existing: {
        if (held.harness != null) {
            const msg = try std.fmt.allocPrint(arena, "@{s} on board {s} is held by a harness session", .{ name, board.name });
            const hint = try std.fmt.allocPrint(arena, "choose another name, or free it: {s} board leave --board {s} --as {s}", .{ cli, board.name, name });
            return usage(out, writer, json, msg, hint);
        }
        note = "already seated; nothing changed (leave and join again to change role or workdir)";
        // The record that took the seat, as it was stored.
        break :existing postedRecord(io, arena, gpa, board, held.joined_seq) orelse return error.BoardRecordMissing;
    } else joined: {
        const info: agent.Board.Joined = .{
            .workdir = if (cmd.workdir) |dir| try resolvePath(io, arena, dir) else try std.process.currentPathAlloc(io, arena),
            .role = cmd.role,
        };
        const seq = board.join(io, gpa, name, info) catch |err| {
            const msg = try std.fmt.allocPrint(arena, "cannot join board {s} as @{s} ({s})", .{ board.name, name, @errorName(err) });
            const hint = switch (err) {
                error.BoardClosed => try std.fmt.allocPrint(arena, "ask the operator to run {s} board reopen --board {s}", .{ cli, board.name }),
                error.InvalidBoardLog => explainError(arena, null, err),
                else => "run 'agent board status' to see who holds the seat",
            };
            return usage(out, writer, json, msg, hint);
        };
        break :joined postedRecord(io, arena, gpa, board, seq) orelse return error.BoardRecordMissing;
    };
    if (json) {
        try store.line(writer, record);
    } else {
        try toonLine(writer, BoardJoinToon{
            .board = board.name,
            .peer = name,
            .role = record.body.joined.role,
            .workdir = record.body.joined.workdir,
            .seq = record.seq,
            .note = note,
        });
        writePeerLine(io, arena, gpa, writer, state, board);
    }
}

pub fn handleStatus(init: std.process.Init, arena: Allocator, writer: *Io.Writer, state: []const u8, cli: []const u8, board: agent.Board.Board, json: bool) !void {
    const status = try boardStatus(init.io, arena, init.gpa, state, board);
    if (json) try store.line(writer, status.wire) else try formatStatus(arena, writer, status, cli);
}

pub fn handleLeave(init: std.process.Init, out: *Output, writer: *Io.Writer, state: []const u8, cli: []const u8, board: agent.Board.Board, cmd: BoardCommand, self_name: ?[]const u8, json: bool, diagnostic: *?[]const u8) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    const name = self_name orelse return usage(out, writer, json, "board leave requires a peer name", "pass --as <name> or set AGENT_PEER");
    const fold = try board.foldPeers(io, arena, gpa);
    if (fold.corrupt) return error.InvalidBoardLog;
    const peer: ?agent.Board.PeerSnapshot = for (fold.peers) |candidate| {
        if (candidate.active and eql(u8, candidate.name, name)) break candidate;
    } else null;
    const owned: ?agent.Board.Worktree = if (peer) |seated| seated.worktree else null;
    const leave_command = try std.fmt.allocPrint(arena, "{s} board leave --board {s} --as {s} --close", .{ cli, board.name, name });
    if (owned) |worktree| {
        if (!cmd.close) {
            const msg = try std.fmt.allocPrint(arena, "@{s} has its own worktree at {s}, and leaving without --close would orphan it", .{ name, worktree.path });
            return usage(out, writer, json, msg, try std.fmt.allocPrint(arena, "run: {s}", .{leave_command}));
        }
        // Holding the session means no turn can add work between
        // the look and the removal. A busy session keeps the seat.
        const sessions = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
        var owner: ?store.Owner = if (peer.?.harness) |harness| store.Owner.open(io, arena, gpa, sessions, harness.session_id) catch |err| switch (err) {
            error.FileNotFound => null,
            else => return err,
        } else null;

        defer if (owner) |*held| held.deinit();
        if (!cmd.force) if (try worktreeHolds(io, arena, worktree, name)) |held| {
            writeBoardUsageError(writer, json, held, try worktreeRecovery(io, arena, worktree, leave_command)) catch {};
            out.reported = true;
            return error.WorktreeHoldsWork;
        };
        if (owner) |*held| if (held.session.state != .closed) {
            try closeSession(init, held, diagnostic);
            try out.closed(held.session);
        };
        if (try agent.seat_worktree.remove(io, arena, worktree)) |refusal| {
            const msg = try std.fmt.allocPrint(arena, "Git could not remove @{s}'s worktree or branch: {s}. The seat is kept", .{ name, refusal.message });
            writeBoardUsageError(writer, json, msg, try std.fmt.allocPrint(arena, "fix that, then run again: {s}", .{leave_command})) catch {};
            out.reported = true;
            return error.WorktreeHoldsWork;
        }
    } else if (cmd.close and peer != null) {
        // A close that can be retried has to leave the seat in place.
        try closePeer(init, out.*, state, board, name, diagnostic);
    }
    const removed: ?[]const u8 = if (owned) |worktree|
        try std.fmt.allocPrint(arena, "worktree {s} and branch {s}", .{ worktree.path, worktree.branch })
    else
        null;
    const leave_res = try board.leaveIdempotent(io, gpa, name, cmd.reason);
    switch (leave_res) {
        .left => |seq| if (json)
            try store.line(writer, postedRecord(io, arena, gpa, board, seq) orelse agent.Board.BoardRecord{
                .seq = seq,
                .ts_ms = store.now(io),
                .from = name,
                .body = .{ .left = .{ .reason = cmd.reason } },
            })
        else
            try toonLine(writer, BoardLeaveToon{
                .status = .left,
                .board = board.name,
                .peer = name,
                .seq = seq,
                .reason = cmd.reason,
                .removed = removed,
            }),
        .already_left => |seq| if (json)
            try store.line(writer, postedRecord(io, arena, gpa, board, seq) orelse agent.Board.BoardRecord{
                .seq = seq,
                .ts_ms = store.now(io),
                .from = name,
                .body = .{ .left = .{ .reason = cmd.reason } },
            })
        else
            try toonLine(writer, BoardLeaveToon{
                .status = .already_left,
                .board = board.name,
                .peer = name,
                .seq = seq,
                .reason = "no-op",
            }),
        .not_seated => |why| if (json)
            try store.line(writer, LeaveNoop{
                .board = board.name,
                .from = name,
                .reason = @tagName(why),
            })
        else
            try toonLine(writer, BoardLeaveToon{
                .status = .not_seated,
                .board = board.name,
                .peer = name,
                .reason = @tagName(why),
            }),
    }
}

pub fn handleMcp(init: std.process.Init, out: *Output, writer: *Io.Writer, state: []const u8, board: agent.Board.Board, self_name: ?[]const u8, json: bool) !void {
    const name = self_name orelse return usage(out, writer, json, "board mcp requires a peer name", "pass --as <name>; the harness starts this server for a seated peer");
    return board_mcp.run(init.io, init.gpa, state, board, name);
}

pub fn inBoardWorktree(arena: Allocator, state: []const u8, workdir: []const u8) !bool {
    const boards = try std.fs.path.join(arena, &.{ state, "zig/boards" });
    if (!std.mem.startsWith(u8, workdir, boards) or workdir.len == boards.len or workdir[boards.len] != '/') return false;
    var parts = std.mem.splitScalar(u8, workdir[boards.len + 1 ..], '/');
    _ = parts.next();
    return eql(u8, parts.next() orelse return false, "worktrees") and parts.next() != null;
}

/// What removing the worktree would lose, or null when nothing would be.
pub fn worktreeHolds(io: Io, arena: Allocator, owned: agent.Board.Worktree, name: []const u8) !?[]const u8 {
    const now = try agent.seat_worktree.inspect(io, arena, owned);
    if (now.disposable(owned)) return null;
    var out: Io.Writer.Allocating = .init(arena);
    try out.writer.print("@{s}'s worktree still holds work:", .{name});
    var listed = false;
    switch (now.presence) {
        .unreadable => {
            try out.writer.print(" Git cannot read {s} as the checkout of {s}, so what it holds is unknown", .{ owned.path, owned.branch });
            listed = true;
        },
        .gone => {},
        .checkout => {
            if (!now.onBranch(owned)) {
                if (now.head.len == 0)
                    try out.writer.print(" HEAD is detached instead of on {s}", .{owned.branch})
                else
                    try out.writer.print(" HEAD is on '{s}' instead of {s}", .{ now.head, owned.branch });
                listed = true;
            }
            if (now.dirty > 0) {
                try out.writer.print("{s} {d} uncommitted or untracked path{s}", .{ if (listed) ";" else "", now.dirty, if (now.dirty == 1) "" else "s" });
                listed = true;
            }
        },
    }
    if (now.ahead) |count| {
        if (count > 0) try out.writer.print("{s} {d} commit{s} on {s} not merged into {s}", .{ if (listed) ";" else "", count, if (count == 1) "" else "s", owned.branch, owned.origin });
    } else if (now.branch_exists) {
        try out.writer.print("{s} cannot compare {s} with the checkout at {s}", .{ if (listed) ";" else "", owned.branch, owned.origin });
    }
    return try out.toOwnedSlice();
}

pub fn worktreeRecovery(io: Io, arena: Allocator, owned: agent.Board.Worktree, leave_command: []const u8) ![]const u8 {
    // With the directory gone only the branch is left to keep or discard.
    Io.Dir.cwd().access(io, owned.path, .{}) catch |err| switch (err) {
        error.FileNotFound => return std.fmt.allocPrint(arena, "the worktree directory is gone, so only branch {s} is left | keep its commits: git -C {s} merge {s} | then: {s} | to discard them instead: {s} --force", .{
            owned.branch, try shellQuote(arena, owned.origin), owned.branch, leave_command, leave_command,
        }),
        else => {},
    };
    return std.fmt.allocPrint(arena, "inspect: git -C {s} status | keep the work: commit it there, then git -C {s} merge {s} | then: {s} | to discard the work instead: {s} --force (a cherry-picked or squash-merged branch also needs --force)", .{
        try shellQuote(arena, owned.path), try shellQuote(arena, owned.origin), owned.branch, leave_command, leave_command,
    });
}

/// Closes the session of the peer that holds `name`. With no session left to
/// close it says so, and the peer can still leave.
pub fn closePeer(init: std.process.Init, output: Output, state: []const u8, board: agent.Board.Board, name: []const u8, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const fold = try board.foldPeers(init.io, arena, init.gpa);
    const seat = fold.seat(name) orelse {
        const message = try std.fmt.allocPrint(arena, "No active peer @{s} on board {s}, so there is no session to close.", .{ name, board.name });
        return output.emit(.{ .diagnostic = .{ .message = message } });
    };
    const id = if (seat.harness) |harness| harness.session_id else {
        const message = try std.fmt.allocPrint(arena, "@{s} is an interactive seat, so there is no session to close.", .{name});
        return output.emit(.{ .diagnostic = .{ .message = message } });
    };
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
    var owner = store.Owner.open(init.io, arena, init.gpa, root, id) catch |err| switch (err) {
        error.FileNotFound => {
            const message = try std.fmt.allocPrint(arena, "Session {s} is missing, so there is nothing to close.", .{id});
            return output.emit(.{ .diagnostic = .{ .message = message } });
        },
        else => return err,
    };
    defer owner.deinit();
    if (owner.session.state == .closed) {
        const message = try std.fmt.allocPrint(arena, "Session {s} is already closed ({t}).", .{ id, owner.session.release });
        return output.emit(.{ .diagnostic = .{ .message = message } });
    }
    try closeSession(init, &owner, diagnostic);
    try output.closed(owner.session);
}

pub const BoardCloseBlocker = struct {
    /// A peer's name, or `runner`.
    who: []const u8,
    blocker: []const u8,
    fix: []const u8,
};

pub const BoardCloseSeat = struct {
    peer: []const u8,
    /// Null for an interactive seat, which has no session to close.
    session: ?[]const u8,
    release: ?store.Release,
    /// The worktree and branch that went with the seat.
    removed: ?[]const u8,
    /// Mail addressed to the peer that it never read.
    unread: usize,
};

pub const BoardCloseToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    status: enum { closed, reopened, already_open, blocked, incomplete },
    closed: ?[]const BoardCloseSeat = null,
    blockers: ?[]const BoardCloseBlocker = null,
    note: ?[]const u8 = null,
    help: ?[]const u8 = null,
};

/// The append lock fixes membership until the single closing record. A runner
/// or session may itself need to append, so only try their locks, never wait.
pub fn boardClose(init: std.process.Init, output: *Output, cmd: BoardCommand, state: []const u8, cli: []const u8, board: agent.Board.Board, json: bool, writer: *Io.Writer) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    const reason_flag = if (cmd.reason) |reason| try std.fmt.allocPrint(arena, " --reason {s}", .{try shellQuote(arena, reason)}) else "";
    const again = try std.fmt.allocPrint(arena, "{s} board {t} --board {s}{s}", .{ cli, cmd.verb, board.name, reason_flag });
    if (Config.nonempty(init.environ_map.get("AGENT_SESSION_ID")) != null) {
        return usage(output, writer, json, "only the local operator can close or reopen a board", try std.fmt.allocPrint(arena, "ask the operator to run: {s}", .{again}));
    }
    const guard = (try board.lifecycle(io, arena, gpa)) orelse {
        return usage(output, writer, json, try std.fmt.allocPrint(arena, "board {s} does not exist", .{board.name}), try std.fmt.allocPrint(arena, "run `{s} board list --all` to see all boards", .{cli}));
    };
    defer guard.deinit();
    const fold = guard.fold;
    const history = try std.fmt.allocPrint(arena, "browse with `{s} board read --board {s} --history` or reopen with `{s} board reopen --board {s}`", .{ cli, board.name, cli, board.name });
    if (cmd.verb == .reopen or fold.archived) {
        const reopening = cmd.verb == .reopen;
        if (reopening) try guard.setArchived(false, null);
        const receipt: BoardCloseToon = .{
            .board = board.name,
            .status = if (!reopening) .closed else if (fold.archived) .reopened else .already_open,
            .note = if (!reopening) "already archived" else if (fold.archived) "history kept, no seats or runner restarted, no old mail delivered" else "already open, no changes",
            .help = if (reopening) try std.fmt.allocPrint(arena, "run `{s} board join --board {s} --as <peer>` to take a seat", .{ cli, board.name }) else history,
        };
        return if (json) store.line(writer, receipt) else toonLine(writer, receipt);
    }
    var seats: std.ArrayList(agent.Board.PeerSnapshot) = .empty;
    for (fold.peers) |peer| {
        if (peer.active) try seats.append(arena, peer);
    }
    var blockers: std.ArrayList(BoardCloseBlocker) = .empty;
    const dir = try Io.Dir.cwd().openDir(io, try board.dirPath(arena), .{});
    defer dir.close(io);
    const lock = try dir.createFile(io, runner.lock_name, .{ .truncate = false, .read = true, .permissions = .fromMode(0o600) });
    defer lock.close(io);
    if (!try lock.tryLock(io, .shared)) {
        const info = try runner.probe(io, arena, board);
        try blockers.append(arena, .{
            .who = agent.Board.runner_name,
            .blocker = if (info) |live| try std.fmt.allocPrint(arena, "the runner is live (pid {d})", .{live.pid}) else "the runner lock is held",
            .fix = try std.fmt.allocPrint(arena, "{s} board run --board {s} --stop --drain", .{ cli, board.name }),
        });
    }

    const sessions = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
    const owners = try arena.alloc(?store.Owner, seats.items.len);
    @memset(owners, null);
    defer for (owners) |owner| if (owner) |held| held.deinit();
    for (seats.items, owners) |peer, *owner| {
        if (peer.harness) |harness| {
            owner.* = store.Owner.open(io, arena, gpa, sessions, harness.session_id) catch |err| switch (err) {
                error.FileNotFound => null,
                error.SessionBusy => busy: {
                    try blockers.append(arena, .{
                        .who = peer.name,
                        .blocker = try std.fmt.allocPrint(arena, "a turn is running in session {s}", .{harness.session_id}),
                        .fix = try std.fmt.allocPrint(arena, "let it finish, then close again; `{s} board status --board {s}` shows what it is doing", .{ cli, board.name }),
                    });
                    break :busy null;
                },
                else => return err,
            };
            if (owner.*) |held| if (held.session.state != .closed and held.session.selection.provider == .codex and held.session.nativeId() != null) {
                var why: ?[]const u8 = null;
                checkProviderHome(init, held.session.selection, &why) catch |err| try blockers.append(arena, .{
                    .who = peer.name,
                    .blocker = why orelse @errorName(err),
                    .fix = "set that variable, then close again",
                });
            };
        }
        if (peer.worktree) |worktree| if (try worktreeHolds(io, arena, worktree, peer.name)) |held| try blockers.append(arena, .{
            .who = peer.name,
            .blocker = held,
            .fix = try worktreeRecovery(io, arena, worktree, try std.fmt.allocPrint(arena, "{s} board leave --board {s} --as {s} --close", .{ cli, board.name, peer.name })),
        });
    }
    if (blockers.items.len > 0) {
        const receipt: BoardCloseToon = .{
            .board = board.name,
            .status = .blocked,
            .blockers = blockers.items,
            .note = try std.fmt.allocPrint(arena, "nothing was closed; all {d} seats are as they were", .{seats.items.len}),
            .help = try std.fmt.allocPrint(arena, "clear each blocker, then run again: {s}", .{again}),
        };
        (if (json) store.line(writer, receipt) else toonLine(writer, receipt)) catch {};
        output.reported = true;
        return error.BoardCloseBlocked;
    }

    var closed: std.ArrayList(BoardCloseSeat) = .empty;
    const halted: ?BoardCloseBlocker = for (seats.items, owners) |peer, *owner| {
        if (owner.*) |*held| {
            var why: ?[]const u8 = null;
            closeSession(init, held, &why) catch |err| break .{
                .who = peer.name,
                .blocker = why orelse @errorName(err),
                .fix = "the seat is kept; fix that, then close again",
            };
        }
        if (peer.worktree) |worktree| if (try agent.seat_worktree.remove(io, arena, worktree)) |refusal| break .{
            .who = peer.name,
            .blocker = try std.fmt.allocPrint(arena, "Git could not remove the worktree or branch: {s}", .{refusal.message}),
            .fix = "the seat is kept; fix that, then close again",
        };
        try closed.append(arena, .{
            .peer = peer.name,
            .session = if (peer.harness) |harness| harness.session_id else null,
            .release = if (owner.*) |held| held.session.release else null,
            .removed = if (peer.worktree) |worktree| try std.fmt.allocPrint(arena, "worktree {s} and branch {s}", .{ worktree.path, worktree.branch }) else null,
            .unread = (try fold.unread(arena, peer, false)).len,
        });
    } else null;
    if (halted == null) try guard.setArchived(true, cmd.reason);
    const receipt: BoardCloseToon = .{
        .board = board.name,
        .status = if (halted == null) .closed else .incomplete,
        .closed = closed.items,
        .blockers = if (halted) |failure| try arena.dupe(BoardCloseBlocker, &.{failure}) else null,
        .note = if (halted != null)
            try std.fmt.allocPrint(arena, "board still open, cleanup finished for {d} of {d} seats before the failure", .{ closed.items.len, seats.items.len })
        else
            "archived, all seats and claims released, history kept",
        .help = if (halted != null)
            try std.fmt.allocPrint(arena, "retry cleanup and archive: {s}", .{again})
        else
            history,
    };
    (if (json) store.line(writer, receipt) else toonLine(writer, receipt)) catch |err| {
        if (err != error.WriteFailed) return err;
    };
    if (halted != null) {
        output.reported = true;
        return error.BoardCloseBlocked;
    }
}

pub fn boardRun(init: std.process.Init, output: *Output, cmd: BoardCommand, state: []const u8, board: agent.Board.Board, json: bool, writer: *Io.Writer, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    output.peer = agent.Board.runner_name;
    const io = init.io;
    const executable: []const u8 = std.process.executablePathAlloc(io, arena) catch "agent";
    if (cmd.stop) {
        const active = try runner.probe(io, arena, board);
        if (active) |info| {
            std.posix.kill(@intCast(info.pid), .TERM) catch {};
            var tries: usize = 0;
            while (tries < 200 and (try runner.probe(io, arena, board)) != null) : (tries += 1) try io.sleep(.fromMilliseconds(50), .awake);
            if (tries == 200) return fail(arena, diagnostic, error.RunnerActive, "The runner on board {s} (pid {d}) did not stop.", .{ board.name, info.pid });
        }
        // Detached turns own their own session locks. Even a previously stopped
        // runner may have left active turns behind. Never signal those turns.
        if (cmd.drain) {
            const deadline: ?Io.Clock.Timestamp = if (cmd.timeout) |limit| .fromNow(io, .{ .raw = limit, .clock = .awake }) else null;
            const fold = try board.foldPeers(io, arena, init.gpa);
            for (fold.peers) |peer| {
                if (!peer.active) continue;
                const seat = peer.harness orelse continue;
                while (try inspect.sessionStatus(io, init.gpa, state, seat.session_id) == .running) {
                    if (deadline) |at| if (at.durationFromNow(io).raw.nanoseconds <= 0)
                        return fail(arena, diagnostic, error.WaitTimeout, "Runner stopped. Drain timed out with {s} still running. No turns were cancelled. Check board status or repeat --stop --drain.", .{peer.name});
                    try io.sleep(.fromMilliseconds(250), .awake);
                }
            }
        }
        return dispatch.writeReceipt(writer, json, .{
            .peer = agent.Board.runner_name,
            .state = .idle,
            .detail = if (cmd.drain) "stopped and drained" else if (active != null) "stopped" else "no runner on this board",
            .pid = if (active) |info| info.pid else null,
        });
    }
    const max_turns = try std.fmt.allocPrint(arena, "{d}", .{cmd.max_turns orelse 30});
    const notify = cmd.notify orelse "coordinator";
    if (cmd.detach) {
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.appendSlice(arena, &.{ executable, "board", "run", "--board", board.name, "--state-dir", state, "--max-turns", max_turns, "--notify", notify });
        if (cmd.check_in) |every| try argv.appendSlice(arena, &.{ "--check-in", try std.fmt.allocPrint(arena, "{d}s", .{every.toSeconds()}), "--council", cmd.council.? });
        const admission = dispatch.launch(io, arena, init.gpa, init.environ_map, argv.items, try std.fs.path.join(arena, &.{ state, "zig/admissions" })) catch |err| switch (err) {
            error.NoAdmission => return fail(arena, diagnostic, err, "The runner ended before it reported. Run agent board run --board {s} without --detach to see why.", .{board.name}),
            else => return err,
        };
        try dispatch.writeReceipt(writer, json, admission);
        if (admission.state == .failed) {
            output.reported = true;
            return error.BoardUsage;
        }
        std.process.exit(0);
    }
    var signals: Signals = .{};
    try signals.install();
    defer signals.restore();
    const after = if (cmd.council) |council| start: {
        const fold = try board.foldPeers(io, arena, init.gpa);
        var names = std.mem.splitScalar(u8, council, ',');
        var turns: usize = 0;
        while (names.next()) |name| {
            const member = fold.seat(name) orelse return fail(arena, diagnostic, error.PeerNotFound, "Council member {s} has no seat on board {s}. Choose an active peer from agent board status --board {s}.", .{ name, board.name, board.name });
            if (member.harness != null) turns += 1;
        }
        if (turns > (cmd.max_turns orelse 30)) return fail(arena, diagnostic, error.UnexpectedArgument, "The council needs {d} automatic turns per review. Choose fewer seats or pass --max-turns {d} or higher.", .{ turns, turns });
        break :start fold.head_seq;
    } else 0;
    var active = runner.start(io, init.gpa, .{
        .board = board,
        .state = state,
        .executable = executable,
        .environ_map = init.environ_map,
        .max_turns = cmd.max_turns orelse 30,
        .notify = notify,
        .check_in = if (cmd.check_in) |every| .{ .every = every, .council = cmd.council.?, .after = after } else null,
        .cancel = &signals.cancel,
        .echo = if (output.admission == null) writer else null,
    }) catch |err| switch (err) {
        error.RunnerActive => {
            const info = runner.probe(io, arena, board) catch null;
            return fail(arena, diagnostic, err, "Board {s} already has a runner (pid {d}). Stop it with: agent board run --board {s} --stop", .{ board.name, if (info) |i| i.pid else 0, board.name });
        },
        else => return err,
    };
    defer active.deinit();
    output.admit(.{ .peer = agent.Board.runner_name, .state = .running, .pid = active.runner.info.pid, .detail = try std.fmt.allocPrint(arena, "waking peers on board {s}, max-turns {s}", .{ board.name, max_turns }) });
    try active.loop();
}
