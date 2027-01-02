//! Turn admission, seat lifecycle, provider execution, steering/control, and detach.
const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");
const Config = @import("config.zig");
const selection_cli = @import("selection.zig");
const inspect = @import("inspect.zig");
const presence = @import("presence.zig");
const mailbox = @import("mailbox.zig");
const dispatch = @import("dispatch.zig");
const collab = @import("collab/commands.zig");
const harness_args = @import("harness_args.zig");
const output_mod = @import("output.zig");
const errors = @import("errors.zig");
const options = @import("options.zig");
const discover_mod = @import("discover.zig");
const main_mod = @import("main.zig");
const board_args = @import("board/args.zig");
const board_worker = @import("board/worker.zig");
const board_operator = @import("board/operator.zig");
const board_views = @import("board/views.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const escaped = std.ascii.hexEscape;

const Provider = store.Provider;
const Output = output_mod.Output;
const closedEvent = output_mod.closedEvent;
const stampEvent = output_mod.stampEvent;
const Sink = output_mod.Sink;
const ProgressTracker = output_mod.ProgressTracker;
const Head = output_mod.Head;
const Options = options.Options;
const parseForTest = options.parseForTest;
const help = options.help;
const version = main_mod.version;
const commandHelp = options.commandHelp;
const validateJson = options.validateJson;
const fail = errors.fail;
const RunResult = errors.RunResult;
const statusOf = errors.statusOf;
const explainError = errors.explainError;
const explainTurn = errors.explainTurn;
const command = errors.command;
const peerCommand = errors.peerCommand;
const handoff = errors.handoff;
const programName = errors.programName;
const defaultState = errors.defaultState;
const argvHasJson = board_args.argvHasJson;
const resumeLine = errors.resumeLine;
const stateRoot = main_mod.stateRoot;
const configFile = main_mod.configFile;
const canonicalDir = main_mod.canonicalDir;
const providerHome = main_mod.providerHome;
const checkProviderHome = main_mod.checkProviderHome;
const closeSession = main_mod.closeSession;
const scratch_name = main_mod.scratch_name;
const discardSessionDir = main_mod.discardSessionDir;
const SeatEnv = main_mod.SeatEnv;
const childEnv = main_mod.childEnv;
const Signals = main_mod.Signals;
const openBoard = main_mod.openBoard;
const invokedPath = main_mod.invokedPath;
const writeHome = discover_mod.writeHome;
const discover = discover_mod.discover;
const runSkill = discover_mod.runSkill;
const runPlugin = discover_mod.runPlugin;
const runBoard = board_worker.runBoard;
const inBoardWorktree = board_operator.inBoardWorktree;
const closePeer = board_operator.closePeer;
const receivesAppMail = board_views.receivesAppMail;
const unknownRecipient = board_views.unknownRecipient;
const formatShellArg = board_views.formatShellArg;
const formatStateDirFlag = board_views.formatStateDirFlag;
const toonLine = output_mod.toonLine;

pub const Seat = struct {
    io: Io,
    gpa: Allocator,
    board: agent.Board.Board,
    name: []const u8,
    /// The active peer's session. Null when this turn has to join.
    session_id: ?[]const u8,
    /// This turn joined, and its session has yet to prove usable.
    joined: bool = false,
    /// The seat's own Git worktree, when it has one.
    worktree: ?agent.Board.Worktree = null,
    /// This turn created `worktree`, and nothing depends on it yet.
    created: bool = false,
    /// ` --state-dir DIR` when the caller named one, for commands it is told to run.
    state_flag: []const u8 = "",
    /// What the seat was given when it joined. A turn that names neither keeps them.
    access: ?agent.Access = null,
    role: ?[]const u8 = null,
    label: ?[]const u8 = null,

    fn find(init: std.process.Init, state: []const u8, name: []const u8, opts: Options, diagnostic: *?[]const u8) !Seat {
        const arena = init.arena.allocator();
        const board = try openBoard(init, state, opts.board, diagnostic);
        const fold = try board.foldPeers(init.io, arena, init.gpa);
        if (fold.corrupt) return error.InvalidBoardLog;
        if (fold.archived) return error.BoardClosed;
        var seat: Seat = .{ .io = init.io, .gpa = init.gpa, .board = board, .name = name, .session_id = null, .state_flag = try formatStateDirFlag(arena, opts.state_dir) };
        var active: Io.Writer.Allocating = .init(arena);
        for (fold.peers) |peer| {
            if (!peer.active) continue;
            if (eql(u8, peer.name, name)) {
                const harness = peer.harness orelse
                    return fail(arena, diagnostic, error.InteractiveSeat, "@{s} on board {s} is an interactive seat, which the harness cannot run. Reach it with agent board post --board {s} --to {s} 'MESSAGE'.", .{ name, board.name, board.name, name });
                seat.session_id = harness.session_id;
                seat.worktree = peer.worktree;
                seat.access = peer.access;
                if (opts.label) |label| if (!eql(u8, peer.label orelse "", label))
                    return fail(arena, diagnostic, error.UnexpectedArgument, "--label applies to a new seat. {s} is already seated.", .{name});
                seat.role = peer.role;
                return seat;
            }
            try active.writer.print("{s}@{s}", .{ if (active.written().len == 0) "" else ", ", peer.name });
        }
        seat.label = opts.label;
        if (opts.to == null) return seat;
        return fail(arena, diagnostic, error.PeerNotFound, "No active peer @{s} on board {s}. Active peers: {s}. Use --as {s} to join as a new peer.", .{
            name, board.name, if (active.written().len == 0) "none" else active.written(), name,
        });
    }

    fn join(self: *Seat, arena: Allocator, owner: *store.Owner, role: ?[]const u8, access: agent.Access, diagnostic: *?[]const u8) !void {
        // Peers can look the session up as soon as the board names it.
        try owner.checkpoint();
        const selection = owner.session.selection;
        // A board that a worktree peer opens belongs to the checkout the peer
        // was seated from, where its coordinator looks for it.
        const origin: agent.worktree.Identity = if (self.worktree) |owned| .{ .root = owned.origin, .repo = owned.repo } else owner.session.scope;
        _ = self.board.withCreationScope(origin).join(self.io, self.gpa, self.name, .{
            .session_id = owner.session.id,
            .provider = @tagName(selection.provider),
            .model = selection.model,
            .workdir = selection.workdir,
            .role = role,
            .label = self.label,
            .worktree = self.worktree,
            .access = access,
        }) catch |err| {
            if (err == error.PeerAlreadyJoined)
                return fail(arena, diagnostic, err, "Another process just joined board {s} as @{s}. Retry with --board {s} --to {s} to continue its session, or choose another --as name.", .{ self.board.name, self.name, self.board.name, self.name });
            return fail(arena, diagnostic, err, "Cannot join board {s} as @{s} ({s}).", .{ self.board.name, self.name, @errorName(err) });
        };
        self.joined = true;
    }

    /// Frees the name when the turn that took it left nothing to continue.
    fn abandon(self: *Seat) void {
        if (self.created) {
            self.created = false;
            var scratch: std.heap.ArenaAllocator = .init(self.gpa);
            defer scratch.deinit();
            _ = agent.seat_worktree.remove(self.io, scratch.allocator(), self.worktree.?) catch {};
        }
        if (!self.joined) return;
        self.joined = false;
        _ = self.board.leave(self.io, self.gpa, self.name, "unbound_launch_failure") catch {};
    }

    /// The seat has something to continue, so it and its worktree stay.
    fn keep(self: *Seat) void {
        self.joined = false;
        self.created = false;
    }

    /// Gives a new seat its own worktree, cut from the commit `dir` has
    /// checked out. Returns the peer's working directory inside it.
    fn isolate(self: *Seat, arena: Allocator, state: []const u8, dir: []const u8, diagnostic: *?[]const u8) ![]const u8 {
        const io = self.io;
        const source = canonicalDir(io, arena, dir) catch |err|
            return fail(arena, diagnostic, err, "Cannot open working directory '{f}' ({s}).", .{ escaped(dir, .lower), @errorName(err) });
        const checkout = try agent.worktree.resolve(io, arena, source);
        const repo = checkout.repo orelse
            return fail(arena, diagnostic, error.NotAGitCheckout, "--worktree needs a Git checkout, and '{f}' is not inside one.", .{escaped(source, .lower)});
        const found = agent.seat_worktree.head(io, arena, source) catch |err| switch (err) {
            error.GitNotFound => return fail(arena, diagnostic, error.NotAGitCheckout, "--worktree needs the git command, and it is not on PATH.", .{}),
            else => return err,
        };
        const base = found orelse
            return fail(arena, diagnostic, error.NotAGitCheckout, "--worktree branches from the current commit, and this repository has none yet.", .{});
        const parent = try std.fs.path.join(arena, &.{ state, "zig/boards", self.board.name, "worktrees" });
        try Io.Dir.cwd().createDirPath(io, parent);
        const owned: agent.Board.Worktree = .{
            .path = try std.fs.path.join(arena, &.{ parent, self.name }),
            .branch = try std.fmt.allocPrint(arena, "board/{s}/{s}", .{ self.board.name, self.name }),
            .base = base,
            .origin = checkout.root,
            .repo = repo,
        };
        if (try agent.seat_worktree.create(io, arena, owned)) |refusal|
            return fail(arena, diagnostic, error.WorktreeUnavailable, "Git could not create a worktree for @{s} on branch {s}: {s}. If an earlier peer of that name left work there, merge or delete that branch, or choose another --as name.", .{ self.name, owned.branch, refusal.message });
        self.worktree = owned;
        self.created = true;
        // The peer starts where the caller stands, in its own copy.
        return std.fs.path.join(arena, &.{ owned.path, source[checkout.root.len..] });
    }

    /// The error for a seat whose session can no longer take a turn.
    fn unusable(self: Seat, arena: Allocator, err: anyerror, what: []const u8, diagnostic: *?[]const u8) anyerror {
        return fail(arena, diagnostic, err, "The session of @{s} on board {s} is {s} ({s}). Run agent board leave{s} --board {s} --as {s}{s}, then use --as {s} to start a new one.", .{
            self.name, self.board.name, what, self.session_id.?, self.state_flag, self.board.name, self.name, if (self.worktree != null) " --close" else "", self.name,
        });
    }

    fn postAnswer(self: Seat, arena: Allocator, output: *Output, target: agent.Board.PostAnswer, parent: ?u64, answer: []const u8, session_id: []const u8) ?u64 {
        const text = agent.Board.truncateUtf8Prefix(answer, 16 * 1024);
        return self.board.post(self.io, self.gpa, self.name, .{
            .routing = .explicit,
            .to = switch (target) {
                .broadcast => null,
                .peer => |peer| peer,
            },
            .kind = .done,
            .reply_to = parent,
            .text = text,
            .truncated = if (text.len < answer.len) true else null,
            .session_id = session_id,
        }) catch |err| {
            self.warn(arena, output, "post the answer to", err);
            return null;
        };
    }

    fn finish(self: Seat, arena: Allocator, output: *Output, info: agent.Board.TurnFinished) void {
        _ = self.board.recordTurnFinished(self.io, self.gpa, self.name, info) catch |err|
            self.warn(arena, output, "record the end of the turn on", err);
    }

    /// The turn is over, so a board failure must not hide its result.
    fn warn(self: Seat, arena: Allocator, output: *Output, what: []const u8, err: anyerror) void {
        const message = std.fmt.allocPrint(arena, "Could not {s} board {s} ({s}). agent status shows the outcome of the turn.", .{ what, self.board.name, @errorName(err) }) catch return;
        output.warn(arena, message);
    }
};

/// How a failed turn ended. A run stays pending when the provider may have
/// acted on it, and a saved answer whose checkpoint failed is just as uncertain.
pub fn turnOutcome(err: anyerror, attempt: store.Attempt) agent.Board.TurnOutcome {
    if (attempt.owner.session.pending != null or attempt.answered) return .unknown;
    return switch (err) {
        error.CodexFailed,
        error.AppServerFailed,
        error.ClaudeFailed,
        error.AgyFailed,
        error.PiFailed,
        error.MissingStructuredOutput,
        error.MissingAnswer,
        error.TurnInterrupted,
        error.TurnTimedOut,
        error.UnsupportedToolFilter,
        => .refused,
        else => .not_started,
    };
}

const writeAtomic = agent.text.writeAtomic;

/// Resolve the destination before spending a turn on its contents.
pub fn resultPath(io: Io, arena: Allocator, path: []const u8, diagnostic: *?[]const u8) ![]const u8 {
    if (path.len == 0 or std.fs.path.isSep(path[path.len - 1]))
        return fail(arena, diagnostic, error.InvalidResultFile, "--result-file needs a file path, not '{f}'.", .{escaped(path, .lower)});
    const parent = std.fs.path.dirname(path) orelse ".";
    const dir = canonicalDir(io, arena, parent) catch |err|
        return fail(arena, diagnostic, err, "Cannot open the --result-file directory '{f}' ({s}).", .{ escaped(parent, .lower), @errorName(err) });
    const resolved = try std.fs.path.join(arena, &.{ dir, std.fs.path.basename(path) });
    if (canonicalDir(io, arena, resolved)) |_| {
        return fail(arena, diagnostic, error.InvalidResultFile, "--result-file '{f}' is a directory. Name a file.", .{escaped(path, .lower)});
    } else |_| return resolved;
}

pub fn readStdin(io: Io, arena: Allocator) ![]const u8 {
    var buf: [4096]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    return input.interface.allocRemaining(arena, .unlimited);
}

pub fn readPrompt(io: Io, arena: Allocator, opts: Options, diagnostic: *?[]const u8) ![]const u8 {
    const prompt = switch (opts.prompt.?) {
        .text => |text| text,
        .stdin => try readStdin(io, arena),
        .file => |path| Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err|
            return fail(arena, diagnostic, err, "Cannot read --prompt-file '{f}' ({s}).", .{ escaped(path, .lower), @errorName(err) }),
    };
    if (std.mem.trim(u8, prompt, &std.ascii.whitespace).len == 0) return error.MissingPrompt;
    if (!std.unicode.utf8ValidateSlice(prompt))
        return fail(arena, diagnostic, error.InvalidPrompt, "The prompt is not valid UTF-8 text.", .{});
    return prompt;
}

test "readPrompt rejects empty and whitespace-only prompts" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    for ([_][]const u8{ "", "   ", "\t\r\n  " }) |blank| {
        try testing.expectError(error.MissingPrompt, readPrompt(testing.io, arena, .{ .prompt = .{ .text = blank } }, &diagnostic));
    }
    try testing.expectEqualStrings(" hi ", try readPrompt(testing.io, arena, .{ .prompt = .{ .text = " hi " } }, &diagnostic));
}

