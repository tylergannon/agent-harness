//! Top-level CLI argument parsing, validation, and global help text.
const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");
const Catalog = @import("catalog.zig");
const selection_cli = @import("selection.zig");
const skill = @import("skill.zig");
const output = @import("output.zig");
const errors = @import("errors.zig");
const board_args = @import("board/args.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const escaped = std.ascii.hexEscape;

const Provider = store.Provider;
const EventMode = output.EventMode;
const Layout = output.Layout;
const Status = errors.Status;
const statusOf = errors.statusOf;
const fail = errors.fail;
const BoardCommand = board_args.BoardCommand;
const BoardVerb = board_args.BoardVerb;
const BoardError = board_args.BoardError;

pub const help =
    \\Run one Codex, Claude Code, Antigravity (agy) or Pi turn and keep the session
    \\for later.
    \\
    \\  agent --model sol 'Write fib.py, run it and report its output.'
    \\
    \\It blocks until the turn ends. Everything is on stdout: the session and the
    \\command that continues it, then the whole answer, or the error and its status.
    \\Stderr stays empty, so leave out 2>&1 and tail. Killing the command stops the
    \\turn and its provider for good.
    \\
    \\Usage: agent [options] PROMPT        PROMPT, or - to read stdin
    \\       agent [options] -- PROMPT     A prompt that starts with - or names a command
    \\       agent [options] --prompt-file PATH
    \\       agent --resume ID | --fork ID [options] PROMPT
    \\       agent --close ID [--json]
    \\       agent --resume ID --steer [--json] TEXT|-
    \\       agent --resume ID --interrupt [--json]
    \\       agent --board BOARD --to NAME --steer [--json] TEXT|-
    \\       agent --board BOARD --to NAME --interrupt [--json]
    \\       agent --as NAME | --to NAME --board BOARD [options] [PROMPT]
    \\       agent board COMMAND
    \\       agent collab COMMAND       Run a playbook with a team of agents.
    \\                                  See agent collab --help for the workflow
    \\       agent plugin COMMAND       Install or check native reporting and delivery
    \\       agent skill [install | show NAME]
    \\       agent --explain [selection options]
    \\       agent --create-config
    \\
    \\Discovery (accepts --state-dir and --json):
    \\  sessions              List the sessions of this Git worktree, or of this
    \\                        directory outside Git. --repo lists every worktree
    \\                        of the repository, --all every session saved
    \\  status ID [--full]    Show one session: running, idle, interrupted or closed,
    \\                        what it was asked, and its answer. While it runs:
    \\                        what it is doing, when it last did anything, and
    \\                        the commands that steer or stop it
    \\  models                List catalog families, versions and pins
    \\  roles                 List roles from ~/.agent/config.json
    \\
    \\Selection:
    \\  --model NAME          Family (fable, sol, neon, …; run `agent models`),
    \\                        version or native ID
    \\  --provider NAME       codex             Codex CLI, run directly
    \\                        codex-app-server  Shared Codex daemon. Adds live text to
    \\                                          --events=live, and --fork
    \\                        claude, agy
    \\                        pi                Embedded agent on a model router
    \\  --role NAME           Role from ~/.agent/config.json
    \\  --label TEXT          Describe a new --as seat on the board (display only)
    \\  --effort LEVEL        codex:  none minimal low medium high xhigh max
    \\                        claude: low medium high xhigh max
    \\                        agy:    low medium high xhigh
    \\                        pi:     unsupported
    \\                        An agy model with an effort suffix fixes the effort
    \\                        "" uses the provider default
    \\  --router NAME|URL     Pi router: a name under routers in the config file, or
    \\                        a base URL. Default: the configured router, then
    \\                        diffusion. Selects --provider pi
    \\  --api-key-env VAR     Variable holding the router's API key. The session
    \\                        saves its name, never the key. Selects --provider pi
    \\  --access LEVEL        full (default), read-only, or workspace (Codex and Pi)
    \\                        Chosen again on every turn, including --resume
    \\  --harness-args ARGS   Extra provider flags, shell-quoted and saved with the
    \\                        session. New codex exec and agy sessions with full
    \\                        access only. Write --harness-args=ARGS
    \\  --explain             Print the fresh selection and its sources as JSON
    \\
    \\Turn:
    \\  -C, --workdir DIR     Work in DIR
    \\  --prompt-file PATH    Read the prompt from PATH
    \\  --output-schema PATH|JSON
    \\                        Request an answer matching a JSON schema. A value
    \\                        starting with { is inline JSON
    \\  --idle-timeout TIME   Longest provider silence (default 10m; units s, m, h)
    \\
    \\Sessions:
    \\  --resume ID           Continue a session, keeping its model and effort
    \\  --fork ID             Branch a session (Claude, codex-app-server, and pi)
    \\  --close ID            Retire a session and exit
    \\  --state-dir DIR       State root (default AGENT_STATE_DIR, then ~/.agent)
    \\
    \\Running turns (target --resume ID or --to NAME, from another process):
    \\  --steer               Send more text to the turn (Claude, codex-app-server
    \\                        and pi)
    \\  --interrupt           Stop the turn, and return once it has stopped. Prints
    \\                        the session's status and its resume: command, or
    \\                        its close: command where the session cannot be
    \\                        continued (codex exec and agy)
    \\
    \\Boards:
    \\  board                 Post, read and wait for messages. See agent board --help
    \\  --as NAME             Join a board as NAME, or continue NAME's active session
    \\  --to NAME             Continue the session of a peer that is already active
    \\  --board NAME          Board for --as or --to (default AGENT_BOARD)
    \\                        With no PROMPT, --as seats the peer without calling a
    \\                        model, and --to has the peer act on its unread mail
    \\  --detach              Start the board turn in the background and print
    \\                        its peer, session, run and state
    \\  --post-answer[=PEER]  Post the answer as kind done to the whole board, or to PEER
    \\                        Without a prompt, links one whole request back to its author
    \\  --worktree            With --as, seat a new peer in its own Git worktree on
    \\                        branch board/BOARD/NAME, cut from the current commit.
    \\                        Without it a peer shares the caller's directory.
    \\                        board status shows the path and branch to merge;
    \\                        board leave --close removes them once merged
    \\
    \\Output:
    \\  A turn blocks until it ends and prints everything on stdout. The first two
    \\  lines come before the provider starts. The answer is last, exactly as written:
    \\    session: session_...
    \\    access: full
    \\    resume: agent --resume session_... --access full 'PROMPT'
    \\    answer:
    \\    ...
    \\  resume: is there only when the session can take another turn.
    \\  A failure prints error: and status: in place of the answer. status is usage,
    \\  not_found, busy, closed, idle, timeout, interrupted or failed. A refused
    \\  --steer or --interrupt can also be unsupported or uncertain.
    \\  With --output-schema stdout has only the answer, and the rest is on stderr.
    \\  To stop a turn, stop this command. Its provider stops with it.
    \\
    \\  --json                Print one JSON object instead, also on failure. Its output
    \\                        field is always a string, even with --output-schema
    \\  --result-file PATH    Also write the answer, or the --json object, to PATH
    \\  --events[=action]     Write JSONL to stderr: completed text, tools and steps
    \\  --events=live         Add previews. Append part_delta by step and index, then
    \\                        replace them with the completed text, reasoning or
    \\                        tool_started.input_json
    \\  -h, --help            Print this help
    \\  -v, -V, --version     Print the version
    \\
    \\Every value option also accepts --flag=VALUE, which allows a leading -.
    \\Exit status:
    \\  0  Success, including steered, interrupted and a board wait that woke
    \\  1  Failure
    \\  2  A mistake in the command
    \\  3  board wait timed out
    \\
    \\Model order: --model, role, --provider default, caller default, global default.
    \\AGENT_CALLER (claude, codex, agy, pi, shell) names the caller. Otherwise it is
    \\detected from Claude, Codex or ANTIGRAVITY_AGENT markers.
    \\
    \\Examples:
    \\  agent --model fable --access read-only 'Find the entry point.'
    \\  agent --model sol 'Write fib.py, run it and report its output.'
    \\  agent --resume session_... --access read-only 'What calls it?'
    \\  git diff | agent --model fable --access read-only -
    \\  agent --as reviewer --board parser --model fable --post-answer 'Review it.'
    \\
;

pub const skill_help =
    \\Usage: agent skill [COMMAND] [options]   Install guidance for other agents
    \\
    \\  (no command)                         Show each skill's state in each app:
    \\                                       missing, current or stale
    \\  install                              Write or repair the skills. Prints
    \\                                       nothing when every copy is current
    \\  show NAME                            Print one skill's SKILL.md
    \\
    \\Skills:
    \\  agent-boards-peer     Read, post and wait on a board as one of its peers
    \\  agent-orchestrator    Discover orchestration workflows through agent --help
    \\
    \\Options:
    \\  --target APP          claude, codex, agy or all (default all)
    \\  --json                Print one JSON object
    \\
    \\Skills go to ~/.claude/skills, ~/.codex/skills and ~/.gemini/config/skills
    \\(CLAUDE_CONFIG_DIR and CODEX_HOME move the first two). Installed commands
    \\name this executable by path unless `agent` on PATH already is this one.
    \\A peer seated with --as gets the board conventions in its first turn and
    \\needs no skill.
    \\
    \\  agent skill
    \\  agent skill install --target codex
    \\  agent skill show agent-boards-peer
    \\
;

pub const plugin_help =
    \\agent plugin install codex|claude|agy   Install or repair through the native CLI
    \\agent plugin status codex|claude|agy    Check readiness and last hook in this worktree
    \\agent plugin hook codex|claude|agy      Receive lifecycle JSON on stdin
    \\
    \\When replacing the earlier presence plugin, remove it from that profile first:
    \\  codex plugin remove presence@agent-harness-local
    \\  claude plugin uninstall presence@agent-harness-local
    \\  agy plugin uninstall agent-harness-presence
    \\Then run agent plugin install for that provider and check its status.
    \\
;

pub fn duration(value: []const u8) !Io.Duration {
    if (value.len < 2) return error.InvalidDuration;
    const scale: i64 = switch (value[value.len - 1]) {
        's' => 1,
        'm' => 60,
        'h' => 3600,
        else => return error.InvalidDuration,
    };
    const count = try std.fmt.parseInt(u32, value[0 .. value.len - 1], 10);
    if (count == 0) return error.InvalidDuration;
    return .fromSeconds(count * scale);
}

test "idle timeout must be positive" {
    for ([_][]const u8{ "0s", "0m", "0h" }) |value| try std.testing.expectError(error.InvalidDuration, duration(value));
    try std.testing.expectEqual(120, (try duration("2m")).toSeconds());
}

pub fn parseEventsArg(arg: []const u8) error{InvalidEventsMode}!EventMode {
    if (eql(u8, arg, "--events") or eql(u8, arg, "--events=action")) return .action;
    if (eql(u8, arg, "--events=live")) return .live;
    return error.InvalidEventsMode;
}

test "the events mode must be attached and known" {
    const testing = std.testing;
    try testing.expectEqual(EventMode.action, try parseEventsArg("--events"));
    try testing.expectEqual(EventMode.action, try parseEventsArg("--events=action"));
    try testing.expectEqual(EventMode.live, try parseEventsArg("--events=live"));
    for ([_][]const u8{ "--events=", "--events=none", "--events=debug", "--events=Live" }) |arg| {
        try testing.expectError(error.InvalidEventsMode, parseEventsArg(arg));
    }
}

/// Exactly one well-formed JSON document.
pub fn validateJson(gpa: Allocator, bytes: []const u8) !bool {
    return std.json.validate(gpa, bytes);
}

test "a schema must be one JSON document" {
    const gpa = std.testing.allocator;
    try std.testing.expect(try validateJson(gpa, "{\"type\":\"object\"}\n"));
    for ([_][]const u8{ "", "{", "{type:1}", "{} {}", "{}x" }) |bytes| {
        try std.testing.expect(!try validateJson(gpa, bytes));
    }
}

pub const Verb = enum { sessions, status, models, roles };

pub fn commandHelp(verb: ?Verb) []const u8 {
    return switch (verb orelse return help) {
        .sessions =>
        \\Usage: agent sessions [--repo | --all] [--state-dir DIR] [--json]
        \\
        \\List sessions in this Git worktree, or this exact directory outside Git.
        \\  --repo           Include sibling worktrees of this Git repository
        \\  --all            Include all sessions under the state root
        \\  --state-dir DIR  State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\  --json           Print the session list as JSON
        \\
        \\Examples:
        \\  agent sessions
        \\  agent sessions --repo --json
        \\
        ,
        .status =>
        \\Usage: agent status ID [--full] [--state-dir DIR] [--json]
        \\
        \\Show the saved prompt, current state and latest answer or failure for ID.
        \\Use agent sessions to find the session ID.
        \\  --full           Include the entire first prompt
        \\  --state-dir DIR  State root (default: $AGENT_STATE_DIR, then ~/.agent)
        \\  --json           Print the session status as JSON
        \\
        \\Examples:
        \\  agent status session_0123456789abcdef0123456789abcdef
        \\  agent status session_0123456789abcdef0123456789abcdef --json
        \\
        ,
        else => help,
    };
}

pub fn commandCorrection(word: []const u8) ?[]const u8 {
    for (word) |byte| if (!std.ascii.isAlphabetic(byte)) return null;
    if (eql(u8, word, "stat")) return "status";
    for (std.enums.values(Verb)) |verb| {
        if (oneEditApart(word, @tagName(verb))) return @tagName(verb);
    }
    for ([_][]const u8{"board"}) |verb| {
        if (oneEditApart(word, verb)) return verb;
    }
    return null;
}

pub fn oneEditApart(a: []const u8, b: []const u8) bool {
    const i = std.mem.findDiff(u8, a, b) orelse return false;
    const left = a[i..];
    const right = b[i..];
    if (left.len == right.len) {
        return eql(u8, left[1..], right[1..]) or
            (left.len >= 2 and left[0] == right[1] and left[1] == right[0] and eql(u8, left[2..], right[2..]));
    }
    if (left.len == right.len + 1) return eql(u8, left[1..], right);
    if (right.len == left.len + 1) return eql(u8, left, right[1..]);
    return false;
}

pub const Switch = enum { @"--json", @"--explain", @"--create-config", @"--steer", @"--interrupt", @"--repo", @"--all", @"--detach", @"--auto", @"--worktree" };

pub const ValueOption = enum {
    @"--provider",
    @"--resume",
    @"--fork",
    @"--close",
    @"--state-dir",
    @"--model",
    @"--label",
    @"--role",
    @"--effort",
    @"--access",
    @"--idle-timeout",
    @"--output-schema",
    @"--prompt-file",
    @"--result-file",
    @"--workdir",
    @"-C",
    @"--board",
    @"--as",
    @"--to",
    @"--harness-args",
    @"--router",
    @"--api-key-env",
};

pub fn optionValue(arena: Allocator, argv: []const [:0]const u8, i: *usize, attached: ?[]const u8, name: []const u8, diagnostic: *?[]const u8) ![]const u8 {
    if (attached) |value| return value;
    if (i.* == argv.len or Options.looksLikeFlag(argv[i.*]))
        return fail(arena, diagnostic, error.MissingOptionValue, "{s} requires a value. Use {s}=VALUE for a value that starts with a hyphen.", .{ name, name });
    defer i.* += 1;
    return argv[i.*];
}

/// `source` names the flag or variable that supplied the name.
pub fn peerName(arena: Allocator, source: []const u8, raw: []const u8, diagnostic: *?[]const u8) ![]const u8 {
    return agent.Board.normalizePeerName(raw) catch |err|
        fail(arena, diagnostic, err, "Invalid peer name '{f}' from {s}. " ++ name_rule ++ " The name all is reserved.", .{ escaped(raw, .lower), source });
}

/// Null addresses the whole board.
pub fn recipientName(arena: Allocator, source: []const u8, raw: []const u8, diagnostic: *?[]const u8) !?[]const u8 {
    return agent.Board.normalizeRecipient(raw) catch |err|
        fail(arena, diagnostic, err, "Invalid recipient '{f}' from {s}. Name a peer, or all. " ++ name_rule, .{ escaped(raw, .lower), source });
}

pub fn boardName(arena: Allocator, source: []const u8, name: []const u8, diagnostic: *?[]const u8) ![]const u8 {
    agent.Board.validateBoardName(name) catch |err|
        return fail(arena, diagnostic, err, "Invalid board name '{f}' from {s}. " ++ name_rule, .{ escaped(name, .lower), source });
    return name;
}

pub const name_rule = "Use up to 48 lowercase letters, digits, _ or -, starting with a letter or digit.";

pub const SkillVerb = enum { status, install, show, help };

/// A mistake is kept in `usage_error` and reported on stdout with exit status 2.
pub const SkillCommand = struct {
    verb: SkillVerb = .status,
    targets: []const skill.Target = std.enums.values(skill.Target),
    name: ?[]const u8 = null,
    json: bool = false,
    usage_error: ?BoardError = null,

    const names = "agent-boards-peer or agent-orchestrator";

    fn mistake(self: SkillCommand, arena: Allocator, help_text: []const u8, comptime fmt: []const u8, args: anytype) !SkillCommand {
        var result = self;
        result.usage_error = .{ .@"error" = try std.fmt.allocPrint(arena, fmt, args), .help = help_text };
        return result;
    }

    fn parse(arena: Allocator, argv: []const [:0]const u8) !SkillCommand {
        var self: SkillCommand = .{};
        for (argv) |arg| {
            if (eql(u8, arg, "--json")) self.json = true;
        }
        var i: usize = 0;
        if (argv.len > 0 and !Options.looksLikeFlag(argv[0])) {
            self.verb = std.meta.stringToEnum(SkillVerb, argv[0]) orelse
                return self.mistake(arena, "run `agent skill`, `agent skill install` or `agent skill show NAME`", "unknown skill command '{f}'", .{escaped(argv[0], .lower)});
            i = 1;
        }
        while (i < argv.len) {
            const arg = argv[i];
            i += 1;
            if (BoardCommand.isHelp(arg)) return .{ .verb = .help };
            if (!Options.looksLikeFlag(arg)) {
                if (self.verb != .show or self.name != null)
                    return self.mistake(arena, "see `agent skill --help`", "unexpected argument '{f}' after skill {t}", .{ escaped(arg, .lower), self.verb });
                self.name = arg;
                continue;
            }
            const name: []const u8, const attached: ?[]const u8 = if (std.mem.cutScalar(u8, arg, '=')) |pair| .{ pair[0], pair[1] } else .{ arg, null };
            if (eql(u8, name, "--json")) {
                if (attached != null) return self.mistake(arena, "write --json alone", "--json does not take a value", .{});
            } else if (eql(u8, name, "--target")) {
                if (self.verb == .show) return self.mistake(arena, "`agent skill show NAME` prints the skill; --target applies to install and status", "--target does not apply to skill show", .{});
                const value: []const u8 = attached orelse value: {
                    if (i == argv.len) return self.mistake(arena, "choose claude, codex, agy or all", "--target needs a value", .{});
                    i += 1;
                    break :value argv[i - 1];
                };
                if (eql(u8, value, "all")) continue;
                const target = std.meta.stringToEnum(skill.Target, value) orelse
                    return self.mistake(arena, "choose claude, codex, agy or all", "unknown target '{f}'", .{escaped(value, .lower)});
                self.targets = try arena.dupe(skill.Target, &.{target});
            } else return self.mistake(arena, "skill commands take --target APP and --json", "unknown option '{f}'", .{escaped(name, .lower)});
        }
        if (self.verb == .show) {
            const wanted = self.name orelse return self.mistake(arena, "name one: " ++ names, "skill show needs a skill name", .{});
            if (skill.find(wanted) == null) return self.mistake(arena, "choose " ++ names, "unknown skill '{f}'", .{escaped(wanted, .lower)});
        }
        return self;
    }
};

/// The parsed command line. Strings borrow from argv.
pub const Options = struct {
    request: selection_cli.Request = .{},
    events: EventMode = .none,
    info: ?enum { help, version } = null,
    verb: ?Verb = null,
    board_command: ?BoardCommand = null,
    skill_command: ?SkillCommand = null,
    status_id: ?[]const u8 = null,
    saved: ?struct { action: enum { @"resume", fork, close }, id: []const u8 } = null,
    prompt: ?union(enum) { text: []const u8, stdin, file: []const u8 } = null,
    idle_timeout: ?Io.Duration = null,
    schema: ?[]const u8 = null,
    result_file: ?[]const u8 = null,
    workdir: ?[]const u8 = null,
    state_dir: ?[]const u8 = null,
    board: ?[]const u8 = null,
    as: ?[]const u8 = null,
    to: ?[]const u8 = null,
    label: ?[]const u8 = null,
    post_answer: ?agent.Board.PostAnswer = null,
    home_view: bool = false,
    full_status: bool = false,
    /// Start the board turn in the background and print its receipt.
    detach: bool = false,
    /// The board's runner started this turn. It skips mail that failed before.
    auto: bool = false,
    json: bool = false,
    explain: bool = false,
    create_config: bool = false,
    steer: bool = false,
    interrupt: bool = false,
    /// Seat the new peer in a Git worktree of its own.
    worktree: bool = false,
    /// Which sessions `agent sessions` lists.
    sessions_scope: ?enum { repo, all } = null,
    harness_args: ?[]const u8 = null,

    /// After a mistake, finds which session the command was for. The mistake can
    /// come before the options that say so.
    pub fn readSession(self: *Options, argv: []const [:0]const u8) void {
        for (argv, 1..) |arg, next| {
            if (eql(u8, arg, "--")) return;
            const name, const attached = std.mem.cutScalar(u8, arg, '=') orelse .{ arg, null };
            const value: []const u8 = attached orelse if (next < argv.len) argv[next] else return;
            const option = std.meta.stringToEnum(ValueOption, name) orelse continue;
            switch (option) {
                .@"--resume" => if (self.saved == null) {
                    self.saved = .{ .id = value, .action = .@"resume" };
                },
                .@"--state-dir" => self.state_dir = value,
                .@"--access" => self.request.access = std.meta.stringToEnum(agent.Access, value) orelse continue,
                else => {},
            }
        }
    }

    /// Leaves `events` set even on failure, so errors follow the requested format.
    pub fn parse(self: *Options, arena: Allocator, argv: []const [:0]const u8, diagnostic: *?[]const u8) !void {
        // The first option that a discovery command cannot take.
        var turn_flag: ?[]const u8 = null;
        var bare_post_answer_word: ?[]const u8 = null;
        var i: usize = 0;
        while (i < argv.len) {
            const arg = argv[i];
            i += 1;
            if (eql(u8, arg, "-h") or eql(u8, arg, "--help")) {
                self.info = .help;
                return;
            }
            if (eql(u8, arg, "-v") or eql(u8, arg, "-V") or eql(u8, arg, "--version")) {
                self.info = .version;
                return;
            }
            const separator = eql(u8, arg, "--");
            if (separator or !looksLikeFlag(arg)) {
                if (self.verb) |verb| {
                    if (verb != .status or self.status_id != null or separator)
                        return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after {t}. To send a prompt, use agent -- PROMPT.", .{ escaped(arg, .lower), verb });
                    self.status_id = arg;
                    continue;
                }
                if (eql(u8, arg, "board")) {
                    if (turn_flag) |flag| return fail(arena, diagnostic, error.UnexpectedArgument, "{s} cannot come before the board command. Put board options after it, as in agent board read --board NAME. To send board as a prompt, use -- board.", .{flag});
                    self.board_command = try .parseCaptured(arena, argv[i..]);
                    return;
                }
                if (eql(u8, arg, "skill")) {
                    if (turn_flag) |flag| return fail(arena, diagnostic, error.UnexpectedArgument, "{s} cannot come before the skill command. To send skill as a prompt, use -- skill.", .{flag});
                    if (self.state_dir != null) return fail(arena, diagnostic, error.UnexpectedArgument, "--state-dir does not apply to agent skill.", .{});
                    self.skill_command = try .parse(arena, argv[i..]);
                    return;
                }
                if (!separator and self.prompt == null and eql(u8, arg, "inspect")) {
                    const id = if (i < argv.len and !looksLikeFlag(argv[i])) argv[i] else "ID";
                    return fail(arena, diagnostic, error.UnexpectedArgument, "agent inspect is now agent status. Run agent status {f}. To send inspect as a prompt, use agent -- inspect.", .{escaped(id, .lower)});
                }
                if (!separator) if (std.meta.stringToEnum(Verb, arg)) |verb| {
                    self.verb = verb;
                    continue;
                };
                if (self.prompt != null)
                    return fail(arena, diagnostic, error.UnexpectedArgument, "Pass either --prompt-file or a prompt argument.", .{});
                if (!separator and !self.steer and !self.interrupt) if (commandCorrection(arg)) |suggested|
                    return fail(arena, diagnostic, error.UnexpectedArgument, "Use 'agent {s}' for the command, or 'agent -- {s}' to send the word as a prompt.", .{ suggested, arg });
                if (separator) {
                    if (i == argv.len) return error.MissingPrompt;
                    self.prompt = .{ .text = argv[i] };
                    i += 1;
                } else self.prompt = if (eql(u8, arg, "-")) .stdin else .{ .text = arg };
                if (i < argv.len) return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after the prompt. Quote a multiword prompt and put options before it.", .{escaped(argv[i], .lower)});
                break;
            }

            const name: []const u8, const attached: ?[]const u8 = if (std.mem.cutScalar(u8, arg, '=')) |pair| .{ pair[0], pair[1] } else .{ arg, null };
            if (self.verb == .status and eql(u8, arg, "--full")) {
                self.full_status = true;
                continue;
            }
            const scope_flag = eql(u8, name, "--repo") or eql(u8, name, "--all");
            const global = eql(u8, name, "--state-dir") or eql(u8, name, "--json") or scope_flag;
            if (!global and turn_flag == null) turn_flag = name;
            if (eql(u8, name, "--events")) {
                if (attached == null and i < argv.len and (eql(u8, argv[i], "live") or eql(u8, argv[i], "action"))) {
                    const mode = argv[i];
                    return fail(arena, diagnostic, error.InvalidEventsMode, "Write --events={s}. To send {s} as the prompt, put -- before it.", .{ mode, mode });
                }
                self.events = parseEventsArg(arg) catch |err|
                    return fail(arena, diagnostic, err, "Invalid --events mode '{f}'. Choose --events, --events=action, or --events=live.", .{escaped(attached orelse "", .lower)});
                continue;
            }
            if (eql(u8, name, "--post-answer")) {
                const target = if (attached) |raw| try recipientName(arena, name, raw, diagnostic) else null;
                self.post_answer = if (target) |peer| .{ .peer = peer } else .broadcast;
                if (attached == null and i + 1 == argv.len and !looksLikeFlag(argv[i]) and !eql(u8, argv[i], "--") and !eql(u8, argv[i], "-")) {
                    if (agent.Board.normalizePeerName(argv[i])) |_| {
                        bare_post_answer_word = argv[i];
                    } else |_| {}
                }
                continue;
            }
            if (std.meta.stringToEnum(Switch, name)) |flag| {
                if (attached != null) return fail(arena, diagnostic, error.UnexpectedArgument, "{t} does not take a value.", .{flag});
                switch (flag) {
                    .@"--json" => self.json = true,
                    .@"--explain" => self.explain = true,
                    .@"--create-config" => self.create_config = true,
                    .@"--steer" => self.steer = true,
                    .@"--interrupt" => self.interrupt = true,
                    .@"--worktree" => self.worktree = true,
                    .@"--repo", .@"--all" => {
                        if (self.sessions_scope != null) return fail(arena, diagnostic, error.UnexpectedArgument, "Choose either --repo or --all, not both.", .{});
                        self.sessions_scope = if (flag == .@"--repo") .repo else .all;
                    },
                    .@"--detach" => self.detach = true,
                    .@"--auto" => self.auto = true,
                }
                continue;
            }
            const option = std.meta.stringToEnum(ValueOption, name) orelse {
                if (eql(u8, name, "--workspace"))
                    return fail(arena, diagnostic, error.UnknownOption, "Unknown option '--workspace'. Use --worktree with --as NAME to seat a peer in its own Git worktree. Without it the peer shares your directory.", .{});
                return fail(arena, diagnostic, error.UnknownOption, "Unknown option '{f}'. See --help, or put -- before a prompt that starts with a hyphen.", .{escaped(name, .lower)});
            };
            const value = try optionValue(arena, argv, &i, attached, name, diagnostic);
            switch (option) {
                .@"--provider" => self.request.provider = std.meta.stringToEnum(Catalog.Route, value) orelse
                    return fail(arena, diagnostic, error.UnknownProvider, "Unknown provider '{f}'. Choose codex, codex-app-server, claude, agy or pi.", .{escaped(value, .lower)}),
                .@"--resume", .@"--fork", .@"--close" => {
                    if (self.saved != null) return fail(arena, diagnostic, error.UnexpectedArgument, "Choose one of --resume, --fork or --close.", .{});
                    self.saved = .{ .id = value, .action = switch (option) {
                        .@"--resume" => .@"resume",
                        .@"--fork" => .fork,
                        else => .close,
                    } };
                },
                .@"--state-dir" => self.state_dir = value,
                .@"--model" => self.request.model = value,
                .@"--label" => {
                    if (std.mem.trim(u8, value, &std.ascii.whitespace).len == 0 or !std.unicode.utf8ValidateSlice(value) or std.mem.findAny(u8, value, "\r\n") != null)
                        return fail(arena, diagnostic, error.UnexpectedArgument, "--label needs one line of text describing a new seat.", .{});
                    self.label = value;
                },
                .@"--role" => self.request.role = value,
                .@"--effort" => self.request.effort = value,
                .@"--access" => self.request.access = std.meta.stringToEnum(agent.Access, value) orelse
                    return fail(arena, diagnostic, error.InvalidAccess, "Unknown access level '{f}'. Choose full, workspace (Codex and Pi only) or read-only.", .{escaped(value, .lower)}),
                .@"--idle-timeout" => self.idle_timeout = duration(value) catch |err|
                    return fail(arena, diagnostic, err, "Invalid --idle-timeout '{f}'. Use a positive whole number of seconds, minutes or hours, such as 10m.", .{escaped(value, .lower)}),
                .@"--output-schema" => self.schema = value,
                .@"--prompt-file" => self.prompt = .{ .file = value },
                .@"--result-file" => self.result_file = value,
                .@"--workdir", .@"-C" => self.workdir = value,
                .@"--board" => self.board = try boardName(arena, name, value, diagnostic),
                .@"--as" => self.as = try peerName(arena, name, value, diagnostic),
                .@"--to" => self.to = try peerName(arena, name, value, diagnostic),
                .@"--harness-args" => self.harness_args = value,
                .@"--router" => self.request.router = value,
                .@"--api-key-env" => self.request.api_key_env = value,
            }
        }

        if (self.sessions_scope) |scope| if (self.verb != .sessions)
            return fail(arena, diagnostic, error.UnexpectedArgument, "--{t} applies only to agent sessions.", .{scope});
        if (self.verb) |verb| {
            const accepted: []const u8 = if (verb == .sessions) "--state-dir, --json, --repo and --all" else "--state-dir and --json";
            if (turn_flag) |flag| return fail(arena, diagnostic, error.UnexpectedArgument, "{t} accepts only {s}, not {s}. To send it as a prompt, use -- {t}.", .{ verb, accepted, flag, verb });
            if (verb == .status and self.status_id == null)
                return fail(arena, diagnostic, error.MissingSessionId, "status requires a session ID. Run agent sessions to list them.", .{});
            return;
        }
        if (self.steer or self.interrupt) return self.checkControl(arena, diagnostic);
        const turn_options = self.prompt != null or self.idle_timeout != null or self.schema != null or
            self.result_file != null or self.workdir != null or self.harness_args != null;
        const selection_options = self.request.model != null or self.request.role != null or
            self.request.effort != null or self.request.access != null or
            self.request.router != null or self.request.api_key_env != null;
        const seated = self.as != null or self.to != null;
        const board_options = seated or self.board != null or self.post_answer != null or self.worktree;
        if (self.label != null and self.as == null)
            return fail(arena, diagnostic, error.UnexpectedArgument, "--label describes a new peer. Use --as NAME --label 'reviewer'.", .{});
        if (self.worktree and self.as == null)
            return fail(arena, diagnostic, error.UnexpectedArgument, "--worktree seats a new peer in its own Git worktree. Use it with --as NAME and --board.", .{});
        if (self.create_config) {
            if (self.explain or self.saved != null or board_options or turn_options or selection_options or self.request.provider != null or
                self.state_dir != null or self.json or self.events != .none)
                return fail(arena, diagnostic, error.UnexpectedArgument, "Run --create-config on its own.", .{});
        } else if (self.explain) {
            if (self.saved != null or board_options or turn_options or self.state_dir != null)
                return fail(arena, diagnostic, error.UnexpectedArgument, "--explain previews a fresh selection. Pass selection options only.", .{});
        } else if (self.as != null and self.to != null) {
            return fail(arena, diagnostic, error.UnexpectedArgument, "Choose either --as NAME or --to NAME, not both.", .{});
        } else if (seated and self.saved != null) {
            return fail(arena, diagnostic, error.UnexpectedArgument, "Use --board B --to NAME for named peers, or --resume ID directly — not both.", .{});
        } else if (self.board != null and !seated) {
            return fail(arena, diagnostic, error.UnexpectedArgument, "--board requires --as NAME or --to NAME on a turn.", .{});
        } else if (self.post_answer != null and !seated) {
            return fail(arena, diagnostic, error.UnexpectedArgument, "--post-answer requires a board turn (--as NAME or --to NAME).", .{});
        } else if (self.saved != null and self.saved.?.action == .close) {
            if (self.closeConflict()) |conflict|
                return fail(arena, diagnostic, error.UnexpectedArgument, "--close takes a session ID and does not take {s}.", .{conflict});
            if (self.prompt) |prompt| switch (prompt) {
                .file => return fail(arena, diagnostic, error.UnexpectedArgument, "--close takes a session ID and does not take --prompt-file.", .{}),
                .stdin => return fail(arena, diagnostic, error.UnexpectedArgument, "--close takes a session ID and does not take '-'.", .{}),
                .text => |text| return fail(arena, diagnostic, error.UnexpectedArgument, "--close takes a session ID and does not take '{f}'.", .{escaped(text, .lower)}),
            };
        } else if (bare_post_answer_word) |word| {
            return fail(arena, diagnostic, error.UnexpectedArgument, "Attach a recipient with --post-answer=PEER PROMPT, or write --post-answer -- PROMPT to send '{f}' as the prompt.", .{escaped(word, .lower)});
        } else if (self.prompt == null and !seated) {
            if (turn_flag != null) return error.MissingPrompt;
            self.home_view = true;
        }
        if (self.detach) {
            if (!seated) return fail(arena, diagnostic, error.UnexpectedArgument, "--detach starts a board turn in the background. Add --as NAME or --to NAME with --board.", .{});
            if (self.prompt != null and self.prompt.? == .stdin)
                return fail(arena, diagnostic, error.UnexpectedArgument, "--detach cannot read the prompt from stdin. Use --prompt-file PATH or pass the prompt as an argument.", .{});
        }
        if (self.auto and (self.to == null or self.prompt != null))
            return fail(arena, diagnostic, error.UnexpectedArgument, "--auto marks a wake by agent board run: --board B --to NAME with no prompt.", .{});
    }

    pub fn layout(self: Options) Layout {
        if (self.board_command != null or self.skill_command != null or self.create_config) return .plain;
        if (self.json) return .json;
        return if (self.schema != null) .answer else .document;
    }

    fn closeConflict(self: Options) ?[]const u8 {
        for ([_]struct { bool, []const u8 }{
            .{ self.request.model != null, "--model" },
            .{ self.request.role != null, "--role" },
            .{ self.request.effort != null, "--effort" },
            .{ self.request.access != null, "--access" },
            .{ self.request.router != null, "--router" },
            .{ self.request.api_key_env != null, "--api-key-env" },
            .{ self.workdir != null, "--workdir" },
            .{ self.schema != null, "--output-schema" },
            .{ self.result_file != null, "--result-file" },
            .{ self.idle_timeout != null, "--idle-timeout" },
            .{ self.harness_args != null, "--harness-args" },
        }) |option| {
            if (option[0]) return option[1];
        }
        return null;
    }

    /// `--steer` and `--interrupt` act on a running turn, so they take a
    /// target and nothing that would configure a turn.
    fn checkControl(self: Options, arena: Allocator, diagnostic: *?[]const u8) !void {
        if (self.steer and self.interrupt)
            return fail(arena, diagnostic, error.UnexpectedArgument, "Choose either --steer or --interrupt, not both.", .{});
        const flag: []const u8 = if (self.steer) "--steer" else "--interrupt";
        const action = if (self.saved) |saved| saved.action else null;
        const conflict: ?[]const u8 = if (action == .fork) "--fork" else if (action == .close) "--close" else for ([_]struct { bool, []const u8 }{
            .{ self.explain, "--explain" },
            .{ self.create_config, "--create-config" },
            .{ self.as != null, "--as" },
            .{ self.post_answer != null, "--post-answer" },
            .{ self.request.model != null, "--model" },
            .{ self.request.role != null, "--role" },
            .{ self.request.effort != null, "--effort" },
            .{ self.request.access != null, "--access" },
            .{ self.request.provider != null, "--provider" },
            .{ self.request.router != null, "--router" },
            .{ self.request.api_key_env != null, "--api-key-env" },
            .{ self.workdir != null, "--workdir" },
            .{ self.schema != null, "--output-schema" },
            .{ self.result_file != null, "--result-file" },
            .{ self.idle_timeout != null, "--idle-timeout" },
            .{ self.harness_args != null, "--harness-args" },
        }) |option| {
            if (option[0]) break option[1];
        } else null;
        if (conflict) |other|
            return fail(arena, diagnostic, error.UnexpectedArgument, "{s} acts on a running turn and does not take {s}.", .{ flag, other });
        if ((self.saved != null) == (self.to != null))
            return fail(arena, diagnostic, error.UnexpectedArgument, "{s} needs one target: --resume ID, or --to NAME with --board.", .{flag});
        if (self.board != null and self.to == null)
            return fail(arena, diagnostic, error.UnexpectedArgument, "--board requires --to NAME with {s}.", .{flag});
        if (self.steer and self.prompt == null) return error.MissingPrompt;
        if (self.interrupt and self.prompt != null)
            return fail(arena, diagnostic, error.UnexpectedArgument, "--interrupt takes no prompt. Use --steer to send text.", .{});
    }

    /// A lone `-` means stdin.
    pub fn looksLikeFlag(arg: []const u8) bool {
        return arg.len >= 2 and arg[0] == '-';
    }
};

test "commands, prompts and option values are told apart" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const Case = struct {
        fn parse(arena: Allocator, argv: []const [:0]const u8) !Options {
            var diagnostic: ?[]const u8 = null;
            var opts: Options = .{};
            try opts.parse(arena, argv, &diagnostic);
            return opts;
        }
    };
    const arena = scratch.allocator();

    const listing = try Case.parse(arena, &.{ "--state-dir", "/tmp/s", "sessions", "--json" });
    try testing.expectEqual(Verb.sessions, listing.verb.?);
    try testing.expect(listing.json and listing.prompt == null);
    try testing.expect(listing.sessions_scope == null);
    try testing.expect((try Case.parse(arena, &.{ "sessions", "--repo" })).sessions_scope.? == .repo);
    try testing.expect((try Case.parse(arena, &.{ "--all", "sessions" })).sessions_scope.? == .all);
    try testing.expectError(error.UnexpectedArgument, Case.parse(arena, &.{ "sessions", "--repo", "--all" }));
    try testing.expectError(error.UnexpectedArgument, Case.parse(arena, &.{ "status", "session_1", "--all" }));
    try testing.expectError(error.UnexpectedArgument, Case.parse(arena, &.{ "--all", "hello" }));
    const inspection = try Case.parse(arena, &.{ "status", "--json", "session_1", "--state-dir=/tmp/s" });
    try testing.expectEqualStrings("session_1", inspection.status_id.?);
    try testing.expectEqualStrings("/tmp/s", inspection.state_dir.?);
    const forced = try Case.parse(arena, &.{ "--json", "--", "sessions" });
    try testing.expect(forced.verb == null);
    try testing.expectEqualStrings("sessions", forced.prompt.?.text);

    const attached = try Case.parse(arena, &.{ "--model=-foo", "--effort", "", "-C=/w", "--events", "--", "live" });
    try testing.expectEqualStrings("-foo", attached.request.model.?);
    try testing.expectEqualStrings("", attached.request.effort.?);
    try testing.expectEqualStrings("/w", attached.workdir.?);
    try testing.expectEqual(EventMode.action, attached.events);
    try testing.expectEqualStrings("live", attached.prompt.?.text);

    const close_json = try Case.parse(arena, &.{ "--close", "session_1", "--json" });
    try testing.expect(close_json.json and close_json.saved.?.action == .close);
    {
        var diag: ?[]const u8 = null;
        try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{ "--close", "session_1", "--model", "sol" }, &diag));
        try testing.expect(std.mem.find(u8, diag.?, "--model") != null);
        try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{ "--close", "session_1", "extra" }, &diag));
        try testing.expect(std.mem.find(u8, diag.?, "extra") != null);
        try testing.expectError(error.InvalidEventsMode, parseForTest(arena, &.{ "--events", "live" }, &diag));
        try testing.expect(std.mem.find(u8, diag.?, "--events=live") != null);
        try testing.expectError(error.InvalidEventsMode, parseForTest(arena, &.{ "--events", "action" }, &diag));
        try testing.expect(std.mem.find(u8, diag.?, "--events=action") != null);
    }
    try testing.expectError(error.MissingOptionValue, Case.parse(arena, &.{ "--model", "--events", "hi" }));
    for ([_][]const [:0]const u8{
        &.{ "--model", "fable", "sessions" },
        &.{ "roles", "--events" },
        &.{ "models", "extra" },
        &.{ "--prompt-file", "p", "hi" },
        &.{ "--prompt-file", "p", "-" },
        &.{ "--explain", "--state-dir", "/tmp/s" },
        &.{ "--json=true", "hi" },
    }) |argv| try testing.expectError(error.UnexpectedArgument, Case.parse(arena, argv));
}

