//! Board turn preamble formatting and peer conventions.
const std = @import("std");
const agent = @import("../root.zig");
const text = @import("../text.zig");
const core = @import("core.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;

const BoardRecord = core.BoardRecord;
const FoldResult = core.FoldResult;
const Message = core.Message;
const MessageKind = core.MessageKind;
const PeerSnapshot = core.PeerSnapshot;

const other_peer_max_bytes = 512;
const max_preamble_claims = 12;
const stub_preview_bytes = 96;
const max_stubs = 5;

pub const PostAnswer = union(enum) {
    broadcast,
    peer: []const u8,
};

/// How a peer runs this harness: the resolved program and, away from the
/// default, its state root.
pub const LiteralCommand = struct {
    executable: []const u8,
    state_dir: ?[]const u8 = null,
};

pub const PreambleOptions = struct {
    peer_name: []const u8,
    /// The common Git directory of the peer's checkout. Null outside Git.
    repo: ?[]const u8 = null,
    access: agent.Access = .full,
    post_answer: ?PostAnswer = null,
    max_bytes: usize = 8 * 1024,
    /// Every command the preamble prints starts with this, so it runs as pasted.
    command: LiteralCommand,
    /// The peer has the board_post and board_read tools this turn.
    tools: bool = false,
    /// Shared app servers do not inherit a seat-specific shell environment.
    seat_env: bool = true,
    /// Leave out held mail. Set for a turn the runner starts, so that mail a
    /// turn already failed to deliver is not offered in a loop.
    skip_failed: bool = false,
};

/// How peers behave on a board. A seated peer reads these in the preamble of
/// its first turn. The installable peer skill carries the same lines to
/// sessions that were not seated by this CLI, so the two never disagree.
pub const conventions = struct {
    pub const cite = "Refer to earlier messages as #SEQ instead of pasting them.";
    pub const lookup = "`board read --seqs A,B` prints any message in full.";
    pub const cursor = "A read or wait with --after ends with `cursor: N`. Pass that N as the next --after. Do not take a cursor from a `--seqs` or `--last` lookup, or from a message's own number: either can skip unread messages.";
    pub const address = "Use --to NAME[,NAME] for action, --cc NAME[,NAME] for passive mail and --to all to wake everyone. Bare posts stay in the log. @mentions are text.";
    /// For a peer that runs `agent board` commands itself.
    pub const commanding = [_][]const u8{ cite, lookup, cursor, address };
};

pub const PreambleResult = struct {
    /// The sole primary request, delivered whole to a peer answering its author.
    answer_to: ?u64 = null,
    text: []const u8,
    /// Owed messages delivered whole, and the other traffic shown.
    offered: []const u64,
    /// Owed messages shown only in part.
    stubbed: []const u64 = &.{},
};

/// The harness and, away from the default, its state root.
pub fn formatAgentCmd(arena: Allocator, cmd: LiteralCommand) ![]const u8 {
    const executable = try text.shellQuote(arena, cmd.executable);
    const state = cmd.state_dir orelse return executable;
    return std.fmt.allocPrint(arena, "{s} --state-dir {s}", .{ executable, try text.shellQuote(arena, state) });
}

fn writeLinePrefix(writer: *Io.Writer, record: BoardRecord, peer_name: []const u8, failed_run: ?[]const u8) !void {
    const message = record.body.message;
    const direct = message.named(peer_name);
    try writer.print("\nseq {d} @{s} [to {s}{s}", .{ record.seq, record.from, if (direct or message.routing == .log) "" else "@", if (direct) "you" else message.audience() });
    if (message.cc) |cc| try writer.print(", cc {s}", .{if (message.copied(peer_name)) "you (FYI)" else cc});
    if (message.kind != .note) try writer.print(", {t}", .{message.kind});
    if (message.reply_to) |reply| try writer.print(", reply #{d}", .{reply});
    try writer.writeByte(']');
    if (message.expect) |kind| if (if (message.respondents) |names| core.containsString(names, peer_name) else message.named(peer_name))
        try writer.print(" [reply to {s} with kind {t} and reply_to {d}]", .{ record.from, kind, record.seq });
    if (failed_run) |run| try writer.print(" [re-offered from run {s}]", .{run});
    try writer.writeByte(' ');
}

/// How a peer is told to fetch what did not fit. Null `seq` asks for all of it.
fn readHint(arena: Allocator, opts: PreambleOptions, board_name: []const u8, peer_name: []const u8, agent_cmd: []const u8, seq: ?u64) ![]const u8 {
    // The tool with no arguments returns unread mail whole, on every provider.
    if (opts.tools) return if (seq != null) " Read it in full with the board_read tool." else " Read them now with the board_read tool.";
    if (opts.access == .@"read-only") return "";
    return if (seq) |n|
        std.fmt.allocPrint(arena, " Read all of it: {s} board read --board {s} --as {s} --seqs {d}", .{ agent_cmd, board_name, peer_name, n })
    else
        std.fmt.allocPrint(arena, " Read them: {s} board read --board {s} --as {s} --unread", .{ agent_cmd, board_name, peer_name });
}

/// One unread message owed to the peer, as the preamble may print it.
const Owed = struct {
    seq: u64,
    /// Lower is delivered first.
    tier: u8,
    prefix: []const u8,
    text: []const u8,
    stub: []const u8,
    selected: bool = false,

    fn len(self: Owed) usize {
        return self.prefix.len + self.text.len;
    }

    fn bySeq(_: void, a: Owed, b: Owed) bool {
        return a.seq < b.seq;
    }

    /// The current assignment first, and the newest of each sort before older ones.
    fn byPriority(_: void, a: Owed, b: Owed) bool {
        return if (a.tier != b.tier) a.tier < b.tier else a.seq > b.seq;
    }
};

/// A brief for the peer, then other mail that names it, then broadcasts, then reports.
fn preambleTier(message: Message, named: bool) u8 {
    if (message.kind == .brief) return 0;
    if (message.kind == .done) return 3;
    return if (named) 1 else 2;
}

fn overflowLine(arena: Allocator, count: usize, hint: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "\n[{d} unread {s} not shown in full.{s}]", .{ count, if (count == 1) "message was" else "messages were", hint });
}

