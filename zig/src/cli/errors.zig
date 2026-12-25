//! Error classification, user-facing diagnostics, and session handoff commands.
const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");
const Config = @import("config.zig");
const main_mod = @import("main.zig");
const board_views = @import("board/views.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Json = agent.codec.Json;
const eql = std.mem.eql;
const escaped = std.ascii.hexEscape;

const resolvePath = main_mod.resolvePath;
const invokedPath = main_mod.invokedPath;
const formatShellArg = board_views.formatShellArg;
const formatStateDirFlag = board_views.formatStateDirFlag;

pub const RunResult = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    session_id: []const u8,
    run_id: []const u8,
    provider: store.Provider,
    transport: store.Transport,
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    access: agent.Access,
    output: []const u8,
    usage: agent.Usage = .{},
    resumable: bool,
    resume_command: ?[]const u8 = null,
    posted_seq: ?u64 = null,
    warning: ?[]const u8 = null,
};

/// The `--json` object of a failed command. The session fields are present once
/// there is a session.
pub const RunFailure = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    @"error": []const u8,
    status: []const u8,
    session_id: ?[]const u8 = null,
    run_id: ?[]const u8 = null,
    access: ?agent.Access = null,
    /// Present only when the session is resumable.
    resume_command: ?[]const u8 = null,
    warning: ?[]const u8 = null,
    /// An answer that arrived before the failure.
    output: ?[]const u8 = null,
};

/// Why a command failed, for a caller that decides what to do next.
pub const Status = enum { usage, not_found, busy, closed, idle, timeout, interrupted, failed };

pub fn statusOf(err: anyerror) Status {
    return switch (err) {
        error.UnknownOption,
        error.UnexpectedArgument,
        error.MissingOptionValue,
        error.MissingPrompt,
        error.InvalidPrompt,
        error.PromptTooLarge,
        error.InvalidEventsMode,
        error.InvalidDuration,
        error.InvalidSessionId,
        error.MissingSessionId,
        error.InvalidPeerName,
        error.InvalidBoardName,
        error.MissingBoard,
        error.InvalidAccess,
        error.InvalidEffort,
        error.EffortConflict,
        error.UnknownProvider,
        error.InvalidModel,
        error.MissingDefaultModel,
        error.MissingProviderDefault,
        error.ModelProviderMismatch,
        error.ModelConflict,
        error.ProviderConflict,
        error.RouterConflict,
        error.WorkdirConflict,
        error.InvalidSchema,
        error.InvalidResultFile,
        error.InvalidStateDir,
        error.InvalidHarnessArgs,
        error.UnsupportedHarnessArgs,
        error.HarnessArgsConflict,
        error.HarnessArgsAccessConflict,
        error.CodexForkUnsupported,
        error.AgyForkUnsupported,
        error.AgyWorkspaceUnsupported,
        error.ClaudeWorkspaceUnsupported,
        error.InvalidApiKeyEnv,
        error.InvalidBaseUrl,
        error.MissingApiKeyEnv,
        error.NotAGitCheckout,
        error.WorktreeAccessConflict,
        => .usage,
        error.UnknownModel,
        error.UnknownRouter,
        error.MissingRole,
        error.SessionNotFound,
        error.PeerNotFound,
        error.FileNotFound,
        => .not_found,
        error.SessionBusy, error.ThreadBusy, error.PeerAlreadyJoined, error.WorktreeUnavailable => .busy,
        error.SessionClosed, error.SessionClosing, error.ThreadArchived => .closed,
        error.SessionIdle => .idle,
        error.IdleTimeout, error.TurnTimedOut => .timeout,
        error.TurnInterrupted, error.Cancelled, error.Canceled, error.SessionPending => .interrupted,
        else => .failed,
    };
}

