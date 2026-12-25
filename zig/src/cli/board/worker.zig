//! `agent board` top-level dispatcher and worker commands (post, read, wait, ack, claim, unclaim).
const std = @import("std");
const agent = @import("agent");
const store = @import("../store.zig");
const Config = @import("../config.zig");
const output_mod = @import("../output.zig");
const errors = @import("../errors.zig");
const options = @import("../options.zig");
const turn = @import("../turn.zig");
const main_mod = @import("../main.zig");
const board_args = @import("args.zig");
const board_views = @import("views.zig");
const board_status = @import("status.zig");
const board_wait = @import("wait.zig");
const operator = @import("operator.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const escaped = std.ascii.hexEscape;

const Output = output_mod.Output;
const Options = options.Options;
const toonLine = output_mod.toonLine;
const isBrokenPipe = output_mod.isBrokenPipe;
const fail = errors.fail;
const explainError = errors.explainError;
const programName = errors.programName;
const defaultState = errors.defaultState;
const peerName = options.peerName;
const name_rule = options.name_rule;
const readStdin = turn.readStdin;
const stateRoot = main_mod.stateRoot;
const openBoard = main_mod.openBoard;
const canonicalDir = main_mod.canonicalDir;
const invokedCommand = main_mod.invokedCommand;
const Signals = main_mod.Signals;

const BoardCommand = board_args.BoardCommand;
const default_board_read_limit = board_views.default_board_read_limit;
const boardSubcommandHelp = board_args.boardSubcommandHelp;
const writeBoardUsageError = board_args.writeBoardUsageError;
const usage = board_args.usage;
const Caller = board_views.Caller;
const BoardPostToon = board_views.BoardPostToon;
const BoardAckToon = board_views.BoardAckToon;
const BoardClaimToon = board_views.BoardClaimToon;
const formatStateDirFlag = board_views.formatStateDirFlag;
const unknownRecipient = board_views.unknownRecipient;
const postedRecord = board_views.postedRecord;
const boardScene = board_views.boardScene;
const idlePeerNote = board_views.idlePeerNote;
const unreadFilter = board_views.unreadFilter;
const unreadFilterMessage = board_views.unreadFilterMessage;
const writeRecords = board_views.writeRecords;
const writeBoardWaitTimeout = board_views.writeBoardWaitTimeout;
const writePeerLine = board_status.writePeerLine;
const collectAndReport = board_wait.collectAndReport;

pub fn runBoard(init: std.process.Init, out: *Output, opts: Options, cmd: BoardCommand, diagnostic: *?[]const u8) !void {
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buf);
    runBoardInner(init, out, &stdout, opts, cmd, diagnostic) catch |err| {
        if (isBrokenPipe(&stdout, err)) return;
        return err;
    };
}