/// Formats an existing snapshot without reading the board.
///
/// The peer's unread mail competes for the budget by priority: a brief for
/// it, then other mail that names it, then broadcasts, then done reports.
/// What is printed whole is `offered`; the rest is `stubbed`, listed in part
/// and counted. Other traffic follows, shortened, when everything owed fit.
pub fn formatPreamble(arena: Allocator, board_name: []const u8, fold: FoldResult, opts: PreambleOptions) !PreambleResult {
    const peer_name = try core.normalizePeerName(opts.peer_name);
    const agent_cmd = try formatAgentCmd(arena, opts.command);
    const peer: PeerSnapshot = fold.seat(peer_name) orelse .{ .name = peer_name, .active = true, .joined_seq = 0, .workdir = "" };

    var requests: usize = 0;
    var parent: ?u64 = null;
    var mine: std.ArrayList(Owed) = .empty;
    var others: std.ArrayList(BoardRecord) = .empty;
    for (fold.messages) |record| {
        if (record.body.message.share == true or std.mem.eql(u8, record.from, peer_name) or peer.hasSeen(record.seq)) continue;
        if (!core.owedTo(record, peer_name, peer.joined_seq)) {
            try others.append(arena, record);
            continue;
        }
        // An automatic turn starts above the mail a turn already failed to deliver.
        if (opts.skip_failed and peer.isHeld(record.seq)) continue;
        const message = record.body.message;
        if (opts.post_answer) |answer| {
            if (message.requests(peer_name) and (message.kind == .brief or message.kind == .question or message.expect != null)) {
                requests += 1;
                const reaches_author = switch (answer) {
                    .broadcast => true,
                    .peer => |target| std.mem.eql(u8, target, record.from),
                };
                if (reaches_author) parent = record.seq;
            }
        }
        const named = message.named(peer_name);
        var prefix: Io.Writer.Allocating = .init(arena);
        const failed_run = if (core.containsSeq(peer.last_failed_seqs, record.seq) or record.seq <= (peer.last_failed_offer orelse 0)) peer.last_failed_run_id else null;
        try writeLinePrefix(&prefix.writer, record, peer_name, failed_run);
        try mine.append(arena, .{
            .seq = record.seq,
            .tier = if (message.copied(peer_name)) 4 else preambleTier(message, named),
            .prefix = try prefix.toOwnedSlice(),
            .text = message.text,
            .stub = try std.fmt.allocPrint(arena, "\n  seq {d} @{s} [{t}] {s}", .{
                record.seq, record.from, message.kind, try text.previewLine(arena, message.text, stub_preview_bytes),
            }),
        });
    }

    var out: Io.Writer.Allocating = .init(arena);
    try writePreambleIntro(&out.writer, board_name, fold, peer_name, opts, agent_cmd);
    var offered: std.ArrayList(u64) = .empty;
    var stubbed: std.ArrayList(u64) = .empty;
    if (mine.items.len == 0 and others.items.len == 0) {
        if (fold.messages.len > 0) try out.writer.writeAll("\nUnread messages: none.");
        out.writer.end = text.truncateUtf8Prefix(out.written(), opts.max_bytes).len;
        return .{ .text = try out.toOwnedSlice(), .offered = &.{} };
    }

    var complete = true;
    if (mine.items.len != 0) {
        try out.writer.print("\nUnread messages addressed to you ({d}):", .{mine.items.len});
        var total: usize = 0;
        for (mine.items) |line| total += line.len();
        var budget = opts.max_bytes -| out.written().len;
        // The one message that is cut short, when even the first cannot fit.
        var cut_seq: ?u64 = null;
        if (total <= budget) {
            for (mine.items) |*line| line.selected = true;
        } else {
            complete = false;
            std.mem.sort(Owed, mine.items, {}, Owed.byPriority);
            // The count is not known yet, so reserve the closing line at its widest.
            const all_hint = try readHint(arena, opts, board_name, peer_name, agent_cmd, null);
            budget -|= (try overflowLine(arena, mine.items.len, all_hint)).len;
            if (mine.items[0].len() > budget) {
                cut_seq = mine.items[0].seq;
            } else for (mine.items) |*line| {
                if (line.len() > budget) continue;
                line.selected = true;
                budget -= line.len();
            }
        }

        std.mem.sort(Owed, mine.items, {}, Owed.bySeq);
        for (mine.items) |line| {
            if (!line.selected) {
                try stubbed.append(arena, line.seq);
                continue;
            }
            try out.writer.writeAll(line.prefix);
            try out.writer.writeAll(line.text);
            try offered.append(arena, line.seq);
        }
        const omitted = stubbed.items.len - @intFromBool(cut_seq != null);
        const closing = if (omitted == 0) "" else try overflowLine(arena, omitted, try readHint(arena, opts, board_name, peer_name, agent_cmd, null));
        if (cut_seq) |seq| for (mine.items) |line| {
            if (line.seq != seq) continue;
            const tail = try std.fmt.allocPrint(arena, "\n[seq {d} is cut short here.{s}]", .{ seq, try readHint(arena, opts, board_name, peer_name, agent_cmd, seq) });
            const room = opts.max_bytes -| (out.written().len + line.prefix.len + tail.len + closing.len);
            try out.writer.writeAll(line.prefix);
            try out.writer.writeAll(text.truncateUtf8Prefix(line.text, room));
            try out.writer.writeAll(tail);
        };
        if (omitted != 0) {
            const header = "\nNot shown:";
            std.mem.sort(Owed, mine.items, {}, Owed.byPriority);
            var stubs: usize = 0;
            for (mine.items) |line| {
                if (line.selected or line.seq == cut_seq) continue;
                const lead: usize = if (stubs == 0) header.len else 0;
                if (stubs == max_stubs or out.written().len + lead + line.stub.len + closing.len > opts.max_bytes) break;
                if (stubs == 0) try out.writer.writeAll(header);
                try out.writer.writeAll(line.stub);
                stubs += 1;
            }
            try out.writer.writeAll(closing);
        }
    }
    if (complete and others.items.len != 0) {
        const header = "\nOther board traffic, not addressed to you:";
        var wrote_header = false;
        for (others.items) |record| {
            var line: Io.Writer.Allocating = .init(arena);
            try writeLinePrefix(&line.writer, record, peer_name, null);
            const body_text = record.body.message.text;
            if (body_text.len > other_peer_max_bytes) {
                try line.writer.print("{s} [truncated — see seq {d}]", .{ text.truncateUtf8Prefix(body_text, other_peer_max_bytes), record.seq });
            } else try line.writer.writeAll(body_text);
            const need = line.written().len + if (wrote_header) 0 else header.len;
            if (out.written().len + need > opts.max_bytes) break;
            if (!wrote_header) try out.writer.writeAll(header);
            wrote_header = true;
            try out.writer.writeAll(line.written());
            // Background that was shown once does not come back.
            try offered.append(arena, record.seq);
        }
    }
    if (out.written().len > opts.max_bytes) out.writer.end = text.truncateUtf8Prefix(out.written(), opts.max_bytes).len;
    // Count before trimming. Even a second request shown as a stub makes
    // attribution ambiguous. Only the sequence number escapes this arena.
    return .{
        .text = try out.toOwnedSlice(),
        .offered = offered.items,
        .stubbed = stubbed.items,
        .answer_to = if (requests == 1 and parent != null and std.mem.findScalar(u64, offered.items, parent.?) != null) parent else null,
    };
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
        try writer.print("@{s} (", .{peer.name});
        if (peer.harness) |harness| {
            try writer.writeAll(harness.provider);
            if (harness.model) |model| try writer.print("/{s}", .{model});
        } else try writer.writeAll("interactive");
        if (peer.label orelse peer.role) |role| try writer.print(", {s}", .{role});
        try writer.writeByte(')');
        teammates = true;
    }
    if (!teammates) try writer.writeAll(" none yet");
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
        try writer.print(" @{s} {s}", .{ claim.holder, text.truncateUtf8Prefix(claim.path, 120) });
        // A path in another repository is not a file this peer can touch.
        if (!core.sameRepo(claim.repo, opts.repo)) try writer.print(" [in another repository: {s}]", .{text.truncateUtf8Prefix(claim.repo orelse "outside Git", 120)});
        claims_shown += 1;
    }
    if (claims_hidden > 0) try writer.print(" and {d} more", .{claims_hidden});
    if (opts.access != .@"read-only") {
        try writer.print("\nDeclare what you edit, with paths from your current directory: {s} board claim --board {s} --as {s} PATH...", .{ agent_cmd, board_name, peer_name });
    }
    if (opts.post_answer) |answer| {
        const target = switch (answer) {
            .broadcast => "all",
            .peer => |peer| try core.normalizePeerName(peer),
        };
        if (can_post) {
            try writer.print("\nYour final output will be auto-posted to @{s} (kind: done); avoid duplicate board post calls.", .{target});
        } else switch (answer) {
            .peer => try writer.print("\nDo NOT run agent board post (read-only sandbox); your final answer will be auto-posted to @{s} by the harness.", .{target}),
            .broadcast => try writer.writeAll("\nDo NOT run agent board post (read-only sandbox); your final answer will be auto-posted to the board (@all) by the harness."),
        }
    }
    if (opts.tools) {
        try writer.writeAll("\nUse board_post (to: names separated by commas, or all; cc: FYI only) and board_read (unread mail).");
        if (opts.access == .@"read-only") try writer.writeAll(" Your read-only access covers files and commands, not the board: you may post.");
    } else if (opts.access != .@"read-only") {
        try writer.print("\nRead new messages: {s} board read --board {s} --as {s} --unread", .{ agent_cmd, board_name, peer_name });
        try writer.print("\nWait for one: {s} board wait --board {s} --as {s} --unread --timeout 5m", .{ agent_cmd, board_name, peer_name });
        try writer.print("\nPost: {s} board post --board {s} --as {s} [--to NAME[,NAME]|all] [--cc NAME[,NAME]] [--reply-to SEQ] '...' (or - for stdin)", .{ agent_cmd, board_name, peer_name });
    }
    if (opts.access == .full and opts.seat_env) try writer.writeAll("\nIn the shell, \"$AGENT_BIN\" board read uses this executable, board and seat. Use $AGENT_SCRATCH for temporary files across turns. Closing the session removes them. Stop your own background jobs before finishing.");
    if (can_post) {
        try writer.writeAll("\nOnly primary recipients request a turn. @mentions are text. Replies go to the author unless redirected. Copies are passive.");
        if (opts.post_answer == null) try writer.writeAll(" Post results needed by peers yourself. Final answers stay off the board.");
    }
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