fn skillArg(arena: Allocator, word: []const u8) ![:0]const u8 {
    // Placeholders stand for values: a number where the CLI wants one, else a name.
    if (eql(u8, word, "CURSOR")) return "7";
    for (word) |c| if (!std.ascii.isUpper(c)) return arena.dupeSentinel(u8, word, 0);
    return arena.dupeSentinel(u8, try std.ascii.allocLowerString(arena, word), 0);
}

test "the committed skills are what this CLI generates, and every command in them parses" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    // Regenerate a stale copy with `just zig-skills`.
    try testing.expectEqualStrings(@embedFile("skill-agent-boards-peer"), try skill.render(arena, skill.peer, "agent"));
    try testing.expectEqualStrings(@embedFile("skill-agent-orchestrator"), try skill.render(arena, skill.orchestrator, "agent"));

    var commands: usize = 0;
    for (skill.all) |one| for (one.parts) |part| switch (part) {
        .text => {},
        .command => |example| {
            var argv: std.ArrayList([:0]const u8) = .empty;
            for (example.argv) |word| try argv.append(arena, try skillArg(arena, word));
            // Collab dispatches before the general options parser.
            if (eql(u8, argv.items[0], "collab")) {
                try testing.expect(@import("collab/commands.zig").parseSessionHelp(argv.items[1..]) == true);
                commands += 1;
                continue;
            }
            var diagnostic: ?[]const u8 = null;
            const opts = parseForTest(arena, argv.items, &diagnostic) catch |err| {
                std.debug.print("{s}: {s} does not parse: {t} {?s}\n", .{ one.name, try std.mem.join(arena, " ", example.argv), err, diagnostic });
                return err;
            };
            if (opts.board_command) |board| if (board.usage_error) |usage| {
                std.debug.print("{s}: {s}: {s}\n", .{ one.name, try std.mem.join(arena, " ", example.argv), usage.message });
                return usage.err;
            };
            commands += 1;
        },
    };
    try testing.expect(commands >= 12);
}

