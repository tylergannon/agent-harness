//! An append-only swarm message bus. A Board borrows its root and name.
//! Returned paths, record slices, and snapshots belong to the caller's arena.
const std = @import("std");
const agent = @import("root.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Cancel = agent.Cancel;
const Json = agent.codec.Json;

const private_dir: Io.File.Permissions = .fromMode(0o700);
const private_file: Io.File.Permissions = .fromMode(0o600);
const scratch_limit = 64 * 1024;
const log_name = "log.jsonl";
const scope_name = "scope.json";

pub const MessageKind = enum { brief, note, question, handoff, done };
pub const TurnOutcome = enum { not_started, refused, completed, unknown };

/// A linked Git worktree that belongs to one seat.
pub const Worktree = struct {
    path: []const u8,
    branch: []const u8,
    /// The commit the branch started from.
    base: []const u8,
    /// Top level of the checkout the peer was seated from.
    origin: []const u8,
    /// The common Git directory, which every linked worktree shares.
    repo: []const u8,
};

pub const Joined = struct {
    session_id: []const u8,
    provider: []const u8,
    model: ?[]const u8 = null,
    workdir: []const u8,
    role: ?[]const u8 = null,
    worktree: ?Worktree = null,
    /// What every later turn of the seat gets unless that turn names another.
    /// Null in a log written before seats kept it.
    access: ?agent.Access = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Message = struct {
    /// Null addresses everyone on the board.
    to: ?[]const u8 = null,
    kind: MessageKind = .note,
    reply_to: ?u64 = null,
    text: []const u8,
    /// Written by releases that kept a directory per run. Read, never written.
    run_path: ?[]const u8 = null,
    truncated: ?bool = null,
    /// The session whose answer this is, when a turn posted it.
    session_id: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const TurnStarted = struct {
    run_id: []const u8,
    offered_through: u64,
    /// Written by releases that kept an event log per run. Read, never written.
    events_path: ?[]const u8 = null,
    /// The board's runner started the turn. Counted against its budget.
    auto: ?bool = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const TurnFinished = struct {
    run_id: []const u8,
    outcome: TurnOutcome,
    committed_through: ?u64 = null,
    /// Written by releases that kept a directory per run. Read, never written.
    run_path: ?[]const u8 = null,
    diagnostic: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Left = struct {
    reason: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

/// Declared ownership of paths. Nothing enforces it.
pub const Claimed = struct {
    /// The common Git directory the paths are relative to. Null outside Git,
    /// where the paths are absolute.
    repo: ?[]const u8 = null,
    paths: []const []const u8,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Unclaimed = struct {
    repo: ?[]const u8 = null,
    /// Empty releases every claim the holder has on the board.
    paths: []const []const u8,

    pub const json_schema = .{ .require_nullable_fields = false };
};

/// A peer read its own mail through this sequence number while its turn ran.
pub const Seen = struct {
    through: u64,
};

pub const Body = union(enum) {
    joined: Joined,
    message: Message,
    turn_started: TurnStarted,
    turn_finished: TurnFinished,
    left: Left,
    seen: Seen,
    claimed: Claimed,
    unclaimed: Unclaimed,
};

pub const Claim = struct {
    holder: []const u8,
    repo: ?[]const u8,
    path: []const u8,
    seq: u64,

    fn lessThan(_: void, a: Claim, b: Claim) bool {
        return switch (std.mem.order(u8, a.holder, b.holder)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.order(u8, a.path, b.path) == .lt,
        };
    }
};

/// The path a second claim ran into, and who holds it.
pub const Overlap = struct { path: []const u8, held: []const u8, holder: []const u8 };

pub const ClaimResult = struct {
    /// Null when every path was already held by the claimant.
    seq: ?u64,
    claimed: []const []const u8,
    overlaps: []const Overlap,
};

pub const UnclaimResult = struct {
    /// Null when there was nothing to release.
    seq: ?u64,
    released: []const Claim,
};

fn sameRepo(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |left| if (b) |right| std.mem.eql(u8, left, right) else false else b == null;
}

fn containsPath(paths: []const []const u8, path: []const u8) bool {
    for (paths) |candidate| if (std.mem.eql(u8, candidate, path)) return true;
    return false;
}

/// True when the paths are equal or one lies inside the other. `.` is the
/// repository root.
pub fn pathsOverlap(a: []const u8, b: []const u8) bool {
    if (std.mem.eql(u8, a, ".") or std.mem.eql(u8, b, ".")) return true;
    const short, const long = if (a.len <= b.len) .{ a, b } else .{ b, a };
    if (!std.mem.startsWith(u8, long, short)) return false;
    return long.len == short.len or long[short.len] == '/';
}

/// The claims in force after each record so far.
const ClaimSet = struct {
    items: std.ArrayList(Claim) = .empty,

    fn holds(self: ClaimSet, holder: []const u8, repo: ?[]const u8, path: []const u8) bool {
        for (self.items.items) |claim| {
            if (std.mem.eql(u8, claim.holder, holder) and sameRepo(claim.repo, repo) and std.mem.eql(u8, claim.path, path)) return true;
        }
        return false;
    }

    fn released(claim: Claim, holder: []const u8, body: Body) bool {
        if (!std.mem.eql(u8, claim.holder, holder)) return false;
        return switch (body) {
            .left => true,
            .unclaimed => |info| info.paths.len == 0 or (sameRepo(claim.repo, info.repo) and containsPath(info.paths, claim.path)),
            else => false,
        };
    }

    /// The record's strings have to outlive the set.
    fn apply(self: *ClaimSet, gpa: Allocator, record: BoardRecord) !void {
        switch (record.body) {
            .claimed => |info| for (info.paths) |path| {
                if (self.holds(record.from, info.repo, path)) continue;
                try self.items.append(gpa, .{ .holder = record.from, .repo = info.repo, .path = path, .seq = record.seq });
            },
            .left, .unclaimed => {
                var kept: usize = 0;
                for (self.items.items) |claim| {
                    if (released(claim, record.from, record.body)) continue;
                    self.items.items[kept] = claim;
                    kept += 1;
                }
                self.items.shrinkRetainingCapacity(kept);
            },
            else => {},
        }
    }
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

/// The board's runner posts under this name. It is never a seat.
pub const runner_name = "runner";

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

fn isMentionBoundaryBefore(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', '\r', '(', '[', '{', '"', '\'', ',', ':', ';' => true,
        else => false,
    };
}

fn isPeerNameChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
}

/// Returns true if `text` contains `@<peer_name>` at a clean token boundary
/// (never matching emails like `a@b.com` or prefixes like `@alice2`).
pub fn mentionsPeer(text: []const u8, peer_name: []const u8) bool {
    if (peer_name.len == 0) return false;
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, pos, '@')) |at| {
        pos = at + 1;
        if (at > 0 and !isMentionBoundaryBefore(text[at - 1])) continue;
        const start = at + 1;
        if (start + peer_name.len > text.len) continue;
        if (!std.mem.eql(u8, text[start .. start + peer_name.len], peer_name)) continue;
        const end = start + peer_name.len;
        if (end < text.len and isPeerNameChar(text[end])) continue;
        return true;
    }
    return false;
}

pub const ReadFilter = struct {
    after: u64 = 0,
    for_peer: ?[]const u8 = null,
    from: ?[]const u8 = null,
    kind: ?MessageKind = null,
    all_events: bool = false,
    limit: ?usize = null,
    last: ?usize = null,
    seqs: ?[]const u64 = null,

    fn normalized(self: ReadFilter) !ReadFilter {
        var result = self;
        if (self.for_peer) |peer| result.for_peer = try normalizePeerName(peer);
        if (self.from) |from| result.from = try normalizePeerName(from);
        return result;
    }

    fn matches(self: ReadFilter, record: BoardRecord) bool {
        if (self.seqs) |wanted| {
            for (wanted) |seq| if (seq == record.seq) return true;
            return false;
        }
        if (record.seq <= self.after) return false;
        if (self.from) |from| if (!std.mem.eql(u8, record.from, from)) return false;
        if (record.body != .message) return self.all_events and self.kind == null and self.for_peer == null;

        const message = record.body.message;
        if (self.kind) |kind| if (message.kind != kind) return false;
        if (self.for_peer) |peer| return addressedTo(record, peer);
        return true;
    }
};

pub const ReadResult = struct {
    records: []const BoardRecord,
    head_seq: u64,
    cursor: u64,
    total_matches: usize = 0,
    board_exists: bool = true,
    timed_out: bool = false,
};

pub const LeaveResult = union(enum) {
    /// Appended a new `left` record at this sequence number.
    left: u64,
    /// Peer already left at this sequence number; no new record appended.
    already_left: u64,
    /// Board does not exist or peer never joined or posted; no write performed.
    not_seated: enum { board_missing, never_participated },
};

pub const BoardSummary = struct {
    name: []const u8,
    head_seq: u64,
    message_count: usize,
    active_peers: usize,
    last_post_seq: u64 = 0,
    last_post_from: ?[]const u8 = null,
};

pub const WaitOptions = struct {
    filter: ReadFilter,
    /// When set, wake only when a message addressed to or mentioning this peer arrives,
    /// then return all records matching `filter` (so surrounding context is preserved).
    wake_for: ?[]const u8 = null,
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
    worktree: ?Worktree = null,
    access: ?agent.Access = null,
    active_run_id: ?[]const u8 = null,
    /// When the running turn started. Posts move `last_activity_ms`, not this.
    active_started_ms: ?i64 = null,
    active_offered_through: ?u64 = null,
    last_run_id: ?[]const u8 = null,
    last_outcome: ?TurnOutcome = null,
    last_diagnostic: ?[]const u8 = null,
    last_failed_offer: ?u64 = null,
    last_failed_run_id: ?[]const u8 = null,
    committed_through: u64 = 0,
    left_seq: ?u64 = null,
    left_reason: ?[]const u8 = null,
    last_activity_ms: i64 = 0,
    last_post_seq: ?u64 = null,
    last_post_text: ?[]const u8 = null,

    fn clearActiveRun(self: *PeerSnapshot) void {
        self.active_run_id = null;
        self.active_offered_through = null;
        self.active_started_ms = null;
    }

    fn apply(self: *PeerSnapshot, record: BoardRecord) void {
        switch (record.body) {
            .joined => unreachable,
            .message => |m| {
                self.last_post_seq = record.seq;
                self.last_post_text = m.text;
            },
            .turn_started => |info| {
                if (!self.active) return;
                self.active_run_id = info.run_id;
                self.active_offered_through = info.offered_through;
                self.active_started_ms = record.ts_ms;
            },
            .turn_finished => |info| {
                if (!self.active or !std.mem.eql(u8, self.active_run_id orelse return, info.run_id)) return;
                const offered = self.active_offered_through;
                self.clearActiveRun();
                self.last_run_id = info.run_id;
                self.last_outcome = info.outcome;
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
            .claimed, .unclaimed => {},
            .seen => |info| {
                if (self.active) self.committed_through = @max(self.committed_through, info.through);
            },
        }
        self.last_activity_ms = record.ts_ms;
    }

    fn lessThan(_: void, a: PeerSnapshot, b: PeerSnapshot) bool {
        return nameLessThan({}, a.name, b.name);
    }
};

pub const UnseatedPoster = struct {
    name: []const u8,
    last_post_seq: u64,
    last_post_text: []const u8,

    fn lessThan(_: void, a: UnseatedPoster, b: UnseatedPoster) bool {
        return nameLessThan({}, a.name, b.name);
    }
};

pub const FoldResult = struct {
    peers: []const PeerSnapshot,
    messages: []const BoardRecord,
    head_seq: u64,
    board_exists: bool = true,
    /// Sorted participants that posted messages on this board without ever joining as a seat.
    unseated_posters: []const UnseatedPoster = &.{},
    /// Claims in force, sorted by holder and then path.
    claims: []const Claim = &.{},
    /// Origin for boards written before scope metadata was added.
    first_join_workdir: ?[]const u8 = null,
    /// Whether a complete, nonempty log line could not be decoded.
    corrupt: bool = false,
    /// Where the runner started a turn, in log order.
    auto_starts: []const u64 = &.{},
    /// The newest message whose sender held no seat when it posted and is not
    /// the runner: the last word from outside the team.
    last_external: u64 = 0,

    pub fn hasParticipant(self: FoldResult, name: []const u8) bool {
        for (self.peers) |peer| {
            if (std.mem.eql(u8, peer.name, name)) return true;
        }
        for (self.claims) |claim| {
            if (std.mem.eql(u8, claim.holder, name)) return true;
        }
        for (self.messages) |record| {
            if (std.mem.eql(u8, record.from, name)) return true;
        }
        return false;
    }
};

pub const PostAnswer = union(enum) {
    broadcast,
    peer: []const u8,
};

pub const LiteralCommand = struct {
    executable: []const u8,
    state_dir: []const u8,
};

pub const PreambleOptions = struct {
    peer_name: []const u8,
    /// The common Git directory of the peer's checkout. Null outside Git.
    repo: ?[]const u8 = null,
    access: agent.Access = .full,
    post_answer: ?PostAnswer = null,
    max_bytes: usize = 8 * 1024,
    /// When set (e.g. codex-app-server), emit literal commands with no env vars.
    literal_command: ?LiteralCommand = null,
    /// The peer has the board_post and board_read tools this turn.
    tools: bool = false,
    /// Leave out mail at or below the last failed offer. Set for a turn the
    /// runner starts, so that mail which failed once is not offered in a loop.
    skip_failed: bool = false,
};

/// How peers behave on a board. A seated peer reads these in the preamble of
/// its first turn. The installable peer skill carries the same lines to
/// sessions that were not seated by this CLI, so the two never disagree.
pub const conventions = struct {
    pub const cite = "Refer to earlier messages as #SEQ instead of pasting them.";
    pub const lookup = "`board read --seqs A,B` prints any message in full.";
    pub const cursor = "A read or wait with --after ends with `cursor: N`. Pass that N as the next --after. Do not take a cursor from a `--seqs` or `--last` lookup, or from a message's own number: either can skip unread messages.";
    pub const address = "Address only whoever must act next, with --to NAME or @NAME. Broadcast only news everyone needs.";
    /// For a peer that runs `agent board` commands itself.
    pub const commanding = [_][]const u8{ cite, lookup, cursor, address };
};

pub const PreambleResult = struct { text: []const u8, offered_through: u64 };

pub const Board = struct {
    boards_root: []const u8,
    name: []const u8,
    creation_scope: ?agent.worktree.Identity = null,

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

    /// An optional origin to record if this handle writes the first record.
    pub fn withCreationScope(self: Board, scope: agent.worktree.Identity) Board {
        var scoped = self;
        scoped.creation_scope = scope;
        return scoped;
    }

    pub fn discoveryScope(self: Board, io: Io, arena: Allocator, gpa: Allocator) !?agent.worktree.Identity {
        const path = try std.fs.path.join(gpa, &.{ self.boards_root, self.name, scope_name });
        defer gpa.free(path);
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(scratch_limit)) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        defer gpa.free(bytes);
        return try Json(agent.worktree.Identity).decode(arena, bytes, null);
    }

    pub fn post(self: Board, io: Io, gpa: Allocator, from: []const u8, msg: Message) !u64 {
        if (msg.to) |to| try validatePeerName(to);
        return self.appendRecord(io, gpa, from, .{ .message = msg });
    }

    pub fn join(self: Board, io: Io, gpa: Allocator, peer: []const u8, info: Joined) !u64 {
        if (std.mem.eql(u8, peer, runner_name)) return error.InvalidPeerName;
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

    pub fn recordSeen(self: Board, io: Io, gpa: Allocator, peer: []const u8, through: u64) !u64 {
        return self.appendRecord(io, gpa, peer, .{ .seen = .{ .through = through } });
    }

    pub fn leave(self: Board, io: Io, gpa: Allocator, peer: []const u8, reason: ?[]const u8) !u64 {
        return self.appendRecord(io, gpa, peer, .{ .left = .{ .reason = reason } });
    }

    /// Idempotent leave: never creates a nonexistent board or appends duplicate `left` records.
    pub fn leaveIdempotent(self: Board, io: Io, gpa: Allocator, peer: []const u8, reason: ?[]const u8) !LeaveResult {
        try validatePeerName(peer);
        const log = (try LockedLog.open(self, io, gpa, .existing)) orelse return .{ .not_seated = .board_missing };
        defer log.close(io, gpa);
        const bytes = log.bytes;

        var max_seq: u64 = 0;
        var state: enum { none, active_or_posted, left } = .none;
        var last_left_seq: u64 = 0;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            _ = scratch.reset(.{ .retain_with_limit = scratch_limit });
            if (try decodeRecord(scratch.allocator(), line)) |record| {
                max_seq = @max(max_seq, record.seq);
                if (std.mem.eql(u8, record.from, peer)) switch (record.body) {
                    .joined, .message, .claimed => state = .active_or_posted,
                    .left => {
                        state = .left;
                        last_left_seq = record.seq;
                    },
                    else => {},
                };
            } else {
                max_seq = @max(max_seq, fallbackSequence(line));
            }
        }
        switch (state) {
            .none => return .{ .not_seated = .never_participated },
            .left => return .{ .already_left = last_left_seq },
            .active_or_posted => {},
        }

        const seq = std.math.add(u64, max_seq, 1) catch return error.SequenceExhausted;
        try log.append(io, gpa, seq, peer, .{ .left = .{ .reason = reason } });
        return .{ .left = seq };
    }

    /// Publish before the first record, under the same append lock. A
    /// subsequent first writer can replace it if no record was written.
    fn publishScope(self: Board, io: Io, gpa: Allocator, dir: Io.Dir) !void {
        const scope = self.creation_scope orelse return;
        var metadata = try dir.createFileAtomic(io, scope_name, .{ .replace = true, .permissions = private_file });
        defer metadata.deinit(io);
        var encoded: Io.Writer.Allocating = .init(gpa);
        defer encoded.deinit();
        try Json(agent.worktree.Identity).encode(&encoded.writer, scope);
        try metadata.file.writeStreamingAll(io, encoded.written());
        try metadata.file.sync(io);
        try metadata.replace(io);
    }

    fn appendRecord(self: Board, io: Io, gpa: Allocator, from: []const u8, body: Body) !u64 {
        try validatePeerName(from);
        const log = (try LockedLog.open(self, io, gpa, .create)).?;
        defer log.close(io, gpa);
        const bytes = log.bytes;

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
        if (seq == 1) try self.publishScope(io, gpa, log.dir);
        try log.append(io, gpa, seq, from, body);
        return seq;
    }

    pub fn read(self: Board, io: Io, arena: Allocator, gpa: Allocator, filter: ReadFilter) !ReadResult {
        const normalized = try filter.normalized();
        const loaded = try self.loadLogOptional(io, gpa);
        const bytes = loaded orelse return .{
            .records = &.{},
            .head_seq = 0,
            .cursor = if (normalized.limit != null and normalized.limit.? == 0) normalized.after else 0,
            .total_matches = 0,
            .board_exists = false,
        };
        defer gpa.free(bytes);
        return scanRead(arena, gpa, bytes, normalized);
    }

    fn loadLogOptional(self: Board, io: Io, gpa: Allocator) !?[]u8 {
        const path = try self.logPath(gpa);
        defer gpa.free(path);
        const file = (try openLog(io, path)) orelse return null;
        defer file.close(io);
        return try readBytes(file, io, gpa, try file.length(io));
    }

    pub fn wait(self: Board, io: Io, arena: Allocator, gpa: Allocator, opts: WaitOptions, cancel: ?*const Cancel) !ReadResult {
        if (opts.poll_interval.nanoseconds <= 0) @panic("poll_interval must be positive");
        const filter = try opts.filter.normalized();
        const wake_peer: ?[]const u8 = if (opts.wake_for) |peer| try normalizePeerName(peer) else null;
        const path = try self.logPath(gpa);
        defer gpa.free(path);
        const deadline: ?Io.Clock.Timestamp = if (opts.timeout) |timeout|
            .fromNow(io, .{ .raw = timeout, .clock = .awake })
        else
            null;
        var last_size: ?u64 = null;
        var last_head: u64 = 0;
        var board_exists = false;

        while (true) {
            if (cancel) |handle| try checkCancel(handle);
            try io.checkCancel();

            if (try openLog(io, path)) |file| {
                defer file.close(io);
                board_exists = true;
                const size = try file.length(io);
                if (size != last_size) {
                    last_size = size;
                    if (size != 0) {
                        const bytes = try readBytes(file, io, gpa, size);
                        defer gpa.free(bytes);
                        if (wake_peer) |peer| {
                            var trigger = filter;
                            trigger.for_peer = peer;
                            const probe = try scanProbe(gpa, bytes, trigger);
                            last_head = probe.head_seq;
                            if (probe.matched) return try scanRead(arena, gpa, bytes, filter);
                        } else {
                            const result = try scanRead(arena, gpa, bytes, filter);
                            last_head = result.head_seq;
                            if (result.records.len != 0) return result;
                        }
                    } else {
                        last_head = 0;
                    }
                }
            } else {
                board_exists = false;
                last_size = 0;
                last_head = 0;
            }

            var delay = opts.poll_interval;
            if (deadline) |at| {
                const remaining = at.durationFromNow(io).raw;
                if (remaining.nanoseconds <= 0) return .{
                    .records = &.{},
                    .head_seq = last_head,
                    .cursor = if (wake_peer != null) filter.after else last_head,
                    .total_matches = 0,
                    .board_exists = board_exists,
                    .timed_out = true,
                };
                delay.nanoseconds = @min(delay.nanoseconds, remaining.nanoseconds);
            }
            try io.sleep(delay, .awake);
        }
    }

    pub fn foldPeers(self: Board, io: Io, arena: Allocator, gpa: Allocator) !FoldResult {
        const loaded = try self.loadLogOptional(io, gpa);
        const bytes = loaded orelse return .{
            .peers = &.{},
            .messages = &.{},
            .head_seq = 0,
            .board_exists = false,
            .unseated_posters = &.{},
        };
        defer gpa.free(bytes);
        var peers: std.StringArrayHashMapUnmanaged(PeerSnapshot) = .empty;
        defer peers.deinit(gpa);
        var posters: std.StringArrayHashMapUnmanaged(UnseatedPoster) = .empty;
        defer posters.deinit(gpa);
        var messages: std.ArrayList(BoardRecord) = .empty;
        defer messages.deinit(gpa);
        var claims: ClaimSet = .{};
        defer claims.items.deinit(gpa);
        var auto_starts: std.ArrayList(u64) = .empty;
        defer auto_starts.deinit(gpa);

        var head: u64 = 0;
        var first_join_workdir: ?[]const u8 = null;
        var corrupt = false;
        var last_external: u64 = 0;
        var lines = completeLines(bytes);
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const record = (try decodeRecord(arena, line)) orelse {
                corrupt = true;
                continue;
            };
            head = @max(head, record.seq);
            try claims.apply(gpa, record);
            if (record.body == .joined) {
                const info = record.body.joined;
                if (first_join_workdir == null) first_join_workdir = info.workdir;
                try peers.put(gpa, record.from, .{
                    .name = record.from,
                    .active = true,
                    .joined_seq = record.seq,
                    .session_id = info.session_id,
                    .provider = info.provider,
                    .model = info.model,
                    .workdir = info.workdir,
                    .role = info.role,
                    .worktree = info.worktree,
                    .access = info.access,
                    .last_activity_ms = record.ts_ms,
                });
            } else {
                if (record.body == .message) {
                    // Judged as of this record: leaving or rejoining later changes nothing.
                    const seated = if (peers.get(record.from)) |peer| peer.active else false;
                    if (!seated and !std.mem.eql(u8, record.from, runner_name)) last_external = record.seq;
                    try messages.append(gpa, record);
                    try posters.put(gpa, record.from, .{
                        .name = record.from,
                        .last_post_seq = record.seq,
                        .last_post_text = record.body.message.text,
                    });
                }
                if (record.body == .turn_started and record.body.turn_started.auto == true) try auto_starts.append(gpa, record.seq);
                if (peers.getPtr(record.from)) |peer| peer.apply(record);
            }
        }
        const sorted = try arena.dupe(PeerSnapshot, peers.values());
        std.mem.sort(PeerSnapshot, sorted, {}, PeerSnapshot.lessThan);
        var unseated: std.ArrayList(UnseatedPoster) = .empty;
        defer unseated.deinit(gpa);
        for (posters.values()) |poster| {
            if (!peers.contains(poster.name)) try unseated.append(gpa, poster);
        }
        std.mem.sort(UnseatedPoster, unseated.items, {}, UnseatedPoster.lessThan);
        std.mem.sort(Claim, claims.items.items, {}, Claim.lessThan);
        return .{
            .peers = sorted,
            .messages = try arena.dupe(BoardRecord, messages.items),
            .head_seq = head,
            .board_exists = true,
            .unseated_posters = try arena.dupe(UnseatedPoster, unseated.items),
            .claims = try arena.dupe(Claim, claims.items.items),
            .first_join_workdir = first_join_workdir,
            .corrupt = corrupt,
            .auto_starts = try arena.dupe(u64, auto_starts.items),
            .last_external = last_external,
        };
    }

    /// Records the paths `from` does not hold yet, and reports every other
    /// holder's claim they run into. One lock covers the check and the append,
    /// so two racing claimants cannot both see an empty board.
    pub fn claim(self: Board, io: Io, arena: Allocator, gpa: Allocator, from: []const u8, repo: ?[]const u8, paths: []const []const u8) !ClaimResult {
        try validatePeerName(from);
        const log = (try LockedLog.open(self, io, gpa, .create)).?;
        defer log.close(io, gpa);
        var claims: ClaimSet = .{};
        defer claims.items.deinit(gpa);
        const max_seq = try log.foldClaims(arena, gpa, &claims);

        var fresh: std.ArrayList([]const u8) = .empty;
        var overlaps: std.ArrayList(Overlap) = .empty;
        for (paths) |path| {
            for (claims.items.items) |held| {
                if (std.mem.eql(u8, held.holder, from) or !sameRepo(held.repo, repo)) continue;
                if (pathsOverlap(held.path, path)) try overlaps.append(arena, .{ .path = path, .held = held.path, .holder = held.holder });
            }
            if (!claims.holds(from, repo, path) and !containsPath(fresh.items, path)) try fresh.append(arena, path);
        }
        if (fresh.items.len == 0) return .{ .seq = null, .claimed = &.{}, .overlaps = overlaps.items };
        const seq = std.math.add(u64, max_seq, 1) catch return error.SequenceExhausted;
        if (seq == 1) try self.publishScope(io, gpa, log.dir);
        try log.append(io, gpa, seq, from, .{ .claimed = .{ .repo = repo, .paths = fresh.items } });
        return .{ .seq = seq, .claimed = fresh.items, .overlaps = overlaps.items };
    }

    /// Releases the named paths in `repo`, or with no paths every claim `from`
    /// holds on the board. Never creates a board.
    pub fn unclaim(self: Board, io: Io, arena: Allocator, gpa: Allocator, from: []const u8, repo: ?[]const u8, paths: []const []const u8) !UnclaimResult {
        try validatePeerName(from);
        const log = (try LockedLog.open(self, io, gpa, .existing)) orelse return .{ .seq = null, .released = &.{} };
        defer log.close(io, gpa);
        var claims: ClaimSet = .{};
        defer claims.items.deinit(gpa);
        const max_seq = try log.foldClaims(arena, gpa, &claims);

        const body: Body = .{ .unclaimed = .{ .repo = if (paths.len == 0) null else repo, .paths = paths } };
        var released: std.ArrayList(Claim) = .empty;
        for (claims.items.items) |held| {
            if (ClaimSet.released(held, from, body)) try released.append(arena, held);
        }
        if (released.items.len == 0) return .{ .seq = null, .released = &.{} };
        const seq = std.math.add(u64, max_seq, 1) catch return error.SequenceExhausted;
        try log.append(io, gpa, seq, from, body);
        return .{ .seq = seq, .released = released.items };
    }

    pub fn summarize(self: Board, io: Io, arena: Allocator, gpa: Allocator) !BoardSummary {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const fold = try self.foldPeers(io, scratch.allocator(), gpa);
        var active: usize = 0;
        for (fold.peers) |peer| {
            if (peer.active) active += 1;
        }
        const last_msg = if (fold.messages.len > 0) fold.messages[fold.messages.len - 1] else null;
        return .{
            .name = self.name,
            .head_seq = fold.head_seq,
            .message_count = fold.messages.len,
            .active_peers = active,
            .last_post_seq = if (last_msg) |m| m.seq else 0,
            .last_post_from = if (last_msg) |m| try arena.dupe(u8, m.from) else null,
        };
    }

    pub fn buildPreamble(self: Board, io: Io, arena: Allocator, gpa: Allocator, opts: PreambleOptions) !PreambleResult {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const fold = try self.foldPeers(io, tmp, gpa);
        var result = try formatPreamble(tmp, self.name, fold, opts);
        result.text = try arena.dupe(u8, result.text);
        return result;
    }
};

/// The log with its append lock held. Whatever is decided from `bytes` stays
/// true until `close`.
const LockedLog = struct {
    dir: Io.Dir,
    lock: Io.File,
    file: Io.File,
    bytes: []u8,

    fn open(board: Board, io: Io, gpa: Allocator, mode: enum { create, existing }) !?LockedLog {
        const path = try board.dirPath(gpa);
        defer gpa.free(path);
        const dir = switch (mode) {
            .create => try Io.Dir.cwd().createDirPathOpen(io, path, .{ .permissions = private_dir }),
            .existing => Io.Dir.cwd().openDir(io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => return null,
                else => return err,
            },
        };
        errdefer dir.close(io);
        const lock = try dir.createFile(io, "append.lock", .{
            .truncate = false,
            .read = true,
            .lock = .exclusive,
            .permissions = private_file,
        });
        errdefer lock.close(io);
        const file = switch (mode) {
            .create => try dir.createFile(io, log_name, .{ .truncate = false, .read = true, .permissions = private_file }),
            .existing => dir.openFile(io, log_name, .{ .mode = .read_write }) catch |err| switch (err) {
                error.FileNotFound => {
                    lock.close(io);
                    dir.close(io);
                    return null;
                },
                else => return err,
            },
        };
        errdefer file.close(io);
        return .{ .dir = dir, .lock = lock, .file = file, .bytes = try readBytes(file, io, gpa, try file.length(io)) };
    }

    fn close(self: LockedLog, io: Io, gpa: Allocator) void {
        gpa.free(self.bytes);
        self.file.close(io);
        self.lock.close(io);
        self.dir.close(io);
    }

    /// Returns the highest sequence number in the log. Records are decoded
    /// into `arena`, which has to outlive `claims`.
    fn foldClaims(self: LockedLog, arena: Allocator, gpa: Allocator, claims: *ClaimSet) !u64 {
        var max_seq: u64 = 0;
        var lines = std.mem.splitScalar(u8, self.bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            if (try decodeRecord(arena, line)) |record| {
                max_seq = @max(max_seq, record.seq);
                try claims.apply(gpa, record);
            } else {
                max_seq = @max(max_seq, fallbackSequence(line));
            }
        }
        return max_seq;
    }

    fn append(self: LockedLog, io: Io, gpa: Allocator, seq: u64, from: []const u8, body: Body) !void {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        if (self.bytes.len != 0 and self.bytes[self.bytes.len - 1] != '\n') try out.writer.writeByte('\n');
        try Json(BoardRecord).encode(&out.writer, .{
            .seq = seq,
            .ts_ms = Io.Timestamp.now(io, .real).toMilliseconds(),
            .from = from,
            .body = body,
        });
        try out.writer.writeByte('\n');
        try self.file.writePositionalAll(io, out.written(), try self.file.length(io));
        try self.file.sync(io);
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
    return Json(BoardRecord).decode(allocator, line, null) catch |err| switch (err) {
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

fn scanProbe(gpa: Allocator, bytes: []const u8, filter: ReadFilter) !struct { matched: bool, head_seq: u64 } {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var head: u64 = 0;
    var matched = false;
    var lines = completeLines(bytes);
    while (lines.next()) |line| {
        _ = scratch.reset(.{ .retain_with_limit = scratch_limit });
        const record = (try decodeRecord(scratch.allocator(), line)) orelse continue;
        head = @max(head, record.seq);
        if (!matched and filter.matches(record)) matched = true;
    }
    return .{ .matched = matched, .head_seq = head };
}

fn scanRead(arena: Allocator, gpa: Allocator, bytes: []const u8, filter: ReadFilter) !ReadResult {
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var head: u64 = 0;
    var total_matches: usize = 0;
    var lines = completeLines(bytes);

    if (filter.last) |last_n| {
        const ring: [][]const u8 = if (last_n > 0) try gpa.alloc([]const u8, last_n) else &.{};
        defer if (last_n > 0) gpa.free(ring);
        var ring_count: usize = 0;
        var ring_pos: usize = 0;
        while (lines.next()) |line| {
            _ = scratch.reset(.{ .retain_with_limit = scratch_limit });
            const record = (try decodeRecord(scratch.allocator(), line)) orelse continue;
            head = @max(head, record.seq);
            if (filter.matches(record)) {
                total_matches += 1;
                if (last_n > 0) {
                    ring[ring_pos] = line;
                    ring_pos = (ring_pos + 1) % last_n;
                    if (ring_count < last_n) ring_count += 1;
                }
            }
        }
        const out = try arena.alloc(BoardRecord, ring_count);
        const start = if (ring_count == last_n and last_n > 0) ring_pos else 0;
        for (0..ring_count) |idx| {
            out[idx] = try Json(BoardRecord).decode(arena, ring[(start + idx) % last_n], null);
        }
        return .{
            .records = out,
            .head_seq = head,
            .cursor = head,
            .total_matches = total_matches,
            .board_exists = true,
        };
    }

    var records: std.ArrayList(BoardRecord) = .empty;
    defer records.deinit(gpa);
    while (lines.next()) |line| {
        _ = scratch.reset(.{ .retain_with_limit = scratch_limit });
        const record = (try decodeRecord(scratch.allocator(), line)) orelse continue;
        head = @max(head, record.seq);
        if (filter.matches(record)) {
            total_matches += 1;
            if (records.items.len < (filter.limit orelse std.math.maxInt(usize))) {
                try records.append(gpa, try Json(BoardRecord).decode(arena, line, null));
            }
        }
    }
    const cursor: u64 = if (filter.seqs != null) head else if (filter.limit) |limit| blk: {
        if (limit == 0) break :blk filter.after;
        if (records.items.len == limit) break :blk records.items[records.items.len - 1].seq;
        break :blk head;
    } else head;
    return .{
        .records = try arena.dupe(BoardRecord, records.items),
        .head_seq = head,
        .cursor = cursor,
        .total_matches = total_matches,
        .board_exists = true,
    };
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

const other_peer_max_bytes = 512;
const max_preamble_claims = 12;

fn shellQuote(arena: Allocator, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "'{s}'", .{try std.mem.replaceOwned(u8, arena, text, "'", "'\\''")});
}

fn formatAgentCmd(arena: Allocator, literal: ?LiteralCommand) ![]const u8 {
    const cmd = literal orelse return "$AGENT_BIN";
    return std.fmt.allocPrint(arena, "{s} --state-dir {s}", .{
        try shellQuote(arena, cmd.executable),
        try shellQuote(arena, cmd.state_dir),
    });
}

/// True when `record` is a message that `peer` has to act on: sent to it, sent
/// to everyone, or naming it as `@peer` anywhere in the text. A peer's own
/// message never addresses it.
pub fn addressedTo(record: BoardRecord, peer: []const u8) bool {
    if (record.body != .message or std.mem.eql(u8, record.from, peer)) return false;
    const message = record.body.message;
    const to = message.to orelse return true;
    return std.mem.eql(u8, to, peer) or mentionsPeer(message.text, peer);
}

/// The first peer a text names with `@`, or null.
pub fn firstMention(text: []const u8) ?[]const u8 {
    var pos: usize = 0;
    while (std.mem.indexOfScalarPos(u8, text, pos, '@')) |at| {
        pos = at + 1;
        if (at > 0 and !isMentionBoundaryBefore(text[at - 1])) continue;
        var end = pos;
        while (end < text.len and isPeerNameChar(text[end])) end += 1;
        const name = text[pos..end];
        if (std.mem.eql(u8, name, "all")) continue;
        validatePeerName(name) catch continue;
        return name;
    }
    return null;
}

/// True when `record` is mail the seat `peer` took at `joined_seq` has to act
/// on. A broadcast reaches those seated when it was posted, so one from before
/// the seat is background. Mail that names the peer waits for it.
pub fn owedTo(record: BoardRecord, peer: []const u8, joined_seq: u64) bool {
    if (!addressedTo(record, peer)) return false;
    const message = record.body.message;
    return record.seq > joined_seq or message.to != null or mentionsPeer(message.text, peer);
}

/// True when a read by the seat's running turn that starts above `after`
/// skips nothing the seat owes: everything up to `after` was committed, was
/// offered to this turn, or was never owed by it.
pub fn readsOn(messages: []const BoardRecord, peer: PeerSnapshot, after: u64) bool {
    if (peer.active_run_id == null) return false;
    const behind = @max(peer.committed_through, peer.active_offered_through orelse 0);
    for (messages) |record| {
        if (record.seq > behind and record.seq <= after and owedTo(record, peer.name, peer.joined_seq)) return false;
    }
    return true;
}

/// The newest message the seat owes an answer to above `floor`, or null.
pub fn newestAddressed(messages: []const BoardRecord, peer: []const u8, floor: u64, joined_seq: u64) ?u64 {
    var newest: ?u64 = null;
    for (messages) |record| {
        if (record.seq > floor and owedTo(record, peer, joined_seq)) newest = @max(newest orelse 0, record.seq);
    }
    return newest;
}

fn writeLinePrefix(writer: *Io.Writer, record: BoardRecord, peer_name: []const u8, failed_run: ?[]const u8) !void {
    const message = record.body.message;
    const direct = if (message.to) |to| std.mem.eql(u8, to, peer_name) else false;
    try writer.print("\nseq {d} @{s} [to {s}{s}", .{ record.seq, record.from, if (direct) "" else "@", if (direct) "you" else message.to orelse "all" });
    if (message.kind != .note) try writer.print(", {t}", .{message.kind});
    if (message.reply_to) |reply| try writer.print(", reply #{d}", .{reply});
    try writer.writeByte(']');
    if (failed_run) |run| try writer.print(" [re-offered from run {s}]", .{run});
    try writer.writeByte(' ');
}

/// How a peer is told to fetch what did not fit.
fn readHint(arena: Allocator, opts: PreambleOptions, board_name: []const u8, peer_name: []const u8, agent_cmd: []const u8, seq: ?u64) ![]const u8 {
    if (opts.tools) return if (seq) |n|
        std.fmt.allocPrint(arena, " Read it in full with the board_read tool (seqs: [{d}]).", .{n})
    else
        " Read them now with the board_read tool.";
    if (opts.access == .@"read-only") return "";
    return if (seq) |n|
        std.fmt.allocPrint(arena, " Read it in full with: {s} board read --board {s} --seqs {d}", .{ agent_cmd, board_name, n })
    else
        std.fmt.allocPrint(arena, " Read them now with: {s} board read --board {s} --for {s}", .{ agent_cmd, board_name, peer_name });
}

/// Formats an existing snapshot without reading the board.
///
/// The peer's unread addressed messages come first and in order. The cursor
/// returned covers every addressed message up to it, so a completed turn never
/// meets the same mail again. Other traffic follows, shortened, when room is
/// left, and never holds the cursor back.
pub fn formatPreamble(arena: Allocator, board_name: []const u8, fold: FoldResult, opts: PreambleOptions) !PreambleResult {
    const peer_name = try normalizePeerName(opts.peer_name);
    const agent_cmd = try formatAgentCmd(arena, opts.literal_command);

    var peer: ?PeerSnapshot = null;
    for (fold.peers) |candidate| {
        if (std.mem.eql(u8, candidate.name, peer_name)) peer = candidate;
    }
    const committed = if (peer) |p| p.committed_through else 0;
    const failed_offer = if (peer) |p| p.last_failed_offer orelse 0 else 0;
    const joined_seq = if (peer) |p| p.joined_seq else 0;
    // An automatic turn starts above the mail that already failed once.
    const floor = if (opts.skip_failed) @max(committed, failed_offer) else committed;

    var mine: std.ArrayList(BoardRecord) = .empty;
    var others: std.ArrayList(BoardRecord) = .empty;
    for (fold.messages) |record| {
        if (record.body != .message or record.seq <= floor or std.mem.eql(u8, record.from, peer_name)) continue;
        try (if (owedTo(record, peer_name, joined_seq)) &mine else &others).append(arena, record);
    }
    const by_seq = struct {
        fn lessThan(_: void, a: BoardRecord, b: BoardRecord) bool {
            return a.seq < b.seq;
        }
    }.lessThan;
    std.mem.sort(BoardRecord, mine.items, {}, by_seq);
    std.mem.sort(BoardRecord, others.items, {}, by_seq);

    var out: Io.Writer.Allocating = .init(arena);
    try writePreambleIntro(&out.writer, board_name, fold, peer_name, opts, agent_cmd);
    if (mine.items.len == 0 and others.items.len == 0) {
        if (fold.head_seq > 0) try out.writer.print("\nUnread messages: none (caught up through seq {d}).", .{fold.head_seq});
        out.writer.end = truncateUtf8Prefix(out.written(), opts.max_bytes).len;
        return .{ .text = try out.toOwnedSlice(), .offered_through = floor };
    }

    var offered = floor;
    var complete = true;
    if (mine.items.len != 0) {
        try out.writer.print("\nUnread messages addressed to you ({d}):", .{mine.items.len});
        for (mine.items, 0..) |record, index| {
            var line: Io.Writer.Allocating = .init(arena);
            const failed_run = if (record.seq <= failed_offer) (if (peer) |p| p.last_failed_run_id else null) else null;
            try writeLinePrefix(&line.writer, record, peer_name, failed_run);
            const text = record.body.message.text;
            const left = mine.items.len - index - 1;
            // Room kept for saying how many did not fit.
            const reserve: usize = if (left == 0) 0 else 200;
            const used = out.written().len + line.written().len;
            if (used + text.len + reserve <= opts.max_bytes) {
                try out.writer.writeAll(line.written());
                try out.writer.writeAll(text);
                offered = record.seq;
                continue;
            }
            complete = false;
            if (index == 0) {
                // The first always goes in, so that a turn always moves the cursor.
                const hint = try readHint(arena, opts, board_name, peer_name, agent_cmd, record.seq);
                const tail = try std.fmt.allocPrint(arena, "\n[seq {d} is cut short here.{s}]", .{ record.seq, hint });
                const room = opts.max_bytes -| (used + tail.len + reserve);
                try out.writer.writeAll(line.written());
                try out.writer.writeAll(truncateUtf8Prefix(text, room));
                try out.writer.writeAll(tail);
                offered = record.seq;
                if (left == 0) break;
                continue;
            }
            const omitted = mine.items.len - index;
            const hint = try readHint(arena, opts, board_name, peer_name, agent_cmd, null);
            const closing = try std.fmt.allocPrint(arena, "\n[{d} more addressed to you (seq {d}-{d}) did not fit.{s} They are offered again on your next turn.]", .{
                omitted, record.seq, mine.items[mine.items.len - 1].seq, hint,
            });
            if (out.written().len + closing.len <= opts.max_bytes) try out.writer.writeAll(closing);
            break;
        }
    }
    if (complete and others.items.len != 0) {
        const header = "\nOther board traffic, not addressed to you:";
        var wrote_header = false;
        for (others.items) |record| {
            var line: Io.Writer.Allocating = .init(arena);
            try writeLinePrefix(&line.writer, record, peer_name, null);
            const text = record.body.message.text;
            if (text.len > other_peer_max_bytes) {
                try line.writer.print("{s} [truncated — see seq {d}]", .{ truncateUtf8Prefix(text, other_peer_max_bytes), record.seq });
            } else try line.writer.writeAll(text);
            const need = line.written().len + if (wrote_header) 0 else header.len;
            if (out.written().len + need > opts.max_bytes) {
                complete = false;
                break;
            }
            if (!wrote_header) try out.writer.writeAll(header);
            wrote_header = true;
            try out.writer.writeAll(line.written());
        }
    }
    // Everything unread was shown, so nothing below the head is left to offer.
    if (complete) offered = @max(offered, fold.head_seq);
    if (out.written().len > opts.max_bytes) out.writer.end = truncateUtf8Prefix(out.written(), opts.max_bytes).len;
    return .{ .text = try out.toOwnedSlice(), .offered_through = offered };
}

fn writePreambleIntro(
    writer: *Io.Writer,
    board_name: []const u8,
    fold: FoldResult,
    peer_name: []const u8,
    opts: PreambleOptions,
    agent_cmd: []const u8,
) !void {
    try writer.print("Swarm board \"{s}\" — you are @{s} (access: {s}).", .{ board_name, peer_name, @tagName(opts.access) });
    try writer.writeAll("\nActive teammates:");
    var teammates = false;
    for (fold.peers) |peer| {
        if (std.mem.eql(u8, peer.name, peer_name)) continue;
        if (!peer.active) continue;
        try writer.writeAll(if (teammates) ", " else " ");
        try writer.print("@{s} ({s}", .{ peer.name, peer.provider });
        if (peer.model) |model| try writer.print("/{s}", .{model});
        if (peer.role) |role| try writer.print(", {s}", .{role});
        try writer.writeByte(')');
        teammates = true;
    }
    if (!teammates) try writer.writeAll(" none");
    var other_posters = false;
    for (fold.unseated_posters) |poster| {
        if (std.mem.eql(u8, poster.name, peer_name)) continue;
        try writer.writeAll(if (other_posters) ", " else " | Other posters: ");
        try writer.print("@{s}", .{poster.name});
        other_posters = true;
    }
    const can_post = opts.tools or opts.access != .@"read-only";
    for (fold.peers) |peer| {
        if (!peer.active or !std.mem.eql(u8, peer.name, peer_name)) continue;
        const owned = peer.worktree orelse break;
        try writer.print("\nYou work in your own Git worktree on branch {s}, apart from every other peer.", .{owned.branch});
        if (opts.access != .@"read-only") try writer.writeAll(" Commit your work there: the coordinator merges that branch.");
    }
    var claims_shown: usize = 0;
    var claims_hidden: usize = 0;
    for (fold.claims) |claim| {
        if (std.mem.eql(u8, claim.holder, peer_name)) continue;
        if (claims_shown == max_preamble_claims) {
            claims_hidden += 1;
            continue;
        }
        try writer.writeAll(if (claims_shown == 0) "\nPaths other peers have claimed, from the repository root (declared, not enforced):" else ",");
        try writer.print(" @{s} {s}", .{ claim.holder, truncateUtf8Prefix(claim.path, 120) });
        // A path in another repository is not a file this peer can touch.
        if (!sameRepo(claim.repo, opts.repo)) try writer.print(" [in another repository: {s}]", .{truncateUtf8Prefix(claim.repo orelse "outside Git", 120)});
        claims_shown += 1;
    }
    if (claims_hidden > 0) try writer.print(" and {d} more", .{claims_hidden});
    if (opts.access != .@"read-only") {
        try writer.print("\nDeclare what you edit, with paths from your current directory: {s} board claim --board {s} --as {s} PATH...", .{ agent_cmd, board_name, peer_name });
    }
    if (opts.post_answer) |answer| {
        const target = switch (answer) {
            .broadcast => "all",
            .peer => |peer| try normalizePeerName(peer),
        };
        if (can_post) {
            try writer.print("\nYour final output will be auto-posted to @{s} (kind: done); avoid duplicate board post calls.", .{target});
        } else switch (answer) {
            .peer => try writer.print("\nDo NOT run agent board post (read-only sandbox); your final answer will be auto-posted to @{s} by the harness.", .{target}),
            .broadcast => try writer.writeAll("\nDo NOT run agent board post (read-only sandbox); your final answer will be auto-posted to the board (@all) by the harness."),
        }
    }
    if (opts.tools) {
        try writer.writeAll("\nPost with the board_post tool (to: a peer name, or all) and read with the board_read tool.");
        if (opts.access == .@"read-only") try writer.writeAll(" Your read-only access covers files and commands, not the board: you may post.");
    } else if (opts.access != .@"read-only") {
        try writer.print("\nRead/post: {s} board read --board {s} --for {s} | {s} board post --board {s}", .{
            agent_cmd, board_name, peer_name, agent_cmd, board_name,
        });
        if (opts.literal_command != null) try writer.print(" --as {s}", .{peer_name});
        try writer.writeAll(" --to <peer|all> '...' (or - for stdin)");
    }
    if (can_post) try writer.writeAll("\nWriting @name in a message wakes that peer. Write the bare name to mention a peer without waking it.");
    // No turn is on record for this seat, so this is its first.
    const first_turn = for (fold.peers) |peer| {
        if (std.mem.eql(u8, peer.name, peer_name)) break peer.last_run_id == null and peer.active_run_id == null;
    } else true;
    if (first_turn) {
        // A peer with board tools, or without commands, has no flags to learn.
        const lines: []const []const u8 = if (opts.tools or opts.access == .@"read-only") &.{conventions.cite} else &conventions.commanding;
        try writer.writeAll("\nBoard conventions:");
        for (lines) |line| try writer.print("\n- {s}", .{line});
    }
}

/// What a board tool answered. `failed` tells the model the call did nothing.
pub const ToolReply = struct { text: []const u8, failed: bool = false };

pub const PostArgs = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    to: []const u8,
    text: []const u8,
    kind: ?[]const u8 = null,
    reply_to: ?u64 = null,
};

pub const ReadArgs = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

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

    pub const post_name = "board_post";
    pub const read_name = "board_read";
    pub const post_description = "Post a message to your team's board. `to` is a teammate's name, or `all` for everyone. Writing @name inside the text also wakes that teammate; write the bare name to mention one without waking it.";
    pub const read_description = "Read board messages addressed to you that you have not seen yet, oldest first. Pass `seqs` to read specific messages in full, whoever they were for.";
    const read_budget = 24 * 1024;

    fn usage(text: []const u8) ToolReply {
        return .{ .text = text, .failed = true };
    }

    /// Null when `name` is not a board tool. `args_json` is the model's argument object.
    pub fn call(self: SeatTools, arena: Allocator, name: []const u8, args_json: []const u8) !?ToolReply {
        const json = if (std.mem.trim(u8, args_json, &std.ascii.whitespace).len == 0) "{}" else args_json;
        if (std.mem.eql(u8, name, post_name)) {
            const args = Json(PostArgs).decode(arena, json, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return usage("board_post needs `to` (a teammate's name, or all) and `text`. `kind` and `reply_to` are optional."),
            };
            return try self.post(arena, args);
        }
        if (std.mem.eql(u8, name, read_name)) {
            const args = Json(ReadArgs).decode(arena, json, null) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => return usage("board_read takes `after` (a seq) or `seqs` (a list of seqs), both optional."),
            };
            return try self.read(arena, args);
        }
        return null;
    }

    pub fn post(self: SeatTools, arena: Allocator, args: PostArgs) !ToolReply {
        if (std.mem.trim(u8, args.text, &std.ascii.whitespace).len == 0) return usage("`text` is empty.");
        const to = normalizeRecipient(args.to) catch return usage("`to` is not a peer name. Use a teammate's name, or all.");
        const kind: MessageKind = if (args.kind) |word|
            std.meta.stringToEnum(MessageKind, word) orelse return usage("`kind` is one of brief, note, question, handoff, done.")
        else
            .note;
        if (args.reply_to) |seq| if (seq == 0) return usage("`reply_to` is a positive seq.");

        const seq = try self.board.post(self.io, self.gpa, self.peer, .{ .to = to, .kind = kind, .reply_to = args.reply_to, .text = args.text });
        var out: Io.Writer.Allocating = .init(arena);
        try out.writer.print("Posted seq {d} to {s} ({t}).", .{ seq, to orelse "all", kind });
        if (to) |name| {
            const fold = try self.board.foldPeers(self.io, arena, self.gpa);
            if (!fold.hasParticipant(name)) {
                try out.writer.print(" Nobody named {s} has joined or posted on this board, so it may go unread. Teammates:", .{name});
                for (fold.peers) |peer| {
                    if (peer.active) try out.writer.print(" {s}", .{peer.name});
                }
                for (fold.unseated_posters) |poster| try out.writer.print(" {s}", .{poster.name});
                try out.writer.writeByte('.');
            }
        }
        return .{ .text = try out.toOwnedSlice() };
    }

    pub fn read(self: SeatTools, arena: Allocator, args: ReadArgs) !ToolReply {
        const fold = try self.board.foldPeers(self.io, arena, self.gpa);
        const me: ?PeerSnapshot = for (fold.peers) |peer| {
            if (peer.active and std.mem.eql(u8, peer.name, self.peer)) break peer;
        } else null;
        const cursor = if (me) |peer| peer.committed_through else 0;

        var out: Io.Writer.Allocating = .init(arena);
        if (args.seqs) |wanted| {
            var found: usize = 0;
            for (fold.messages) |record| {
                if (std.mem.indexOfScalar(u64, wanted, record.seq) == null) continue;
                found += 1;
                try writeToolMessage(&out.writer, record, self.peer);
            }
            if (found == 0) try out.writer.writeAll("None of those seqs is a message on this board.");
            return .{ .text = try out.toOwnedSlice() };
        }

        const after = args.after orelse cursor;
        var last: u64 = after;
        var shown: usize = 0;
        var left: usize = 0;
        for (fold.messages) |record| {
            if (record.seq <= after or !owedTo(record, self.peer, if (me) |peer| peer.joined_seq else 0)) continue;
            if (left != 0 or (shown != 0 and out.written().len + record.body.message.text.len > read_budget)) {
                left += 1;
                continue;
            }
            try writeToolMessage(&out.writer, record, self.peer);
            last = record.seq;
            shown += 1;
        }
        if (shown == 0) {
            try out.writer.print("Nothing new for you above seq {d}. Board head is seq {d}.", .{ after, fold.head_seq });
        } else if (left != 0) {
            try out.writer.print("{d} more for you above seq {d}. Call board_read again.", .{ left, last });
        } else try out.writer.print("That is everything for you through seq {d}.", .{last});
        // An empty page has shown nothing, whatever `after` was.
        if (me) |peer| if (shown != 0 and last > cursor and readsOn(fold.messages, peer, after)) {
            _ = self.board.recordSeen(self.io, self.gpa, self.peer, last) catch {};
        };
        return .{ .text = try out.toOwnedSlice() };
    }
};

fn writeToolMessage(writer: *Io.Writer, record: BoardRecord, me: []const u8) !void {
    const message = record.body.message;
    const direct = if (message.to) |to| std.mem.eql(u8, to, me) else false;
    try writer.print("seq {d} from {s} to {s} ({t}", .{ record.seq, record.from, if (direct) "you" else message.to orelse "all", message.kind });
    if (message.reply_to) |reply| try writer.print(", reply to {d}", .{reply});
    try writer.print(")\n{s}\n\n", .{message.text});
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
    const RecordCodec = comptime Json(BoardRecord);
    const NoticeCodec = comptime Json(CursorNotice);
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

    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "first", .offered_through = 1 });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "first", .outcome = .completed, .committed_through = 1 });
    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "failed", .offered_through = 3 });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "failed", .outcome = .unknown, .diagnostic = "interrupted" });
    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "unfinished", .offered_through = 4 });
    const left_seq = try board.leave(io, gpa, "alice", "switching sessions");
    const left_peer = (try board.foldPeers(io, a, gpa)).peers[0];
    try testing.expect(!left_peer.active);
    try testing.expectEqual(left_seq, left_peer.left_seq.?);
    try testing.expectEqualStrings("switching sessions", left_peer.left_reason.?);
    try testing.expectEqual(@as(?[]const u8, null), left_peer.active_run_id);
    try testing.expectEqual(@as(u64, 1), left_peer.committed_through);
    try testing.expectEqual(@as(u64, 3), left_peer.last_failed_offer.?);

    const joined_seq = try board.join(io, gpa, "alice", .{ .session_id = "session-b", .provider = "codex", .workdir = "/b" });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "unfinished", .outcome = .completed, .committed_through = 4 });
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

    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "new", .offered_through = 8 });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "unfinished", .outcome = .completed, .committed_through = 4 });
    const running = (try board.foldPeers(io, a, gpa)).peers[0];
    try testing.expectEqualStrings("new", running.active_run_id.?);
    try testing.expectEqual(@as(u64, 8), running.active_offered_through.?);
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

    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "refused-run", .offered_through = offered });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "refused-run", .outcome = .refused });
    const refused_fold = try board.foldPeers(io, a, gpa);
    try testing.expectEqualStrings("alice", refused_fold.peers[0].name);
    try testing.expectEqual(@as(u64, 0), refused_fold.peers[0].committed_through);
    try testing.expectEqual(offered, refused_fold.peers[0].last_failed_offer.?);
    const refused = try board.buildPreamble(io, a, gpa, opts);
    // Everything unread was shown, so the offer runs to the head of the log.
    try testing.expectEqual(refused_fold.head_seq, refused.offered_through);
    try testing.expectEqual(@as(usize, 2), std.mem.count(u8, refused.text, "[re-offered from run refused-run]"));

    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "retry", .offered_through = offered });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "retry", .outcome = .completed, .committed_through = offered });
    const completed = (try board.foldPeers(io, a, gpa)).peers[0];
    try testing.expectEqual(offered, completed.committed_through);
    try testing.expectEqual(@as(?u64, null), completed.last_failed_offer);
    try testing.expectEqualStrings("retry", completed.last_run_id.?);
    const committed = try board.buildPreamble(io, a, gpa, opts);
    try testing.expectEqual(offered, committed.offered_through);
    try testing.expect(std.mem.indexOf(u8, committed.text, "Unread messages addressed to you") == null);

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
    const pointer = try std.fmt.allocPrint(a, "\n[seq {d} is cut short here.]", .{big_seq});
    try testing.expect(std.mem.endsWith(u8, big.text, pointer));
    try testing.expect(std.mem.count(u8, big.text, "😀") > 1000);
}