pub const Schema = union(enum) {
    inline_json: []const u8,
    /// Absolute, because providers run in the session's working directory.
    path: []const u8,

    fn load(io: Io, arena: Allocator, value: []const u8, diagnostic: *?[]const u8) !Schema {
        const text = std.mem.trimStart(u8, value, " \t\r\n");
        if (std.mem.startsWith(u8, text, "{")) {
            if (!try validateJson(arena, text))
                return fail(arena, diagnostic, error.InvalidSchema, "The inline --output-schema is not valid JSON. Check its quoting.", .{});
            return .{ .inline_json = text };
        }
        const bytes = Io.Dir.cwd().readFileAlloc(io, value, arena, .unlimited) catch |err|
            return fail(arena, diagnostic, err, "Cannot read --output-schema file '{f}' ({s}). Inline JSON must start with {{.", .{ escaped(value, .lower), @errorName(err) });
        if (!try validateJson(arena, bytes))
            return fail(arena, diagnostic, error.InvalidSchema, "The --output-schema file '{f}' is not valid JSON.", .{escaped(value, .lower)});
        return .{ .path = try Io.Dir.cwd().realPathFileAlloc(io, value, arena) };
    }
};

pub fn saveSchema(io: Io, arena: Allocator, dir: Io.Dir, json: []const u8) ![]const u8 {
    try writeAtomic(io, dir, "schema.json", .fromMode(0o600), json);
    return dir.realPathFileAlloc(io, "schema.json", arena);
}