fn runBoardInner(init: std.process.Init, out: *Output, stdout: *Io.File.Writer, opts: Options, cmd: BoardCommand, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const json = cmd.json or opts.json;
    const writer = &stdout.interface;

    if (cmd.usage_error) |u| return usage(out, writer, u.json or json, u.message, u.help);
    if (cmd.verb == .help) {
        const examples = try std.mem.replaceOwned(u8, arena, boardSubcommandHelp(cmd.help_for orelse .help), "agent board", try std.fmt.allocPrint(arena, "{s} board", .{try invokedCommand(init)}));
        Io.File.stdout().writeStreamingAll(io, examples) catch |err| {
            if (err == error.BrokenPipe) return;
            return err;
        };
        return;
    }

    const explicit_state_dir = cmd.state_dir orelse opts.state_dir;
    const state = stateRoot(init, explicit_state_dir) catch |err| {
        return usage(out, writer, json, explainError(arena, diagnostic.*, err), "pass --state-dir <dir> or set AGENT_STATE_DIR");
    };
    const boards_root = try std.fs.path.join(arena, &.{ state, "zig/boards" });
    // How every command this prints starts: this program, on this state root.
    const cli = try std.fmt.allocPrint(arena, "{s}{s}", .{
        try programName(init, (try init.minimal.args.toSlice(arena))[0]),
        try formatStateDirFlag(arena, if (try defaultState(init, state)) null else state),
    });

    if (cmd.verb == .home) return operator.handleHome(init, arena, writer, state, cli, boards_root, json);
    if (cmd.verb == .list) return operator.handleList(init, arena, writer, state, cli, boards_root, cmd, json);

    const board = openBoard(init, state, cmd.board, diagnostic) catch |err| {
        const msg = diagnostic.* orelse explainError(arena, null, err);
        return usage(out, writer, json, msg, "pass --board <name> or set AGENT_BOARD; run 'agent board list' to see boards");
    };
    const inherited_peer = Config.nonempty(init.environ_map.get("AGENT_PEER"));
    // Set by the harness for a seated turn's tools. A turn on another board, or
    // a nested agent that inherited only the name, is not this seat.
    const seat_session: ?[]const u8 = if (init.environ_map.get("AGENT_BOARD")) |name|
        (if (eql(u8, name, board.name)) Config.nonempty(init.environ_map.get("AGENT_SESSION_ID")) else null)
    else
        null;
    const in_session = Config.nonempty(init.environ_map.get("AGENT_SESSION_ID")) != null;
    const self_name: ?[]const u8 = cmd.as orelse if (inherited_peer) |raw| peerName(arena, "AGENT_PEER", raw, diagnostic) catch |err| {
        const msg = diagnostic.* orelse explainError(arena, null, err);
        return usage(out, writer, json, msg, name_rule ++ " The name all is reserved.");
    } else null;

    // A local operator invokes lifecycle commands directly. A hosted seat can
    // request help by mail. This is a guard against mistakes, not isolation.
    if (in_session and (cmd.verb == .run or (cmd.verb == .leave and (cmd.close or cmd.force)))) {
        return usage(out, writer, json, "runner and session lifecycle belong to the local operator", "ask the operator on the board to run this command");
    }
    if (seat_session != null and cmd.as != null and !eql(u8, cmd.as.?, inherited_peer orelse "")) {
        return usage(out, writer, json, "a hosted turn cannot act as another peer on its own board", "omit --as to use your seat, or observe mail with board read --for NAME");
    }
    const caller: Caller = .{ .name = self_name, .explicit = cmd.as != null, .seat_session = seat_session, .in_session = in_session };

    switch (cmd.verb) {
        .home, .help, .list => unreachable,
        .post => return handlePost(init, out, stdout, writer, state, cli, board, cmd, self_name, caller, json),
        .read => return handleRead(init, out, writer, state, cli, board, cmd, self_name, caller, json),
        .wait => return handleWait(init, out, stdout, writer, state, cli, board, cmd, self_name, caller, json, diagnostic),
        .ack => return handleAck(init, out, writer, cli, board, cmd, self_name, json),
        .claim, .unclaim => return handleClaim(init, out, writer, board, cmd, self_name, json),
        .join => return operator.handleJoin(init, out, writer, state, board, cmd, self_name, cli, json),
        .run => return operator.boardRun(init, out, cmd, state, board, json, writer, diagnostic),
        .close, .reopen => return operator.boardClose(init, out, cmd, state, cli, board, json, writer),
        .mcp => return operator.handleMcp(init, out, writer, state, board, self_name, json),
        .status => return operator.handleStatus(init, arena, writer, state, cli, board, json),
        .leave => return operator.handleLeave(init, out, writer, state, cli, board, cmd, self_name, json, diagnostic),
    }
}