test "preamble offers addressed mail first and its cursor never skips any" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const records = [_]BoardRecord{
        .{ .seq = 6, .ts_ms = 1, .from = "bob", .body = .{ .message = .{ .text = "broadcast" } } },
        .{ .seq = 3, .ts_ms = 1, .from = "bob", .body = .{ .message = .{ .text = "before" } } },
        .{ .seq = 4, .ts_ms = 1, .from = "bob", .body = .{ .message = .{ .to = "charlie", .text = "about alice, for charlie" } } },
        .{ .seq = 5, .ts_ms = 1, .from = "bob", .body = .{ .message = .{ .to = "alice", .text = "direct" } } },
        .{ .seq = 7, .ts_ms = 1, .from = "alice", .body = .{ .message = .{ .text = "my own text" } } },
        .{ .seq = 8, .ts_ms = 1, .from = "bob", .body = .{ .message = .{ .to = "charlie", .text = "ask @alice" } } },
    };
    const fold: FoldResult = .{ .peers = &.{}, .messages = &records, .head_seq = 8 };

    const full = try formatPreamble(a, "swarm", fold, .{ .peer_name = "alice", .post_answer = .broadcast });
    try testing.expectEqual(@as(u64, 8), full.offered_through);
    try testing.expect(std.mem.indexOf(u8, full.text, "Unread messages addressed to you (4):" ++
        "\nseq 3 @bob [to @all] before\nseq 5 @bob [to you] direct\nseq 6 @bob [to @all] broadcast\nseq 8 @bob [to @charlie] ask @alice") != null);
    try testing.expect(std.mem.endsWith(u8, full.text, "\nOther board traffic, not addressed to you:\nseq 4 @bob [to @charlie] about alice, for charlie"));
    try testing.expect(std.mem.indexOf(u8, full.text, "my own text") == null);
    try testing.expect(std.mem.indexOf(u8, full.text, "auto-posted to @all") != null);
    try testing.expect(std.mem.indexOf(u8, full.text, "$AGENT_BIN board post") != null);
    try testing.expect(std.mem.indexOf(u8, full.text, "Writing @name in a message wakes that peer.") != null);

    // Too small for the last addressed message: the cursor stops before it.
    var intro: Io.Writer.Allocating = .init(a);
    try writePreambleIntro(&intro.writer, "swarm", fold, "alice", .{ .peer_name = "alice" }, "$AGENT_BIN");
    const tight = try formatPreamble(a, "swarm", fold, .{
        .peer_name = "alice",
        .max_bytes = intro.written().len + "\nUnread messages addressed to you (4):".len + "\nseq 3 @bob [to @all] before\nseq 5 @bob [to you] direct".len + 200 + 20,
    });
    try testing.expectEqual(@as(u64, 5), tight.offered_through);
    try testing.expect(tight.text.len <= intro.written().len + 500);
    try testing.expect(std.mem.indexOf(u8, tight.text, "[2 more addressed to you (seq 6-8) did not fit.") != null);
    try testing.expect(std.mem.indexOf(u8, tight.text, "Other board traffic") == null);

    const read_only = try formatPreamble(a, "swarm", fold, .{ .peer_name = "alice", .access = .@"read-only", .post_answer = .broadcast });
    try testing.expect(std.mem.indexOf(u8, read_only.text, "\nDo NOT run agent board post (read-only sandbox); your final answer will be auto-posted to the board (@all) by the harness.") != null);
    try testing.expect(std.mem.indexOf(u8, read_only.text, "$AGENT_BIN") == null);

    const with_tools = try formatPreamble(a, "swarm", fold, .{ .peer_name = "alice", .access = .@"read-only", .tools = true });
    try testing.expect(std.mem.indexOf(u8, with_tools.text, "\nPost with the board_post tool (to: a peer name, or all) and read with the board_read tool.") != null);
    try testing.expect(std.mem.indexOf(u8, with_tools.text, "Do NOT run") == null);
}