const testing = std.testing;

test "the preamble delivers the brief whole, lists what it leaves out and prints commands that run as pasted" {
    const gpa = testing.allocator;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const msg = struct {
        fn at(seq: u64, from: []const u8, to: ?[]const u8, kind: MessageKind, body_text: []const u8) BoardRecord {
            return .{ .seq = seq, .ts_ms = 1, .from = from, .body = .{ .message = .{ .to = to, .kind = kind, .text = body_text } } };
        }
    }.at;
    const report = try a.alloc(u8, 6000);
    @memset(report, 'r');
    const assignment = try a.alloc(u8, 2000);
    @memset(assignment, 'b');
    const records = [_]BoardRecord{
        msg(2, "auditor", null, .done, report),
        msg(3, "bob", "carol", .note, "between others"),
        msg(4, "coordinator", "alice", .brief, assignment),
        msg(5, "bob", null, .question, "can @alice confirm?"),
    };
    const alice: PeerSnapshot = .{ .name = "alice", .active = true, .joined_seq = 1, .harness = .{ .session_id = "s", .provider = "pi" }, .workdir = "/w" };
    const fold: FoldResult = .{ .peers = &.{alice}, .messages = &records, .head_seq = 5 };
    const command: LiteralCommand = .{ .executable = "/opt/my tools/agent", .state_dir = "/tmp/st" };

    const answer: PreambleOptions = .{ .peer_name = "alice", .command = command, .max_bytes = 4096, .post_answer = .{ .peer = "coordinator" } };
    try testing.expect((try formatPreamble(a, "swarm", fold, answer)).answer_to == null);
    var single = fold;
    single.messages = records[0..3];
    try testing.expectEqual(@as(?u64, 4), (try formatPreamble(a, "swarm", single, answer)).answer_to);
    var elsewhere = answer;
    elsewhere.post_answer = .{ .peer = "bob" };
    try testing.expect((try formatPreamble(a, "swarm", single, elsewhere)).answer_to == null);

    // The report came first and is three times the brief, and the brief still arrives whole.
    const turn = try formatPreamble(a, "swarm", fold, .{ .peer_name = "alice", .command = command, .max_bytes = 4096 });
    try testing.expect(turn.text.len <= 4096);
    try testing.expectEqualSlices(u64, &.{ 4, 5 }, turn.offered);
    try testing.expectEqualSlices(u64, &.{2}, turn.stubbed);
    try testing.expect(std.mem.find(u8, turn.text, assignment) != null);
    try testing.expect(std.mem.find(u8, turn.text, "Unread messages addressed to you (3):") != null);
    try testing.expect(std.mem.find(u8, turn.text, "\nNot shown:\n  seq 2 @auditor [done] rrrr") != null);
    try testing.expect(std.mem.find(u8, turn.text, "[1 unread message was not shown in full. Read them: '/opt/my tools/agent' --state-dir /tmp/st board read --board swarm --as alice --unread]") != null);
    try testing.expect(std.mem.find(u8, turn.text, "\nWait for one: '/opt/my tools/agent' --state-dir /tmp/st board wait --board swarm --as alice --unread --timeout 5m") != null);
    // Other peers' traffic waits until everything owed has fit.
    try testing.expect(std.mem.find(u8, turn.text, "between others") == null);

    // A peer with the board tools is pointed at them, and one that can do neither is not sent to a command.
    const tools = try formatPreamble(a, "swarm", fold, .{ .peer_name = "alice", .command = command, .max_bytes = 4096, .tools = true, .access = .@"read-only" });
    try testing.expect(std.mem.find(u8, tools.text, "Read them now with the board_read tool.]") != null);
    const sandboxed = try formatPreamble(a, "swarm", fold, .{ .peer_name = "alice", .command = command, .max_bytes = 4096, .access = .@"read-only" });
    try testing.expect(std.mem.find(u8, sandboxed.text, "board read") == null);

    // With room for everything, the rest of the board follows, and showing it once is enough.
    const roomy = try formatPreamble(a, "swarm", fold, .{ .peer_name = "alice", .command = .{ .executable = "agent" }, .max_bytes = 16 * 1024 });

    try testing.expectEqualSlices(u64, &.{ 2, 4, 5, 3 }, roomy.offered);
    try testing.expectEqual(@as(usize, 0), roomy.stubbed.len);
    try testing.expect(std.mem.find(u8, roomy.text, "\nRead new messages: agent board read --board swarm --as alice --unread") != null);
    try testing.expect(std.mem.find(u8, roomy.text, "Other board traffic, not addressed to you:\nseq 3 @bob [to @carol] between others") != null);

    // A message too large for any turn is cut short, and that is not having had it.
    const huge = try a.alloc(u8, 9000);
    @memset(huge, 'h');
    const one = [_]BoardRecord{msg(2, "coordinator", "alice", .brief, huge)};
    const cut = try formatPreamble(a, "swarm", .{ .peers = &.{alice}, .messages = &one, .head_seq = 2 }, .{ .peer_name = "alice", .command = .{ .executable = "agent" }, .max_bytes = 4096, .post_answer = .{ .peer = "coordinator" } });
    try testing.expect(cut.answer_to == null);
    try testing.expect(cut.text.len <= 4096);
    try testing.expectEqual(@as(usize, 0), cut.offered.len);
    try testing.expectEqualSlices(u64, &.{2}, cut.stubbed);
    try testing.expect(std.mem.find(u8, cut.text, "[seq 2 is cut short here. Read all of it: agent board read --board swarm --as alice --seqs 2]") != null);

    // A turn the runner starts leaves out what a turn already failed to deliver.
    var held = alice;
    held.held = &.{2};
    const auto = try formatPreamble(a, "swarm", .{ .peers = &.{held}, .messages = &records, .head_seq = 5 }, .{ .peer_name = "alice", .command = command, .max_bytes = 4096, .skip_failed = true });
    try testing.expectEqualSlices(u64, &.{ 4, 5 }, auto.offered[0..2]);
    try testing.expectEqual(@as(usize, 0), auto.stubbed.len);
    try testing.expect(std.mem.find(u8, auto.text, "seq 2 @auditor") == null);
}