test "a run result omits absent fields and keeps structured output a string" {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try Json(RunResult).encode(&out.writer, .{
        .session_id = "session_1",
        .run_id = "run_1",
        .provider = .codex,
        .transport = .codex_exec,
        .access = .full,
        .output = "{\"n\":1}",
        .resumable = false,
    });
    try std.testing.expect(std.mem.find(u8, out.written(), "\"output\":\"{\\\"n\\\":1}\"") != null);
    try std.testing.expect(std.mem.find(u8, out.written(), "resume_command") == null);
}

pub const stderr_tail_bytes = 2048;

/// The end of valid UTF-8 `bytes`, starting on a codepoint boundary.
pub fn tailUtf8(bytes: []const u8, max_bytes: usize) struct { slice: []const u8, truncated: bool } {
    if (bytes.len <= max_bytes) return .{ .slice = bytes, .truncated = false };
    var start = bytes.len - max_bytes;
    while (start < bytes.len and (bytes[start] & 0xC0) == 0x80) start += 1;
    return .{ .slice = bytes[start..], .truncated = true };
}

test "the output tail never splits a codepoint" {
    const testing = std.testing;
    const max = stderr_tail_bytes;
    const filler: [max + 1]u8 = @splat('a');

    for ([_][]const u8{ "", "short", filler[0..max] }) |text| {
        const tail = tailUtf8(text, max);
        try testing.expect(!tail.truncated);
        try testing.expectEqualStrings(text, tail.slice);
    }
    const ascii = tailUtf8(&filler, max);
    try testing.expect(ascii.truncated);
    try testing.expectEqual(max, ascii.slice.len);

    var out: Io.Writer.Allocating = .init(testing.allocator);
    defer out.deinit();
    for ([_][]const u8{ "¢", "€", "💡" }) |codepoint| {
        // Put the cut after each byte inside the codepoint.
        for (1..codepoint.len) |cut| {
            var buf: [max + 4]u8 = undefined;
            const text = try std.fmt.bufPrint(&buf, "{s}{s}", .{ codepoint, filler[0 .. max - (codepoint.len - cut)] });
            const tail = tailUtf8(text, max);
            try testing.expect(tail.truncated);
            try testing.expectEqualStrings(text[codepoint.len..], tail.slice);
            try testing.expect(std.unicode.utf8ValidateSlice(tail.slice));
            out.clearRetainingCapacity();
            try Json(agent.Event).encode(&out.writer, .{ .tool_finished = .{
                .id = "tool",
                .ok = true,
                .output = tail.slice,
                .output_bytes = text.len,
                .truncated = tail.truncated,
            } });
        }
    }
}

/// A shell command that continues or closes a session. A resumed turn resolves
/// access afresh, so the command always states the access level when given.
pub fn command(arena: Allocator, executable: []const u8, state: []const u8, verb: []const u8, id: []const u8, access: ?agent.Access) ![]const u8 {
    const target = try std.fmt.allocPrint(arena, "--{s} {s}", .{ verb, id });
    return handoff(arena, executable, state, target, access);
}

/// A shell command that gives a named peer its next turn.
pub fn peerCommand(arena: Allocator, executable: []const u8, state: []const u8, board_name: []const u8, peer_name: []const u8, access: ?agent.Access) ![]const u8 {
    const target = try std.fmt.allocPrint(arena, "--board {s} --to {s}", .{ try shellQuote(arena, board_name), peer_name });
    return handoff(arena, executable, state, target, access);
}

const shellQuote = agent.text.singleQuote;

pub fn handoff(arena: Allocator, executable: []const u8, state: []const u8, target: []const u8, access: ?agent.Access) ![]const u8 {
    const base = try std.fmt.allocPrint(arena, "{s} --state-dir {s} {s}", .{ try shellQuote(arena, executable), try shellQuote(arena, state), target });
    const level = access orelse return base;
    return std.fmt.allocPrint(arena, "{s} --access {t}", .{ base, level });
}

/// How to run this program again: `agent` when it was found on PATH, and
/// otherwise its full path.
pub fn programName(init: std.process.Init, argv0: []const u8) ![]const u8 {
    const arena = init.arena.allocator();
    if (std.mem.findScalar(u8, argv0, '/') == null) return formatShellArg(arena, argv0);
    return formatShellArg(arena, invokedPath(init) catch argv0);
}