/// Steers or interrupts another process's turn. It reads the session without
/// its lock, which that process holds.
pub fn control(init: std.process.Init, output: *Output, opts: Options, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const state = try stateRoot(init, opts.state_dir);
    const id = if (opts.saved) |saved| saved.id else (try Seat.find(init, state, opts.to.?, opts, diagnostic)).session_id.?;
    const snapshot = store.readSessionSnapshot(io, init.gpa, arena, state, id) catch |err| switch (err) {
        error.FileNotFound => return fail(arena, diagnostic, err, "Cannot find session {s} under '{f}'. Run agent sessions, and check --state-dir.", .{ id, escaped(state, .lower) }),
        error.InvalidSessionId => return fail(arena, diagnostic, err, "Invalid session ID '{f}'. Use the session_... ID printed by agent.", .{escaped(id, .lower)}),
        else => return err,
    };
    const session_dir = try std.fs.path.join(arena, &.{ state, "zig/sessions", id });
    const action: agent.control.ControlAction = if (opts.steer)
        .{ .steer = .{ .text = try readPrompt(io, arena, opts, diagnostic) } }
    else
        .{ .interrupt = .{} };
    const receipt = try agent.control.send(io, init.gpa, arena, session_dir, if (snapshot.pending) |pending| pending.run_id else null, action);

    // An interrupt that may have landed is settled by watching the turn end.
    if (opts.interrupt and (receipt.status == .interrupted or receipt.status == .uncertain))
        return stopped(init, output, opts, state, id, session_dir, diagnostic);
    switch (receipt.status) {
        .steered, .interrupted => {},
        .idle, .unsupported, .uncertain => |status| {
            diagnostic.* = receipt.detail;
            output.receipt = status;
            return if (status == .idle) error.SessionIdle else error.ControlFailed;
        },
    }
    const writer = output.stdout;
    return output_mod.emit(writer, opts.json, receipt);
}

/// Long enough for a provider to be terminated after its grace period, and for
/// the turn's process to record how the turn ended.
const stop_wait: Io.Duration = .fromSeconds(20);

/// Reports an interrupt once the turn has ended, with the session's next
/// command. The turn's process holds `owner.lock` until it has saved the outcome.
pub fn stopped(init: std.process.Init, output: *Output, opts: Options, state: []const u8, id: []const u8, session_dir: []const u8, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const lock = try Io.Dir.cwd().openFile(io, try std.fs.path.join(arena, &.{ session_dir, "owner.lock" }), .{});
    defer lock.close(io);
    const end: Io.Clock.Timestamp = .fromNow(io, .{ .clock = .awake, .raw = stop_wait });
    while (!try lock.tryLock(io, .shared)) {
        if (end.untilNow(io).raw.nanoseconds >= 0) {
            output.receipt = .uncertain;
            return fail(arena, diagnostic, error.ControlFailed, "The turn was told to stop and is still running after {d}s. Check it with agent status {s}", .{ stop_wait.toSeconds(), id });
        }
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    const info = try inspect.inspectSession(io, init.gpa, arena, state, id);
    const session = info.session;
    const continues = session.state == .open and session.native_bound and session.pending == null;
    const access: agent.Access = if (info.latest_turn) |latest| latest.access else .full;
    const next = if (continues)
        try resumeLine(init, state, try sessionTarget(arena, null, id), access)
    else
        try std.fmt.allocPrint(arena, "{s}{s} --close {s}", .{
            try programName(init, (try init.minimal.args.toSlice(arena))[0]),
            try formatStateDirFlag(arena, opts.state_dir),
            id,
        });
    const writer = output.stdout;
    if (opts.json) return store.line(writer, agent.control.ControlReceipt{
        .status = .interrupted,
        .detail = if (continues) "The turn has stopped. The session can be resumed." else "The turn has stopped. The session cannot be resumed, so retire it with --close.",
    });
    const StoppedDoc = struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        session: []const u8,
        status: inspect.Status,
        @"resume": ?[]const u8 = null,
        close: ?[]const u8 = null,
    };
    return toonLine(writer, StoppedDoc{
        .session = id,
        .status = info.status,
        .@"resume" = if (continues) next else null,
        .close = if (!continues) next else null,
    });
}

/// Whether a seated turn on this route gets the board tools. A route that
/// cannot offer them posts with the CLI, or not at all under read-only access.
pub fn offersBoardTools(selection: store.Selection, access: agent.Access) bool {
    return switch (selection.transport) {
        .claude, .codex_exec => true,
        // Full access keeps MCP off; see `Agy.runTurn`.
        .agy => access == .@"read-only" and (selection.harness_args == null or selection.harness_args.?.len == 0),
        .pi, .codex_app_server => true,
    };
}

/// Starts this same command in the background and prints what became of it.
pub fn detach(init: std.process.Init, output: *Output, opts: Options, argv: []const [:0]const u8, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const state = try stateRoot(init, opts.state_dir);
    var child_argv: std.ArrayList([]const u8) = .empty;
    try child_argv.append(arena, std.process.executablePathAlloc(init.io, arena) catch argv[0]);
    var literal = false;
    for (argv[1..]) |arg| {
        if (!literal and eql(u8, arg, "--detach")) continue;
        if (eql(u8, arg, "--")) literal = true;
        try child_argv.append(arena, arg);
    }
    const admission = dispatch.launch(init.io, arena, init.gpa, init.environ_map, child_argv.items, try std.fs.path.join(arena, &.{ state, "zig/admissions" })) catch |err| switch (err) {
        error.NoAdmission => return fail(arena, diagnostic, err, "The background turn ended before it reported whether it started. Run the same command without --detach to see why.", .{}),
        else => return err,
    };
    try dispatch.writeReceipt(output.stdout, opts.json, admission);
    if (admission.state == .failed) {
        output.reported = true;
        return fail(arena, diagnostic, error.DetachedTurnFailed, "{s}", .{admission.detail orelse "The background turn failed to start."});
    }
}

pub fn mapToolFilter(filter: ?selection_cli.ToolFilter) ?agent.ToolFilter {
    const f = filter orelse return null;
    return switch (f) {
        .allow => |a| .{ .allow = a.names },
        .deny => |d| .{ .deny = d.names },
    };
}

pub fn run(init: std.process.Init, output: *Output, diagnostic: *?[]const u8) !u8 {
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (try collab.route(init, argv[1..])) |status| return status;
    try runCommand(init, output, argv, diagnostic);
    return 0;
}