test "preamble shortens other traffic, cuts an oversized first message and skips mail that failed" {
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();

    const foreign_blob = try a.alloc(u8, 12_000);
    @memset(foreign_blob, 'z');
    const foreign = [_]BoardRecord{
        .{ .seq = 2, .ts_ms = 1, .from = "bob", .body = .{ .message = .{ .to = "charlie", .text = foreign_blob } } },
        .{ .seq = 3, .ts_ms = 1, .from = "bob", .body = .{ .message = .{ .to = "alice", .text = "Direct task for alice." } } },
    };
    const shortened = try formatPreamble(a, "t3", .{
        .peers = &.{},
        .messages = &foreign,
        .head_seq = 3,
        .unseated_posters = &.{.{ .name = "bob", .last_post_seq = 3, .last_post_text = "Direct task for alice." }},
    }, .{ .peer_name = "alice" });
    try testing.expect(shortened.text.len <= 8 * 1024);
    try testing.expectEqual(@as(u64, 3), shortened.offered_through);
    try testing.expect(std.mem.indexOf(u8, shortened.text, "Direct task for alice.") != null);
    try testing.expect(std.mem.indexOf(u8, shortened.text, "[truncated — see seq 2]") != null);
    try testing.expectEqual(@as(usize, 512), std.mem.count(u8, shortened.text, "z"));
    try testing.expect(std.mem.indexOf(u8, shortened.text, "Other posters: @bob") != null);

    var many = try a.alloc(BoardRecord, 30);
    const pad = try a.alloc(u8, 600);
    @memset(pad, 'x');
    for (0..30) |idx| {
        many[idx] = .{ .seq = idx + 1, .ts_ms = 1, .from = "coord", .body = .{ .message = .{
            .to = "rev",
            .text = try std.fmt.allocPrint(a, "finding {d}: {s}", .{ idx + 1, pad }),
        } } };
    }
    const many_fold: FoldResult = .{ .peers = &.{}, .messages = many, .head_seq = 30 };
    const overflow = try formatPreamble(a, "pre1", many_fold, .{
        .peer_name = "rev",
        .literal_command = .{ .executable = "/opt/bin/agent", .state_dir = "/tmp/st" },
    });
    try testing.expect(overflow.text.len <= 8 * 1024);
    try testing.expect(std.mem.indexOf(u8, overflow.text, "$AGENT_BIN") == null);
    try testing.expect(std.mem.indexOf(u8, overflow.text, "'/opt/bin/agent' --state-dir '/tmp/st' board post --board pre1 --as rev") != null);
    const shown = overflow.offered_through;
    try testing.expect(shown > 0 and shown < 30);
    try testing.expect(std.mem.endsWith(u8, overflow.text, try std.fmt.allocPrint(
        a,
        "[{d} more addressed to you (seq {d}-30) did not fit. Read them now with: '/opt/bin/agent' --state-dir '/tmp/st' board read --board pre1 --for rev They are offered again on your next turn.]",
        .{ 30 - shown, shown + 1 },
    )));

    const with_tools = try formatPreamble(a, "pre1", many_fold, .{ .peer_name = "rev", .access = .@"read-only", .tools = true });
    try testing.expect(std.mem.endsWith(u8, with_tools.text, "did not fit. Read them now with the board_read tool. They are offered again on your next turn.]"));
    const read_only = try formatPreamble(a, "pre1", many_fold, .{ .peer_name = "rev", .access = .@"read-only" });
    try testing.expect(std.mem.endsWith(u8, read_only.text, "did not fit. They are offered again on your next turn.]"));

    // A turn the runner starts leaves out what failed before. A manual turn offers it again.
    const rev: PeerSnapshot = .{ .name = "rev", .active = true, .joined_seq = 1, .session_id = "s", .provider = "claude", .workdir = "/", .last_failed_offer = 29, .last_failed_run_id = "run_9" };
    const failed_fold: FoldResult = .{ .peers = &.{rev}, .messages = many, .head_seq = 30 };
    const auto = try formatPreamble(a, "pre1", failed_fold, .{ .peer_name = "rev", .skip_failed = true });
    try testing.expectEqual(@as(u64, 30), auto.offered_through);
    try testing.expect(std.mem.indexOf(u8, auto.text, "addressed to you (1):\nseq 30 ") != null);
    const manual = try formatPreamble(a, "pre1", failed_fold, .{ .peer_name = "rev" });
    try testing.expect(std.mem.indexOf(u8, manual.text, "seq 1 @coord [to you] [re-offered from run run_9] finding 1:") != null);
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
    try testing.expectEqual(direct, limited.cursor);
    const zero_limit = try board.read(io, a, gpa, .{ .after = broadcast, .limit = 0 });
    try testing.expectEqual(@as(usize, 0), zero_limit.records.len);
    try testing.expectEqual(broadcast, zero_limit.cursor);
    try testing.expectEqual(head, zero_limit.head_seq);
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
    const empty_timeout = try board.wait(io, reject_alloc.allocator(), gpa, .{
        .filter = .{ .for_peer = "alice" },
        .timeout = .fromMilliseconds(8),
        .poll_interval = .fromMilliseconds(2),
    }, null);
    try testing.expect(empty_timeout.timed_out);
    try testing.expectEqual(@as(usize, 0), empty_timeout.records.len);
    try testing.expectEqual(@as(u64, 0), empty_timeout.head_seq);
    try testing.expect(!empty_timeout.board_exists);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "swarm", .{}));
    _ = try board.post(io, gpa, "alice", .{ .text = "do not wake" });
    const nonmatch_timeout = try board.wait(io, reject_alloc.allocator(), gpa, .{
        .filter = .{ .for_peer = "alice" },
        .timeout = .fromMilliseconds(8),
        .poll_interval = .fromMilliseconds(2),
    }, null);
    try testing.expect(nonmatch_timeout.timed_out);
    try testing.expectEqual(@as(usize, 0), nonmatch_timeout.records.len);
    try testing.expectEqual(@as(u64, 1), nonmatch_timeout.head_seq);
    try testing.expectEqual(@as(u64, 1), nonmatch_timeout.cursor);
    try testing.expect(nonmatch_timeout.board_exists);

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