test "skill commands parse, and a mistake is kept for the report" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    const status = (try parseForTest(arena, &.{"skill"}, &diagnostic)).skill_command.?;
    try testing.expect(status.verb == .status and status.targets.len == 3 and status.usage_error == null);
    const install = (try parseForTest(arena, &.{ "skill", "install", "--target=codex", "--json" }, &diagnostic)).skill_command.?;
    try testing.expect(install.verb == .install and install.json and install.targets.len == 1 and install.targets[0] == .codex);
    try testing.expectEqual(@as(usize, 3), (try parseForTest(arena, &.{ "skill", "install", "--target", "all" }, &diagnostic)).skill_command.?.targets.len);
    try testing.expectEqualStrings("agent-orchestrator", (try parseForTest(arena, &.{ "skill", "show", "agent-orchestrator" }, &diagnostic)).skill_command.?.name.?);
    try testing.expectEqual(SkillVerb.help, (try parseForTest(arena, &.{ "skill", "install", "--help" }, &diagnostic)).skill_command.?.verb);
    for ([_][]const [:0]const u8{
        &.{ "skill", "install", "--target", "cursor" },
        &.{ "skill", "install", "--target" },
        &.{ "skill", "remove" },
        &.{ "skill", "show" },
        &.{ "skill", "show", "nope" },
        &.{ "skill", "show", "agent-boards-peer", "--target", "codex" },
        &.{ "skill", "install", "extra" },
        &.{ "skill", "--force" },
    }) |argv| try testing.expect((try parseForTest(arena, argv, &diagnostic)).skill_command.?.usage_error != null);
    try testing.expectEqualStrings("skill", (try parseForTest(arena, &.{ "--", "skill" }, &diagnostic)).prompt.?.text);
}