fn runCommand(init: std.process.Init, output: *Output, argv: []const [:0]const u8, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    if (argv.len > 1 and eql(u8, argv[1], "plugin")) return runPlugin(init, output, argv[2..], diagnostic);
    var opts: Options = .{};
    const parsed = opts.parse(arena, argv[1..], diagnostic);
    output.events = opts.events;
    if (parsed) |_| {} else |_| {
        // The mistake can come before the flag.
        if (argvHasJson(argv[1..])) opts.json = true;
    }
    output.layout = opts.layout();
    parsed catch |err| {
        opts.readSession(argv[1..]);
        const saved = opts.saved orelse return err;
        if (saved.action != .@"resume" or opts.steer or opts.interrupt) return err;
        const mistake = diagnostic.*;
        defer diagnostic.* = mistake;
        const resolver = selection_cli.Resolver.load(configFile(init, diagnostic) catch return err, io, init.gpa) catch return err;
        const state = stateRoot(init, opts.state_dir) catch return err;
        nameSession(init, output, opts, resolver, state, null, saved.id, diagnostic) catch {};
        return err;
    };
    if (opts.info) |info| return Io.File.stdout().writeStreamingAll(io, switch (info) {
        .help => commandHelp(opts.verb),
        .version => version,
    });
    if (opts.home_view) return writeHome(init, opts, diagnostic);
    if (opts.board_command) |cmd| return runBoard(init, output, opts, cmd, diagnostic);
    if (opts.skill_command) |cmd| return runSkill(init, output, opts, cmd);
    if (opts.verb) |verb| return discover(init, opts, verb, diagnostic);
    if (opts.create_config) {
        const config_file = try configFile(init, diagnostic);
        const created = try config_file.create(io);
        var buf: [4096]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(io, &buf);
        try stdout.interface.print("{s} {s}\n", .{ if (created) "Created" else "Config already exists at", config_file.path });
        return stdout.interface.flush();
    }
    if ((opts.to != null or opts.as != null) and Config.nonempty(init.environ_map.get("AGENT_SESSION_ID")) != null) {
        const own_board = Config.nonempty(init.environ_map.get("AGENT_BOARD"));
        if (own_board != null and eql(u8, opts.board orelse own_board.?, own_board.?))
            return fail(arena, diagnostic, error.UnexpectedArgument, "Hosted peers request work with board post --to NAME. Ask the operator to start or control a seat directly.", .{});
    }
    if ((opts.interrupt or opts.steer or (opts.saved != null and opts.saved.?.action == .close)) and Config.nonempty(init.environ_map.get("AGENT_SESSION_ID")) != null)
        return fail(init.arena.allocator(), diagnostic, error.UnexpectedArgument, "A hosted peer cannot control other sessions. Ask the local operator to do this.", .{});
    if (opts.steer or opts.interrupt) return control(init, output, opts, diagnostic);
    output.peer = opts.as orelse opts.to orelse "";
    if (opts.detach) return detach(init, output, opts, argv, diagnostic);

    const fork = opts.saved != null and opts.saved.?.action == .fork;
    const close = opts.saved != null and opts.saved.?.action == .close;
    const resolver: ?selection_cli.Resolver = if (close) null else try .load(try configFile(init, diagnostic), io, init.gpa);
    if (opts.explain) {
        var buf: [4096]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(io, &buf);
        return store.line(&stdout.interface, try resolver.?.fresh(opts.request, .detect(init.environ_map)));
    }
    const state = try stateRoot(init, opts.state_dir);
    var seat: ?Seat = if (opts.as orelse opts.to) |name| try .find(init, state, name, opts, diagnostic) else null;
    errdefer if (seat) |*s| s.abandon();
    // Asking again for a taken seat is answered from the board. It starts no
    // turn and waits for none.
    if (seat) |s| if (opts.as != null and opts.prompt == null and s.session_id != null and !close and !fork) {
        const fold = try s.board.foldPeers(io, arena, init.gpa);
        for (fold.peers) |peer| {
            if (!peer.active or !eql(u8, peer.name, s.name)) continue;
            const harness = peer.harness orelse continue;
            const receipt: dispatch.Admission = .{ .peer = s.name, .session = harness.session_id, .state = if (peer.active_run_id == null) .idle else .running, .detail = "already seated" };
            if (output.admission != null) return output.admit(receipt);
            return dispatch.writeReceipt(output.stdout, opts.json, receipt);
        }
    };
    // A wake names neither, so a read-only seat stays read-only.
    if (seat) |s| {
        if (opts.request.access == null) opts.request.access = s.access;
        if (opts.request.role == null) opts.request.role = s.role;
    }
    const id: ?[]const u8 = if (opts.saved) |saved| saved.id else if (seat) |s| s.session_id else null;
    const decision = if (id == null) try resolver.?.fresh(opts.request, .detect(init.environ_map)) else null;
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
    const executable: []const u8 = std.process.executablePathAlloc(io, arena) catch "agent";
    if (id) |key| if (!close and !fork) {
        try nameSession(init, output, opts, resolver.?, state, seat, key, diagnostic);
    };
    var source: ?store.Owner = if (id) |key| store.Owner.open(io, arena, init.gpa, root, key) catch |err| switch (err) {
        error.FileNotFound => return if (seat) |s| s.unusable(arena, err, "missing", diagnostic) else fail(arena, diagnostic, err, "Cannot find session {s} or its checkpoint under '{f}'. Check the ID and use the session's original --state-dir.", .{ key, escaped(root, .lower) }),
        error.InvalidSessionId => return fail(arena, diagnostic, err, "Invalid session ID '{f}'. Use the session_... ID printed by agent.", .{escaped(key, .lower)}),
        else => return err,
    } else null;
    defer if (source) |owner| owner.deinit();
    if (source) |*owner| {
        const source_dir = try std.fs.path.join(arena, &.{ root, owner.session.id });
        agent.control.sweep(io, init.gpa, source_dir);
        const s = &owner.session;
        if (close) {
            if (opts.request.provider) |p| {
                const same = switch (s.selection.transport) {
                    .codex_exec => p == .codex,
                    .codex_app_server => p == .@"codex-app-server",
                    .claude => p == .claude,
                    .agy => p == .agy,
                    .pi => p == .pi,
                };
                if (!same) return error.ProviderConflict;
            }
            try closeSession(init, owner, diagnostic);
            if (opts.json) {
                var buf: [4096]u8 = undefined;
                var stdout = Io.File.stdout().writerStreaming(io, &buf);
                var event = closedEvent(s.*);
                stampEvent(&event, io);
                return store.line(&stdout.interface, event);
            }
            return output.closed(s.*);
        }
        if (s.state != .open) {
            const err = if (s.state == .closed) error.SessionClosed else error.SessionClosing;
            return if (seat) |held| held.unusable(arena, err, "closed", diagnostic) else err;
        }
        if (s.pending) |pending| {
            output.resume_command = null;
            _ = pending;
            const retire = try command(arena, executable, state, "close", s.id, null);
            const status = try handoff(arena, executable, state, try std.fmt.allocPrint(arena, "status {s}", .{s.id}), null);
            return fail(arena, diagnostic, error.SessionPending, "The last turn of this session was stopped or its process died, so the session cannot be continued. Start a new one. {s} shows what is recorded of that turn. To retire the session use {s}", .{ status, retire });
        }
    }
    if (opts.worktree and id != null)
        return fail(arena, diagnostic, error.UnexpectedArgument, "@{s} is already seated on board {s}. --worktree applies only when a new peer is seated.", .{ seat.?.name, seat.?.board.name });
    const isolated: ?[]const u8 = if (opts.worktree) try seat.?.isolate(arena, state, opts.workdir orelse ".", diagnostic) else null;
    const dir = isolated orelse opts.workdir orelse if (source) |owner| owner.session.selection.workdir else ".";
    const resolved_dir = canonicalDir(io, arena, dir) catch |err|
        return fail(arena, diagnostic, err, "Cannot open working directory '{f}' ({s}).", .{ escaped(dir, .lower), @errorName(err) });
    var turn: agent.Turn = .{ .access = .full, .idle_timeout = opts.idle_timeout orelse .fromSeconds(600), .prompt = "" };
    // A role's tool filter applies to this invocation and is never saved.
    var role_tools: ?selection_cli.ToolFilter = null;
    const selection: store.Selection = if (source) |owner| blk: {
        const saved = owner.session.selection;
        if (opts.harness_args != null)
            return fail(arena, diagnostic, error.HarnessArgsConflict, "--harness-args can only be set when starting a new session. Omit it to reuse the session's saved arguments.", .{});
        const continued = try resolver.?.continued(opts.request, saved);
        turn.access = continued.value;
        try store.validateHarnessArgsContinuation(saved, turn.access, opts.harness_args != null);
        role_tools = try resolver.?.roleTools(opts.request.role, saved.provider, turn.access);
        if (!eql(u8, resolved_dir, saved.workdir))
            return fail(arena, diagnostic, error.WorkdirConflict, "Working directory '{f}' conflicts with the saved directory '{f}'. Omit -C to use the saved directory.", .{ escaped(resolved_dir, .lower), escaped(saved.workdir, .lower) });
        try checkProviderHome(init, saved, diagnostic);
        break :blk saved;
    } else blk: {
        const chosen = decision.?;
        turn.access = chosen.access;
        role_tools = chosen.tools;
        const extra_args: ?[]const []const u8 = if (opts.harness_args) |raw| args: {
            const args = try harness_args.split(arena, raw, diagnostic);
            try harness_args.validate(arena, chosen.transport, chosen.access, args, diagnostic);
            break :args args;
        } else null;
        break :blk .{
            .harness_args = extra_args,
            .provider = chosen.provider,
            .transport = chosen.transport,
            .model = chosen.model,
            .effort = chosen.effort,
            .workdir = resolved_dir,
            .provider_home = try providerHome(init, chosen.provider, state),
        };
    };
    // A --resume of a peer's session carries no seat, so the directory decides.
    if (selection.provider == .codex and turn.access == .workspace and try inBoardWorktree(arena, state, selection.workdir))
        return fail(arena, diagnostic, error.WorktreeAccessConflict, "This session works in a board peer's own Git worktree, and Codex at workspace access cannot commit there: Git has to write to the repository's .git, outside the worktree. Use --access full, or read-only for a turn that only reads.", .{});
    if (opts.prompt == null and source == null) {
        // A seat with no prompt is taken without calling the model. Its first
        // turn starts the provider session.
        var cold = try store.Owner.create(io, arena, root, selection);
        defer cold.deinit();
        seat.?.join(arena, &cold, opts.request.role, turn.access, diagnostic) catch |err| {
            cold.dir.deleteFile(io, "session.json") catch {};
            discardSessionDir(io, root, cold.session.id);
            return err;
        };
        seat.?.keep();
        const receipt: dispatch.Admission = .{ .peer = seat.?.name, .session = cold.session.id, .state = .idle, .detail = "seated" };
        if (output.admission != null) return output.admit(receipt);
        return dispatch.writeReceipt(output.stdout, opts.json, receipt);
    }
    if (selection.transport == .codex_exec and fork) return error.CodexForkUnsupported;
    if (selection.provider == .agy and fork) return error.AgyForkUnsupported;
    const result_file = if (opts.result_file) |path| try resultPath(io, arena, path, diagnostic) else null;
    const schema = if (opts.schema) |value| try Schema.load(io, arena, value, diagnostic) else null;
    if (schema) |s| if (s == .path) {
        turn.schema_path = s.path;
    };
    var wake_trigger: ?u64 = null;
    if (opts.prompt == null) {
        // A drain: act on unread mail, and call no model when there is none.
        // The session lock is held, so no other turn of this seat can commit
        // the same mail meanwhile.
        const s = seat.?;
        const fold = try s.board.foldPeers(io, arena, init.gpa);
        const me: agent.Board.PeerSnapshot = for (fold.peers) |peer| {
            if (peer.active and eql(u8, peer.name, s.name)) break peer;
        } else return fail(arena, diagnostic, error.PeerNotFound, "@{s} left board {s} before this turn could start.", .{ s.name, s.board.name });
        const session_id = if (me.harness) |harness| harness.session_id else "";
        if (!eql(u8, session_id, source.?.session.id))
            return fail(arena, diagnostic, error.PeerNotFound, "The seat @{s} on board {s} was taken by another session before this turn could start. Retry.", .{ s.name, s.board.name });
        // An automatic turn does not start for mail a turn already failed to deliver.
        if (opts.auto) wake_trigger = fold.wakes(me);
        const pending = if (opts.auto) wake_trigger != null else (try fold.unread(arena, me, false)).len != 0;
        if (!pending) {
            const receipt: dispatch.Admission = .{ .peer = s.name, .session = session_id, .state = .idle, .detail = "nothing unread" };

            if (output.admission != null) return output.admit(receipt);
            return dispatch.writeReceipt(output.stdout, opts.json, receipt);
        }
        turn.prompt = "Act on the unread board messages addressed to you above. When there is nothing left for you to do, stop.";
    } else turn.prompt = try readPrompt(io, arena, opts, diagnostic);
    // A missing binding fails here, before a fork creates its session. Codex and
    // Claude IDs are UUIDs. An agy conversation ID is opaque. A Pi session also
    // needs its transcript and router.
    var native: ?[36]u8 = null;
    var conversation: ?[]const u8 = null;
    var saved_pi: ?struct { session_id: []const u8, history_path: []const u8, router: agent.PiRouter } = null;
    if (source) |o| unbound: {
        const c = o.session.continuation;
        const bound = c.nativeId() orelse {
            // A seat that has yet to take a turn starts its provider session now.
            if (seat != null and !fork) break :unbound;
            return error.MissingBinding;
        };
        switch (c) {
            .codex_exec, .codex_app_server, .claude => native = try agent.nativeId(bound),
            .agy => conversation = bound,
            .pi => |pi| saved_pi = .{
                .session_id = bound,
                .history_path = pi.history_path orelse return error.InvalidSession,
                .router = try resolver.?.savedRouter(pi.router orelse return error.InvalidSession),
            },
        }
    }
    var fresh = if (source == null or fork) try store.Owner.create(io, arena, root, selection) else null;
    defer if (fresh) |o| o.deinit();
    const owner = if (fresh) |*o| o else &source.?;
    var child_env = try childEnv(init.gpa, init.environ_map, if (seat) |s| .{
        .AGENT_BOARD = s.board.name,
        .AGENT_BOARD_DIR = try s.board.dirPath(arena),
        .AGENT_PEER = s.name,
        .AGENT_SESSION_ID = owner.session.id,
        .AGENT_STATE_DIR = state,
        .AGENT_BIN = executable,
    } else null, selection.transport, owner.session.id);
    defer child_env.deinit();
    try child_env.put("AGENT_CALLER", @tagName(selection.provider));
    try child_env.put("AGENT_HARNESS_SESSION_ID", owner.session.id);
    // Only full access can write outside the working directory.
    if (seat != null and turn.access == .full) {
        try owner.dir.createDirPath(io, scratch_name);
        try child_env.put("AGENT_SCRATCH", try std.fs.path.join(arena, &.{ root, owner.session.id, scratch_name }));
    }
    var harness: agent.AgentHarness = switch (selection.transport) {
        .codex_exec => .{ .codex_exec = .{
            .workdir = selection.workdir,
            .model = selection.model,
            .effort = selection.effort,
            .environ_map = &child_env,
            .thread_id = native,
            .extra_args = selection.harness_args orelse &.{},
            .session_total = if (source) |o| o.session.session_total else null,
        } },
        .codex_app_server => .{ .codex_app_server = .{
            .workdir = selection.workdir,
            .model = selection.model,
            .effort = selection.effort,
            .environ_map = &child_env,
            .session = if (native) |uuid| (if (fork) .{ .fork = uuid } else .{ .existing = uuid }) else .fresh,
            .session_total = if (source != null and !fork) source.?.session.session_total else null,
        } },
        .claude => .{ .claude = .{
            .workdir = selection.workdir,
            .model = selection.model,
            .effort = selection.effort,
            .environ_map = &child_env,
            .session = if (native) |uuid| (if (fork) .{ .fork = uuid } else .{ .existing = uuid }) else .fresh,
            .tools = mapToolFilter(role_tools),
        } },
        .agy => agy: {
            var provider: agent.Agy = .{
                .workdir = selection.workdir,
                .model = selection.model,
                .effort = selection.effort,
                .environ_map = &child_env,
                .extra_args = selection.harness_args orelse &.{},
                .collab_member = mailbox.memberFromEnv(&child_env) != null,
            };
            if (conversation) |bound| try provider.setConversationId(bound);
            break :agy .{ .agy = provider };
        },
        .pi => pi: {
            const model_id = selection.model orelse return error.InvalidSession;
            const router = if (saved_pi) |saved| saved.router else try resolver.?.routerForModel(opts.request, model_id);
            var provider: agent.Pi = .{
                .workdir = selection.workdir,
                .model = model_id,
                .router = router,
                .effort = selection.effort,
                .tools = mapToolFilter(role_tools),
                .environ_map = &child_env,
            };
            if (saved_pi != null and !fork) {
                try provider.setSessionId(saved_pi.?.session_id);
                provider.history_path = saved_pi.?.history_path;
            } else {
                provider.history_path = try std.fs.path.join(arena, &.{ root, owner.session.id, "pi", "history.jsonl" });
                if (saved_pi) |parent| provider.fork_from = parent.history_path;
                // Saved with the first checkpoint. The turn then adds the ID.
                owner.session.continuation = .{ .pi = .{ .history_path = provider.history_path, .router = .from(router) } };
            }
            break :pi .{ .pi = provider };
        },
    };
    if (seat) |s| if (offersBoardTools(selection, turn.access)) {
        turn.board_tools = .{
            // Providers can filter the MCP environment. Set the opt-out in the
            // server command so only this managed invocation skips the ledger.
            .command = try arena.dupe([]const u8, &.{
                "/usr/bin/env", "AXOLOTL_LOG=0", executable, "board", "mcp",
                "--board",      s.board.name,    "--as",     s.name,  "--state-dir",
                state,
            }),
            .boards_root = s.board.boards_root,
            .board = s.board.name,

            .peer = s.name,
            .apps = presence.receivers(io, arena, init.gpa, state, s.board, try s.board.foldPeers(io, arena, init.gpa)) catch &.{},
        };
    };
    const resume_command = try handoffFor(arena, executable, state, seat, owner.session.id, turn.access);
    if (seat) |*s| if (s.session_id == null) s.join(arena, owner, opts.request.role, turn.access, diagnostic) catch |err| {
        if (fresh) |*o| {
            const discard_id = o.session.id;
            o.dir.deleteFile(io, "session.json") catch {};
            o.deinit();
            fresh = null;
            discardSessionDir(io, root, discard_id);
        }
        return err;
    };
    if (seat) |s| if (opts.post_answer) |answer| switch (answer) {
        .peer => |target| {
            const fold = try s.board.foldPeers(io, arena, init.gpa);
            if (unknownRecipient(init, state, s.board.name, fold, target, "The answer will still be posted.")) |warning| output.warn(arena, warning);
        },
        .broadcast => {},
    };
    const preamble: ?agent.Board.PreambleResult = if (seat) |s| try s.board.buildPreamble(io, arena, init.gpa, .{
        .peer_name = s.name,
        .repo = (try agent.worktree.resolve(io, arena, selection.workdir)).repo,
        .access = turn.access,
        .post_answer = opts.post_answer,
        .skip_failed = opts.auto,
        .tools = turn.board_tools != null,
        .seat_env = selection.transport != .codex_app_server,
        .command = .{ .executable = executable, .state_dir = if (try defaultState(init, state)) null else state },
    }) else null;
    // Install signal handlers before admitting the run so a signal arriving
    // right after admission still records how the turn ended.
    var signals: Signals = .{};
    try signals.install();
    defer signals.restore();
    if (try signals.cancel.isTriggered()) return error.Cancelled;

    // The session keeps the user's prompt apart from the board's preamble.
    var provider_turn = turn;
    if (preamble) |p| provider_turn.prompt = try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ p.text, turn.prompt });
    const session_dir = try std.fs.path.join(arena, &.{ root, owner.session.id });

    var attempt = try owner.begin(arena, turn, if (fork) id else null);
    var sink: Sink = .{ .output = output.*, .attempt = &attempt, .arena = arena, .progress = .init(init.gpa) };
    // A fork needs its parent only until the provider confirms a distinct binding.
    // The selection strings live in the invocation arena, independently of the lock.
    if (fork) {
        sink.parent = source;
        source = null;
    }
    defer sink.deinit();
    const session_path = std.fs.path.join(arena, &.{ session_dir, "session.json" }) catch |err| {
        attempt.fail(err, .not_started) catch {};
        return err;
    };
    if (output.announce(session_path, owner.session.id, attempt.pending, resume_command)) |_| {} else |_| {
        sink.stderr_lost = true;
    }
    output.run_id = attempt.pending.run_id;
    output.resume_command = null;
    output.head = .{
        .session = owner.session.id,
        .access = turn.access,
        .@"resume" = try resumeLine(init, state, try sessionTarget(arena, seat, owner.session.id), turn.access),
        .worktree = if (seat) |s| s.worktree else null,
    };
    // A closed stdout is reported when the answer cannot be written.
    output.writeHead() catch {};

    const inline_schema = if (schema) |s| (if (s == .inline_json) s.inline_json else null) else null;
    const outcome = launch: {
        if (signals.cancel.isTriggered() catch false) {
            attempt.fail(error.Cancelled, .not_started) catch {};
            break :launch error.Cancelled;
        }
        if (seat) |s| _ = s.board.recordTurnStarted(io, init.gpa, s.name, .{
            .run_id = attempt.pending.run_id,
            .trigger = wake_trigger,
            .auto = if (opts.auto) true else null,
            .offered = preamble.?.offered,
            .stubbed = preamble.?.stubbed,
        }) catch |err| {
            attempt.fail(err, .not_started) catch {};
            diagnostic.* = try std.fmt.allocPrint(arena, "Cannot record the turn on board {s} ({s}). The provider was not started.", .{ s.board.name, @errorName(err) });
            break :launch err;
        };
        if (seat) |s| output.admit(.{ .peer = s.name, .session = owner.session.id, .run = attempt.pending.run_id, .state = .running });
        break :launch execute(io, init.gpa, &harness, provider_turn, inline_schema, &sink, session_dir, init.environ_map, &signals.cancel);
    };
    const next: ?[]const u8 = if (resumable(owner.session)) resume_command else null;
    const execution = outcome catch |err| {
        const message = explainTurn(arena, diagnostic.*, sink.said(), err);
        diagnostic.* = message;
        if (seat) |*s| {
            const ended = turnOutcome(err, attempt);
            s.finish(arena, output, .{ .run_id = attempt.pending.run_id, .outcome = ended, .diagnostic = message });
            if (ended == .unknown or owner.session.nativeId() != null) s.keep();
            s.abandon();
        }
        if (!sink.stderr_lost) output.finished(attempt, next, null, message) catch {};
        output.reported = true;
        output.resume_command = next;
        return err;
    };
    const result = execution.result;
    defer result.deinit(init.gpa);
    const save_error = execution.save_error;
    const resumable_next: ?[]const u8 = if (save_error == null) next else null;
    var posted_seq: ?u64 = null;
    if (seat) |*s| {
        s.keep();
        if (opts.post_answer) |target| posted_seq = s.postAnswer(arena, output, target, if (opts.prompt == null) preamble.?.answer_to else null, result.output, owner.session.id);
        if (save_error) |err| {
            const message = std.fmt.allocPrint(arena, "The answer was delivered, but saving the session failed ({s}).", .{@errorName(err)}) catch @errorName(err);
            s.finish(arena, output, .{ .run_id = attempt.pending.run_id, .outcome = .unknown, .diagnostic = message });
        } else {
            s.finish(arena, output, .{
                .run_id = attempt.pending.run_id,
                .outcome = .completed,
            });
        }
    }

    const json: ?[]const u8 = if (opts.json) json: {
        var object: Io.Writer.Allocating = .init(arena);
        try store.line(&object.writer, RunResult{
            .session_id = owner.session.id,
            .run_id = attempt.pending.run_id,
            .provider = selection.provider,
            .transport = selection.transport,
            .model = selection.model,
            .effort = selection.effort,
            .access = turn.access,
            .output = result.output,
            .usage = result.usage,
            .resumable = resumable_next != null,
            .resume_command = resumable_next,
            .posted_seq = posted_seq,
            .warning = output.warning(),
        });
        break :json object.written();
    } else null;
    // A watcher can read the file once it sees run_finished. If saving or writing
    // --result-file fails, run_finished says so and the answer still reaches stdout.
    const unsaved: ?anyerror = if (result_file) |path|
        if (writeAtomic(io, Io.Dir.cwd(), path, .default_file, json orelse result.output)) null else |err| err
    else
        null;
    if (save_error) |err| {
        const retire = try command(arena, executable, state, "close", owner.session.id, null);
        diagnostic.* = try std.fmt.allocPrint(arena, "The answer was delivered, but saving the session failed ({s}). Retire this session with {s}", .{ @errorName(err), retire });
    } else if (unsaved) |err| {
        diagnostic.* = try std.fmt.allocPrint(arena, "Cannot write --result-file '{f}' ({s}). The answer is here and in agent status.", .{ escaped(result_file.?, .lower), @errorName(err) });
    }
    const undelivered: ?anyerror = save_error orelse unsaved;
    if (!sink.stderr_lost) output.finished(attempt, resumable_next, posted_seq, if (undelivered != null) diagnostic.* else null) catch {};
    if (undelivered) |err| {
        output.reported = true;
        output.resume_command = resumable_next;
        output.answer = try arena.dupe(u8, result.output);
        // Not the caller's mistake, whatever the error is called.
        return if (statusOf(err) == .failed) err else error.Undelivered;
    }
    if (json) |object| {
        try output.stdout.writeAll(object);
        return output.stdout.flush();
    }
    output.resume_command = resumable_next;
    try output.writeAnswer(result.output, posted_seq);
}