test "leaveIdempotent avoids phantom boards and duplicate leave records" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const board = try Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "idem");

    try testing.expectEqual(LeaveResult{ .not_seated = .board_missing }, try board.leaveIdempotent(io, gpa, "ghost", null));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "idem", .{}));

    _ = try board.post(io, gpa, "x", .{ .text = "hi" });
    try testing.expectEqual(LeaveResult{ .not_seated = .never_participated }, try board.leaveIdempotent(io, gpa, "ghost", null));
    try testing.expectEqual(LeaveResult{ .left = 2 }, try board.leaveIdempotent(io, gpa, "x", "done"));
    try testing.expectEqual(LeaveResult{ .already_left = 2 }, try board.leaveIdempotent(io, gpa, "x", "again"));
    const all = try board.read(io, a, gpa, .{ .all_events = true });
    try testing.expectEqual(@as(usize, 2), all.records.len);
}

test "mentionsPeer respects token boundaries, --seqs/--last read accurately and wake_for returns context" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    // Mention boundary checks (no email or prefix false positives).
    try testing.expect(mentionsPeer("@alice check this", "alice"));
    try testing.expect(mentionsPeer("hi @alice, please review", "alice"));
    try testing.expect(mentionsPeer("(@alice)", "alice"));
    try testing.expect(!mentionsPeer("user@alice.com", "alice"));
    try testing.expect(!mentionsPeer("@alice2 hi", "alice"));
    try testing.expect(!mentionsPeer("@alice-bot hi", "alice"));
    try testing.expect(!mentionsPeer("@alice_1 hi", "alice"));
    try testing.expect(!mentionsPeer("@Alice hi", "alice"));

    const board = try Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "rich");
    _ = try board.post(io, gpa, "coord", .{ .to = "bob", .text = "msg 1 for bob" });
    _ = try board.post(io, gpa, "bob", .{ .to = "charlie", .text = "msg 2 chatter" });
    _ = try board.post(io, gpa, "bob", .{ .to = "charlie", .text = "msg 3 cc @alice please look" });
    _ = try board.post(io, gpa, "coord", .{ .to = "bob", .text = "msg 4 email test@alice.com" });
    _ = try board.post(io, gpa, "coord", .{ .text = "msg 5 broadcast" });

    // --for alice catches inline @alice mention (seq 3) and broadcast (seq 5), ignores email (seq 4).
    const inbox = try board.read(io, a, gpa, .{ .for_peer = "alice" });
    try testing.expectEqual(@as(usize, 2), inbox.records.len);
    try testing.expectEqual(@as(u64, 3), inbox.records[0].seq);
    try testing.expectEqual(@as(u64, 5), inbox.records[1].seq);

    // --seqs random access returns exact requested seqs in order with head cursor.
    const targeted = try board.read(io, a, gpa, .{ .seqs = &.{ 2, 5 } });
    try testing.expectEqual(@as(usize, 2), targeted.records.len);
    try testing.expectEqual(@as(u64, 2), targeted.records[0].seq);
    try testing.expectEqual(@as(u64, 5), targeted.records[1].seq);
    try testing.expectEqual(@as(u64, 5), targeted.cursor);

    // --last 2 returns last 2 matching in oldest-first order with total_matches and head cursor.
    const tail = try board.read(io, a, gpa, .{ .last = 2 });
    try testing.expectEqual(@as(usize, 2), tail.records.len);
    try testing.expectEqual(@as(usize, 5), tail.total_matches);
    try testing.expectEqual(@as(u64, 4), tail.records[0].seq);
    try testing.expectEqual(@as(u64, 5), tail.records[1].seq);
    try testing.expectEqual(@as(u64, 5), tail.cursor);

    // wake_for wakes on @alice (seq 3) and returns ALL messages after seq 1 (seqs 2..5) for context!
    const woken = try board.wait(io, a, gpa, .{
        .filter = .{ .after = 1 },
        .wake_for = "alice",
        .timeout = .fromMilliseconds(10),
        .poll_interval = .fromMilliseconds(2),
    }, null);
    try testing.expect(!woken.timed_out);
    try testing.expectEqual(@as(usize, 4), woken.records.len);
    try testing.expectEqual(@as(u64, 2), woken.records[0].seq);
    try testing.expectEqual(@as(u64, 5), woken.records[3].seq);

    // wake_for does NOT wake on non-mention or inline @all inside a direct message,
    // and on timeout keeps cursor = filter.after (not head_seq) so unseen context is never lost.
    const board2 = try Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "quiet");
    _ = try board2.post(io, gpa, "bob", .{ .to = "charlie", .text = "not for alice test@alice.com and don't spam @all" });
    try testing.expectEqual(@as(usize, 0), (try board2.read(io, a, gpa, .{ .for_peer = "alice" })).records.len);
    var reject_alloc: testing.FailingAllocator = .init(gpa, .{ .fail_index = 0 });
    const slept = try board2.wait(io, reject_alloc.allocator(), gpa, .{
        .filter = .{ .after = 0 },
        .wake_for = "alice",
        .timeout = .fromMilliseconds(8),
        .poll_interval = .fromMilliseconds(2),
    }, null);
    try testing.expect(slept.timed_out);
    try testing.expectEqual(@as(u64, 1), slept.head_seq);
    try testing.expectEqual(@as(u64, 0), slept.cursor);
}