pub fn parseForTest(arena: Allocator, argv: []const [:0]const u8, diagnostic: *?[]const u8) !Options {
    diagnostic.* = null;
    var opts: Options = .{};
    try opts.parse(arena, argv, diagnostic);
    return opts;
}

test "near-miss command words require an explicit prompt separator" {
    const testing = std.testing;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    for ([_][2][:0]const u8{
        .{ "session", "sessions" }, .{ "sesions", "sessions" }, .{ "sessinos", "sessions" },
        .{ "model", "models" },     .{ "role", "roles" },       .{ "boards", "board" },
        .{ "stat", "status" },      .{ "stauts", "status" },
    }) |case| {
        try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{case[0]}, &diagnostic));
        try testing.expectEqual(Status.usage, statusOf(error.UnexpectedArgument));
        const suggestion = try std.fmt.allocPrint(arena, "Use 'agent {s}' for the command, or 'agent -- {s}'", .{ case[1], case[0] });
        try testing.expect(std.mem.startsWith(u8, diagnostic.?, suggestion));
        try testing.expectEqualStrings(case[0], (try parseForTest(arena, &.{ "--", case[0] }, &diagnostic)).prompt.?.text);
    }
    for ([_][:0]const u8{ "Summarize", "session log", "model?" }) |prompt|
        try testing.expectEqualStrings(prompt, (try parseForTest(arena, &.{prompt}, &diagnostic)).prompt.?.text);
    try testing.expectEqual(Verb.sessions, (try parseForTest(arena, &.{"sessions"}, &diagnostic)).verb.?);
}