/// Has whatever fails next reported under the session, which exists already.
pub fn nameSession(
    init: std.process.Init,
    output: *Output,
    opts: Options,
    resolver: selection_cli.Resolver,
    state: []const u8,
    seat: ?Seat,
    id: []const u8,
    diagnostic: *?[]const u8,
) !void {
    const arena = init.arena.allocator();
    const before = diagnostic.*;
    defer diagnostic.* = before;
    const saved = store.readSessionSnapshot(init.io, init.gpa, arena, state, id) catch return;
    // Settings that conflict with the session are the failure to report. The
    // access to continue it with does not depend on them.
    const access = for ([_]selection_cli.Request{ opts.request, .{ .access = opts.request.access }, .{} }) |request| {
        break (resolver.continued(request, saved.selection) catch continue).value;
    } else return;
    output.head = .{ .session = saved.id, .access = access, .@"resume" = try resumeLine(init, state, try sessionTarget(arena, seat, saved.id), access) };
    if (!resumable(saved)) return;
    const executable: []const u8 = std.process.executablePathAlloc(init.io, arena) catch "agent";
    output.resume_command = try handoffFor(arena, executable, state, seat, saved.id, access);
}

/// How a command names the session: a board peer by its seat, and any other by ID.
pub fn sessionTarget(arena: Allocator, seat: ?Seat, id: []const u8) ![]const u8 {
    if (seat) |s| return std.fmt.allocPrint(arena, "--board {s} --to {s}", .{ s.board.name, s.name });
    return std.fmt.allocPrint(arena, "--resume {s}", .{id});
}

