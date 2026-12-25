//! An append-only swarm message bus. A Board borrows its root and name.
//! Returned paths, record slices, and snapshots belong to the caller's arena.
const std = @import("std");
const agent = @import("../root.zig");
const preamble = @import("preamble.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Cancel = agent.Cancel;
const Json = agent.codec.Json;

const private_dir: Io.File.Permissions = .fromMode(0o700);
const private_file: Io.File.Permissions = .fromMode(0o600);
const scratch_limit = 64 * 1024;
const log_name = "log.jsonl";
const scope_name = "scope.json";

pub const MessageKind = enum { brief, note, question, answer, review, handoff, done };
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
    /// Null, with `provider`, for an interactive seat: one that `board join`
    /// gave to a person or an outside orchestrator, which no harness session backs.
    session_id: ?[]const u8 = null,
    provider: ?[]const u8 = null,
    model: ?[]const u8 = null,
    workdir: []const u8,
    role: ?[]const u8 = null,
    /// Display only. Never used for model or tool selection.
    label: ?[]const u8 = null,
    worktree: ?Worktree = null,
    /// What every later turn of the seat gets unless that turn names another.
    /// Null in a log written before seats kept it.
    access: ?agent.Access = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Message = struct {
    /// Comma-separated primary recipients. Null is a broadcast unless log-only.
    to: ?[]const u8 = null,
    cc: ?[]const u8 = null,
    /// Older records used prose mentions as additional recipients.
    routing: ?enum { explicit, log } = null,
    kind: MessageKind = .note,
    reply_to: ?u64 = null,
    /// Pre-release history from boards using the older quiet-post flag.
    share: ?bool = null,
    expect: ?MessageKind = null,
    respondents: ?[]const []const u8 = null,
    blocked_peer: ?[]const u8 = null,
    text: []const u8,
    /// Written by releases that kept a directory per run. Read, never written.
    run_path: ?[]const u8 = null,
    truncated: ?bool = null,
    /// The session whose answer this is, when a turn posted it.
    session_id: ?[]const u8 = null,

    pub fn direct(to: ?[]const u8, cc: ?[]const u8, kind: MessageKind, reply_to: ?u64, text: []const u8) Message {
        return .{ .to = to, .cc = cc, .routing = .explicit, .kind = kind, .reply_to = reply_to, .text = text };
    }

    pub fn audience(self: Message) []const u8 {
        if (self.routing == .log or self.share == true) return "log";
        return self.to orelse "all";
    }

    pub fn named(self: Message, peer: []const u8) bool {
        if (self.to) |list| if (inList(list, peer)) return true;
        return self.routing == null and mentionsPeer(self.text, peer);
    }

    pub fn copied(self: Message, peer: []const u8) bool {
        return inList(self.cc orelse return false, peer);
    }

    pub fn requests(self: Message, peer: []const u8) bool {
        return self.share != true and self.routing != .log and (self.to == null or self.named(peer));
    }

    pub fn label(self: Message, arena: Allocator) ![]const u8 {
        return if (self.cc) |list| std.fmt.allocPrint(arena, "{s} (cc {s})", .{ self.audience(), list }) else self.audience();
    }

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const TurnStarted = struct {
    run_id: []const u8,
    /// Written by releases that tracked reading with one cursor. Read, never written.
    offered_through: ?u64 = null,
    /// Written by releases that kept an event log per run. Read, never written.
    events_path: ?[]const u8 = null,
    /// The board's runner started the turn. Counted against its budget.
    auto: ?bool = null,
    trigger: ?u64 = null,
    /// What the preamble delivered: owed messages whole, and the other
    /// traffic it showed. Seen once the turn completes.
    offered: ?[]const u64 = null,
    /// Owed messages the preamble showed only in part.
    stubbed: ?[]const u64 = null,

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

/// A seat has had the whole body of each message in `seqs`. Stored with seq 0:
/// a receipt is not a board event, so it takes no number and no read returns it.
pub const Seen = struct {
    /// Written by releases that tracked reading with one cursor. Read, never written.
    through: ?u64 = null,
    seqs: ?[]const u64 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const Body = union(enum) {
    closed: struct {
        pub const json_schema = .{ .require_nullable_fields = false };
        reason: ?[]const u8 = null,
    },
    reopened: struct {},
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

pub fn sameRepo(a: ?[]const u8, b: ?[]const u8) bool {
    return if (a) |left| if (b) |right| std.mem.eql(u8, left, right) else false else b == null;
}

pub fn containsString(items: []const []const u8, value: []const u8) bool {
    for (items) |candidate| if (std.mem.eql(u8, candidate, value)) return true;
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
            .unclaimed => |info| info.paths.len == 0 or (sameRepo(claim.repo, info.repo) and containsString(info.paths, claim.path)),
            else => false,
        };
    }

    /// The record's strings have to outlive the set.
    fn apply(self: *ClaimSet, gpa: Allocator, record: BoardRecord) !void {
        switch (record.body) {
            .closed => self.items.clearRetainingCapacity(),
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
    /// Ends a read that moves no cursor: where the board stands.
    head: struct { seq: u64 },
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

pub fn inList(csv: []const u8, name: []const u8) bool {
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |part| if (std.mem.eql(u8, part, name)) return true;
    return false;
}

/// Normalize once at the input boundary. Folds borrow the stored names.
pub fn recipientList(arena: Allocator, raw: []const u8) ![]const u8 {
    var list: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |part| {
        const name = try normalizePeerName(std.mem.trim(u8, part, " \t"));
        if (inList(list.items, name)) continue;
        if (list.items.len > 0) try list.append(arena, ',');
        try list.appendSlice(arena, name);
    }
    return list.items;
}

pub fn primaryList(arena: Allocator, raw: []const u8) !?[]const u8 {
    if (std.mem.eql(u8, stripAt(raw), "all")) return null;
    return try recipientList(arena, raw);
}

/// A copy is additive. Only an explicit primary recipient redirects a reply.
pub fn routed(to: ?[]const u8, given: bool, cc: ?[]const u8, parent: ?[]const u8, kind: MessageKind, reply: ?u64, text: []const u8) Message {
    if (given) return .direct(to, cc, kind, reply, text);
    if (parent != null) return .direct(parent, cc, kind, reply, text);
    return .{ .routing = .log, .cc = cc, .kind = kind, .reply_to = reply, .text = text };
}

pub fn overlap(to: ?[]const u8, cc: ?[]const u8) bool {
    var it = std.mem.splitScalar(u8, cc orelse return false, ',');
    while (it.next()) |peer| if (inList(to orelse return true, peer)) return true;
    return false;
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
    exclude_from: ?[]const u8 = null,
    kind: ?MessageKind = null,
    all_events: bool = false,
    limit: ?usize = null,
    last: ?usize = null,
    seqs: ?[]const u64 = null,
    /// Only what the seat `for_peer` owes and has not seen.
    unread: bool = false,
    /// With `unread`: the seat's turn is running, so what its preamble
    /// delivered is left out too. The caller knows whether the session is alive.
    during_turn: bool = false,
    /// Filled in by `Board.read` and `Board.wait`.
    unread_of: ?PeerSnapshot = null,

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
        if (record.seq <= self.after or record.body == .seen) return false;
        if (self.from) |from| if (!std.mem.eql(u8, record.from, from)) return false;
        if (self.exclude_from) |name| if (std.mem.eql(u8, record.from, name)) return false;
        if (record.body != .message) return self.all_events and self.kind == null and self.for_peer == null;

        const message = record.body.message;
        if (self.kind) |kind| if (message.kind != kind) return false;
        if (self.unread) {
            // No seat, nothing unread: an unseated name has no reading to remember.
            const seat = self.unread_of orelse return false;
            return seat.owes(record, self.during_turn);
        }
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
    /// Null for an interactive seat, which no harness session backs.
    harness: ?Harness = null,
    workdir: []const u8,
    role: ?[]const u8 = null,
    /// Display only. Never used for model or tool selection.
    label: ?[]const u8 = null,
    worktree: ?Worktree = null,
    access: ?agent.Access = null,
    active_run_id: ?[]const u8 = null,
    /// When the running turn started. Posts move `last_activity_ms`, not this.
    active_started_ms: ?i64 = null,
    /// Only a log from before `offered` sets this.
    active_offered_through: ?u64 = null,
    /// What the running turn's preamble delivered, pending its outcome.
    active_offered: []const u64 = &.{},
    active_stubbed: []const u64 = &.{},
    last_run_id: ?[]const u8 = null,
    last_finished_seq: ?u64 = null,
    auto_turns: usize = 0,
    last_outcome: ?TurnOutcome = null,
    last_diagnostic: ?[]const u8 = null,
    /// Only a log from before `offered` sets this.
    last_failed_offer: ?u64 = null,
    /// The last turn that did not complete, and what its preamble had shown.
    last_failed_run_id: ?[]const u8 = null,
    last_failed_seqs: []const u64 = &.{},
    /// Everything at or below this is seen. Only logs from before `seqs` move it.
    committed_through: u64 = 0,
    /// Sorted. Messages seen above `committed_through`.
    seen: []const u64 = &.{},
    /// Sorted. Messages a turn already tried to deliver that are still not
    /// seen. It only shrinks by the seat seeing them.
    held: []const u64 = &.{},
    left_seq: ?u64 = null,
    left_reason: ?[]const u8 = null,
    last_activity_ms: i64 = 0,
    last_post_seq: ?u64 = null,
    last_post_text: ?[]const u8 = null,

    pub const Harness = struct {
        session_id: []const u8,
        provider: []const u8,
        model: ?[]const u8 = null,
    };

    /// The seat has had the complete message, replied to it or acknowledged it.
    pub fn hasSeen(self: PeerSnapshot, seq: u64) bool {
        return seq <= self.committed_through or containsSeq(self.seen, seq);
    }

    /// The running turn's preamble delivered it, so the turn need not read it again.
    pub fn offeredNow(self: PeerSnapshot, seq: u64) bool {
        return seq <= (self.active_offered_through orelse 0) or containsSeq(self.active_offered, seq);
    }

    /// A turn already tried to deliver it, so it starts no automatic turn.
    pub fn isHeld(self: PeerSnapshot, seq: u64) bool {
        return seq <= (self.last_failed_offer orelse 0) or containsSeq(self.held, seq);
    }

    /// True when `record` is mail this seat still has to read. `during_turn`
    /// says its turn is running, which also leaves out what the preamble delivered.
    pub fn owes(self: PeerSnapshot, record: BoardRecord, during_turn: bool) bool {
        if (!owedTo(record, self.name, self.joined_seq) or self.hasSeen(record.seq)) return false;
        return !(during_turn and self.offeredNow(record.seq));
    }

    fn clearActiveRun(self: *PeerSnapshot) void {
        self.active_run_id = null;
        self.active_offered_through = null;
        self.active_offered = &.{};
        self.active_stubbed = &.{};
        self.active_started_ms = null;
    }

    /// `tally` collects what this record shows the seat has seen or been held from.
    fn apply(self: *PeerSnapshot, arena: Allocator, gpa: Allocator, tally: *Tally, record: BoardRecord) !void {
        switch (record.body) {
            .joined => unreachable,
            .message => |m| {
                self.last_post_seq = record.seq;
                self.last_post_text = m.text;
                // Answering a message is having read it.
                if (m.reply_to) |target| if (self.active and target < record.seq) try tally.seen.append(gpa, target);
            },
            .turn_started => |info| {
                if (!self.active) return;
                if (info.auto == true) self.auto_turns += 1;
                self.active_run_id = info.run_id;
                self.active_offered_through = info.offered_through;
                self.active_offered = info.offered orelse &.{};
                self.active_stubbed = info.stubbed orelse &.{};
                self.active_started_ms = record.ts_ms;
            },
            .turn_finished => |info| {
                if (!self.active or !std.mem.eql(u8, self.active_run_id orelse return, info.run_id)) return;
                const offered_through = self.active_offered_through;
                const offered = self.active_offered;
                const stubbed = self.active_stubbed;
                self.clearActiveRun();
                self.last_run_id = info.run_id;
                self.last_finished_seq = record.seq;
                self.last_outcome = info.outcome;
                self.last_diagnostic = info.diagnostic;
                if (info.outcome == .completed) {
                    if (info.committed_through) |seq| self.committed_through = @max(self.committed_through, seq);
                    try tally.seen.appendSlice(gpa, offered);
                    try tally.held.appendSlice(gpa, stubbed);
                    self.last_failed_offer = null;
                    self.last_failed_run_id = null;
                    self.last_failed_seqs = &.{};
                } else {
                    self.last_failed_offer = offered_through;
                    self.last_failed_run_id = info.run_id;
                    self.last_failed_seqs = try std.mem.concat(arena, u64, &.{ offered, stubbed });
                    try tally.held.appendSlice(gpa, self.last_failed_seqs);
                }
            },
            .left => |info| {
                self.active = false;
                self.left_seq = record.seq;
                self.left_reason = info.reason;
                self.clearActiveRun();
            },
            .claimed, .unclaimed, .closed, .reopened => {},
            .seen => |info| {
                if (!self.active) return;
                if (info.through) |through| self.committed_through = @max(self.committed_through, through);
                if (info.seqs) |seqs| try tally.seen.appendSlice(gpa, seqs);
                // A receipt is not activity anyone would look for.
                return;
            },
        }
        self.last_activity_ms = record.ts_ms;
    }

    fn lessThan(_: void, a: PeerSnapshot, b: PeerSnapshot) bool {
        return nameLessThan({}, a.name, b.name);
    }
};

/// What one seat has seen and been held from, while its log is folded.
const Tally = struct {
    seen: std.ArrayList(u64) = .empty,
    held: std.ArrayList(u64) = .empty,

    fn reset(self: *Tally) void {
        self.seen.clearRetainingCapacity();
        self.held.clearRetainingCapacity();
    }

    fn deinit(self: *Tally, gpa: Allocator) void {
        self.seen.deinit(gpa);
        self.held.deinit(gpa);
    }
};

pub fn containsSeq(sorted: []const u64, seq: u64) bool {
    return std.sort.binarySearch(u64, sorted, seq, struct {
        fn order(want: u64, have: u64) std.math.Order {
            return std.math.order(want, have);
        }
    }.order) != null;
}

/// Sorted, without repeats, and without anything `drop` says to leave out.
fn sortedSet(arena: Allocator, items: []u64, snapshot: PeerSnapshot, comptime drop: fn (PeerSnapshot, u64) bool) ![]const u64 {
    std.mem.sort(u64, items, {}, std.sort.asc(u64));
    var out: std.ArrayList(u64) = .empty;
    for (items) |seq| {
        if (out.items.len != 0 and out.items[out.items.len - 1] == seq) continue;
        if (!drop(snapshot, seq)) try out.append(arena, seq);
    }
    return out.items;
}

fn belowFloor(snapshot: PeerSnapshot, seq: u64) bool {
    return seq <= snapshot.committed_through;
}

pub const UnseatedPoster = struct {
    name: []const u8,
    last_post_seq: u64,
    last_post_text: []const u8,

    fn lessThan(_: void, a: UnseatedPoster, b: UnseatedPoster) bool {
        return nameLessThan({}, a.name, b.name);
    }
};

pub const FoldResult = struct {
    archived: bool = false,
    history_through: u64 = 0,
    last_record_ms: i64 = 0,
    boundaries: []const u64 = &.{},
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
    wakes_recorded: []const Wake = &.{},
    /// The newest message whose sender held no seat when it posted and is not
    /// the runner: the last word from outside the team.
    last_external: u64 = 0,

    pub const Wake = struct { trigger: u64, seq: u64, peer: []const u8 };

    pub fn writeLinks(self: FoldResult, writer: *Io.Writer, seq: u64) !void {
        for (self.messages) |r| {
            if (r.body.message.reply_to == seq) try writer.print(" | replied #{d}", .{r.seq});
        }
        for (self.wakes_recorded) |wake| {
            if (wake.trigger == seq) try writer.print(" | started {s} #{d}", .{ wake.peer, wake.seq });
        }
    }

    /// The seat `name` holds now, if it holds one.
    pub fn seat(self: FoldResult, name: []const u8) ?PeerSnapshot {
        for (self.peers) |peer| {
            if (peer.active and std.mem.eql(u8, peer.name, name)) return peer;
        }
        return null;
    }

    /// The mail `of` still has to read, oldest first. This is the one
    /// definition of unread: every reader and the runner go through it.
    pub fn unread(self: FoldResult, arena: Allocator, of: PeerSnapshot, during_turn: bool) ![]const BoardRecord {
        var out: std.ArrayList(BoardRecord) = .empty;
        for (self.messages) |record| {
            if (of.owes(record, during_turn)) try out.append(arena, record);
        }
        return out.items;
    }

    /// The newest unread mail that may start an automatic turn for `of`, or null.
    pub fn wakes(self: FoldResult, of: PeerSnapshot) ?u64 {
        var newest: ?u64 = null;
        for (self.messages) |record| {
            if (of.owes(record, false) and record.body.message.requests(of.name) and !of.isHeld(record.seq)) newest = record.seq;
        }
        return newest;
    }

    pub fn author(self: FoldResult, seq: u64) ?[]const u8 {
        for (self.messages) |record| if (record.seq == seq) return record.from;
        return null;
    }

    pub fn pendingSummary(self: FoldResult, arena: Allocator, peer: []const u8) !?[]const u8 {
        const waiting = try self.unread(arena, self.seat(peer) orelse return null, true);
        if (waiting.len == 0) return null;
        var out: Io.Writer.Allocating = .init(arena);
        try out.writer.print("{d} pending", .{waiting.len});
        for (waiting[waiting.len -| 4..]) |record| {
            try out.writer.print(" #{d} {s}/{t}", .{ record.seq, record.from, record.body.message.kind });
        }
        return try out.toOwnedSlice();
    }

    /// Reveal siblings after submitting an independent answer. This is a
    /// receipt, not delivery: it never acknowledges mail or starts a turn.
    pub fn siblingSummary(self: FoldResult, arena: Allocator, peer: []const u8, parent: ?u64) !?[]const u8 {
        const seq = parent orelse return null;
        var out: Io.Writer.Allocating = .init(arena);
        var count: usize = 0;
        var it = std.mem.reverseIterator(self.messages);
        while (it.next()) |record| {
            if (record.seq <= seq) break;
            if (record.body.message.reply_to != seq or std.mem.eql(u8, peer, record.from)) continue;
            if (count < 4) try out.writer.print(" #{d} {s}/{t}", .{ record.seq, record.from, record.body.message.kind });
            count += 1;
        }
        if (count == 0) return null;
        return try std.fmt.allocPrint(arena, "{d} other {s} to #{d}:{s}", .{ count, if (count == 1) "reply" else "replies", seq, out.written() });
    }

    /// The messages that answer `seq`, oldest first.
    pub fn replies(self: FoldResult, arena: Allocator, seq: u64) ![]const BoardRecord {
        var out: std.ArrayList(BoardRecord) = .empty;
        for (self.messages) |record| {
            if (record.body.message.reply_to == seq) try out.append(arena, record);
        }
        return out.items;
    }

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
        for ([_]?[]const u8{ msg.to, msg.cc }) |names| if (names) |csv| {
            var it = std.mem.splitScalar(u8, csv, ',');
            while (it.next()) |name| try validatePeerName(name);
        };
        if (msg.routing == .log) {
            if (msg.to != null) return error.InvalidPeerName;
        } else if (overlap(msg.to, msg.cc)) return error.InvalidPeerName;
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

    /// Records that the seat `peer` took at `joined_seq` has had the whole
    /// body of each message in `seqs`. A later holder of the name is someone
    /// else, so this fails with `SeatChanged` rather than speak for it.
    pub fn markSeen(self: Board, io: Io, gpa: Allocator, peer: []const u8, joined_seq: u64, seqs: []const u64) !void {
        _ = try self.appendChecked(io, gpa, peer, .{ .seen = .{ .seqs = seqs } }, joined_seq);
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
                if (record.body == .closed) state = .none;
                if (std.mem.eql(u8, record.from, peer)) switch (record.body) {
                    .joined, .message, .claimed => state = .active_or_posted,
                    .left => {
                        state = .left;
                        last_left_seq = record.seq;
                    },
                    else => {},
                };
            } else {
                return error.InvalidBoardLog;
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
        return self.appendChecked(io, gpa, from, body, null);
    }

    /// With `seat`, appends only while `from` still holds the seat it took at that seq.
    fn appendChecked(self: Board, io: Io, gpa: Allocator, from: []const u8, body: Body, seat: ?u64) !u64 {
        try validatePeerName(from);
        const log = (try LockedLog.open(self, io, gpa, .create)).?;
        defer log.close(io, gpa);
        const bytes = log.bytes;

        var max_seq: u64 = 0;
        // The seq at which `from` took the seat it holds now.
        var held: ?u64 = null;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        var lines = std.mem.splitScalar(u8, bytes, '\n');
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            _ = scratch.reset(.{ .retain_with_limit = scratch_limit });
            if (try decodeRecord(scratch.allocator(), line)) |record| {
                max_seq = @max(max_seq, record.seq);
                if (record.body == .closed) held = null;
                // Membership projects onto just the join and leave events for this seat.
                if (std.mem.eql(u8, record.from, from)) switch (record.body) {
                    .joined => held = record.seq,
                    .left => held = null,
                    else => {},
                };
            } else {
                return error.InvalidBoardLog;
            }
        }
        if (body == .joined and held != null) return error.PeerAlreadyJoined;
        if (seat) |expected| if (held != expected) return error.SeatChanged;
        // A receipt takes no number, so the numbers other readers see have no gaps.
        const seq = if (body == .seen) 0 else std.math.add(u64, max_seq, 1) catch return error.SequenceExhausted;
        if (seq == 1) try self.publishScope(io, gpa, log.dir);
        try log.append(io, gpa, seq, from, body);
        return seq;
    }

    pub fn read(self: Board, io: Io, arena: Allocator, gpa: Allocator, filter: ReadFilter) !ReadResult {
        var normalized = try filter.normalized();
        if (normalized.unread) normalized.unread_of = (try self.foldPeers(io, arena, gpa)).seat(normalized.for_peer orelse @panic("an unread filter needs for_peer"));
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
                        if (!filter.all_events and try closedTail(bytes, gpa)) return error.BoardClosed;
                        if (wake_peer) |peer| {
                            var trigger = filter;
                            trigger.for_peer = peer;
                            const probe = try scanProbe(gpa, bytes, trigger);
                            last_head = probe.head_seq;
                            if (probe.matched) return try scanRead(arena, gpa, bytes, filter);
                        } else {
                            // The fold lives only for this scan; a long wait keeps none of them.
                            var fold_arena: std.heap.ArenaAllocator = .init(gpa);
                            defer fold_arena.deinit();
                            var effective = filter;
                            if (filter.unread) effective.unread_of = (try self.foldPeers(io, fold_arena.allocator(), gpa)).seat(filter.for_peer orelse @panic("an unread filter needs for_peer"));
                            const result = try scanRead(arena, gpa, bytes, effective);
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
        var wakes_recorded: std.ArrayList(FoldResult.Wake) = .empty;
        var auto_starts: std.ArrayList(u64) = .empty;
        defer auto_starts.deinit(gpa);
        var tallies: std.StringArrayHashMapUnmanaged(Tally) = .empty;
        defer {
            for (tallies.values()) |*tally| tally.deinit(gpa);
            tallies.deinit(gpa);
        }

        var head: u64 = 0;
        var first_join_workdir: ?[]const u8 = null;
        var corrupt = false;
        var last_external: u64 = 0;
        var archived = false;
        var history_through: u64 = 0;
        var last_record_ms: i64 = 0;
        var boundaries: std.ArrayList(u64) = .empty;
        var lines = completeLines(bytes);
        while (lines.next()) |line| {
            if (line.len == 0) continue;
            const record = (try decodeRecord(arena, line)) orelse {
                corrupt = true;
                continue;
            };
            head = @max(head, record.seq);
            try claims.apply(gpa, record);
            if (record.seq != 0) last_record_ms = record.ts_ms;
            if (record.body == .closed or record.body == .reopened) {
                archived = record.body == .closed;
                history_through = record.seq;
                if (archived) try boundaries.append(arena, record.seq);
                last_external = record.seq;
                for (peers.values()) |*peer| {
                    if (!peer.active) continue;
                    peer.active = false;
                    peer.left_seq = record.seq;
                    peer.left_reason = if (archived) record.body.closed.reason orelse "board closed" else "board reopened";
                    peer.clearActiveRun();
                }
                continue;
            }
            if (record.body == .joined) {
                const info = record.body.joined;
                if (first_join_workdir == null) first_join_workdir = info.workdir;
                try peers.put(gpa, record.from, .{
                    .name = record.from,
                    .active = true,
                    .joined_seq = record.seq,
                    .committed_through = history_through,
                    .harness = if (info.session_id) |session_id| .{
                        .session_id = session_id,
                        .provider = info.provider orelse "unknown",
                        .model = info.model,
                    } else null,
                    .workdir = info.workdir,
                    .role = info.role,
                    .label = info.label,
                    .worktree = info.worktree,
                    .access = info.access,
                    .last_activity_ms = record.ts_ms,
                });
                // A new holder of the name has seen nothing.
                const tally = try tallies.getOrPut(gpa, record.from);
                if (tally.found_existing) tally.value_ptr.reset() else tally.value_ptr.* = .{};
            } else {
                if (record.body == .message) {
                    // Judged as of this record: leaving or rejoining later changes nothing.
                    // An interactive seat is someone outside the team the runner drives.
                    const seated = if (peers.get(record.from)) |peer| peer.active and peer.harness != null else false;
                    if (record.body.message.share != true and !seated and !std.mem.eql(u8, record.from, runner_name)) last_external = record.seq;
                    try messages.append(gpa, record);
                    try posters.put(gpa, record.from, .{
                        .name = record.from,
                        .last_post_seq = record.seq,
                        .last_post_text = record.body.message.text,
                    });
                }
                if (record.body == .turn_started and record.body.turn_started.auto == true) {
                    try auto_starts.append(gpa, record.seq);
                    if (record.body.turn_started.trigger) |trigger| try wakes_recorded.append(arena, .{ .trigger = trigger, .seq = record.seq, .peer = record.from });
                }
                if (peers.getPtr(record.from)) |peer| try peer.apply(arena, gpa, tallies.getPtr(record.from).?, record);
            }
        }
        for (peers.values()) |*peer| {
            const tally = tallies.getPtr(peer.name).?;
            peer.seen = try sortedSet(arena, tally.seen.items, peer.*, belowFloor);
            peer.held = try sortedSet(arena, tally.held.items, peer.*, PeerSnapshot.hasSeen);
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
            .wakes_recorded = wakes_recorded.items,
            .last_external = last_external,
            .archived = archived,
            .history_through = history_through,
            .last_record_ms = last_record_ms,
            .boundaries = boundaries.items,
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
            if (!claims.holds(from, repo, path) and !containsString(fresh.items, path)) try fresh.append(arena, path);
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

    /// Keep membership stable while the CLI retires sessions. Session locks
    /// must be tried without blocking while this guard is held.
    pub fn lifecycle(self: Board, io: Io, arena: Allocator, gpa: Allocator) !?Lifecycle {
        const log = (try LockedLog.open(self, io, gpa, .existing)) orelse return null;
        errdefer log.close(io, gpa);
        const fold = try self.foldPeers(io, arena, gpa);
        if (fold.corrupt or fold.head_seq == 0 or !std.mem.endsWith(u8, log.bytes, "\n")) return error.InvalidBoardLog;
        return .{ .log = log, .fold = fold, .io = io, .gpa = gpa };
    }

    pub fn buildPreamble(self: Board, io: Io, arena: Allocator, gpa: Allocator, opts: preamble.PreambleOptions) !preamble.PreambleResult {
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const tmp = scratch.allocator();
        const fold = try self.foldPeers(io, tmp, gpa);
        const result = try preamble.formatPreamble(tmp, self.name, fold, opts);
        return .{
            .text = try arena.dupe(u8, result.text),
            .answer_to = result.answer_to,
            .offered = try arena.dupe(u64, result.offered),
            .stubbed = try arena.dupe(u64, result.stubbed),
        };
    }
};

pub const Lifecycle = struct {
    log: LockedLog,
    fold: FoldResult,
    io: Io,
    gpa: Allocator,

    pub fn deinit(self: Lifecycle) void {
        self.log.close(self.io, self.gpa);
    }
    pub fn setArchived(self: Lifecycle, archive: bool, reason: ?[]const u8) !void {
        if (archive == self.fold.archived) return;
        try self.log.append(self.io, self.gpa, try std.math.add(u64, self.fold.head_seq, 1), "coordinator", if (archive) .{ .closed = .{ .reason = reason } } else .{ .reopened = .{} });
    }
};

fn closedTail(bytes: []const u8, gpa: Allocator) !bool {
    const end = std.mem.trimEnd(u8, bytes, "\n");
    const start = if (std.mem.lastIndexOfScalar(u8, end, '\n')) |i| i + 1 else 0;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const last = (try decodeRecord(scratch.allocator(), end[start..])) orelse return false;
    return last.body == .closed;
}

/// The log with its append lock held. Whatever is decided from `bytes` stays
/// true until `close`.
const LockedLog = struct {
    dir: Io.Dir,
    lock: Io.File,
    file: Io.File,
    bytes: []u8,

    fn openAppendLock(dir: Io.Dir, io: Io) !Io.File {
        const name = "append.lock";
        const existing: Io.Dir.OpenFileOptions = .{ .mode = .read_write, .lock = .exclusive };
        // Darwin can return ENOENT when two openat(O_CREAT) calls race on
        // a missing name. Create exclusively and open the winner on EEXIST.
        return dir.openFile(io, name, existing) catch |err| switch (err) {
            error.FileNotFound => dir.createFile(io, name, .{
                .exclusive = true,
                .read = true,
                .lock = .exclusive,
                .permissions = private_file,
            }) catch |create_err| switch (create_err) {
                error.PathAlreadyExists => dir.openFile(io, name, existing),
                else => return create_err,
            },
            else => return err,
        };
    }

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
        const lock = try openAppendLock(dir, io);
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
                return error.InvalidBoardLog;
            }
        }
        return max_seq;
    }

    fn append(self: LockedLog, io: Io, gpa: Allocator, seq: u64, from: []const u8, body: Body) !void {
        if (body != .reopened and try closedTail(self.bytes, gpa)) return error.BoardClosed;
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

/// A copy arrives in the inbox but cannot, by itself, schedule a turn.
pub fn addressedTo(record: BoardRecord, peer: []const u8) bool {
    if (record.body != .message or std.mem.eql(u8, record.from, peer)) return false;
    const message = record.body.message;
    return message.requests(peer) or message.copied(peer);
}

/// True when `record` is mail the seat `peer` took at `joined_seq` has to act
/// on. A broadcast reaches those seated when it was posted, so one from before
/// the seat is background. Mail that names the peer waits for it.
pub fn owedTo(record: BoardRecord, peer: []const u8, joined_seq: u64) bool {
    if (!addressedTo(record, peer)) return false;
    const message = record.body.message;
    return record.seq > joined_seq or message.named(peer) or message.copied(peer);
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

test "append preserves an unterminated known record and refuses an unknown record" {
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

        if (i == 1) {
            try testing.expectError(error.InvalidBoardLog, board.post(io, gpa, "bob", .{ .text = "next" }));
            try testing.expectEqualStrings(prefix, try dir.readFileAlloc(io, log_name, a, .unlimited));
            continue;
        }
        try testing.expectEqual(@as(u64, 43), try board.post(io, gpa, "bob", .{ .text = "next" }));
        const written = try dir.readFileAlloc(io, log_name, gpa, .unlimited);
        defer gpa.free(written);
        try testing.expectEqualStrings(prefix, written[0..prefix.len]);
        const appended = written[prefix.len..];
        try testing.expect(std.mem.startsWith(u8, appended, "\n{\"seq\":43,"));
        try testing.expectEqual(@as(usize, 2), std.mem.count(u8, appended, "\n"));

        const after = try board.read(io, a, gpa, .{});
        try testing.expectEqual(@as(u64, 43), after.head_seq);
        try testing.expectEqual(@as(usize, 2), after.records.len);
    }
}

const JoinAttempt = struct {
    board: Board,
    result: anyerror!u64 = undefined,

    fn run(self: *JoinAttempt) void {
        self.result = self.board.join(testing.io, std.heap.page_allocator, "alice", test_join);
    }
};

fn expectSingleFirstJoin(board: Board) !void {
    const io = testing.io;
    const gpa = testing.allocator;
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
}

test "join reserves a seat atomically and rejoin resets its run state" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);

    // Reuse would only exercise opening an existing lock after the first race.
    for (0..16) |i| {
        const name = try std.fmt.allocPrint(a, "fresh-{d}", .{i});
        try expectSingleFirstJoin(try Board.init(root, name));
    }
    const board = try Board.init(root, "swarm");
    try expectSingleFirstJoin(board);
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
        .harness = .{ .session_id = "session-b", .provider = "codex" },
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

test "a seat has seen what it had whole, and mail a turn failed to deliver is held" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const board = try Board.init(try tmp.dir.realPathFileAlloc(io, ".", a), "swarm");

    const early = try board.post(io, gpa, "coordinator", .{ .text = "posted before anyone sat down" });
    const joined = try board.join(io, gpa, "alice", test_join);
    const direct = try board.post(io, gpa, "coordinator", .{ .to = "alice", .text = "for alice" });
    const everyone = try board.post(io, gpa, "coordinator", .{ .text = "for everyone" });
    const brief = try board.post(io, gpa, "bob", .{ .to = "alice", .kind = .brief, .text = "do this" });

    // What a turn is told it was given outlives the fold it was built from.
    const built = try board.buildPreamble(io, a, gpa, .{ .peer_name = "alice", .command = .{ .executable = "agent" } });
    try testing.expectEqualSlices(u64, &.{ direct, everyone, brief, early }, built.offered);
    try testing.expectEqual(@as(usize, 0), built.stubbed.len);

    // A broadcast from before the seat is background, not mail.
    var fold = try board.foldPeers(io, a, gpa);

    var alice = fold.seat("alice").?;
    try testing.expectEqual(@as(usize, 3), (try fold.unread(a, alice, false)).len);
    try testing.expect(!alice.owes(fold.messages[0], false));
    try testing.expectEqual(early, fold.messages[0].seq);

    // A running turn has what its preamble delivered whole, and only that.
    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "r1", .offered = &.{direct}, .stubbed = &.{everyone} });
    fold = try board.foldPeers(io, a, gpa);
    alice = fold.seat("alice").?;
    try testing.expectEqual(@as(usize, 2), (try fold.unread(a, alice, true)).len);
    try testing.expectEqual(@as(usize, 3), (try fold.unread(a, alice, false)).len);

    // A turn that does not complete has seen nothing. What it was shown is held.
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "r1", .outcome = .unknown });
    fold = try board.foldPeers(io, a, gpa);
    alice = fold.seat("alice").?;
    try testing.expectEqual(@as(usize, 3), (try fold.unread(a, alice, false)).len);
    try testing.expectEqualSlices(u64, &.{ direct, everyone }, alice.held);
    try testing.expectEqualSlices(u64, &.{ direct, everyone }, alice.last_failed_seqs);
    try testing.expectEqual(brief, fold.wakes(alice).?);

    // A turn that completes has seen what it was given whole. Its stub stays held.
    _ = try board.recordTurnStarted(io, gpa, "alice", .{ .run_id = "r2", .offered = &.{direct}, .stubbed = &.{everyone} });
    _ = try board.recordTurnFinished(io, gpa, "alice", .{ .run_id = "r2", .outcome = .completed });
    const reply = try board.post(io, gpa, "alice", .{ .to = "bob", .kind = .answer, .reply_to = brief, .text = "done" });
    fold = try board.foldPeers(io, a, gpa);
    alice = fold.seat("alice").?;
    try testing.expect(alice.hasSeen(direct) and alice.hasSeen(brief));
    try testing.expectEqualSlices(u64, &.{everyone}, alice.held);
    try testing.expectEqual(@as(?[]const u8, null), alice.last_failed_run_id);
    // Held mail is still unread, and starts no automatic turn.
    try testing.expectEqual(@as(usize, 1), (try fold.unread(a, alice, false)).len);
    try testing.expectEqual(@as(?u64, null), fold.wakes(alice));
    try testing.expectEqual(reply, (try fold.replies(a, brief))[0].seq);

    // A receipt takes no sequence number and no read returns it.
    try board.markSeen(io, gpa, "alice", joined, &.{everyone});
    fold = try board.foldPeers(io, a, gpa);
    alice = fold.seat("alice").?;
    try testing.expectEqual(reply, fold.head_seq);
    try testing.expectEqual(@as(usize, 0), (try fold.unread(a, alice, false)).len);
    try testing.expectEqual(@as(usize, 0), alice.held.len);
    for ((try board.read(io, a, gpa, .{ .all_events = true })).records) |record| try testing.expect(record.body != .seen);
    const mine = try board.read(io, a, gpa, .{ .for_peer = "alice", .unread = true });
    try testing.expectEqual(@as(usize, 0), mine.records.len);

    // A later holder of the name has seen nothing, and nobody speaks for it.
    _ = try board.leave(io, gpa, "alice", null);
    _ = try board.join(io, gpa, "alice", .{ .workdir = "/interactive" });
    try testing.expectError(error.SeatChanged, board.markSeen(io, gpa, "alice", joined, &.{direct}));
    fold = try board.foldPeers(io, a, gpa);
    alice = fold.seat("alice").?;
    try testing.expectEqual(@as(?PeerSnapshot.Harness, null), alice.harness);
    const again = try fold.unread(a, alice, false);
    try testing.expectEqual(@as(usize, 2), again.len);
    try testing.expectEqual(direct, again[0].seq);
    try testing.expectEqual(brief, again[1].seq);

    // A post from an interactive seat is still a word from outside the team.
    const outside = try board.post(io, gpa, "alice", .{ .text = "carry on" });
    try testing.expectEqual(outside, (try board.foldPeers(io, a, gpa)).last_external);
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

test "one explicit message wakes primaries, passive mail stays unread and prose never routes" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const names = try recipientList(arena.allocator(), "alice, @bob,alice");
    try testing.expectEqualStrings("alice,bob", names);
    try testing.expectError(error.InvalidPeerName, recipientList(arena.allocator(), "alice,,bob"));
    const records = [_]BoardRecord{
        .{ .seq = 5, .ts_ms = 1, .from = "lead", .body = .{ .message = .direct(names, "observer", .brief, null, "@other") } },
        .{ .seq = 6, .ts_ms = 1, .from = "lead", .body = .{ .message = routed(null, false, null, null, .note, null, "@alice") } },
    };
    const fold: FoldResult = .{ .messages = &records, .peers = &.{}, .head_seq = 6 };
    var peer: PeerSnapshot = .{ .name = "bob", .active = true, .workdir = "/", .joined_seq = 1 };
    try testing.expectEqual(@as(?u64, 5), fold.wakes(peer));
    peer.name = "observer";
    try testing.expectEqual(@as(?u64, null), fold.wakes(peer));
    try testing.expectEqual(@as(usize, 1), (try fold.unread(arena.allocator(), peer, true)).len);
    try testing.expect(!addressedTo(records[0], "other"));
    try testing.expect(!addressedTo(records[1], "alice"));
    var broadcast = records[0];
    broadcast.body.message = .direct(null, null, .note, null, "@other");
    try testing.expect(owedTo(broadcast, "other", 2));
    try testing.expect(!owedTo(broadcast, "other", 7));
    broadcast.body.message.routing = null;
    try testing.expect(owedTo(broadcast, "other", 7));
}

test "cc preserves a reply's primary author unless explicitly redirected" {
    const reply = routed(null, false, "qa", "lead", .review, 3, "done");
    try testing.expect(reply.requests("lead") and reply.copied("qa") and !reply.requests("qa"));
    const redirected = routed("doc", true, "qa", "lead", .review, 3, "done");
    try testing.expect(redirected.requests("doc") and !redirected.requests("lead"));
    try testing.expect(overlap("qa,doc", "doc"));
    try testing.expect(overlap(null, "doc"));
}