test "a peer is taught the board conventions in its first turn only" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cmd: LiteralCommand = .{ .executable = "agent" };
    // Seated without a prompt, so the seat exists before any turn has run.
    var alice: PeerSnapshot = .{ .name = "alice", .active = true, .joined_seq = 1, .harness = .{ .session_id = "s", .provider = "codex" }, .workdir = "/" };
    var fold: FoldResult = .{ .peers = &.{alice}, .messages = &.{}, .head_seq = 1 };

    const first = (try formatPreamble(a, "swarm", fold, .{ .peer_name = "alice", .command = cmd })).text;
    for (conventions.commanding) |line| try testing.expect(std.mem.indexOf(u8, first, line) != null);
    try testing.expect(std.mem.indexOf(u8, (try formatPreamble(a, "swarm", .{ .peers = &.{}, .messages = &.{}, .head_seq = 0 }, .{ .peer_name = "alice", .command = cmd })).text, "Board conventions") != null);

    // A peer with board tools, or with read-only access, learns only how to cite.
    for ([_]PreambleOptions{ .{ .peer_name = "alice", .command = cmd, .tools = true }, .{ .peer_name = "alice", .command = cmd, .access = .@"read-only" } }) |opts| {
        const preamble_text = (try formatPreamble(a, "swarm", fold, opts)).text;
        try testing.expect(std.mem.indexOf(u8, preamble_text, "\nBoard conventions:\n- " ++ conventions.cite) != null);
        try testing.expect(std.mem.indexOf(u8, preamble_text, conventions.cursor) == null);
    }

    alice.last_run_id = "run_1";
    fold.peers = &.{alice};
    try testing.expect(std.mem.indexOf(u8, (try formatPreamble(a, "swarm", fold, .{ .peer_name = "alice", .command = cmd })).text, "Board conventions") == null);
}