/// Whether `state` is the root a command uses when it names none.
pub fn defaultState(init: std.process.Init, state: []const u8) !bool {
    const arena = init.arena.allocator();
    const home = Config.nonempty(init.environ_map.get("HOME")) orelse return false;
    const default = resolvePath(init.io, arena, try std.fs.path.join(arena, &.{ home, ".agent" })) catch return false;
    return eql(u8, default, state);
}

/// The command that gives a session its next turn, ready to copy once PROMPT is
/// replaced. It names the state root only when that is not the default one.
pub fn resumeLine(init: std.process.Init, state: []const u8, target: []const u8, access: agent.Access) ![]const u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    const elsewhere = !try defaultState(init, state);
    return std.fmt.allocPrint(arena, "{s}{s} {s} --access {t} 'PROMPT'", .{
        try programName(init, argv[0]),
        try formatStateDirFlag(arena, if (elsewhere) state else null),
        target,
        access,
    });
}

test "session handoff quotes paths and always states access when given" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const base = "'/opt/team'\\''s tools/agent' --state-dir '/var/team'\\''s state' --resume session_0123456789abcdef";
    for ([_]struct { ?agent.Access, []const u8 }{
        .{ null, base },
        .{ .full, base ++ " --access full" },
        .{ .@"read-only", base ++ " --access read-only" },
        .{ .workspace, base ++ " --access workspace" },
    }) |case| {
        const actual = try command(arena, "/opt/team's tools/agent", "/var/team's state", "resume", "session_0123456789abcdef", case[0]);
        try std.testing.expectEqualStrings(case[1], actual);
    }
}

test "a board turn hands off by peer name" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const base = "'/opt/team'\\''s tools/agent' --state-dir '/var/team'\\''s state' --board 'parser' --to amy";
    for ([_]struct { ?agent.Access, []const u8 }{
        .{ null, base },
        .{ .full, base ++ " --access full" },
        .{ .@"read-only", base ++ " --access read-only" },
        .{ .workspace, base ++ " --access workspace" },
    }) |case| {
        const actual = try peerCommand(arena, "/opt/team's tools/agent", "/var/team's state", "parser", "amy", case[0]);
        try std.testing.expectEqualStrings(case[1], actual);
    }
}

pub fn fail(arena: Allocator, diagnostic: *?[]const u8, err: anytype, comptime fmt: []const u8, args: anytype) (@TypeOf(err) || Allocator.Error) {
    diagnostic.* = try std.fmt.allocPrint(arena, fmt, args);
    return err;
}