pub fn handoffFor(arena: Allocator, executable: []const u8, state: []const u8, seat: ?Seat, id: []const u8, access: agent.Access) ![]const u8 {
    if (seat) |s| return peerCommand(arena, executable, state, s.board.name, s.name, access);
    return command(arena, executable, state, "resume", id, access);
}

pub fn resumable(session: store.Session) bool {
    return session.state == .open and session.nativeId() != null and session.pending == null;
}

pub const Execution = struct {
    result: agent.Result,
    save_error: ?anyerror = null,
};

/// Run an admitted turn with signals wired to cancel it, serving `--steer` and
/// `--interrupt` meanwhile, and record the outcome. The caller owns `result`
/// even when `save_error` is non-null.
pub fn execute(
    io: Io,
    gpa: Allocator,
    harness: *agent.AgentHarness,
    admitted: agent.Turn,
    inline_schema: ?[]const u8,
    sink: *Sink,
    session_dir: []const u8,
    environ_map: ?*const std.process.Environ.Map,
    cancel: *const agent.Cancel,
) !Execution {
    const attempt = sink.attempt;
    var turn = admitted;
    if (inline_schema) |json| {
        turn.schema_path = saveSchema(io, sink.arena, attempt.owner.dir, json) catch |err| {
            attempt.fail(err, .not_started) catch {};
            return err;
        };
    }
    turn.cancel = cancel;
    var steering: ?agent.Steering = switch (harness.*) {
        .claude, .codex_app_server, .pi => agent.Steering.init() catch |err| {
            attempt.fail(err, .not_started) catch {};
            return err;
        },
        .codex_exec, .agy => null,
    };
    defer if (steering) |*st| st.deinit();
    turn.steering = if (steering) |*st| st else null;
    const server = agent.control.Server.init(io, gpa, .{
        .session_dir = session_dir,
        .transport = @tagName(harness.*),
        .steering = turn.steering,
        .cancel = cancel,
        .environ_map = environ_map,
    }) catch |err| {
        attempt.fail(err, .not_started) catch {};
        return err;
    };
    defer server.deinit(io);
    if (cancel.isTriggered() catch false) {
        attempt.fail(error.Cancelled, .not_started) catch {};
        return error.Cancelled;
    }
    const outcome = harness.runTurn(io, gpa, turn, sink);
    // Wake waiting callers with `idle` before the server stops.
    if (turn.steering) |st| st.close(io);
    const result = outcome catch |err| {
        attempt.detail = sink.failures.getLastOrNull();
        const kept_total = attempt.usage.session_total orelse attempt.owner.session.session_total;
        try attempt.fail(err, switch (err) {
            error.ProviderLaunchFailed, error.PromptTooLarge, error.AgyWorkspaceUnsupported, error.EffortConflict => .not_started,
            error.ThreadBusy, error.ThreadArchived, error.DaemonNotRunning => .not_started,
            error.MissingApiKey, error.InvalidApiKey, error.InvalidBaseUrl, error.InvalidApiKeyEnv, error.MissingApiKeyEnv, error.InvalidTokenLimits => .not_started,
            error.MissingHistory => .not_started,
            // The app-server checks the thread before it submits the prompt. The
            // other providers have the prompt by the time they name their thread.
            error.UnexpectedThread => if (harness.* == .codex_app_server) .not_started else .unknown,
            // The provider exited or sent its terminal error. Anything the
            // harness stopped itself can still be running remotely.
            error.CodexFailed => .{ .refused = if (harness.* == .codex_exec) harness.codex_exec.session_total else null },
            // A successful Claude turn can also end without the requested structure.
            error.AppServerFailed, error.ClaudeFailed, error.AgyFailed, error.PiFailed, error.MissingStructuredOutput => .{
                .refused = if (harness.* == .codex_exec) null else kept_total,
            },
            // The provider confirmed the interrupt, so nothing is left running.
            error.TurnInterrupted, error.TurnTimedOut => .{ .refused = if (harness.* == .codex_exec) null else kept_total },
            // Claude names its tools only after it has the prompt, and is then
            // stopped. A bound session stays resumable.
            error.UnsupportedToolFilter => .{ .refused = kept_total },
            // The daemon or router confirmed that the turn completed, just
            // without text.
            error.MissingAnswer => if (harness.* == .codex_app_server or harness.* == .pi) .{ .refused = kept_total } else .unknown,
            else => .unknown,
        });
        return err;
    };
    const save_error: ?anyerror = if (attempt.finish(result)) null else |err| err;
    return .{ .result = result, .save_error = save_error };
}

