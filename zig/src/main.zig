const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Codec = agent.codec.Codec;
const eql = std.mem.eql;
const escaped = std.ascii.hexEscape;

const version = "agent 0.1.0-dev (zig)\n";
const help =
    \\Run one Codex or Claude Code turn and keep the session for later.
    \\
    \\Usage: agent [options] PROMPT        PROMPT, or - to read stdin
    \\       agent [options] -- PROMPT     A prompt that starts with - or names a command
    \\       agent [options] --prompt-file PATH
    \\       agent --resume ID | --fork ID [options] PROMPT
    \\       agent --close ID
    \\       agent --explain [selection options]
    \\       agent --create-config
    \\
    \\Discovery (accepts --state-dir and --json):
    \\  sessions              List saved sessions
    \\  inspect ID            Show one session and its latest run
    \\  models                List catalog families, versions and pins
    \\  roles                 List roles from ~/.agent/config.json
    \\
    \\Selection:
    \\  --model NAME          Family (fable, sol), version (fable-5.2) or native ID
    \\  --provider NAME       codex or claude
    \\  --role NAME           Role from ~/.agent/config.json
    \\  --effort LEVEL        codex:  none minimal low medium high xhigh max
    \\                        claude: low medium high xhigh max
    \\                        "" uses the provider default
    \\  --access LEVEL        full (default), read-only, or workspace (Codex only)
    \\                        Chosen again on every turn, including --resume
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
    \\  --fork ID             Branch a Claude session
    \\  --close ID            Retire a session and exit
    \\  --state-dir DIR       State root (default AGENT_STATE_DIR, then ~/.agent)
    \\
    \\Output:
    \\  --json                Print one JSON object on stdout. Its output field is
    \\                        always a string, even with --output-schema
    \\  --result-file PATH    Also write the exact stdout content to PATH
    \\  --events[=action]     Write JSONL to stderr: completed text, tools and steps
    \\  --events=live         Add previews. Append part_delta by step and index, then
    \\                        replace them with the completed text, reasoning or
    \\                        tool_started.input_json
    \\  -h, --help            Print this help
    \\  -v, --version         Print the version
    \\
    \\Every value option also accepts --flag=VALUE, which allows a leading -.
    \\Stdout carries only the result. Stderr carries progress, paths and errors.
    \\The exit status is 0 on success and 1 on failure.
    \\
    \\Model order: --model, role, --provider default, caller default, global default.
    \\AGENT_CALLER (claude, codex, agy, pi, shell) names the caller. Otherwise it is
    \\detected from Claude, Codex or ANTIGRAVITY_AGENT markers.
    \\
    \\Examples:
    \\  agent --model fable --access read-only 'Find the entry point.'
    \\  agent --model sol --events --json 'Fix the failing test.' 2>events.jsonl
    \\  agent --resume session_... --access read-only 'What calls it?'
    \\  git diff | agent --model fable --access read-only -
    \\
;

const store = @import("store.zig");
const Provider = store.Provider;

const Config = @import("config.zig");
const Catalog = @import("catalog.zig");
const selection_cli = @import("selection.zig");
const inspect = @import("inspect.zig");

test {
    _ = selection_cli;
    _ = Catalog;
    _ = Config;
    _ = inspect;
}

pub const EventMode = enum { none, action, live };
pub const Tier = enum { action, live, debug };

/// The JSONL contract shared by stderr and the private `events.jsonl`.
pub const CliEvent = union(enum) {
    run_started: struct {
        session_id: []const u8,
        run_id: []const u8,
        session_path: []const u8,
        run_path: []const u8,
        events_path: []const u8,
        access: agent.Access,
        resume_command: []const u8,
    },
    session_bound: struct { session_id: []const u8, native_id: []const u8 },
    run_finished: struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        ok: bool,
        diagnostic: ?[]const u8 = null,
        usage: agent.Usage = .{},
        resumable: bool,
        /// Present only when the session is resumable.
        resume_command: ?[]const u8 = null,
        access: agent.Access,
    },
    session_closed: struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        session_id: []const u8,
        release: store.Release,
        warning: ?[]const u8 = null,
    },
    step_started: @FieldType(agent.Event, "step_started"),
    part_started: @FieldType(agent.Event, "part_started"),
    part_delta: @FieldType(agent.Event, "part_delta"),
    step_streamed: @FieldType(agent.Event, "step_streamed"),
    text: agent.Text,
    reasoning: agent.Text,
    tool_started: agent.ToolCall,
    tool_finished: struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        id: []const u8,
        ok: bool,
        exit_code: ?i32 = null,
        output: []const u8,
        /// Size of the complete output, which can exceed `output` on stderr.
        output_bytes: u64,
        truncated: bool,
        parent: ?[]const u8 = null,
    },
    file_change: @FieldType(agent.Event, "file_change"),
    diagnostic: @FieldType(agent.Event, "diagnostic"),
    raw_native: @FieldType(agent.Event, "raw_native"),
    step_ended: @FieldType(agent.Event, "step_ended"),

    /// Complete and untruncated. Slices stay borrowed from `event`.
    fn from(event: agent.Event, session_id: []const u8) CliEvent {
        return switch (event) {
            .session_bound => |bound| .{ .session_bound = .{ .session_id = session_id, .native_id = bound.native_id } },
            .tool_finished => |result| .{ .tool_finished = .{
                .id = result.id,
                .ok = result.ok,
                .exit_code = result.exit_code,
                .output = result.output,
                .output_bytes = result.output.len,
                .truncated = false,
                .parent = result.parent,
            } },
            inline else => |payload, tag| @unionInit(CliEvent, @tagName(tag), payload),
        };
    }
};

pub fn tier(tag: std.meta.Tag(CliEvent)) Tier {
    return switch (tag) {
        .run_started,
        .session_bound,
        .run_finished,
        .session_closed,
        .step_started,
        .text,
        .reasoning,
        .tool_started,
        .tool_finished,
        .file_change,
        .diagnostic,
        .step_ended,
        => .action,
        .part_started, .part_delta, .step_streamed => .live,
        .raw_native => .debug,
    };
}