test "claims overlap by path component, release on unclaim and leave, and stay per repository" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const board = try Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "claims");

    try testing.expect(pathsOverlap("src", "src/a.zig"));
    try testing.expect(pathsOverlap("src/a.zig", "src/a.zig"));
    try testing.expect(pathsOverlap(".", "anything"));
    try testing.expect(!pathsOverlap("src", "src2/a.zig"));
    try testing.expect(!pathsOverlap("src/a.zig", "src/b.zig"));

    const first = try board.claim(io, a, gpa, "amy", "/r/.git", &.{"src/a.zig"});
    try testing.expectEqual(@as(?u64, 1), first.seq);
    try testing.expectEqual(@as(usize, 0), first.overlaps.len);

    const second = try board.claim(io, a, gpa, "bob", "/r/.git", &.{ "src", "docs" });
    try testing.expectEqual(@as(usize, 2), second.claimed.len);
    try testing.expectEqual(@as(usize, 1), second.overlaps.len);
    try testing.expectEqualStrings("amy", second.overlaps[0].holder);
    try testing.expectEqualStrings("src/a.zig", second.overlaps[0].held);

    // The same path in another repository is another claim.
    const elsewhere = try board.claim(io, a, gpa, "bob", "/other/.git", &.{"src/a.zig"});
    try testing.expectEqual(@as(usize, 0), elsewhere.overlaps.len);

    const again = try board.claim(io, a, gpa, "amy", "/r/.git", &.{"src/a.zig"});
    try testing.expectEqual(@as(?u64, null), again.seq);
    try testing.expectEqual(@as(usize, 1), again.overlaps.len);

    const partial = try board.unclaim(io, a, gpa, "bob", "/r/.git", &.{"docs"});
    try testing.expectEqual(@as(usize, 1), partial.released.len);
    try testing.expectEqual(@as(usize, 3), (try board.foldPeers(io, a, gpa)).claims.len);

    const all = try board.unclaim(io, a, gpa, "bob", null, &.{});
    try testing.expectEqual(@as(usize, 2), all.released.len);
    try testing.expectEqual(@as(?u64, null), (try board.unclaim(io, a, gpa, "bob", null, &.{})).seq);

    // A claimant that never took a seat can still leave, and that releases.
    try testing.expect((try board.leaveIdempotent(io, gpa, "amy", null)) == .left);
    try testing.expectEqual(@as(usize, 0), (try board.foldPeers(io, a, gpa)).claims.len);
}