test "board turns take one seat and explain conflicts" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;

    const joined = try parseForTest(arena, &.{ "--as", "@amy", "--board=b", "--post-answer", "--", "bob" }, &diagnostic);
    try testing.expectEqualStrings("amy", joined.as.?);
    try testing.expect(joined.post_answer.? == .broadcast);
    try testing.expectEqualStrings("bob", joined.prompt.?.text);
    const prose = try parseForTest(arena, &.{ "--as", "@amy", "--board=b", "--post-answer", "Review the code." }, &diagnostic);
    try testing.expect(prose.post_answer.? == .broadcast);
    try testing.expectEqualStrings("Review the code.", prose.prompt.?.text);
    try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{ "--as", "amy", "--board=b", "--post-answer", "bob" }, &diagnostic));
    try testing.expect(std.mem.find(u8, diagnostic.?, "--post-answer=PEER PROMPT") != null);
    try testing.expect(std.mem.find(u8, diagnostic.?, "--post-answer -- PROMPT") != null);
    for ([_][:0]const u8{ "--post-answer=all", "--post-answer=@all" }) |flag| {
        try testing.expect((try parseForTest(arena, &.{ "--to", "amy", flag, "hi" }, &diagnostic)).post_answer.? == .broadcast);
    }
    const direct = try parseForTest(arena, &.{ "--to", "amy", "--post-answer=@bob", "hi" }, &diagnostic);
    try testing.expectEqualStrings("bob", direct.post_answer.?.peer);
    try testing.expectError(error.InvalidPeerName, parseForTest(arena, &.{ "--to", "amy", "--post-answer=", "hi" }, &diagnostic));

    const saved = "Use --board B --to NAME for named peers, or --resume ID directly — not both.";
    const explain = "--explain previews a fresh selection. Pass selection options only.";
    const create = "Run --create-config on its own.";
    for ([_]struct { []const u8, []const [:0]const u8 }{
        .{ saved, &.{ "--as", "amy", "--resume", "session_1", "hi" } },
        .{ saved, &.{ "--to", "amy", "--fork", "session_1", "hi" } },
        .{ saved, &.{ "--to", "amy", "--close", "session_1" } },
        .{ "Choose either --as NAME or --to NAME, not both.", &.{ "--as", "amy", "--to", "bob", "hi" } },
        .{ "--board requires --as NAME or --to NAME on a turn.", &.{ "--board", "b", "hi" } },
        .{ "--post-answer requires a board turn (--as NAME or --to NAME).", &.{ "--post-answer", "hi" } },
        .{ explain, &.{ "--explain", "--board", "b" } },
        .{ explain, &.{ "--explain", "--as", "amy" } },
        .{ explain, &.{ "--explain", "--post-answer" } },
        .{ create, &.{ "--create-config", "--to", "amy" } },
    }) |case| {
        try testing.expectError(error.UnexpectedArgument, parseForTest(arena, case[1], &diagnostic));
        try testing.expectEqualStrings(case[0], diagnostic.?);
    }
}