test "every CLI event encodes and has a tier" {
    _ = Codec(CliEvent);
    for (std.enums.values(std.meta.Tag(CliEvent))) |tag| {
        const expected: Tier = switch (tag) {
            .part_started, .part_delta, .step_streamed => .live,
            .raw_native => .debug,
            else => .action,
        };
        try std.testing.expectEqual(expected, tier(tag));
    }
}

/// The `--json` envelope. `output` stays a string even for structured answers.
const RunResult = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    session_id: []const u8,
    run_id: []const u8,
    provider: store.Provider,
    transport: std.meta.Tag(agent.AgentHarness),
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    access: agent.Access,
    output: []const u8,
    usage: agent.Usage = .{},
    resumable: bool,
    resume_command: ?[]const u8 = null,
};

test "a run result omits absent fields and keeps structured output a string" {
    var out: Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try Codec(RunResult).encode(&out.writer, .{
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

const stderr_tail_bytes = 2048;

/// The end of valid UTF-8 `bytes`, starting on a codepoint boundary.
fn tailUtf8(bytes: []const u8, max_bytes: usize) struct { slice: []const u8, truncated: bool } {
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
            try Codec(CliEvent).encode(&out.writer, .{ .tool_finished = .{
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
/// access afresh, so the command repeats any restriction.
fn command(arena: Allocator, executable: []const u8, state: []const u8, verb: []const u8, id: []const u8, access: ?agent.Access) ![]const u8 {
    const escaped_executable = try std.mem.replaceOwned(u8, arena, executable, "'", "'\\''");
    const escaped_state = try std.mem.replaceOwned(u8, arena, state, "'", "'\\''");
    const base = try std.fmt.allocPrint(arena, "'{s}' --state-dir '{s}' --{s} {s}", .{ escaped_executable, escaped_state, verb, id });
    const level = access orelse return base;
    if (level == .full) return base;
    return std.fmt.allocPrint(arena, "{s} --access {t}", .{ base, level });
}

test "session handoff quotes paths and repeats restricted access" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const base = "'/opt/team'\\''s tools/agent' --state-dir '/var/team'\\''s state' --resume session_0123456789abcdef";
    for ([_]struct { ?agent.Access, []const u8 }{
        .{ null, base },
        .{ .full, base },
        .{ .@"read-only", base ++ " --access read-only" },
        .{ .workspace, base ++ " --access workspace" },
    }) |case| {
        const actual = try command(arena, "/opt/team's tools/agent", "/var/team's state", "resume", "session_0123456789abcdef", case[0]);
        try std.testing.expectEqualStrings(case[1], actual);
    }
}

const Output = struct {
    events: EventMode = .none,
    /// A `run_finished` event already carried the failure.
    reported: bool = false,
    writer: *Io.Writer,

    fn emit(self: Output, event: CliEvent) !void {
        switch (self.events) {
            .none => {
                if (event != .diagnostic) return;
                try self.writer.print("{s}\n", .{event.diagnostic.message});
                return self.writer.flush();
            },
            .action => if (tier(event) != .action) return,
            .live => if (tier(event) == .debug) return,
        }
        switch (event) {
            .reasoning => |reasoning| if (reasoning.text.len == 0) return,
            .tool_finished => |result| {
                const tail = tailUtf8(result.output, stderr_tail_bytes);
                var shown = result;
                shown.output = tail.slice;
                shown.truncated = tail.truncated;
                return store.line(self.writer, CliEvent{ .tool_finished = shown });
            },
            else => {},
        }
        return store.line(self.writer, event);
    }

    fn announce(self: Output, arena: Allocator, root: []const u8, r: store.Run, resume_command: []const u8) !void {
        const base = try std.fs.path.join(arena, &.{ root, r.session_id });
        const dir = try std.fs.path.join(arena, &.{ base, "runs", r.id });
        const session_path = try std.fs.path.join(arena, &.{ base, "session.json" });
        const run_path = try std.fs.path.join(arena, &.{ dir, "run.json" });
        const events_path = try std.fs.path.join(arena, &.{ dir, "events.jsonl" });
        if (self.events != .none) return self.emit(.{ .run_started = .{
            .session_id = r.session_id,
            .run_id = r.id,
            .session_path = session_path,
            .run_path = run_path,
            .events_path = events_path,
            .access = r.access,
            .resume_command = resume_command,
        } });
        try self.writer.print("Session {s}  {s}\nRun {s}  {s}\nEvents {s}\n", .{ r.session_id, session_path, r.id, run_path, events_path });
        try self.writer.flush();
    }

    /// `resume_command` is null when the session cannot take another turn, and
    /// `diagnostic` is null on success.
    fn finished(self: Output, r: store.Run, resume_command: ?[]const u8, diagnostic: ?[]const u8) !void {
        if (self.events != .none) return self.emit(.{ .run_finished = .{
            .ok = diagnostic == null,
            .diagnostic = diagnostic,
            .usage = r.usage,
            .resumable = resume_command != null,
            .resume_command = resume_command,
            .access = r.access,
        } });
        try self.writer.print("Resume with {s}\n", .{resume_command orelse return});
        try self.writer.flush();
    }

    fn closed(self: Output, s: store.Session) !void {
        const warning: ?[]const u8 = if (s.release == .unconfirmed) "Native release unconfirmed. Prior work may still be running." else null;
        if (self.events != .none) return self.emit(.{ .session_closed = .{ .session_id = s.id, .release = s.release, .warning = warning } });
        try self.writer.print("Closed {s} ({t})\n", .{ s.id, s.release });
        if (warning) |message| try self.writer.print("{s}\n", .{message});
        try self.writer.flush();
    }
};

test "stderr tiers filter events and shorten only tool output" {
    const testing = std.testing;
    const long: [stderr_tail_bytes + 10]u8 = @splat('x');
    const events = [_]agent.Event{
        .{ .part_delta = .{ .step = 1, .index = 0, .kind = .text, .delta = "h" } },
        .{ .reasoning = .{ .text = "" } },
        .{ .raw_native = .{ .json = "{}" } },
        .{ .diagnostic = .{ .message = "refused", .failure = true } },
        .{ .tool_finished = .{ .id = "t", .ok = true, .output = &long } },
    };
    for ([_]struct { EventMode, usize }{ .{ .none, 1 }, .{ .action, 2 }, .{ .live, 3 } }) |case| {
        var out: Io.Writer.Allocating = .init(testing.allocator);
        defer out.deinit();
        const output: Output = .{ .events = case[0], .writer = &out.writer };
        for (events) |event| {
            const full: CliEvent = .from(event, "session_1");
            if (full == .tool_finished) try testing.expectEqual(long.len, full.tool_finished.output.len);
            try output.emit(full);
        }
        const text = out.written();
        try testing.expectEqual(case[1], std.mem.countScalar(u8, text, '\n'));
        if (case[0] == .none) {
            try testing.expectEqualStrings("refused\n", text);
            continue;
        }
        for ([_][]const u8{ "\"failure\":true", "\"output_bytes\":2058", "\"truncated\":true" }) |field| {
            try testing.expect(std.mem.find(u8, text, field) != null);
        }
    }
}

const Sink = struct {
    output: Output,
    attempt: *store.Attempt,
    arena: Allocator,
    log: ?*Io.Writer,
    parent: ?store.Owner = null,
    failures: std.ArrayList([]const u8) = .empty,

    fn releaseParent(self: *Sink) void {
        if (self.parent) |parent| parent.deinit();
        self.parent = null;
    }

    fn warn(self: *Sink) void {
        self.log = null;
        self.attempt.run.storage_warning = true;
        self.output.emit(.{ .diagnostic = .{ .message = "Incomplete events.jsonl. See run.json for the outcome." } }) catch {};
    }

    pub fn onEvent(self: *Sink, event: agent.Event) !void {
        switch (event) {
            .session_bound => |bound| {
                try self.attempt.bind(bound.native_id);
                self.releaseParent();
            },
            .step_ended => |step| if (step.session_total != null) {
                self.attempt.run.usage = .{ .turn = step.turn, .session_total = step.session_total };
            },
            .diagnostic => |d| if (d.failure and d.message.len != 0) {
                // A diagnostic borrows the provider's line buffer. Keep a
                // copy until we know whether this run ended in failure.
                for (self.failures.items) |message| {
                    if (eql(u8, message, d.message)) break;
                } else {
                    try self.failures.append(self.arena, try self.arena.dupe(u8, d.message));
                }
            },
            else => {},
        }
        const full: CliEvent = .from(event, self.attempt.run.session_id);
        if (self.log) |writer| store.line(writer, full) catch self.warn();
        try self.output.emit(full);
    }
};

fn duration(value: []const u8) !Io.Duration {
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

fn parseEventsArg(arg: []const u8) error{InvalidEventsMode}!EventMode {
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
fn validateJson(gpa: Allocator, bytes: []const u8) !bool {
    return std.json.validate(gpa, bytes);
}

test "a schema must be one JSON document" {
    const gpa = std.testing.allocator;
    try std.testing.expect(try validateJson(gpa, "{\"type\":\"object\"}\n"));
    for ([_][]const u8{ "", "{", "{type:1}", "{} {}", "{}x" }) |bytes| {
        try std.testing.expect(!try validateJson(gpa, bytes));
    }
}

const Verb = enum { sessions, inspect, models, roles };

const Switch = enum { @"--json", @"--explain", @"--create-config" };

const ValueOption = enum {
    @"--provider",
    @"--resume",
    @"--fork",
    @"--close",
    @"--state-dir",
    @"--model",
    @"--role",
    @"--effort",
    @"--access",
    @"--idle-timeout",
    @"--output-schema",
    @"--prompt-file",
    @"--result-file",
    @"--workdir",
    @"-C",
};

/// The parsed command line. Strings borrow from argv.
const Options = struct {
    request: selection_cli.Request = .{},
    events: EventMode = .none,
    info: ?enum { help, version } = null,
    verb: ?Verb = null,
    inspect_id: ?[]const u8 = null,
    saved: ?struct { action: enum { @"resume", fork, close }, id: []const u8 } = null,
    prompt: ?union(enum) { text: []const u8, stdin, file: []const u8 } = null,
    idle_timeout: ?Io.Duration = null,
    schema: ?[]const u8 = null,
    result_file: ?[]const u8 = null,
    workdir: ?[]const u8 = null,
    state_dir: ?[]const u8 = null,
    json: bool = false,
    explain: bool = false,
    create_config: bool = false,

    /// Leaves `events` set even on failure, so errors follow the requested format.
    fn parse(self: *Options, arena: Allocator, argv: []const [:0]const u8, diagnostic: *?[]const u8) !void {
        // The first option that a discovery command cannot take.
        var turn_flag: ?[]const u8 = null;
        var i: usize = 0;
        while (i < argv.len) {
            const arg = argv[i];
            i += 1;
            if (eql(u8, arg, "-h") or eql(u8, arg, "--help")) {
                self.info = .help;
                return;
            }
            if (eql(u8, arg, "-v") or eql(u8, arg, "--version")) {
                self.info = .version;
                return;
            }
            const separator = eql(u8, arg, "--");
            if (separator or !looksLikeFlag(arg)) {
                if (self.verb) |verb| {
                    if (verb != .inspect or self.inspect_id != null or separator)
                        return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after {t}. To send a prompt, use agent -- PROMPT.", .{ escaped(arg, .lower), verb });
                    self.inspect_id = arg;
                    continue;
                }
                if (!separator) if (std.meta.stringToEnum(Verb, arg)) |verb| {
                    self.verb = verb;
                    continue;
                };
                if (self.prompt != null)
                    return fail(arena, diagnostic, error.UnexpectedArgument, "Pass either --prompt-file or a prompt argument.", .{});
                if (separator) {
                    if (i == argv.len) return error.MissingPrompt;
                    self.prompt = .{ .text = argv[i] };
                    i += 1;
                } else self.prompt = if (eql(u8, arg, "-")) .stdin else .{ .text = arg };
                if (i < argv.len) return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after the prompt. Quote a multiword prompt and put options before it.", .{escaped(argv[i], .lower)});
                break;
            }

            const name: []const u8, const attached: ?[]const u8 = if (std.mem.cutScalar(u8, arg, '=')) |pair| .{ pair[0], pair[1] } else .{ arg, null };
            const global = eql(u8, name, "--state-dir") or eql(u8, name, "--json");
            if (!global and turn_flag == null) turn_flag = name;
            if (eql(u8, name, "--events")) {
                self.events = parseEventsArg(arg) catch |err|
                    return fail(arena, diagnostic, err, "Invalid --events mode '{f}'. Choose --events, --events=action, or --events=live.", .{escaped(attached orelse "", .lower)});
                continue;
            }
            if (std.meta.stringToEnum(Switch, name)) |flag| {
                if (attached != null) return fail(arena, diagnostic, error.UnexpectedArgument, "{t} does not take a value.", .{flag});
                switch (flag) {
                    .@"--json" => self.json = true,
                    .@"--explain" => self.explain = true,
                    .@"--create-config" => self.create_config = true,
                }
                continue;
            }
            const option = std.meta.stringToEnum(ValueOption, name) orelse
                return fail(arena, diagnostic, error.UnknownOption, "Unknown option '{f}'. See --help, or put -- before a prompt that starts with a hyphen.", .{escaped(name, .lower)});
            const value: []const u8 = attached orelse value: {
                if (i == argv.len or looksLikeFlag(argv[i]))
                    return fail(arena, diagnostic, error.MissingOptionValue, "{t} requires a value. Use {t}=VALUE for a value that starts with a hyphen.", .{ option, option });
                i += 1;
                break :value argv[i - 1];
            };
            switch (option) {
                .@"--provider" => self.request.provider = std.meta.stringToEnum(Catalog.Route, value) orelse
                    return fail(arena, diagnostic, error.UnknownProvider, "Unknown provider '{f}'. Choose codex or claude.", .{escaped(value, .lower)}),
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
                .@"--role" => self.request.role = value,
                .@"--effort" => self.request.effort = value,
                .@"--access" => self.request.access = std.meta.stringToEnum(agent.Access, value) orelse
                    return fail(arena, diagnostic, error.InvalidAccess, "Unknown access level '{f}'. Choose full, workspace (Codex only) or read-only.", .{escaped(value, .lower)}),
                .@"--idle-timeout" => self.idle_timeout = duration(value) catch |err|
                    return fail(arena, diagnostic, err, "Invalid --idle-timeout '{f}'. Use a positive whole number of seconds, minutes or hours, such as 10m.", .{escaped(value, .lower)}),
                .@"--output-schema" => self.schema = value,
                .@"--prompt-file" => self.prompt = .{ .file = value },
                .@"--result-file" => self.result_file = value,
                .@"--workdir", .@"-C" => self.workdir = value,
            }
        }

        if (self.verb) |verb| {
            if (turn_flag) |flag| return fail(arena, diagnostic, error.UnexpectedArgument, "{t} accepts only --state-dir and --json, not {s}. To send it as a prompt, use -- {t}.", .{ verb, flag, verb });
            if (verb == .inspect and self.inspect_id == null)
                return fail(arena, diagnostic, error.MissingSessionId, "inspect requires a session ID. Run agent sessions to list them.", .{});
            return;
        }
        const turn_options = self.prompt != null or self.idle_timeout != null or self.schema != null or
            self.result_file != null or self.workdir != null;
        const selection_options = self.request.model != null or self.request.role != null or
            self.request.effort != null or self.request.access != null;
        if (self.create_config) {
            if (self.explain or self.saved != null or turn_options or selection_options or self.request.provider != null or
                self.state_dir != null or self.json or self.events != .none)
                return fail(arena, diagnostic, error.UnexpectedArgument, "Run --create-config on its own.", .{});
        } else if (self.explain) {
            if (self.saved != null or turn_options or self.state_dir != null)
                return fail(arena, diagnostic, error.UnexpectedArgument, "--explain previews a fresh selection. Pass selection options only.", .{});
        } else if (self.saved != null and self.saved.?.action == .close) {
            if (turn_options or selection_options or self.json)
                return fail(arena, diagnostic, error.UnexpectedArgument, "--close takes a session ID. Omit the prompt and turn options.", .{});
        } else if (self.prompt == null) return error.MissingPrompt;
    }

    /// A lone `-` means stdin.
    fn looksLikeFlag(arg: []const u8) bool {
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
    const inspection = try Case.parse(arena, &.{ "inspect", "--json", "session_1", "--state-dir=/tmp/s" });
    try testing.expectEqualStrings("session_1", inspection.inspect_id.?);
    try testing.expectEqualStrings("/tmp/s", inspection.state_dir.?);
    const forced = try Case.parse(arena, &.{ "--json", "--", "sessions" });
    try testing.expect(forced.verb == null);
    try testing.expectEqualStrings("sessions", forced.prompt.?.text);

    const attached = try Case.parse(arena, &.{ "--model=-foo", "--effort", "", "-C=/w", "--events", "live" });
    try testing.expectEqualStrings("-foo", attached.request.model.?);
    try testing.expectEqualStrings("", attached.request.effort.?);
    try testing.expectEqualStrings("/w", attached.workdir.?);
    try testing.expectEqual(EventMode.action, attached.events);
    try testing.expectEqualStrings("live", attached.prompt.?.text);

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

fn fail(arena: Allocator, diagnostic: *?[]const u8, err: anytype, comptime fmt: []const u8, args: anytype) (@TypeOf(err) || Allocator.Error) {
    diagnostic.* = try std.fmt.allocPrint(arena, fmt, args);
    return err;
}

/// What went wrong and what to do about it. A specific `diagnostic` wins, with
/// the available choices added where it lacks them.
fn explainError(arena: Allocator, diagnostic: ?[]const u8, err: anyerror) []const u8 {
    const hint: ?[]const u8 = switch (err) {
        error.InvalidEffort => "Codex accepts none, minimal, low, medium, high, xhigh or max. Claude accepts low, medium, high, xhigh or max.",
        error.UnknownModel => "Run agent models to list families and versions.",
        error.MissingRole => "Run agent roles to list configured roles.",
        else => null,
    };
    if (diagnostic) |message| {
        const advice = hint orelse return message;
        return std.fmt.allocPrint(arena, "{s}. {s}", .{ std.mem.trimEnd(u8, message, "."), advice }) catch message;
    }
    return hint orelse switch (err) {
        error.MissingPrompt => "Supply a quoted prompt, --prompt-file PATH, or - to read it from stdin.",
        error.MissingHome => "Set HOME to locate ~/.agent/config.json and the default state directory.",
        error.InvalidStateDir => "Supply a nonempty --state-dir or AGENT_STATE_DIR.",
        error.InvalidDuration => "Use a positive whole number of seconds, minutes or hours, such as 10m.",
        error.InvalidAccess => "Choose --access full, workspace (Codex only) or read-only.",
        error.UnknownProvider => "Choose --provider codex or claude.",
        error.CodexForkUnsupported => "--fork is available for Claude sessions. Start a new Codex session or use --resume.",
        error.SessionClosed => "This session is closed. Start a new one.",
        error.SessionClosing => "This session is being closed. Run --close again to finish retiring it.",
        error.SessionBusy => "Another process is using this session. Wait for its turn to finish, then retry.",
        error.SessionPending => "An earlier run in this session is unresolved. Read it with agent inspect ID, then retire the session with --close ID.",
        error.SessionNotFound, error.FileNotFound => "No such session or file. Run agent sessions to list sessions, and check --state-dir.",
        error.InvalidSessionId => "Use the session_... ID printed by agent. Run agent sessions to list them.",
        error.InvalidSession, error.InvalidRunId, error.InvalidThreadId => "The saved session record is damaged or from another version. Start a new session.",
        error.MissingBinding => "The provider never confirmed this session, so there is nothing to continue. Start a new one.",
        error.ProviderConflict => "--provider differs from the session's provider. Omit it to use the saved one.",
        error.ProviderHomeConflict => "The provider home differs from the one that created this session. Restore CODEX_HOME or CLAUDE_CONFIG_DIR.",
        error.ProviderLaunchFailed => "The provider did not start. Install codex or claude, sign in and check PATH.",
        error.CodexFailed => "Codex ended the turn with an error. Its messages precede this one and are saved in run.json.",
        error.ClaudeFailed => "Claude ended the turn with an error. Its messages precede this one and are saved in run.json.",
        error.MissingStructuredOutput => "Claude finished without the structured output that --output-schema requires. Simplify the schema or restate the request, then retry.",
        error.ProviderTerminated => "The provider stopped before finishing the turn. Its outcome is unknown, so retire this session with --close and start another.",
        error.IncompleteTurn, error.MissingAnswer => "The provider exited without a complete answer. Read events.jsonl, then retire this session with --close and start another.",
        error.MissingThread, error.UnexpectedThread, error.UnexpectedTurn => "The provider sent an unexpected event sequence. Check that its CLI version is supported and read events.jsonl.",
        error.IdleTimeout => "The provider was silent for the whole --idle-timeout and was stopped. Its outcome is unknown. Retire this session with --close, and allow more time on the next one.",
        error.Canceled, error.Cancelled => "The turn was canceled and the local provider stopped. Its outcome is unknown, so retire this session with --close before starting another.",
        error.WriteFailed, error.BrokenPipe => "Could not write output. The reader may have closed the pipe, or the disk may be full.",
        error.ReadFailed => "Could not read the input stream.",
        error.AccessDenied, error.PermissionDenied => "Permission denied. Check access to the state directory and provider home.",
        error.NoSpaceLeft => "The disk is full. Free some space and retry.",
        error.OutOfMemory => "Out of memory.",
        else => std.fmt.allocPrint(arena, "Unexpected failure ({s}). If a run started, its run.json and events.jsonl have the details.", .{@errorName(err)}) catch "Out of memory.",
    };
}

test "errors keep their specific message and gain the available choices" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try std.testing.expectEqualStrings("specific", explainError(arena, "specific", error.SessionBusy));
    try std.testing.expectEqualStrings(
        "--model: unknown model 'x'. Run agent models to list families and versions.",
        explainError(arena, "--model: unknown model 'x'.", error.UnknownModel),
    );
}

pub fn main(init: std.process.Init) u8 {
    var buffer: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(init.io, &buffer);
    var output: Output = .{ .writer = &stderr.interface };
    var diagnostic: ?[]const u8 = null;
    run(init, &output, &diagnostic) catch |err| {
        if (output.reported) return 1;
        const message = explainError(init.arena.allocator(), diagnostic, err);
        output.emit(.{ .diagnostic = .{ .message = message, .failure = true } }) catch {};
        return 1;
    };
    return 0;
}

fn canonicalDir(io: Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    return dir.realPathFileAlloc(io, ".", arena);
}

/// Resolve a directory that may not exist yet. The filesystem resolves the
/// deepest existing ancestor, including any `..` that follows a symlink. Only
/// the missing remainder is resolved lexically.
fn resolvePath(io: Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    var ancestor: ?[]const u8 = path;
    while (ancestor) |prefix| : (ancestor = std.fs.path.dirname(prefix)) {
        const real = canonicalDir(io, arena, prefix) catch |err| switch (err) {
            error.FileNotFound, error.NotDir => continue,
            else => return err,
        };
        const missing = std.mem.trimStart(u8, path[prefix.len..], std.fs.path.sep_str);
        return std.fs.path.resolveAlloc(arena, &.{ real, missing });
    }
    return std.fs.path.resolveAlloc(arena, &.{ try canonicalDir(io, arena, "."), path });
}

test "state paths follow symlinks before resolving missing components" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    (try tmp.dir.createDirPathOpen(io, "real/child", .{})).close(io);
    try tmp.dir.symLink(io, "real/child", "link", .{ .is_directory = true });
    const base = try tmp.dir.realPathFileAlloc(io, ".", arena);

    for ([_][2][]const u8{
        .{ "link", "real/child" },
        .{ "link/..", "real" },
        .{ "link/new/leaf", "real/child/new/leaf" },
        .{ "link/../new/", "real/new" },
        .{ "link/new/../other", "real/child/other" },
    }) |case| {
        const expected = try std.fs.path.join(arena, &.{ base, case[1] });
        const absolute = try std.fs.path.join(arena, &.{ base, case[0] });
        try testing.expectEqualStrings(expected, try resolvePath(io, arena, absolute));
        const relative = try std.fs.path.join(arena, &.{ ".zig-cache/tmp", &tmp.sub_path, case[0] });
        try testing.expectEqualStrings(expected, try resolvePath(io, arena, relative));
    }
    const missing = "missing-" ++ tmp.sub_path;
    const expected = try std.fs.path.join(arena, &.{ try canonicalDir(io, arena, "."), missing });
    try testing.expectEqualStrings(expected, try resolvePath(io, arena, missing));
}

fn providerHomeVariable(provider: Provider) []const u8 {
    return switch (provider) {
        .codex => "CODEX_HOME",
        .claude => "CLAUDE_CONFIG_DIR",
    };
}

fn providerHome(init: std.process.Init, provider: Provider) ![]const u8 {
    const arena = init.arena.allocator();
    const path = Config.nonempty(init.environ_map.get(providerHomeVariable(provider))) orelse blk: {
        const home = Config.nonempty(init.environ_map.get("HOME")) orelse return error.MissingHome;
        const default_dir = switch (provider) {
            .codex => ".codex",
            .claude => ".claude",
        };
        break :blk try std.fs.path.join(arena, &.{ home, default_dir });
    };
    return canonicalDir(init.io, arena, path) catch |err| switch (err) {
        error.FileNotFound => resolvePath(init.io, arena, path),
        else => err,
    };
}

fn checkProviderHome(init: std.process.Init, saved: store.Selection, diagnostic: *?[]const u8) !void {
    if (eql(u8, try providerHome(init, saved.provider), saved.provider_home)) return;
    diagnostic.* = try std.fmt.allocPrint(init.arena.allocator(), "This session belongs to provider home {s}. Set {s} to that directory and retry.", .{ saved.provider_home, providerHomeVariable(saved.provider) });
    return error.ProviderHomeConflict;
}

/// The process environment as providers should see it: an empty home override
/// counts as unset. The caller owns the returned map.
fn childEnv(gpa: std.mem.Allocator, source: *const std.process.Environ.Map) !std.process.Environ.Map {
    var env = try source.clone(gpa);
    for (std.enums.values(Provider)) |provider| {
        const name = providerHomeVariable(provider);
        const value = env.get(name) orelse continue;
        if (value.len == 0) _ = env.swapRemove(name);
    }
    return env;
}

/// Published for `handleSignal` while a turn's signal handlers are installed.
var active_cancel: std.atomic.Value(?*const agent.Cancel) = .init(null);

/// Async-signal-safe: only an atomic load and `Cancel.trigger`.
fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    if (active_cancel.load(.acquire)) |cancel| cancel.trigger();
}

fn stateRoot(init: std.process.Init, state_dir: ?[]const u8) ![]const u8 {
    const arena = init.arena.allocator();
    const requested = state_dir orelse init.environ_map.get("AGENT_STATE_DIR") orelse
        try std.fs.path.join(arena, &.{ Config.nonempty(init.environ_map.get("HOME")) orelse return error.MissingHome, ".agent" });
    if (requested.len == 0) return error.InvalidStateDir;
    return resolvePath(init.io, arena, requested);
}

fn configFile(init: std.process.Init, diagnostic: *?[]const u8) !Config.File {
    const home = Config.nonempty(init.environ_map.get("HOME")) orelse return error.MissingHome;
    return .init(home, init.arena.allocator(), diagnostic);
}

fn discover(init: std.process.Init, opts: Options, verb: Verb, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const writer = &stdout.interface;
    switch (verb) {
        .sessions => {
            const list = try inspect.listSessions(io, init.gpa, arena, try stateRoot(init, opts.state_dir));
            try if (opts.json) store.line(writer, list) else inspect.formatSessions(writer, list);
        },
        .inspect => {
            const id = opts.inspect_id.?;
            const state = try stateRoot(init, opts.state_dir);
            const info = inspect.inspectSession(io, init.gpa, arena, state, id) catch |err| switch (err) {
                error.InvalidSessionId => return fail(arena, diagnostic, err, "Invalid session ID '{f}'. Use the session_... ID printed by agent sessions.", .{escaped(id, .lower)}),
                error.SessionNotFound => return fail(arena, diagnostic, err, "Cannot find session {s} under '{f}'. Run agent sessions, or pass the session's original --state-dir.", .{ id, escaped(state, .lower) }),
                else => return err,
            };
            try if (opts.json) store.line(writer, info) else inspect.formatInspection(writer, info);
        },
        // A missing config file loads as an empty one.
        .models => {
            const resolver = try selection_cli.Resolver.load(try configFile(init, diagnostic), io, init.gpa);
            const list = try inspect.listModels(init.gpa, arena, &resolver.config);
            try if (opts.json) store.line(writer, list) else inspect.formatModels(writer, list);
        },
        .roles => {
            const resolver = try selection_cli.Resolver.load(try configFile(init, diagnostic), io, init.gpa);
            const list = try inspect.listRoles(arena, &resolver.config);
            try if (opts.json) store.line(writer, list) else inspect.formatRoles(writer, list);
        },
    }
}

fn writeAtomic(io: Io, dir: Io.Dir, path: []const u8, permissions: Io.File.Permissions, bytes: []const u8) !void {
    var file = try dir.createFileAtomic(io, path, .{ .replace = true, .permissions = permissions });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.file.sync(io);
    try file.replace(io);
}

/// Resolve the destination before spending a turn on its contents.
fn resultPath(io: Io, arena: Allocator, path: []const u8, diagnostic: *?[]const u8) ![]const u8 {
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

fn readPrompt(io: Io, arena: Allocator, opts: Options, diagnostic: *?[]const u8) ![]const u8 {
    const prompt = switch (opts.prompt.?) {
        .text => |text| text,
        .stdin => blk: {
            var buf: [4096]u8 = undefined;
            var input = Io.File.stdin().readerStreaming(io, &buf);
            break :blk try input.interface.allocRemaining(arena, .unlimited);
        },
        .file => |path| Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) catch |err|
            return fail(arena, diagnostic, err, "Cannot read --prompt-file '{f}' ({s}).", .{ escaped(path, .lower), @errorName(err) }),
    };
    if (prompt.len == 0) return error.MissingPrompt;
    if (!std.unicode.utf8ValidateSlice(prompt))
        return fail(arena, diagnostic, error.InvalidPrompt, "The prompt is not valid UTF-8 text.", .{});
    return prompt;
}

const Schema = union(enum) {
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

fn saveSchema(io: Io, arena: Allocator, dir: Io.Dir, json: []const u8) ![]const u8 {
    try writeAtomic(io, dir, "schema.json", .fromMode(0o600), json);
    return dir.realPathFileAlloc(io, "schema.json", arena);
}

fn run(init: std.process.Init, output: *Output, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len <= 1) return Io.File.stdout().writeStreamingAll(io, help);
    var opts: Options = .{};
    const parsed = opts.parse(arena, argv[1..], diagnostic);
    output.events = opts.events;
    try parsed;
    if (opts.info) |info| return Io.File.stdout().writeStreamingAll(io, switch (info) {
        .help => help,
        .version => version,
    });
    if (opts.verb) |verb| return discover(init, opts, verb, diagnostic);
    if (opts.create_config) {
        const config_file = try configFile(init, diagnostic);
        const created = try config_file.create(io);
        var buf: [4096]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(io, &buf);
        try stdout.interface.print("{s} {s}\n", .{ if (created) "Created" else "Config already exists at", config_file.path });
        return stdout.interface.flush();
    }

    const id: ?[]const u8 = if (opts.saved) |saved| saved.id else null;
    const fork = opts.saved != null and opts.saved.?.action == .fork;
    const close = opts.saved != null and opts.saved.?.action == .close;
    const resolver: ?selection_cli.Resolver = if (close) null else try .load(try configFile(init, diagnostic), io, init.gpa);
    const decision = if (id == null) try resolver.?.fresh(opts.request, .detect(init.environ_map)) else null;
    if (opts.explain) {
        var buf: [4096]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(io, &buf);
        return store.line(&stdout.interface, decision.?);
    }
    const state = try stateRoot(init, opts.state_dir);
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
    const executable: []const u8 = std.process.executablePathAlloc(io, arena) catch "agent";
    var source: ?store.Owner = if (id) |key| store.Owner.open(io, arena, init.gpa, root, key) catch |err| switch (err) {
        error.FileNotFound => return fail(arena, diagnostic, err, "Cannot find session {s} or its checkpoint under '{f}'. Check the ID and use the session's original --state-dir.", .{ key, escaped(root, .lower) }),
        error.InvalidSessionId => return fail(arena, diagnostic, err, "Invalid session ID '{f}'. Use the session_... ID printed by agent.", .{escaped(key, .lower)}),
        else => return err,
    } else null;
    defer if (source) |owner| owner.deinit();
    if (source) |*owner| {
        const s = &owner.session;
        if (close) {
            if (opts.request.provider) |p| if (!eql(u8, @tagName(p), @tagName(s.selection.provider))) return error.ProviderConflict;
            if (s.state != .closed and s.selection.provider == .codex and s.native_id != null) {
                try checkProviderHome(init, s.selection, diagnostic);
            }
            var retire_env = try childEnv(init.gpa, init.environ_map);
            defer retire_env.deinit();
            owner.retire(&retire_env) catch |err|
                return fail(arena, diagnostic, err, "Native release unconfirmed ({s}). Run --close again to retry.", .{@errorName(err)});
            return output.closed(s.*);
        }
        if (s.state == .closed) return error.SessionClosed;
        if (s.state == .closing) return error.SessionClosing;
        if (s.pending) |pending| {
            const path = try std.fs.path.join(arena, &.{ root, s.id, "runs", pending });
            const retire = try command(arena, executable, state, "close", s.id, null);
            return fail(arena, diagnostic, error.SessionPending, "Unresolved run at {s}. To retire this session use {s}", .{ path, retire });
        }
    }
    const dir = opts.workdir orelse if (source) |owner| owner.session.selection.workdir else ".";
    const resolved_dir = canonicalDir(io, arena, dir) catch |err|
        return fail(arena, diagnostic, err, "Cannot open working directory '{f}' ({s}).", .{ escaped(dir, .lower), @errorName(err) });
    var turn: agent.Turn = .{ .access = .full, .idle_timeout = opts.idle_timeout orelse .fromSeconds(600), .prompt = "" };
    const selection: store.Selection = if (source) |owner| blk: {
        const saved = owner.session.selection;
        turn.access = try resolver.?.continued(opts.request, saved);
        if (!eql(u8, resolved_dir, saved.workdir))
            return fail(arena, diagnostic, error.WorkdirConflict, "Working directory '{f}' conflicts with the saved directory '{f}'. Omit -C to use the saved directory.", .{ escaped(resolved_dir, .lower), escaped(saved.workdir, .lower) });
        try checkProviderHome(init, saved, diagnostic);
        break :blk saved;
    } else blk: {
        const chosen = decision.?;
        turn.access = chosen.access;
        break :blk .{
            .provider = chosen.provider,
            .transport = chosen.transport,
            .model = chosen.model,
            .effort = chosen.effort,
            .workdir = resolved_dir,
            .provider_home = try providerHome(init, chosen.provider),
        };
    };
    if (selection.provider == .codex and fork) return error.CodexForkUnsupported;
    const result_file = if (opts.result_file) |path| try resultPath(io, arena, path, diagnostic) else null;
    const schema = if (opts.schema) |value| try Schema.load(io, arena, value, diagnostic) else null;
    if (schema) |s| if (s == .path) {
        turn.schema_path = s.path;
    };
    turn.prompt = try readPrompt(io, arena, opts, diagnostic);
    const native = if (source) |o| try agent.nativeId(o.session.native_id orelse return error.MissingBinding) else null;
    var child_env = try childEnv(init.gpa, init.environ_map);
    defer child_env.deinit();
    try child_env.put("AGENT_CALLER", @tagName(selection.provider));
    var harness: agent.AgentHarness = switch (selection.transport) {
        .codex_exec => .{ .codex_exec = .{
            .workdir = selection.workdir,
            .model = selection.model,
            .effort = selection.effort,
            .environ_map = &child_env,
            .thread_id = native,
            .session_total = if (source) |o| o.session.session_total else null,
        } },
        .claude => .{ .claude = .{
            .workdir = selection.workdir,
            .model = selection.model,
            .effort = selection.effort,
            .environ_map = &child_env,
            .session = if (native) |uuid| (if (fork) .{ .fork = uuid } else .{ .existing = uuid }) else .fresh,
        } },
    };
    var fresh = if (source == null or fork) try store.Owner.create(io, arena, root, selection) else null;
    defer if (fresh) |o| o.deinit();
    const owner = if (fresh) |*o| o else &source.?;
    const resume_command = try command(arena, executable, state, "resume", owner.session.id, turn.access);
    var attempt = try owner.begin(arena, turn, if (fork) id else null);
    defer attempt.dir.close(io);
    const log = attempt.openLog() catch null;
    defer if (log) |file| file.close(io);
    var buf: [4096]u8 = undefined;
    var writer = if (log) |file| file.writerStreaming(io, &buf) else null;
    var sink: Sink = .{ .output = output.*, .attempt = &attempt, .arena = arena, .log = if (writer) |*w| &w.interface else null };
    // A fork needs its parent only until Claude confirms a distinct binding.
    // The selection strings live in the invocation arena, independently of the lock.
    if (fork) {
        sink.parent = source;
        source = null;
    }
    defer sink.releaseParent();
    output.announce(arena, root, attempt.run, resume_command) catch |err| {
        try attempt.fail(err, .not_started);
        return err;
    };
    if (log == null) sink.warn();

    const inline_schema = if (schema) |s| (if (s == .inline_json) s.inline_json else null) else null;
    const outcome = execute(io, init.gpa, &harness, turn, inline_schema, &sink);
    const next: ?[]const u8 = if (resumable(owner.session)) resume_command else null;
    const result = outcome catch |err| {
        output.finished(attempt.run, next, explainError(arena, diagnostic.*, err)) catch {};
        output.reported = output.events != .none;
        return err;
    };
    defer result.deinit(init.gpa);

    var delivery: Io.Writer.Allocating = .init(arena);
    if (opts.json) {
        try store.line(&delivery.writer, RunResult{
            .session_id = attempt.run.session_id,
            .run_id = attempt.run.id,
            .provider = selection.provider,
            .transport = selection.transport,
            .model = selection.model,
            .effort = selection.effort,
            .access = turn.access,
            .output = result.output,
            .usage = result.usage,
            .resumable = next != null,
            .resume_command = next,
        });
    } else try delivery.writer.print("{s}\n", .{result.output});
    // A watcher can read the file once it sees run_finished. If the file fails,
    // the answer still reaches stdout.
    const saved = if (result_file) |path| writeAtomic(io, Io.Dir.cwd(), path, .default_file, delivery.written()) else {};
    output.finished(attempt.run, next, null) catch {};
    try Io.File.stdout().writeStreamingAll(io, delivery.written());
    saved catch |err|
        return fail(arena, diagnostic, err, "Cannot write --result-file '{f}' ({s}). The answer is on stdout and in run.json.", .{ escaped(result_file.?, .lower), @errorName(err) });
}

fn resumable(session: store.Session) bool {
    return session.state == .open and session.native_id != null and session.pending == null;
}

/// Run an admitted turn with SIGINT and SIGTERM wired to cancel it, and record
/// the outcome. The caller owns the result.
fn execute(io: Io, gpa: Allocator, harness: *agent.AgentHarness, admitted: agent.Turn, inline_schema: ?[]const u8, sink: *Sink) !agent.Result {
    const attempt = sink.attempt;
    var turn = admitted;
    if (inline_schema) |json| {
        turn.schema_path = saveSchema(io, sink.arena, attempt.dir, json) catch |err| {
            try attempt.fail(err, .not_started);
            return err;
        };
        attempt.run.schema_path = turn.schema_path;
    }
    // Defers run in reverse: restore the handlers, unpublish, then close.
    var cancel = try agent.Cancel.init();
    defer cancel.deinit();
    active_cancel.store(&cancel, .release);
    defer active_cancel.store(null, .release);
    const action: std.posix.Sigaction = .{
        .handler = .{ .handler = handleSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    var old_int: std.posix.Sigaction = undefined;
    var old_term: std.posix.Sigaction = undefined;
    std.posix.sigaction(.INT, &action, &old_int);
    defer std.posix.sigaction(.INT, &old_int, null);
    std.posix.sigaction(.TERM, &action, &old_term);
    defer std.posix.sigaction(.TERM, &old_term, null);
    turn.cancel = &cancel;
    const result = harness.runTurn(io, gpa, turn, sink) catch |err| {
        attempt.run.diagnostic_details = sink.failures.items;
        try attempt.fail(err, switch (err) {
            error.ProviderLaunchFailed => .not_started,
            // The provider exited or sent its terminal error. Anything the
            // harness stopped itself can still be running remotely.
            error.CodexFailed => .{ .refused = harness.codex_exec.session_total },
            // A successful Claude turn can also end without the requested structure.
            error.ClaudeFailed, error.MissingStructuredOutput => .{ .refused = null },
            else => .unknown,
        });
        return err;
    };
    errdefer result.deinit(gpa);
    try attempt.finish(result);
    return result;
}
