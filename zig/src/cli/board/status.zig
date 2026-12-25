//! Board status projection, peer activity calculation, and status TOON rendering.
const std = @import("std");
const agent = @import("agent");
const store = @import("../store.zig");
const inspect = @import("../inspect.zig");
const output = @import("../output.zig");
const runner = @import("runner.zig");
const views = @import("views.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const toonLine = output.toonLine;
const formatInlinePreview = views.formatInlinePreview;

pub const BoardStatusPeerRow = struct {
    name: []const u8,
    state: PeerState,
    provider: ?[]const u8,
    model: ?[]const u8,
    role: ?[]const u8,
    unread: usize,
    auto_turns: usize = 0,
    /// For a running peer: how long its turn has run and what it last did.
    activity: ?[]const u8,
    last_post: ?[]const u8,
};

pub const BoardPosterRow = struct {
    name: []const u8,
    last_seq: u64,
    preview: []const u8,
};

pub const BoardStatusToon = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    exists: ?bool = null,
    archived: ?bool = null,
    head_seq: ?u64 = null,
    messages: ?usize = null,
    active_peers: ?usize = null,
    runner: ?[]const u8 = null,
    peers: []const BoardStatusPeerRow = &.{},
    worktrees: []const BoardWorktreeRow = &.{},
    claims: []const BoardClaimRow = &.{},
    posters: []const BoardPosterRow = &.{},
    note: ?[]const u8 = null,
    help: ?[]const u8 = null,
};

pub const BoardWorktreeRow = struct {
    peer: []const u8,
    branch: []const u8,
    path: []const u8,
    /// Commits the origin checkout does not have yet.
    ahead: usize,
    dirty: usize,
};

pub const BoardClaimRow = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    who: []const u8,
    path: []const u8,
    /// Populated only when claims span multiple repositories; `codec.Toon` drops the column when all null.
    repo: ?[]const u8 = null,
};

/// What `board claim` and `board unclaim` print, as TOON or JSON.
pub const PeerState = enum { running, idle, interrupted, interactive, closed, left };

pub const PeerStatus = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    name: []const u8,
    state: PeerState,
    /// Absent, with `provider`, for an interactive seat.
    session_id: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    role: ?[]const u8 = null,
    access: ?agent.Access = null,
    /// Messages for this peer that it has yet to see.
    unread: usize = 0,
    auto_turns: usize = 0,
    /// One below the peer's first unread message.
    committed_through: u64,
    active_run_id: ?[]const u8 = null,
    /// When the running turn started.
    turn_started_ms: ?i64 = null,
    /// When its provider last reported anything.
    last_event_ms: ?i64 = null,
    /// What it was last seen doing.
    doing: ?[]const u8 = null,
    last_outcome: ?agent.Board.TurnOutcome = null,
    last_activity_ms: i64,
    left_reason: ?[]const u8 = null,
    worktree: ?PeerWorktree = null,
};

/// A seated peer's worktree as Git reports it now.
pub const PeerWorktree = struct {
    path: []const u8,
    branch: []const u8,
    base: []const u8,
    origin: []const u8,
    repo: []const u8,
    /// `checkout` when Git reads the path as this peer's worktree.
    presence: enum { gone, checkout, unreadable },
    /// The branch HEAD is on. Empty when detached.
    head: []const u8,
    /// Changed and untracked paths.
    dirty: usize,
    /// Commits the origin checkout does not have. Null when Git cannot say.
    ahead: ?usize,
};

pub const BoardStatus = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    board: []const u8,
    head_seq: u64,
    archived: ?bool = null,
    incomplete: ?bool = null,
    /// Present while `agent board run` holds the board.
    runner: ?runner.Info = null,
    now_ms: i64,
    peers: []const PeerStatus,
    claims: []const agent.Board.Claim = &.{},
};

/// `session` is how the peer's session stands, by its checkpoint and its turn
/// lock. Null when the session cannot be read.
pub fn derivePeerState(peer: agent.Board.PeerSnapshot, session: ?inspect.Status) PeerState {
    if (!peer.active) return .left;
    if (peer.harness == null) return .interactive;
    return switch (session orelse return .closed) {
        .running => .running,
        .idle => .idle,
        .interrupted => .interrupted,
        .closed => .closed,
    };
}

pub const PeerPostMeta = struct {
    last_post_seq: ?u64 = null,
    last_post_preview: ?[]const u8 = null,
};

pub const PosterSummary = struct {
    name: []const u8,
    last_post_seq: u64,
    last_post_preview: []const u8,
};

pub const BoardStatusView = struct {
    wire: BoardStatus,
    board_exists: bool,
    message_count: usize,
    peer_posts: []const PeerPostMeta,
    unseated_posters: []const PosterSummary,
};