/// What went wrong and what to do about it. A specific `diagnostic` wins, with
/// the available choices added where it lacks them.
pub fn explainError(arena: Allocator, diagnostic: ?[]const u8, err: anyerror) []const u8 {
    const hint: ?[]const u8 = switch (err) {
        error.InvalidEffort => "Codex accepts none, minimal, low, medium, high, xhigh or max. Claude accepts low, medium, high, xhigh or max. agy: low, medium, high or xhigh; a model with an effort suffix fixes the effort. Pi accepts none of them.",
        error.MissingRole => "Run agent roles to list configured roles.",
        else => null,
    };
    if (diagnostic) |message| {
        const advice = hint orelse return message;
        return std.fmt.allocPrint(arena, "{s}. {s}", .{ std.mem.trimEnd(u8, message, "."), advice }) catch message;
    }
    return hint orelse switch (err) {
        error.InvalidBoardLog, error.IncompleteLog => "Incomplete board log. Stop old clients and check the agent version and log before writing.",
        error.BoardClosed => "Archived board. Read its history or use board reopen --board NAME.",
        error.MissingPrompt => "Supply a quoted prompt, --prompt-file PATH, or - to read it from stdin.",
        error.MissingHome => "Set HOME to locate ~/.agent/config.json and the default state directory.",
        error.InvalidStateDir => "Supply a nonempty --state-dir or AGENT_STATE_DIR.",
        error.InvalidDuration => "Use a positive whole number of seconds, minutes or hours, such as 10m.",
        error.InvalidAccess => "Choose --access full, workspace (Codex and Pi only) or read-only.",
        error.UnknownProvider => "Choose --provider codex, codex-app-server, claude, agy or pi.",
        error.CodexForkUnsupported => "--fork is available for Claude, codex-app-server and pi sessions (not direct codex exec). Start with --provider codex-app-server to fork a Codex thread.",
        error.AgyForkUnsupported => "--fork is available for Claude, codex-app-server and pi sessions (not Antigravity/agy).",
        error.AgyWorkspaceUnsupported => "agy supports --access full and read-only. workspace is available on Codex and Pi only.",
        error.EffortConflict => "The model already includes a conflicting effort suffix (e.g. gemini-helium-low). Use the matching native ID (e.g. gemini-helium-high) or omit --effort.",
        error.PromptTooLarge => "agy takes the prompt as a command argument, limited to 120 KiB. Save long content to a file and name its path in the prompt.",
        error.SessionClosed => "This session is closed. Start a new one.",
        error.SessionClosing => "This session is being closed. Run --close again to finish retiring it.",
        error.SessionBusy => "Another process is using this session. Wait for its turn to finish, then retry.",
        error.SessionPending => "An earlier run in this session is unresolved. Read it with agent status ID, then retire the session with --close ID.",
        error.SessionNotFound, error.FileNotFound => "No such session or file. Run agent sessions to list sessions, and check --state-dir.",
        error.InvalidSessionId => "Use the session_... ID printed by agent. Run agent sessions to list them.",
        error.InvalidSession, error.InvalidRunId, error.InvalidThreadId => "The saved session record is damaged or from another version. Start a new session.",
        error.MissingBinding => "The provider never confirmed this session, so there is nothing to continue. Start a new one.",
        error.ProviderConflict => "--provider differs from the session's provider. Omit it to use the saved one.",
        error.ProviderHomeConflict => "The provider home differs from the one that created this session. Restore CODEX_HOME, CLAUDE_CONFIG_DIR or ANTIGRAVITY_HOME.",
        error.ProviderLaunchFailed => "The provider did not start. Install codex, claude or agy, sign in and check PATH.",
        error.ThreadArchived => "This Codex thread is archived and cannot be resumed or forked. Start a new session.",
        error.ThreadBusy => "This Codex thread already has an active turn running in another client. Wait for it to finish and retry; no work was interrupted.",
        error.DaemonNotRunning => "The Codex app-server daemon is not running. Start it with 'codex app-server daemon start' and retry.",
        error.AppServerFailed => "The Codex app-server daemon ended the turn with an error.",
        error.ArchiveFailed => "The provider refused to archive this thread.",
        error.CodexFailed => "Codex ended the turn with an error.",
        error.ClaudeFailed => "Claude ended the turn with an error.",
        error.AgyFailed => "Antigravity (agy) ended the turn with an error.",
        error.PiFailed => "Pi ended the turn with an error.",
        error.MissingApiKey, error.InvalidApiKey => "The Pi router's API key is missing or malformed. Set its environment variable or pass --router URL --api-key-env VAR.",
        error.InvalidBaseUrl => "The Pi router needs an https URL, or http on localhost, without credentials, query or fragment.",
        error.InvalidApiKeyEnv => "--api-key-env takes the name of an environment variable, and never the key itself.",
        error.MissingApiKeyEnv => "--router: a custom router requires --api-key-env VAR.",
        error.MissingHistory => "This Pi session's history.jsonl is missing, so its conversation cannot be continued. Restore the file in the session directory, or start a new session.",
        error.InvalidTokenLimits => "The Pi router's maxTokens and contextWindow must be positive, with maxTokens no larger than contextWindow.",
        error.MissingStructuredOutput => "The provider finished without the structured output that --output-schema requires. Simplify the schema or restate the request, then retry.",
        error.ProviderTerminated => "The provider stopped before finishing the turn. Its outcome is unknown, so retire this session with --close and start another.",
        error.MissingAnswer => "The provider finished without an answer. If agent status shows no resume line, retire this session with --close and start another.",
        error.IncompleteTurn => "The provider exited without a complete answer. Retire this session with --close and start another.",
        error.MissingThread, error.UnexpectedThread, error.UnexpectedTurn => "The provider sent an unexpected event sequence. Check that its CLI version is supported; the provider's own transcript has the events.",
        error.IdleTimeout => "The provider was silent for the whole --idle-timeout and did not confirm stopping. Its outcome is unknown; retire this session with --close, and allow more time on the next one.",
        error.Canceled, error.Cancelled => "The turn was stopped, and this session cannot be continued. Start a new one.",
        error.TurnInterrupted => "The turn was interrupted.",
        error.TurnTimedOut => "The provider was silent for the whole --idle-timeout, so its turn was stopped. Allow more time with --idle-timeout, or resume with a smaller step.",
        error.UnsupportedToolFilter => "The role's tool filter cannot be applied. Check the tool names in tools.allow or tools.deny; filters work on Claude and Pi only.",
        error.InvalidHarnessArgs => "--harness-args needs shell-quoted provider flags. It cannot contain --, or set what the harness controls, such as the model, access, output or session.",
        error.UnsupportedHarnessArgs => "--harness-args needs a codex exec or agy session with --access full.",
        error.HarnessArgsConflict => "--harness-args can only be set when starting a new session. Omit it to reuse the session's saved arguments.",
        error.HarnessArgsAccessConflict => "This session has saved harness arguments, which require --access full.",
        error.SessionIdle => "The session is idle. Use --resume ID or --board B --to NAME to start a turn.",
        error.ControlFailed => "The running turn did not confirm the command.",
        error.WriteFailed, error.BrokenPipe => "Could not write output. The reader may have closed the pipe, or the disk may be full.",
        error.ReadFailed => "Could not read the input stream.",
        error.AccessDenied, error.PermissionDenied => "Permission denied. Check access to the state directory and provider home.",
        error.NoSpaceLeft => "The disk is full. Free some space and retry.",
        error.OutOfMemory => "Out of memory.",
        else => std.fmt.allocPrint(arena, "Unexpected failure ({s}). If a turn started, agent status ID shows how it ended.", .{@errorName(err)}) catch "Out of memory.",
    };
}