fn handlePost(init: std.process.Init, output: *Output, stdout: *Io.File.Writer, writer: *Io.Writer, state: []const u8, cli: []const u8, board: agent.Board.Board, cmd: BoardCommand, self_name: ?[]const u8, caller: Caller, json: bool) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    switch (cmd.verb) {
        .post => {
            if (json and cmd.print_seq) {
                return usage(output, writer, json, "choose one post receipt", "use --print-seq for a number or --json for the record");
            }
            const raw_text = switch (cmd.text.?) {
                .literal => |text| text,
                .stdin => std.mem.trimEnd(u8, try readStdin(io, arena), "\r\n"),
            };
            if (std.mem.trim(u8, raw_text, &std.ascii.whitespace).len == 0) {
                return usage(output, writer, json, "message is empty or whitespace-only", "pass a non-empty message: agent board post --board <name> '<message>' (or pipe text to '-')");
            }
            if (!std.unicode.utf8ValidateSlice(raw_text)) {
                return usage(output, writer, json, "message is not valid UTF-8 text", "encode the message as UTF-8");
            }
            const fold = try board.foldPeers(io, arena, gpa);
            const from = self_name orelse "coordinator";
            const kind = cmd.filter.kind orelse .note;
            const parent = if (cmd.reply_to) |seq| fold.author(seq) orelse {
                return usage(output, writer, json, "--reply-to must identify a message on this board", "read the board to find the original message number");
            } else null;
            var message = agent.Board.routed(cmd.to, cmd.to_given, cmd.cc, parent, kind, cmd.reply_to, raw_text);
            if (cmd.expect) |expected| {
                const list = cmd.all_of orelse message.to.?;
                var names: std.ArrayList([]const u8) = .empty;
                var iter = std.mem.splitScalar(u8, list, ',');
                while (iter.next()) |peer| {
                    if (eql(u8, peer, from) or fold.seat(peer) == null) {
                        try writeBoardUsageError(writer, json, try std.fmt.allocPrint(arena, "Cannot await {s}. Only other seated peers can be required.", .{peer}), "Check board status. Nothing was posted.");
                        output.reported = true;
                        return error.BoardUsage;
                    }
                    try names.append(arena, peer);
                }
                message.expect = expected;
                message.respondents = names.items;
            }
            if (message.routing == .explicit and agent.Board.overlap(message.to, message.cc)) {
                return usage(output, writer, json, "the reply already goes to the author", "remove the author from --cc or redirect the reply with --to NAME");
            }
            const scope = try agent.worktree.resolve(io, arena, ".");
            const seq = try board.withCreationScope(scope).post(io, gpa, from, message);
            var hosted: usize = 0;
            for (fold.peers) |peer| {
                if (peer.active and peer.harness != null and !eql(u8, peer.name, from) and message.requests(peer.name)) hosted += 1;
            }
            var hints: std.ArrayList([]const u8) = .empty;
            for ([_]?[]const u8{ message.to, message.cc }) |names| {
                var it = std.mem.splitScalar(u8, names orelse continue, ',');
                while (it.next()) |target| {
                    if (unknownRecipient(init, state, board.name, fold, target, "The message was posted.")) |warning| {
                        if (json or cmd.print_seq) output.warn(arena, warning) else try hints.append(arena, warning);
                    }
                }
            }
            if (cmd.expect != null) {
                const Receipt = struct {
                    seq: u64,
                    harness_recipients: usize,
                    required: []const []const u8,
                    continuation: []const u8,
                    note: ?[]const u8 = null,
                    pub const json_schema = .{ .require_nullable_fields = false };
                };
                const receipt: Receipt = .{
                    .seq = seq,
                    .harness_recipients = hosted,
                    .required = message.respondents.?,
                    .continuation = try std.fmt.allocPrint(arena, "{s} board wait --board {s} --as {s} --reply-to {d} --timeout 5m{s}", .{ cli, board.name, from, seq, if (json) " --json" else "" }),
                    .note = if (hints.items.len != 0) try std.mem.join(arena, "\n", hints.items) else null,
                };
                if (json) try store.line(writer, receipt) else try toonLine(writer, receipt);
                try writer.flush();
                var signals: Signals = .{};
                try signals.install();
                defer signals.restore();
                var requester = caller;
                requester.name = from;
                const wait: BoardCommand = .{ .verb = .post, .reply_to = seq, .timeout = cmd.timeout };
                const joined = if (fold.seat(from)) |held| held.joined_seq else null;
                return collectAndReport(init, output, stdout, state, cli, board, wait, .{}, requester, joined, json, &signals.cancel);
            }
            if (cmd.print_seq) {
                try writer.print("{d}\n", .{seq});
                return writer.flush();
            }
            if (json) {
                try store.line(writer, postedRecord(io, arena, gpa, board, seq) orelse agent.Board.BoardRecord{
                    .seq = seq,
                    .ts_ms = store.now(io),
                    .from = from,
                    .body = .{ .message = message },
                });
                return;
            }
            const posted = try board.foldPeers(io, arena, gpa);
            try toonLine(writer, BoardPostToon{
                .seq = seq,
                .harness_recipients = hosted,
                .from = if (self_name == null) "coordinator (default; pass --as NAME to post as someone else)" else null,
                .to = message.audience(),
                .cc = message.cc,
                .kind = kind,
                .reply_to = cmd.reply_to,
                .unread = try posted.pendingSummary(arena, from),
                .thread = try posted.siblingSummary(arena, from, cmd.reply_to),
                .note = note: {
                    if (message.routing == .log) {
                        try hints.append(arena, "No turn requested. Use --to NAME[,NAME] for action.");
                    } else if (message.to) |targets| {
                        var it = std.mem.splitScalar(u8, targets, ',');
                        while (it.next()) |target| {
                            if (try idlePeerNote(init.io, init.gpa, arena, state, cli, board, fold, target, from)) |hint| try hints.append(arena, hint);
                        }
                    }
                    break :note if (hints.items.len != 0) try std.mem.join(arena, "\n", hints.items) else null;
                },
            });
            return;
        },

        else => unreachable,
    }
}