test "a mid-turn read counts when it skips nothing the seat owes" {
    const msg = struct {
        fn at(seq: u64, from: []const u8, to: ?[]const u8) BoardRecord {
            return .{ .seq = seq, .ts_ms = 1, .from = from, .body = .{ .message = .{ .to = to, .text = "x" } } };
        }
    }.at;
    const records = [_]BoardRecord{ msg(6, "author", "verifier"), msg(9, "verifier", "author"), msg(11, "author", "verifier"), msg(12, "author", "verifier") };
    var verifier: PeerSnapshot = .{ .name = "verifier", .active = true, .joined_seq = 2, .session_id = "s", .provider = "codex", .workdir = "/", .active_run_id = "run_1", .active_offered_through = 6 };
    // Seq 6 was in this turn's preamble and 7 to 9 hold nothing for the verifier.
    try testing.expect(readsOn(&records, verifier, 9));
    try testing.expect(readsOn(&records, verifier, 0));
    // Starting above 11 would skip it.
    try testing.expect(!readsOn(&records, verifier, 11));
    verifier.active_offered_through = 0;
    try testing.expect(!readsOn(&records, verifier, 9));
    verifier.active_run_id = null;
    try testing.expect(!readsOn(&records, verifier, 0));
}

test "a peer is taught the board conventions in its first turn only" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // Seated without a prompt, so the seat exists before any turn has run.
    var alice: PeerSnapshot = .{ .name = "alice", .active = true, .joined_seq = 1, .session_id = "s", .provider = "codex", .workdir = "/" };
    var fold: FoldResult = .{ .peers = &.{alice}, .messages = &.{}, .head_seq = 1 };

    const first = (try formatPreamble(a, "swarm", fold, .{ .peer_name = "alice" })).text;
    for (conventions.commanding) |line| try testing.expect(std.mem.indexOf(u8, first, line) != null);
    try testing.expect(std.mem.indexOf(u8, (try formatPreamble(a, "swarm", .{ .peers = &.{}, .messages = &.{}, .head_seq = 0 }, .{ .peer_name = "alice" })).text, "Board conventions") != null);

    // A peer with board tools, or with read-only access, learns only how to cite.
    for ([_]PreambleOptions{ .{ .peer_name = "alice", .tools = true }, .{ .peer_name = "alice", .access = .@"read-only" } }) |opts| {
        const text = (try formatPreamble(a, "swarm", fold, opts)).text;
        try testing.expect(std.mem.indexOf(u8, text, "\nBoard conventions:\n- " ++ conventions.cite) != null);
        try testing.expect(std.mem.indexOf(u8, text, conventions.cursor) == null);
    }

    alice.last_run_id = "run_1";
    fold.peers = &.{alice};
    try testing.expect(std.mem.indexOf(u8, (try formatPreamble(a, "swarm", fold, .{ .peer_name = "alice" })).text, "Board conventions") == null);
}