test "errors keep their specific message and gain the available choices" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try std.testing.expectEqualStrings("specific", explainError(arena, "specific", error.SessionBusy));
    try std.testing.expectEqualStrings(
        "--role: no such role. Run agent roles to list configured roles.",
        explainError(arena, "--role: no such role", error.MissingRole),
    );
}

/// The message for a turn that failed: what the provider said, and then what to
/// do about it where that is not plain.
pub fn explainTurn(arena: Allocator, diagnostic: ?[]const u8, said: ?[]const u8, err: anyerror) []const u8 {
    const advice = explainError(arena, diagnostic, err);
    const message = std.mem.trim(u8, said orelse return advice, &std.ascii.whitespace);
    return switch (err) {
        error.CodexFailed,
        error.AppServerFailed,
        error.ClaudeFailed,
        error.AgyFailed,
        error.PiFailed,
        error.ProviderLaunchFailed,
        error.MissingApiKey,
        error.InvalidApiKey,
        => message,
        error.ProviderTerminated,
        error.IncompleteTurn,
        error.MissingAnswer,
        error.MissingStructuredOutput,
        error.MissingThread,
        error.UnexpectedThread,
        error.UnexpectedTurn,
        => std.fmt.allocPrint(arena, "{s} The provider's last message: {s}", .{ advice, message }) catch advice,
        else => advice,
    };
}