test "sessions and status have focused help and global help still works" {
    const testing = std.testing;
    var scratch: std.heap.ArenaAllocator = .init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;
    for ([_]struct { []const [:0]const u8, []const u8, []const u8 }{
        .{ &.{ "sessions", "--help" }, "Usage: agent sessions", "--repo" },
        .{ &.{ "status", "-h" }, "Usage: agent status ID", "latest answer" },
    }) |case| {
        const opts = try parseForTest(arena, case[0], &diagnostic);
        try testing.expect(opts.info.? == .help);
        const page = commandHelp(opts.verb);
        try testing.expect(std.mem.startsWith(u8, page, case[1]));
        try testing.expect(std.mem.find(u8, page, case[2]) != null);
        try testing.expect(std.mem.find(u8, page, "--post-answer") == null);
    }
    try testing.expectEqualStrings(help, commandHelp((try parseForTest(arena, &.{"--help"}, &diagnostic)).verb));
}

test "runner options distinguish starting from stopping and require a named council" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const start = try BoardCommand.parseCaptured(arena, &.{ "run", "--notify", "@lead", "--check-in", "2m", "--council", "qa,@lead,qa", "--detach" });
    try std.testing.expect(start.detach);
    try std.testing.expectEqualStrings("lead", start.notify.?);
    try std.testing.expectEqualStrings("qa,lead", start.council.?);
    try std.testing.expectEqual(120, start.check_in.?.toSeconds());
    const stop = try BoardCommand.parseCaptured(arena, &.{ "run", "--stop", "--drain" });
    try std.testing.expect(stop.stop and stop.drain);
    for ([_][]const [:0]const u8{
        &.{ "run", "--drain" },
        &.{ "run", "--stop", "--detach" },
        &.{ "run", "--stop", "--max-turns", "5" },
        &.{ "run", "--notify", "all" },
        &.{ "run", "--check-in", "5m" },
        &.{ "run", "--council", "qa" },
        &.{ "run", "--check-in", "1m", "--council", "qa,all" },
    }) |args| try std.testing.expect((try BoardCommand.parseCaptured(arena, args)).usage_error != null);
}