fn handleRead(init: std.process.Init, output: *Output, writer: *Io.Writer, state: []const u8, cli: []const u8, board: agent.Board.Board, cmd: BoardCommand, self_name: ?[]const u8, caller: Caller, json: bool) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    switch (cmd.verb) {
        .read => {
            const scene = try boardScene(io, arena, gpa, state, board, caller);
            if (cmd.history) {
                const page = try agent.Board.historyPage(arena, scene.fold, board.name, cmd.before, cmd.filter.limit orelse 12, cli);
                if (json) return store.line(writer, page);
                return toonLine(writer, page);
            }
            var wanted = cmd.filter;
            if (scene.seat != null and !cmd.after_explicit and wanted.for_peer == null and wanted.seqs == null and wanted.last == null and !wanted.all_events) wanted.unread = true;
            var effective_filter = unreadFilter(wanted, self_name) catch |err| {
                return usage(output, writer, json, unreadFilterMessage(err), "pass --as <name> or set AGENT_PEER, and drop --for");
            };
            // What a reader asks for by number, or has yet to see, it gets whole.
            const effective_full = cmd.full or effective_filter.seqs != null or effective_filter.unread;
            if (!json and !effective_full and effective_filter.limit == null and effective_filter.last == null) {
                effective_filter.limit = default_board_read_limit;
            }
            effective_filter.during_turn = scene.running;
            const result = try board.read(io, arena, gpa, effective_filter);
            try writeRecords(arena, writer, board.name, cli, effective_filter, result, json, effective_full, scene);
            if (scene.seat) |seat| scene.markDelivered(io, gpa, arena, board, seat.joined_seq, result.records, json or effective_full);
            if (!json) writePeerLine(io, arena, gpa, writer, state, board);
            return;
        },

        else => unreachable,
    }
}

fn handleWait(init: std.process.Init, output: *Output, stdout: *Io.File.Writer, writer: *Io.Writer, state: []const u8, cli: []const u8, board: agent.Board.Board, cmd: BoardCommand, self_name: ?[]const u8, caller: Caller, json: bool, diagnostic: *?[]const u8) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    switch (cmd.verb) {
        .wait => {
            // The seat that started waiting. A later holder of the name is someone else.
            const waiting_seat: ?u64 = if (self_name) |name|
                if ((try board.foldPeers(io, arena, gpa)).seat(name)) |seat| seat.joined_seq else null
            else
                null;
            var wanted = cmd.filter;
            // A seat that says nothing else about what to wait for means its own inbox.
            if (waiting_seat != null and cmd.reply_to == null and !cmd.after_explicit and wanted.for_peer == null and cmd.wake_for == null) wanted.unread = true;
            // A seat watching the whole board should not wake on its own post.
            if (cmd.after_explicit and !wanted.unread and wanted.from == null and wanted.for_peer == null and cmd.wake_for == null) wanted.exclude_from = self_name;
            var filter = unreadFilter(wanted, self_name) catch |err| {
                return usage(output, writer, json, unreadFilterMessage(err), "pass --as <name> or set AGENT_PEER, and drop --for");
            };
            var signals: Signals = .{};
            try signals.install();
            defer signals.restore();
            if (cmd.reply_to != null or cmd.until_idle) {
                return collectAndReport(init, output, stdout, state, cli, board, cmd, filter, caller, waiting_seat, json, &signals.cancel);
            }
            // While a running turn's preamble is what hides a message, the wait
            // looks again every little while: a turn that dies appends nothing.
            const look: Io.Duration = .fromSeconds(2);
            var left = cmd.timeout;
            const result = while (true) {
                filter.during_turn = filter.unread and (try boardScene(io, arena, gpa, state, board, caller)).running;
                const slice = if (!filter.during_turn) left else if (left) |all| @as(Io.Duration, .{ .nanoseconds = @min(all.nanoseconds, look.nanoseconds) }) else look;
                const found = board.wait(io, arena, gpa, .{
                    .filter = filter,
                    .wake_for = cmd.wake_for,
                    .timeout = slice,
                }, &signals.cancel) catch |err| switch (err) {
                    error.Cancelled => return fail(arena, diagnostic, err, "Stopped waiting.", .{}),
                    else => return err,
                };
                if (!found.timed_out or !filter.during_turn) break found;
                if (left) |*all| {
                    all.nanoseconds -= slice.?.nanoseconds;
                    if (all.nanoseconds <= 0) break found;
                }
            };
            // Taken after the wait, so the seat is the one the reader acts as.
            const scene = try boardScene(io, arena, gpa, state, board, caller);

            if (result.timed_out) {
                writeBoardWaitTimeout(arena, writer, board.name, cli, filter, cmd.wake_for, result, json, scene) catch |err| {
                    if (!isBrokenPipe(stdout, err)) return err;
                };
                if (!json) writePeerLine(io, arena, gpa, writer, state, board);
                output.reported = true;
                return error.WaitTimeout;
            }
            try writeRecords(arena, writer, board.name, cli, filter, result, json, true, scene);
            if (waiting_seat) |joined_seq| scene.markDelivered(io, gpa, arena, board, joined_seq, result.records, true);
            if (!json) writePeerLine(io, arena, gpa, writer, state, board);
            return;
        },

        else => unreachable,
    }
}