test "a provider sees only its own board seat" {
    const testing = std.testing;
    var source: std.process.Environ.Map = .init(testing.allocator);
    defer source.deinit();
    const seat_only = [_][]const u8{ "AGENT_BOARD", "AGENT_BOARD_DIR", "AGENT_PEER", "AGENT_SESSION_ID", "AGENT_SCRATCH" };
    for (seat_only) |name| try source.put(name, "parent");
    try source.put("AGENT_STATE_DIR", "/state");

    var plain = try childEnv(testing.allocator, &source, null, .claude, "session_1");
    defer plain.deinit();
    for (seat_only) |name| try testing.expect(plain.get(name) == null);
    try testing.expectEqualStrings("/state", plain.get("AGENT_STATE_DIR").?);

    const values: SeatEnv = .{
        .AGENT_BOARD = "b",
        .AGENT_BOARD_DIR = "/s/zig/boards/b",
        .AGENT_PEER = "amy",
        .AGENT_SESSION_ID = "session_1",
        .AGENT_STATE_DIR = "/s",
        .AGENT_BIN = "/bin/agent",
    };
    var seated = try childEnv(testing.allocator, &source, values, .claude, "session_1");
    defer seated.deinit();
    inline for (comptime std.meta.fieldNames(SeatEnv)) |name| {
        try testing.expectEqualStrings(@field(values, name), seated.get(name).?);
    }
}

test "provider Axolotl context is scoped to the child transport" {
    const testing = std.testing;
    var source: std.process.Environ.Map = .init(testing.allocator);
    defer source.deinit();
    try source.put("AXOLOTL_CALLER", "claude");
    try source.put("AXOLOTL_SESSION", "session_parent");
    try source.put("AXOLOTL_LOG", "0");
    try source.put("CLAUDECODE", "1");

    for ([_]struct { store.Transport, ?[]const u8 }{
        .{ .claude, "claude" },
        .{ .codex_exec, "codex" },
        .{ .agy, "antigravity" },
        .{ .codex_app_server, null },
        .{ .pi, null },
    }) |case| {
        const transport, const caller = case;
        var child = try childEnv(testing.allocator, &source, null, transport, "session_child");
        defer child.deinit();
        try testing.expectEqualStrings("0", child.get("AXOLOTL_LOG").?);
        if (caller) |name| {
            try testing.expectEqualStrings(name, child.get("AXOLOTL_CALLER").?);
            try testing.expectEqualStrings("session_child", child.get("AXOLOTL_SESSION").?);
        } else {
            try testing.expectEqual(null, child.get("AXOLOTL_CALLER"));
            try testing.expectEqual(null, child.get("AXOLOTL_SESSION"));
            try testing.expectEqual(null, child.get("CLAUDECODE"));
        }
    }
    try testing.expectEqualStrings("claude", source.get("AXOLOTL_CALLER").?);
    try testing.expectEqualStrings("session_parent", source.get("AXOLOTL_SESSION").?);
}