test "steer and interrupt take one target and no turn options" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;

    const steer = try parseForTest(arena, &.{ "--state-dir", "/s", "--resume", "session_1", "--steer", "--json", "go left" }, &diagnostic);
    try testing.expect(steer.steer and !steer.interrupt and steer.json);
    try testing.expectEqualStrings("go left", steer.prompt.?.text);
    // The flag takes no value, so the next word is the prompt.
    const word = try parseForTest(arena, &.{ "--to", "amy", "--board", "b", "--steer", "sessions-are-text" }, &diagnostic);
    try testing.expectEqualStrings("sessions-are-text", word.prompt.?.text);
    try testing.expect((try parseForTest(arena, &.{ "--to", "amy", "--steer", "-" }, &diagnostic)).prompt.? == .stdin);
    try testing.expect((try parseForTest(arena, &.{ "--to", "amy", "--steer", "--prompt-file", "p" }, &diagnostic)).prompt.? == .file);
    try testing.expectEqualStrings("--x", (try parseForTest(arena, &.{ "--to", "amy", "--steer", "--", "--x" }, &diagnostic)).prompt.?.text);
    try testing.expect((try parseForTest(arena, &.{ "--resume", "session_1", "--interrupt" }, &diagnostic)).interrupt);
    try testing.expect((try parseForTest(arena, &.{ "--board", "b", "--to", "amy", "--interrupt", "--json" }, &diagnostic)).interrupt);
    try testing.expectEqualStrings("--color never", (try parseForTest(arena, &.{ "--harness-args=--color never", "hi" }, &diagnostic)).harness_args.?);

    try testing.expectError(error.MissingPrompt, parseForTest(arena, &.{ "--resume", "session_1", "--steer" }, &diagnostic));
    try testing.expectError(error.MissingOptionValue, parseForTest(arena, &.{ "--harness-args", "--color", "hi" }, &diagnostic));

    for ([_][]const [:0]const u8{
        &.{ "--steer", "hi" },
        &.{"--interrupt"},
        &.{ "--resume", "session_1", "--steer", "--interrupt", "hi" },
        &.{ "--resume", "session_1", "--to", "amy", "--interrupt" },
        &.{ "--resume", "session_1", "--board", "b", "--interrupt" },
        &.{ "--resume", "session_1", "--interrupt", "hi" },
        &.{ "--resume", "session_1", "--interrupt", "--prompt-file", "p" },
        &.{ "--resume", "session_1", "--steer=yes", "hi" },
        &.{ "--resume", "session_1", "--interrupt=now" },
        &.{ "--fork", "session_1", "--steer", "hi" },
        &.{ "--close", "session_1", "--interrupt" },
        &.{ "--as", "amy", "--steer", "hi" },
        &.{ "--to", "amy", "--post-answer", "--steer", "hi" },
        &.{ "--explain", "--interrupt" },
        &.{ "--create-config", "--interrupt" },
        &.{ "--steer", "sessions" },
        &.{ "--interrupt", "board", "list" },
        &.{ "--explain", "--harness-args=x" },
        &.{ "--create-config", "--harness-args=x" },
        &.{ "--close", "session_1", "--harness-args=x" },
        &.{ "roles", "--harness-args=x" },
        &.{ "--close", "session_1", "--router=r" },
        &.{ "--create-config", "--api-key-env=K" },
        &.{ "models", "--router=r" },
    }) |argv| {
        try testing.expectError(error.UnexpectedArgument, parseForTest(arena, argv, &diagnostic));
        try testing.expect(diagnostic != null);
    }
    for ([_][:0]const u8{
        "--model=m",         "--role=r",         "--effort=low",    "--access=full",
        "--provider=agy",    "--workdir=/w",     "--result-file=r", "--output-schema={}",
        "--idle-timeout=1m", "--harness-args=x", "--router=r",      "--api-key-env=K",
    }) |option| {
        for ([_][]const [:0]const u8{
            &.{ "--resume", "session_1", option, "--interrupt" },
            &.{ "--to", "amy", option, "--steer", "hi" },
        }) |argv| try testing.expectError(error.UnexpectedArgument, parseForTest(arena, argv, &diagnostic));
    }
}