fn handleAck(init: std.process.Init, output: *Output, writer: *Io.Writer, cli: []const u8, board: agent.Board.Board, cmd: BoardCommand, self_name: ?[]const u8, json: bool) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    switch (cmd.verb) {
        .ack => {
            const name = self_name orelse {
                return usage(output, writer, json, "board ack requires a peer name", "pass --as <name> or set AGENT_PEER");
            };
            const fold = try board.foldPeers(io, arena, gpa);
            const seat = fold.seat(name) orelse {
                const msg = try std.fmt.allocPrint(arena, "@{s} has no seat on board {s}, so it has nothing to acknowledge", .{ name, board.name });
                const hint = try std.fmt.allocPrint(arena, "take a seat first: {s} board join --board {s} --as {s}", .{ cli, board.name, name });
                return usage(output, writer, json, msg, hint);
            };
            const unread = try fold.unread(arena, seat, false);
            var acked: std.ArrayList(u64) = .empty;
            for (unread) |record| {
                const wanted = if (cmd.filter.seqs) |seqs| std.mem.findScalar(u64, seqs, record.seq) != null else true;
                if (wanted) try acked.append(arena, record.seq);
            }
            // An explicit acknowledgement that cannot be kept is an error.
            if (acked.items.len > 0) try board.markSeen(io, gpa, name, seat.joined_seq, acked.items);
            if (json)
                try store.line(writer, BoardAckToon{ .board = board.name, .peer = name, .acked = acked.items, .unread = unread.len - acked.items.len })
            else
                try toonLine(writer, BoardAckToon{
                    .board = board.name,
                    .peer = name,
                    .acked = acked.items,
                    .unread = unread.len - acked.items.len,
                    .note = if (acked.items.len == 0) "nothing to acknowledge: none of these is an unread message for you" else null,
                });
            return;
        },

        else => unreachable,
    }
}

fn handleClaim(init: std.process.Init, output: *Output, writer: *Io.Writer, board: agent.Board.Board, cmd: BoardCommand, self_name: ?[]const u8, json: bool) !void {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();
    switch (cmd.verb) {
        .claim, .unclaim => {
            const holder = self_name orelse "coordinator";
            const cwd = try canonicalDir(io, arena, ".");
            const here = try agent.worktree.resolve(io, arena, cwd);
            const paths = try arena.alloc([]const u8, cmd.paths.len);
            for (paths, cmd.paths) |*path, raw| {
                path.* = if (here.repo != null)
                    agent.seat_worktree.claimPath(arena, here.root, cwd, raw) catch |err| switch (err) {
                        error.OutOfMemory => return err,
                        error.OutsideRepository => {
                            const msg = try std.fmt.allocPrint(arena, "'{f}' is outside this repository ({s})", .{ escaped(raw, .lower), here.root });
                            return usage(output, writer, json, msg, "claim paths inside the repository you are standing in");
                        },
                    }
                else
                    try std.fs.path.resolve(arena, &.{ cwd, raw });
            }
            const repo = here.repo;
            var view: BoardClaimToon = .{ .board = board.name, .holder = holder };
            if (cmd.verb == .claim) {
                const result = try board.withCreationScope(here).claim(io, arena, gpa, holder, repo, paths);
                view.seq = result.seq;
                if (result.claimed.len > 0) view.claimed = result.claimed else view.note = "already held; nothing recorded";
                if (result.overlaps.len > 0) {
                    view.overlaps = result.overlaps;
                    view.warning = "these paths overlap another peer's claim. Both claims stand; settle who edits what with the holder before editing";
                }
            } else {
                const result = try board.unclaim(io, arena, gpa, holder, repo, paths);
                view.seq = result.seq;
                if (result.released.len == 0) {
                    view.note = "nothing to release";
                } else {
                    const released = try arena.alloc([]const u8, result.released.len);
                    for (released, result.released) |*path, held| path.* = held.path;
                    view.released = released;
                }
            }
            if (json) try store.line(writer, view) else try toonLine(writer, view);
            return;
        },

        else => unreachable,
    }
}