/// Never waits for a session's lock, so a running turn does not block it.
pub fn boardStatus(io: Io, arena: Allocator, gpa: Allocator, state: []const u8, board: agent.Board.Board) !BoardStatusView {
    const fold = try board.foldPeers(io, arena, gpa);
    const peers = try arena.alloc(PeerStatus, fold.peers.len);
    const peer_posts = try arena.alloc(PeerPostMeta, fold.peers.len);
    for (peers, peer_posts, fold.peers) |*status, *post_meta, peer| {
        const info: ?inspect.SessionInspection = if (peer.harness) |harness| inspect.inspectSession(io, gpa, arena, state, harness.session_id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        } else null;
        const peer_state = derivePeerState(peer, if (info) |i| i.status else null);
        const progress = if (peer_state == .running) info.?.progress else null;
        const unread = if (peer.active) try fold.unread(arena, peer, false) else &.{};
        status.* = .{
            .name = peer.name,
            .state = peer_state,
            .session_id = if (peer.harness) |harness| harness.session_id else null,
            .provider = if (peer.harness) |harness| harness.provider else null,
            .model = if (peer.harness) |harness| harness.model else null,
            .role = peer.label orelse peer.role,
            .access = peer.access,
            .unread = unread.len,
            .auto_turns = peer.auto_turns,
            .committed_through = if (unread.len > 0) unread[0].seq - 1 else fold.head_seq,
            .active_run_id = peer.active_run_id,
            .turn_started_ms = if (peer_state == .running) peer.active_started_ms else null,
            .last_event_ms = if (progress) |p| p.last_event_ms else null,
            .doing = if (progress) |p| p.doing else null,
            .last_outcome = peer.last_outcome,
            .last_activity_ms = peer.last_activity_ms,
            .left_reason = peer.left_reason,
            .worktree = if (peer.active) if (peer.worktree) |owned| view: {
                const now = try agent.seat_worktree.inspect(io, arena, owned);
                break :view .{
                    .path = owned.path,
                    .branch = owned.branch,
                    .base = owned.base,
                    .origin = owned.origin,
                    .repo = owned.repo,
                    .presence = switch (now.presence) {
                        .gone => .gone,
                        .checkout => .checkout,
                        .unreadable => .unreadable,
                    },
                    .head = now.head,
                    .dirty = now.dirty,
                    .ahead = now.ahead,
                };
            } else null else null,
        };
        post_meta.* = .{
            .last_post_seq = peer.last_post_seq,
            .last_post_preview = if (peer.last_post_text) |txt| try formatInlinePreview(arena, txt, 60) else null,
        };
    }
    const posters = try arena.alloc(PosterSummary, fold.unseated_posters.len);
    for (posters, fold.unseated_posters) |*out_poster, p| {
        out_poster.* = .{
            .name = p.name,
            .last_post_seq = p.last_post_seq,
            .last_post_preview = try formatInlinePreview(arena, p.last_post_text, 60),
        };
    }
    return .{
        .wire = .{
            .board = board.name,
            .head_seq = fold.head_seq,
            .archived = if (fold.archived) true else null,
            .incomplete = if (fold.corrupt) true else null,
            .runner = if (runner.probe(io, arena, board) catch null) |info| info.withUsage(fold) else null,
            .now_ms = store.now(io),
            .peers = peers,
            .claims = fold.claims,
        },
        .board_exists = fold.board_exists,
        .message_count = fold.messages.len,
        .peer_posts = peer_posts,
        .unseated_posters = posters,
    };
}

pub fn buildBoardStatusToon(arena: Allocator, view: BoardStatusView, cli: []const u8) !BoardStatusToon {
    const status = view.wire;
    if (!view.board_exists) {
        return .{
            .board = status.board,
            .exists = false,
            .help = try std.fmt.allocPrint(arena, "run `{s} board post --board {s} '<message>'` to create it", .{ cli, status.board }),
        };
    }
    var active: usize = 0;
    var running = false;
    for (status.peers) |peer| {
        if (peer.state == .running) running = true;
        if (peer.state != .left and peer.state != .closed) active += 1;
    }
    const peer_rows = try arena.alloc(BoardStatusPeerRow, status.peers.len);
    for (peer_rows, status.peers, view.peer_posts) |*row, peer, post_meta| {
        row.* = .{
            .name = peer.name,
            .state = peer.state,
            .provider = peer.provider,
            .model = peer.model,
            .role = peer.role,
            .unread = peer.unread,
            .auto_turns = peer.auto_turns,
            .activity = try peerActivity(arena, peer, status.now_ms),
            .last_post = if (post_meta.last_post_seq) |seq|
                try std.fmt.allocPrint(arena, "#{d} {s}", .{ seq, post_meta.last_post_preview orelse "" })
            else
                null,
        };
    }
    var worktree_rows: std.ArrayList(BoardWorktreeRow) = .empty;
    for (status.peers) |peer| {
        const owned = peer.worktree orelse continue;
        try worktree_rows.append(arena, .{
            .peer = peer.name,
            .branch = owned.branch,
            .path = if (owned.presence != .checkout)
                try std.fmt.allocPrint(arena, "{s} ({t})", .{ owned.path, owned.presence })
            else if (owned.ahead == null)
                try std.fmt.allocPrint(arena, "{s} (cannot compare with {s})", .{ owned.path, owned.origin })
            else
                owned.path,
            .ahead = owned.ahead orelse 0,
            .dirty = owned.dirty,
        });
    }
    const span_repos = for (status.claims) |claim| {
        if (!eql(u8, claim.repo orelse "", status.claims[0].repo orelse "")) break true;
    } else false;
    const claim_rows = try arena.alloc(BoardClaimRow, status.claims.len);
    for (claim_rows, status.claims) |*row, claim| {
        row.* = .{
            .who = claim.holder,
            .path = claim.path,
            .repo = if (span_repos) claim.repo orelse "none" else null,
        };
    }
    const poster_rows = try arena.alloc(BoardPosterRow, view.unseated_posters.len);
    for (poster_rows, view.unseated_posters) |*row, poster| {
        row.* = .{
            .name = poster.name,
            .last_seq = poster.last_post_seq,
            .preview = poster.last_post_preview,
        };
    }
    return .{
        .board = status.board,
        .head_seq = status.head_seq,
        .archived = status.archived,
        .messages = view.message_count,
        .active_peers = active,
        .runner = if (status.runner) |r|
            try r.summary(arena)
        else if (running)
            "none (existing turns can finish without a runner)"
        else
            "none",
        .peers = peer_rows,
        .worktrees = worktree_rows.items,
        .claims = claim_rows,
        .posters = poster_rows,
        .note = if (status.incomplete == true) "Incomplete board log. Check versions before writing." else if (peer_rows.len == 0 and poster_rows.len == 0 and status.claims.len == 0)
            try std.fmt.allocPrint(arena, "0 peers on board '{s}'", .{status.board})
        else
            null,
        .help = if (worktree_rows.items.len > 0)
            try std.fmt.allocPrint(arena, "merge a peer's work from the checkout it was seated in with `git merge <branch>`, then run `{s} board leave --board {s} --as <peer> --close` to remove its worktree and branch", .{ cli, status.board })
        else
            null,
    };
}

/// `3m12s` for a running turn.
pub fn elapsed(arena: Allocator, ms: i64) ![]const u8 {
    return agent.text.formatDuration(arena, ms, "");
}

/// How long a running peer's turn has run, and its last step. Null otherwise.
pub fn peerActivity(arena: Allocator, peer: PeerStatus, now_ms: i64) !?[]const u8 {
    if (peer.state != .running) return null;
    var out: Io.Writer.Allocating = .init(arena);
    if (peer.turn_started_ms) |started| try out.writer.print("{s}", .{try elapsed(arena, now_ms - started)});
    if (peer.last_event_ms) |at| {
        try out.writer.print("{s}{s}", .{ if (out.written().len == 0) "" else ", ", try agent.text.formatDuration(arena, now_ms - at, " ago") });
        if (peer.doing) |doing| try out.writer.print(": {s}", .{try formatInlinePreview(arena, doing, 70)});
    }
    return if (out.written().len == 0) null else try out.toOwnedSlice();
}

/// One line on every active peer, such as
/// `author(running 3m12s, 8s ago: running Bash: zig build), verifier(idle)`.
pub fn peerLine(arena: Allocator, status: BoardStatus) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    for (status.peers) |peer| {
        if (peer.state == .left) continue;
        try out.writer.print("{s}{s}({t}", .{ if (out.written().len == 0) "" else ", ", peer.name, peer.state });
        if (try peerActivity(arena, peer, status.now_ms)) |activity| try out.writer.print(" {s}", .{activity});
        try out.writer.writeByte(')');
    }
    return out.toOwnedSlice();
}

/// After a read or a wait: who is working, so that no second command is needed to tell.
pub fn writePeerLine(io: Io, arena: Allocator, gpa: Allocator, writer: *Io.Writer, state: []const u8, board: agent.Board.Board) void {
    const view = boardStatus(io, arena, gpa, state, board) catch return;
    const line = peerLine(arena, view.wire) catch return;
    if (line.len == 0) return;
    toonLine(writer, struct { peers: []const u8 }{ .peers = line }) catch {};
}

pub fn formatStatus(arena: Allocator, writer: *Io.Writer, view: BoardStatusView, cli: []const u8) !void {
    return toonLine(writer, try buildBoardStatusToon(arena, view, cli));
}

test "peer state follows the seat and the session's lock" {
    const testing = std.testing;
    const seated: agent.Board.PeerSnapshot = .{ .name = "amy", .active = true, .joined_seq = 1, .harness = .{ .session_id = "s", .provider = "codex" }, .workdir = "/w" };
    var running_peer = seated;
    running_peer.active_run_id = "run_1";
    var left_peer = seated;
    left_peer.active = false;

    for ([_]struct { PeerState, agent.Board.PeerSnapshot, ?inspect.Status }{
        .{ .left, left_peer, .running },
        .{ .closed, seated, null },
        .{ .closed, running_peer, .closed },
        .{ .idle, seated, .idle },
        .{ .running, running_peer, .running },
        // The board still names a run, but nothing holds the session's lock.
        .{ .interrupted, running_peer, .interrupted },
        .{ .interactive, .{ .name = "you", .active = true, .joined_seq = 2, .workdir = "/w" }, null },
    }) |case| try testing.expectEqual(case[0], derivePeerState(case[1], case[2]));
}
