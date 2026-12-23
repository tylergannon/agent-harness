const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Codec = agent.codec.Codec;
const eql = std.mem.eql;
const escaped = std.ascii.hexEscape;

const version = "agent 0.1.0-dev (zig)\n";
const help =
    \\Run one Codex, Claude Code, Antigravity (agy) or Pi turn and keep the session
    \\for later.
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
    \\       agent --as NAME | --to NAME --board BOARD [options] PROMPT
    \\       agent board COMMAND
    \\       agent secret COMMAND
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
    \\  --model NAME          Family (fable, sol, neon, …; run `agent models`),
    \\                        version or native ID
    \\  --provider NAME       codex             Codex CLI, run directly
    \\                        codex-app-server  Shared Codex daemon. Adds live text to
    \\                                          --events=live, and --fork
    \\                        claude, agy
    \\                        pi                Embedded agent on a model router
    \\  --role NAME           Role from ~/.agent/config.json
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
    \\  --secret NAME         Secret name in the native OS keyring vault (fallback
    \\                        after --api-key-env). Selects --provider pi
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
    \\  --interrupt           Stop the turn. On Claude, codex-app-server and pi a
    \\                        confirmed interrupt leaves the session resumable.
    \\                        On codex exec and agy it cancels the turn, and the
    \\                        session has to be retired with --close
    \\
    \\Boards:
    \\  board                 Post, read and wait for messages. See agent board --help
    \\  --as NAME             Join a board as NAME, or continue NAME's active session
    \\  --to NAME             Continue the session of a peer that is already active
    \\  --board NAME          Board for --as or --to (default AGENT_BOARD)
    \\  --post-answer[=PEER]  Post the answer to the whole board, or to PEER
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
    \\Exit status:
    \\  0  Success, including steered, interrupted and a board wait that woke
    \\  1  Failure, including an unsupported or uncertain steer or interrupt
    \\  2  The steer or interrupt target is idle. Start a turn with --resume or --to
    \\  3  board wait timed out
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
    \\  agent --as reviewer --board parser --model fable --post-answer 'Review it.'
    \\
;

const board_help =
    \\Usage: agent board COMMAND [options]    Exchange messages between agents
    \\
    \\  list                                 List boards
    \\  post [--as NAME] [--to NAME|all] [--kind KIND] [--reply-to SEQ] TEXT|-
    \\  read [--after SEQ] [--for NAME] [--from NAME] [--kind KIND] [--all-events] [--limit N]
    \\  wait [--after SEQ] [--for NAME] [--from NAME] [--kind KIND] [--timeout TIME]
    \\  status                               Show each peer and its state
    \\  leave [--as NAME] [--reason TEXT] [--close]
    \\                                       Give up a seat (and close its session)
    \\
    \\Every command takes --state-dir DIR, all but list take --board NAME, and all but
    \\leave take --json. KIND is brief, note (default), question, handoff or done.
    \\--board defaults to AGENT_BOARD, --as to AGENT_PEER (post: then coordinator) and
    \\--state-dir to AGENT_STATE_DIR. wait exits with 3 on timeout (units s, m, h).
    \\
    \\  agent board post --board parser --to reviewer --kind question 'Is it safe?'
    \\  agent board wait --board parser --for coordinator --after 7 --timeout 10m --json
    \\
;

const secret_help =
    \\Usage: agent secret COMMAND [options]   Manage secrets in the native OS keyring
    \\
    \\  set NAME                             Store a secret from stdin or a hidden prompt
    \\  list [--json]                        List stored secret names and metadata
    \\  delete NAME                          Remove a secret from the vault
    \\
    \\Secret values are never accepted as command-line arguments.
    \\When running headless without a keyring, set the router's environment variable
    \\(for example DIFFUSION_API_KEY) instead.
    \\
    \\  agent secret set diffusion
    \\  agent secret list --json
    \\  agent secret delete diffusion
    \\
;

const store = @import("store.zig");
const Provider = store.Provider;

const Config = @import("config.zig");
const Catalog = @import("catalog.zig");
const selection_cli = @import("selection.zig");
const inspect = @import("inspect.zig");
const harness_args = @import("harness_args.zig");

test {
    _ = harness_args;
    _ = selection_cli;
    _ = Catalog;
    _ = Config;
    _ = inspect;
}

pub const EventMode = enum { none, action, live };
pub const Tier = enum { action, live, debug };

pub fn tier(tag: std.meta.Tag(agent.Event)) Tier {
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

test "every event encodes via Codec(agent.Event) and has a tier" {
    _ = Codec(agent.Event);
    for (std.enums.values(std.meta.Tag(agent.Event))) |tag| {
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
    transport: store.Transport,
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
            try Codec(agent.Event).encode(&out.writer, .{ .tool_finished = .{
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
fn command(arena: Allocator, executable: []const u8, state: []const u8, verb: []const u8, id: []const u8, access: ?agent.Access) ![]const u8 {
    const target = try std.fmt.allocPrint(arena, "--{s} {s}", .{ verb, id });
    return handoff(arena, executable, state, target, access);
}

/// A shell command that gives a named peer its next turn.
fn peerCommand(arena: Allocator, executable: []const u8, state: []const u8, board_name: []const u8, peer_name: []const u8, access: ?agent.Access) ![]const u8 {
    const target = try std.fmt.allocPrint(arena, "--board {s} --to {s}", .{ try shellQuote(arena, board_name), peer_name });
    return handoff(arena, executable, state, target, access);
}

fn shellQuote(arena: Allocator, text: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "'{s}'", .{try std.mem.replaceOwned(u8, arena, text, "'", "'\\''")});
}

fn handoff(arena: Allocator, executable: []const u8, state: []const u8, target: []const u8, access: ?agent.Access) ![]const u8 {
    const base = try std.fmt.allocPrint(arena, "{s} --state-dir {s} {s}", .{ try shellQuote(arena, executable), try shellQuote(arena, state), target });
    const level = access orelse return base;
    return std.fmt.allocPrint(arena, "{s} --access {t}", .{ base, level });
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

const RunPaths = struct {
    session: []const u8,
    run: []const u8,
    events: []const u8,

    fn init(arena: Allocator, root: []const u8, r: store.Run) !RunPaths {
        const base = try std.fs.path.join(arena, &.{ root, r.session_id });
        const dir = try std.fs.path.join(arena, &.{ base, "runs", r.id });
        return .{
            .session = try std.fs.path.join(arena, &.{ base, "session.json" }),
            .run = try std.fs.path.join(arena, &.{ dir, "run.json" }),
            .events = try std.fs.path.join(arena, &.{ dir, "events.jsonl" }),
        };
    }
};

/// Keeps stamped event timestamps monotonic across threads and clock steps.
var last_event_ts_ms: std.atomic.Value(i64) = .init(0);

fn nextEventTs(io: Io) i64 {
    const ts = store.now(io);
    const prev = last_event_ts_ms.rmw(.Max, ts, .monotonic);
    return @max(prev, ts);
}

fn stampEvent(event: *agent.Event, io: Io) void {
    switch (event.*) {
        inline else => |*payload| if (payload.ts_ms == 0) {
            payload.ts_ms = nextEventTs(io);
        },
    }
}

const Output = struct {
    io: Io,
    events: EventMode = .none,
    /// The failure needs no further message, such as after `run_finished`.
    reported: bool = false,
    writer: *Io.Writer,

    fn emit(self: Output, event: agent.Event) !void {
        var stamped = event;
        stampEvent(&stamped, self.io);
        switch (self.events) {
            .none => {
                if (stamped != .diagnostic) return;
                try self.writer.print("{s}\n", .{stamped.diagnostic.message});
                return self.writer.flush();
            },
            .action => if (tier(stamped) != .action) return,
            .live => if (tier(stamped) == .debug) return,
        }
        switch (stamped) {
            .reasoning => |reasoning| if (reasoning.text.len == 0) return,
            .tool_finished => |result| {
                const tail = tailUtf8(result.output, stderr_tail_bytes);
                var shown = result;
                shown.output_bytes = result.output_bytes orelse result.output.len;
                shown.output = tail.slice;
                shown.truncated = tail.truncated;
                return store.line(self.writer, agent.Event{ .tool_finished = shown });
            },
            else => {},
        }
        return store.line(self.writer, stamped);
    }

    fn announce(self: Output, paths: RunPaths, r: store.Run, resume_command: []const u8, access_source: []const u8) !void {
        if (self.events != .none) return self.emit(.{ .run_started = .{
            .session_id = r.session_id,
            .run_id = r.id,
            .session_path = paths.session,
            .run_path = paths.run,
            .events_path = paths.events,
            .access = r.access,
            .resume_command = resume_command,
        } });
        try self.writer.print("Session {s}  {s}\nRun {s}  {s}\nEvents {s}\nAccess {t} ({s})\n", .{
            r.session_id, paths.session, r.id, paths.run, paths.events, r.access, access_source,
        });
        try self.writer.flush();
    }

    /// `resume_command` is null when the session cannot take another turn, and
    /// `diagnostic` is null on success.
    fn finished(self: Output, r: store.Run, resume_command: ?[]const u8, posted_seq: ?u64, diagnostic: ?[]const u8) !void {
        if (self.events != .none) return self.emit(.{ .run_finished = .{
            .ok = diagnostic == null,
            .diagnostic = diagnostic,
            .usage = r.usage,
            .resumable = resume_command != null,
            .resume_command = resume_command,
            .access = r.access,
            .posted_seq = posted_seq,
        } });
        if (posted_seq) |seq| try self.writer.print("Posted seq {d}\n", .{seq});
        if (resume_command) |resume_with| try self.writer.print("Resume with {s}\n", .{resume_with});
        try self.writer.flush();
    }

    fn closed(self: Output, s: store.Session) !void {
        const event = closedEvent(s);
        if (self.events != .none) return self.emit(event);
        try self.writer.print("Closed {s} ({t})\n", .{ s.id, s.release });
        if (event.session_closed.warning) |message| try self.writer.print("{s}\n", .{message});
        try self.writer.flush();
    }
};

fn closedEvent(s: store.Session) agent.Event {
    const warning: ?[]const u8 = if (s.release == .unconfirmed) "Native release unconfirmed. Prior work may still be running." else null;
    return .{ .session_closed = .{ .session_id = s.id, .release = s.release, .warning = warning } };
}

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
        const output: Output = .{ .io = testing.io, .events = case[0], .writer = &out.writer };
        for (events) |event| {
            if (event == .tool_finished) try testing.expectEqual(long.len, event.tool_finished.output.len);
            try output.emit(event);
        }
        const text = out.written();
        try testing.expectEqual(case[1], std.mem.countScalar(u8, text, '\n'));
        if (case[0] == .none) {
            try testing.expectEqualStrings("refused\n", text);
            continue;
        }
        for ([_][]const u8{ "\"ts_ms\":", "\"failure\":true", "\"output_bytes\":2058", "\"truncated\":true" }) |field| {
            try testing.expect(std.mem.find(u8, text, field) != null);
        }
    }
}

const Sink = struct {
    output: Output,
    attempt: *store.Attempt,
    arena: Allocator,
    log: ?*Io.Writer,
    stderr_lost: bool = false,
    parent: ?store.Owner = null,
    failures: std.ArrayList([]const u8) = .empty,

    fn releaseParent(self: *Sink) void {
        if (self.parent) |parent| parent.deinit();
        self.parent = null;
    }

    fn warn(self: *Sink) void {
        self.log = null;
        self.attempt.run.storage_warning = true;
        if (!self.stderr_lost) self.output.emit(.{ .diagnostic = .{ .message = "Incomplete events.jsonl. See run.json for the outcome." } }) catch {
            self.stderr_lost = true;
        };
    }

    pub fn onEvent(self: *Sink, event: agent.Event) !void {
        var enriched = event;
        switch (event) {
            .session_bound => |bound| {
                try self.attempt.bind(bound.native_id);
                self.releaseParent();
                enriched.session_bound.session_id = self.attempt.run.session_id;
            },
            .tool_finished => |result| {
                enriched.tool_finished.output_bytes = result.output_bytes orelse result.output.len;
                enriched.tool_finished.truncated = result.truncated orelse false;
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
        stampEvent(&enriched, self.output.io);
        if (self.log) |writer| store.line(writer, enriched) catch self.warn();
        if (!self.stderr_lost) self.output.emit(enriched) catch {
            self.stderr_lost = true;
        };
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

const Switch = enum { @"--json", @"--explain", @"--create-config", @"--steer", @"--interrupt" };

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
    @"--board",
    @"--as",
    @"--to",
    @"--harness-args",
    @"--router",
    @"--api-key-env",
    @"--secret",
};

fn optionValue(arena: Allocator, argv: []const [:0]const u8, i: *usize, attached: ?[]const u8, name: []const u8, diagnostic: *?[]const u8) ![]const u8 {
    if (attached) |value| return value;
    if (i.* == argv.len or Options.looksLikeFlag(argv[i.*]))
        return fail(arena, diagnostic, error.MissingOptionValue, "{s} requires a value. Use {s}=VALUE for a value that starts with a hyphen.", .{ name, name });
    defer i.* += 1;
    return argv[i.*];
}

/// `source` names the flag or variable that supplied the name.
fn peerName(arena: Allocator, source: []const u8, raw: []const u8, diagnostic: *?[]const u8) ![]const u8 {
    return agent.Board.normalizePeerName(raw) catch |err|
        fail(arena, diagnostic, err, "Invalid peer name '{f}' from {s}. " ++ name_rule ++ " The name all is reserved.", .{ escaped(raw, .lower), source });
}

/// Null addresses the whole board.
fn recipientName(arena: Allocator, source: []const u8, raw: []const u8, diagnostic: *?[]const u8) !?[]const u8 {
    return agent.Board.normalizeRecipient(raw) catch |err|
        fail(arena, diagnostic, err, "Invalid recipient '{f}' from {s}. Name a peer, or all. " ++ name_rule, .{ escaped(raw, .lower), source });
}

fn boardName(arena: Allocator, source: []const u8, name: []const u8, diagnostic: *?[]const u8) ![]const u8 {
    agent.Board.validateBoardName(name) catch |err|
        return fail(arena, diagnostic, err, "Invalid board name '{f}' from {s}. " ++ name_rule, .{ escaped(name, .lower), source });
    return name;
}

const name_rule = "Use up to 48 lowercase letters, digits, _ or -, starting with a letter or digit.";

const BoardVerb = enum { help, list, post, read, wait, status, leave };

const BoardOption = enum {
    @"--state-dir",
    @"--json",
    @"--board",
    @"--as",
    @"--to",
    @"--kind",
    @"--reply-to",
    @"--after",
    @"--for",
    @"--from",
    @"--all-events",
    @"--limit",
    @"--timeout",
    @"--reason",
    @"--close",

    fn appliesTo(self: BoardOption, verb: BoardVerb) bool {
        return switch (self) {
            .@"--state-dir" => true,
            .@"--json" => verb != .leave,
            .@"--board" => verb != .list,
            .@"--as" => verb == .post or verb == .leave,
            .@"--to", .@"--reply-to" => verb == .post,
            .@"--kind" => verb == .post or verb == .read or verb == .wait,
            .@"--after", .@"--for", .@"--from" => verb == .read or verb == .wait,
            .@"--all-events", .@"--limit" => verb == .read,
            .@"--timeout" => verb == .wait,
            .@"--reason", .@"--close" => verb == .leave,
        };
    }
};

/// A parsed `agent board` command. Strings borrow from argv.
const BoardCommand = struct {
    verb: BoardVerb = .help,
    state_dir: ?[]const u8 = null,
    json: bool = false,
    board: ?[]const u8 = null,
    as: ?[]const u8 = null,
    to: ?[]const u8 = null,
    reply_to: ?u64 = null,
    text: ?union(enum) { literal: []const u8, stdin } = null,
    /// `kind` also classifies a posted message.
    filter: agent.Board.ReadFilter = .{},
    timeout: ?Io.Duration = null,
    reason: ?[]const u8 = null,
    /// Retire the peer's session before it leaves.
    close: bool = false,

    fn parse(arena: Allocator, argv: []const [:0]const u8, diagnostic: *?[]const u8) !BoardCommand {
        if (argv.len == 0 or isHelp(argv[0])) return .{};
        const verb = std.meta.stringToEnum(BoardVerb, argv[0]) orelse
            return fail(arena, diagnostic, error.UnexpectedArgument, "Unknown board command '{f}'. Choose list, post, read, wait, status or leave, and put options after it. To send a prompt, use agent -- PROMPT.", .{escaped(argv[0], .lower)});
        var self: BoardCommand = .{ .verb = verb };
        var i: usize = 1;
        while (i < argv.len) {
            const arg = argv[i];
            i += 1;
            if (isHelp(arg)) return .{};
            const separator = eql(u8, arg, "--");
            if (separator or !Options.looksLikeFlag(arg)) {
                if (verb != .post or self.text != null)
                    return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after board {t}. Quote a multiword message.", .{ escaped(arg, .lower), verb });
                if (separator) {
                    if (i == argv.len) break;
                    self.text = .{ .literal = argv[i] };
                    i += 1;
                } else self.text = if (eql(u8, arg, "-")) .stdin else .{ .literal = arg };
                continue;
            }
            const name: []const u8, const attached: ?[]const u8 = if (std.mem.cutScalar(u8, arg, '=')) |pair| .{ pair[0], pair[1] } else .{ arg, null };
            const option = std.meta.stringToEnum(BoardOption, name) orelse
                return fail(arena, diagnostic, error.UnknownOption, "Unknown option '{f}'. See agent board --help.", .{escaped(name, .lower)});
            if (!option.appliesTo(verb))
                return fail(arena, diagnostic, error.UnexpectedArgument, "board {t} does not take {s}. See agent board --help.", .{ verb, name });
            const switched: ?*bool = switch (option) {
                .@"--json" => &self.json,
                .@"--all-events" => &self.filter.all_events,
                .@"--close" => &self.close,
                else => null,
            };
            if (switched) |on| {
                if (attached != null) return fail(arena, diagnostic, error.UnexpectedArgument, "{s} does not take a value.", .{name});
                on.* = true;
                continue;
            }
            const value = try optionValue(arena, argv, &i, attached, name, diagnostic);
            switch (option) {
                .@"--json", .@"--all-events", .@"--close" => unreachable,
                .@"--state-dir" => self.state_dir = value,
                .@"--board" => self.board = try boardName(arena, name, value, diagnostic),
                .@"--as" => self.as = try peerName(arena, name, value, diagnostic),
                .@"--to" => self.to = try recipientName(arena, name, value, diagnostic),
                .@"--for" => self.filter.for_peer = try peerName(arena, name, value, diagnostic),
                .@"--from" => self.filter.from = try peerName(arena, name, value, diagnostic),
                .@"--kind" => self.filter.kind = std.meta.stringToEnum(agent.Board.MessageKind, value) orelse
                    return fail(arena, diagnostic, error.InvalidMessageKind, "Unknown message kind '{f}'. Choose brief, note, question, handoff or done.", .{escaped(value, .lower)}),
                .@"--reply-to" => self.reply_to = try count(u64, arena, name, value, diagnostic),
                .@"--after" => self.filter.after = try count(u64, arena, name, value, diagnostic),
                .@"--limit" => self.filter.limit = try count(usize, arena, name, value, diagnostic),
                .@"--timeout" => self.timeout = duration(value) catch |err|
                    return fail(arena, diagnostic, err, "Invalid --timeout '{f}'. Use a positive whole number of seconds, minutes or hours, such as 10m.", .{escaped(value, .lower)}),
                .@"--reason" => {
                    if (!std.unicode.utf8ValidateSlice(value))
                        return fail(arena, diagnostic, error.InvalidReason, "The --reason is not valid UTF-8 text.", .{});
                    self.reason = value;
                },
            }
        }
        if (verb == .post and self.text == null)
            return fail(arena, diagnostic, error.MissingMessage, "board post needs one quoted message, or - to read it from stdin.", .{});
        return self;
    }

    fn isHelp(arg: []const u8) bool {
        return eql(u8, arg, "-h") or eql(u8, arg, "--help");
    }

    fn count(comptime T: type, arena: Allocator, name: []const u8, value: []const u8, diagnostic: *?[]const u8) !T {
        return std.fmt.parseInt(T, value, 10) catch |err|
            fail(arena, diagnostic, err, "Invalid {s} '{f}'. Use a whole number.", .{ name, escaped(value, .lower) });
    }
};

const SecretVerb = enum { help, set, list, delete };

const SecretCommand = struct {
    verb: SecretVerb = .help,
    name: ?[]const u8 = null,
    json: bool = false,

    fn parse(arena: Allocator, argv: []const [:0]const u8, diagnostic: *?[]const u8) !SecretCommand {
        if (argv.len == 0 or BoardCommand.isHelp(argv[0])) return .{};
        const verb = std.meta.stringToEnum(SecretVerb, argv[0]) orelse
            return fail(arena, diagnostic, error.UnexpectedArgument, "Unknown secret command '{f}'. Choose set, list or delete. To send a prompt, use agent -- PROMPT.", .{escaped(argv[0], .lower)});
        var self: SecretCommand = .{ .verb = verb };
        var i: usize = 1;
        while (i < argv.len) {
            const arg = argv[i];
            i += 1;
            if (BoardCommand.isHelp(arg)) return .{};
            if (Options.looksLikeFlag(arg)) {
                const name: []const u8, const attached: ?[]const u8 = if (std.mem.cutScalar(u8, arg, '=')) |pair| .{ pair[0], pair[1] } else .{ arg, null };
                if (eql(u8, name, "--json")) {
                    if (verb != .list) return fail(arena, diagnostic, error.UnexpectedArgument, "secret {t} does not take --json.", .{verb});
                    if (attached != null) return fail(arena, diagnostic, error.UnexpectedArgument, "--json does not take a value.", .{});
                    self.json = true;
                    continue;
                }
                return fail(arena, diagnostic, error.UnknownOption, "Unknown option '{f}'. See agent secret --help.", .{escaped(name, .lower)});
            }
            if (verb == .list) {
                return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after secret list.", .{escaped(arg, .lower)});
            }
            if (self.name != null) {
                if (verb == .set) {
                    return fail(arena, diagnostic, error.UnexpectedArgument, "Do not pass secret values as command-line arguments. Run 'agent secret set {s}' to enter it interactively or pipe it on stdin.", .{self.name.?});
                }
                return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after secret {t}.", .{ escaped(arg, .lower), verb });
            }
            agent.secret.validateName(arg) catch |err|
                return fail(arena, diagnostic, err, "Invalid secret name '{f}'. Use 1 to 64 ASCII letters, digits, ., _ or -.", .{escaped(arg, .lower)});
            self.name = arg;
        }
        if ((verb == .set or verb == .delete) and self.name == null) {
            return fail(arena, diagnostic, error.MissingSecretName, "secret {t} requires a secret NAME. Example: agent secret {t} diffusion", .{ verb, verb });
        }
        return self;
    }
};

/// The parsed command line. Strings borrow from argv.
const Options = struct {
    request: selection_cli.Request = .{},
    events: EventMode = .none,
    info: ?enum { help, version } = null,
    verb: ?Verb = null,
    board_command: ?BoardCommand = null,
    secret_command: ?SecretCommand = null,
    inspect_id: ?[]const u8 = null,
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
    post_answer: ?agent.Board.PostAnswer = null,
    json: bool = false,
    explain: bool = false,
    create_config: bool = false,
    steer: bool = false,
    interrupt: bool = false,
    harness_args: ?[]const u8 = null,

    /// Leaves `events` set even on failure, so errors follow the requested format.
    fn parse(self: *Options, arena: Allocator, argv: []const [:0]const u8, diagnostic: *?[]const u8) !void {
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
                if (eql(u8, arg, "board")) {
                    if (turn_flag) |flag| return fail(arena, diagnostic, error.UnexpectedArgument, "{s} cannot come before the board command. Put board options after it, as in agent board read --board NAME. To send board as a prompt, use -- board.", .{flag});
                    self.board_command = try .parse(arena, argv[i..], diagnostic);
                    return;
                }
                if (eql(u8, arg, "secret")) {
                    if (turn_flag) |flag| return fail(arena, diagnostic, error.UnexpectedArgument, "{s} cannot come before the secret command. Put secret options after it, as in agent secret list --json. To send secret as a prompt, use -- secret.", .{flag});
                    if (self.state_dir != null) return fail(arena, diagnostic, error.UnexpectedArgument, "--state-dir does not apply to agent secret.", .{});
                    self.secret_command = try .parse(arena, argv[i..], diagnostic);
                    return;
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
                }
                continue;
            }
            const option = std.meta.stringToEnum(ValueOption, name) orelse
                return fail(arena, diagnostic, error.UnknownOption, "Unknown option '{f}'. See --help, or put -- before a prompt that starts with a hyphen.", .{escaped(name, .lower)});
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
                .@"--secret" => self.request.secret = value,
            }
        }

        if (self.verb) |verb| {
            if (turn_flag) |flag| return fail(arena, diagnostic, error.UnexpectedArgument, "{t} accepts only --state-dir and --json, not {s}. To send it as a prompt, use -- {t}.", .{ verb, flag, verb });
            if (verb == .inspect and self.inspect_id == null)
                return fail(arena, diagnostic, error.MissingSessionId, "inspect requires a session ID. Run agent sessions to list them.", .{});
            return;
        }
        if (self.steer or self.interrupt) return self.checkControl(arena, diagnostic);
        const turn_options = self.prompt != null or self.idle_timeout != null or self.schema != null or
            self.result_file != null or self.workdir != null or self.harness_args != null;
        const selection_options = self.request.model != null or self.request.role != null or
            self.request.effort != null or self.request.access != null or
            self.request.router != null or self.request.api_key_env != null or
            self.request.secret != null;
        const seated = self.as != null or self.to != null;
        const board_options = seated or self.board != null or self.post_answer != null;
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
        } else if (self.prompt == null) return error.MissingPrompt;
    }

    fn closeConflict(self: Options) ?[]const u8 {
        for ([_]struct { bool, []const u8 }{
            .{ self.request.model != null, "--model" },
            .{ self.request.role != null, "--role" },
            .{ self.request.effort != null, "--effort" },
            .{ self.request.access != null, "--access" },
            .{ self.request.router != null, "--router" },
            .{ self.request.api_key_env != null, "--api-key-env" },
            .{ self.request.secret != null, "--secret" },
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
            .{ self.request.secret != null, "--secret" },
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

fn fail(arena: Allocator, diagnostic: *?[]const u8, err: anytype, comptime fmt: []const u8, args: anytype) (@TypeOf(err) || Allocator.Error) {
    diagnostic.* = try std.fmt.allocPrint(arena, fmt, args);
    return err;
}

/// What went wrong and what to do about it. A specific `diagnostic` wins, with
/// the available choices added where it lacks them.
fn explainError(arena: Allocator, diagnostic: ?[]const u8, err: anyerror) []const u8 {
    const hint: ?[]const u8 = switch (err) {
        error.InvalidEffort => "Codex accepts none, minimal, low, medium, high, xhigh or max. Claude accepts low, medium, high, xhigh or max. agy: low, medium, high or xhigh; a model with an effort suffix fixes the effort. Pi accepts none of them.",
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
        error.SessionPending => "An earlier run in this session is unresolved. Read it with agent inspect ID, then retire the session with --close ID.",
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
        error.AppServerFailed => "The Codex app-server daemon ended the turn with an error. Its messages precede this one and are saved in run.json.",
        error.ArchiveFailed => "The provider refused to archive this thread. Its messages precede this one and are saved in run.json.",
        error.CodexFailed => "Codex ended the turn with an error. Its messages precede this one and are saved in run.json.",
        error.ClaudeFailed => "Claude ended the turn with an error. Its messages precede this one and are saved in run.json.",
        error.AgyFailed => "Antigravity (agy) ended the turn with an error. Its messages precede this one and are saved in run.json.",
        error.PiFailed => "Pi ended the turn with an error. Its messages precede this one and are saved in run.json.",
        error.MissingApiKey, error.InvalidApiKey => "The Pi router's API key is missing or malformed. Set its environment variable, store it with 'agent secret set NAME', or pass --router URL --api-key-env VAR / --secret NAME.",
        error.InvalidBaseUrl => "The Pi router needs an https URL, or http on localhost, without credentials, query or fragment.",
        error.InvalidApiKeyEnv => "--api-key-env takes the name of an environment variable, and never the key itself.",
        error.MissingApiKeyEnv, error.MissingAuthSource => "--router: a custom router URL requires --api-key-env VAR or --secret NAME.",
        error.InvalidSecretName => "Secret names must be 1 to 64 ASCII characters using letters, digits, ., _ or -.",
        error.MissingSecretName => "Supply a secret NAME. Example: agent secret set diffusion",
        error.EmptySecretValue => "Secret value must not be empty or whitespace only.",
        error.InvalidSecretValue => "Secret value contains invalid control characters.",
        error.SecretNotFound => "No such secret in the OS keyring. Run agent secret list to see stored secrets.",
        error.KeyringUnavailable => "The native OS keyring is unavailable in this environment. Set the router's environment variable (for example DIFFUSION_API_KEY) instead, or unlock/enable your OS keyring.",
        error.KeyringFailed => "The native OS keyring command failed. Check keyring permissions or set the router's environment variable instead.",
        error.InvalidVault => "The OS keyring vault data is corrupted and could not be decoded.",
        error.UnsupportedVaultVersion => "The OS keyring vault uses an unsupported version. Upgrade agent to read it.",
        error.VaultFull => "The OS keyring vault has reached its maximum of 256 secrets. Delete unused secrets first.",
        error.MissingHistory => "This Pi session's history.jsonl is missing, so its conversation cannot be continued. Restore the file in the session directory, or start a new session.",
        error.InvalidTokenLimits => "The Pi router's maxTokens and contextWindow must be positive, with maxTokens no larger than contextWindow.",
        error.MissingStructuredOutput => "The provider finished without the structured output that --output-schema requires. Simplify the schema or restate the request, then retry.",
        error.ProviderTerminated => "The provider stopped before finishing the turn. Its outcome is unknown, so retire this session with --close and start another.",
        error.MissingAnswer => "The provider finished without an answer. Read events.jsonl. If no resume command follows, retire this session with --close and start another.",
        error.IncompleteTurn => "The provider exited without a complete answer. Read events.jsonl, then retire this session with --close and start another.",
        error.MissingThread, error.UnexpectedThread, error.UnexpectedTurn => "The provider sent an unexpected event sequence. Check that its CLI version is supported and read events.jsonl.",
        error.IdleTimeout => "The provider was silent for the whole --idle-timeout and did not confirm stopping. Its outcome is unknown; retire this session with --close, and allow more time on the next one.",
        error.Canceled, error.Cancelled => "The turn was canceled without confirmation from the provider. Its outcome is unknown, so retire this session with --close before starting another.",
        error.TurnInterrupted => "The turn was interrupted. Continue with the resume command if one follows, and otherwise start a new session.",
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
    var output: Output = .{ .io = init.io, .writer = &stderr.interface };
    var diagnostic: ?[]const u8 = null;
    run(init, &output, &diagnostic) catch |err| {
        const status: u8 = switch (err) {
            error.SessionIdle => 2,
            error.WaitTimeout => 3,
            else => 1,
        };
        if (output.reported) return status;
        const message = explainError(init.arena.allocator(), diagnostic, err);
        output.emit(.{ .diagnostic = .{ .message = message, .failure = true } }) catch {};
        return status;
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

/// Null for Pi, which runs inside this process and has no home of its own.
fn providerHomeVariable(provider: Provider) ?[]const u8 {
    return switch (provider) {
        .codex => "CODEX_HOME",
        .claude => "CLAUDE_CONFIG_DIR",
        .agy => "ANTIGRAVITY_HOME",
        .pi => null,
    };
}

/// `state` stands in as Pi's home, because its transcripts are kept there.
fn providerHome(init: std.process.Init, provider: Provider, state: []const u8) ![]const u8 {
    const arena = init.arena.allocator();
    const variable = providerHomeVariable(provider) orelse return state;
    const path = Config.nonempty(init.environ_map.get(variable)) orelse blk: {
        const home = Config.nonempty(init.environ_map.get("HOME")) orelse return error.MissingHome;
        const default_dir = switch (provider) {
            .codex => ".codex",
            .claude => ".claude",
            .agy => ".gemini/antigravity",
            .pi => unreachable,
        };
        break :blk try std.fs.path.join(arena, &.{ home, default_dir });
    };
    return canonicalDir(init.io, arena, path) catch |err| switch (err) {
        error.FileNotFound => resolvePath(init.io, arena, path),
        else => err,
    };
}

fn checkProviderHome(init: std.process.Init, saved: store.Selection, diagnostic: *?[]const u8) !void {
    // A Pi session carries its transcript's path, so any home will do.
    const variable = providerHomeVariable(saved.provider) orelse return;
    if (eql(u8, try providerHome(init, saved.provider, saved.provider_home), saved.provider_home)) return;
    diagnostic.* = try std.fmt.allocPrint(init.arena.allocator(), "This session belongs to provider home {s}. Set {s} to that directory and retry.", .{ saved.provider_home, variable });
    return error.ProviderHomeConflict;
}

/// Retires a session on request, archiving its Codex thread if it has one.
fn closeSession(init: std.process.Init, owner: *store.Owner, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const s = &owner.session;
    if (s.state != .closed and s.selection.provider == .codex and s.nativeId() != null) {
        try checkProviderHome(init, s.selection, diagnostic);
    }
    var env = try childEnv(init.gpa, init.environ_map, null);
    defer env.deinit();
    owner.retire(init.gpa, &env) catch |err| {
        if (err == error.DaemonNotRunning)
            return fail(arena, diagnostic, err, "The Codex app-server daemon is not running. Start it with 'codex app-server daemon start' and retry --close.", .{});
        return fail(arena, diagnostic, err, "Native release unconfirmed ({s}). Run --close again to retry.", .{@errorName(err)});
    };
}

/// The variables that tell a provider's shell which seat it holds. The fields
/// are the variable names.
const SeatEnv = struct {
    AGENT_BOARD: []const u8,
    AGENT_BOARD_DIR: []const u8,
    AGENT_PEER: []const u8,
    AGENT_SESSION_ID: []const u8,
    AGENT_STATE_DIR: []const u8,
    AGENT_BIN: []const u8,
};

/// The process environment as providers should see it: an empty home override
/// counts as unset, and an inherited board seat belongs to the parent alone.
/// The caller owns the returned map.
fn childEnv(gpa: Allocator, source: *const std.process.Environ.Map, seat: ?SeatEnv) !std.process.Environ.Map {
    var env = try source.clone(gpa);
    errdefer env.deinit();
    for (std.enums.values(Provider)) |provider| {
        const name = providerHomeVariable(provider) orelse continue;
        const value = env.get(name) orelse continue;
        if (value.len == 0) _ = env.swapRemove(name);
    }
    for ([_][]const u8{ "AGENT_BOARD", "AGENT_BOARD_DIR", "AGENT_PEER", "AGENT_SESSION_ID" }) |name| _ = env.swapRemove(name);
    if (seat) |values| {
        inline for (comptime std.meta.fieldNames(SeatEnv)) |name| try env.put(name, @field(values, name));
    }
    return env;
}

/// Published for `handleSignal` while `Signals` is installed.
var active_cancel: std.atomic.Value(?*const agent.Cancel) = .init(null);

/// Async-signal-safe: only an atomic load and `Cancel.trigger`.
fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    if (active_cancel.load(.acquire)) |cancel| cancel.trigger();
}

/// Wires SIGINT, SIGTERM and non-ignored SIGHUP to a `Cancel`. Keep it in place while installed.
const Signals = struct {
    cancel: agent.Cancel = undefined,
    old_int: std.posix.Sigaction = undefined,
    old_term: std.posix.Sigaction = undefined,
    old_hup: std.posix.Sigaction = undefined,
    hup_installed: bool = false,

    fn install(self: *Signals) !void {
        self.cancel = try .init();
        active_cancel.store(&self.cancel, .release);
        const action: std.posix.Sigaction = .{
            .handler = .{ .handler = handleSignal },
            .mask = std.posix.sigemptyset(),
            .flags = 0,
        };
        std.posix.sigaction(.INT, &action, &self.old_int);
        std.posix.sigaction(.TERM, &action, &self.old_term);
        std.posix.sigaction(.HUP, null, &self.old_hup);
        if ((self.old_hup.flags & std.posix.SA.SIGINFO) != 0 or self.old_hup.handler.handler != std.posix.SIG.IGN) {
            std.posix.sigaction(.HUP, &action, &self.old_hup);
            self.hup_installed = true;
        }
    }

    /// Restores the handlers before closing what they signal.
    fn restore(self: *Signals) void {
        if (self.hup_installed) {
            std.posix.sigaction(.HUP, &self.old_hup, null);
            self.hup_installed = false;
        }
        std.posix.sigaction(.TERM, &self.old_term, null);
        std.posix.sigaction(.INT, &self.old_int, null);
        active_cancel.store(null, .release);
        self.cancel.deinit();
    }
};

fn stateRoot(init: std.process.Init, state_dir: ?[]const u8) ![]const u8 {
    const arena = init.arena.allocator();
    const requested = state_dir orelse Config.nonempty(init.environ_map.get("AGENT_STATE_DIR")) orelse
        try std.fs.path.join(arena, &.{ Config.nonempty(init.environ_map.get("HOME")) orelse return error.MissingHome, ".agent" });
    if (requested.len == 0) return error.InvalidStateDir;
    return resolvePath(init.io, arena, requested);
}

fn ignoreBrokenPipe(stdout: *const Io.File.Writer, err: anyerror) !void {
    if (err == error.WriteFailed) {
        if (stdout.err) |write_err| if (write_err == error.BrokenPipe) return;
    }
    return err;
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
    const outcome: anyerror!void = switch (verb) {
        .sessions => blk: {
            const list = try inspect.listSessions(io, init.gpa, arena, try stateRoot(init, opts.state_dir));
            break :blk if (opts.json) store.line(writer, list) else inspect.formatSessions(writer, list);
        },
        .inspect => blk: {
            const id = opts.inspect_id.?;
            const state = try stateRoot(init, opts.state_dir);
            const info = inspect.inspectSession(io, init.gpa, arena, state, id) catch |err| switch (err) {
                error.InvalidSessionId => return fail(arena, diagnostic, err, "Invalid session ID '{f}'. Use the session_... ID printed by agent sessions.", .{escaped(id, .lower)}),
                error.SessionNotFound => return fail(arena, diagnostic, err, "Cannot find session {s} under '{f}'. Run agent sessions, or pass the session's original --state-dir.", .{ id, escaped(state, .lower) }),
                else => return err,
            };
            break :blk if (opts.json) store.line(writer, info) else inspect.formatInspection(writer, info);
        },
        // A missing config file loads as an empty one.
        .models => blk: {
            const resolver = try selection_cli.Resolver.load(try configFile(init, diagnostic), io, init.gpa);
            const list = try inspect.listModels(init.gpa, arena, &resolver.config);
            break :blk if (opts.json) store.line(writer, list) else inspect.formatModels(writer, list);
        },
        .roles => blk: {
            const resolver = try selection_cli.Resolver.load(try configFile(init, diagnostic), io, init.gpa);
            const list = try inspect.listRoles(arena, &resolver.config);
            break :blk if (opts.json) store.line(writer, list) else inspect.formatRoles(writer, list);
        },
    };
    outcome catch |err| return ignoreBrokenPipe(&stdout, err);
}

fn openBoard(init: std.process.Init, state: []const u8, requested: ?[]const u8, diagnostic: *?[]const u8) !agent.Board.Board {
    const arena = init.arena.allocator();
    const name = requested orelse name: {
        const inherited = Config.nonempty(init.environ_map.get("AGENT_BOARD")) orelse
            return fail(arena, diagnostic, error.MissingBoard, "Name a board with --board NAME, or set AGENT_BOARD.", .{});
        break :name try boardName(arena, "AGENT_BOARD", inherited, diagnostic);
    };
    return .init(try std.fs.path.join(arena, &.{ state, "zig/boards" }), name);
}

fn runBoard(init: std.process.Init, output: *Output, opts: Options, cmd: BoardCommand, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    if (cmd.verb == .help) return Io.File.stdout().writeStreamingAll(io, board_help);
    const json = cmd.json or opts.json;
    const state = try stateRoot(init, cmd.state_dir orelse opts.state_dir);
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const writer = &stdout.interface;
    if (cmd.verb == .list) {
        const boards = try agent.Board.listBoards(io, arena, gpa, try std.fs.path.join(arena, &.{ state, "zig/boards" }));
        if (json) return store.line(writer, BoardList{ .boards = boards });
        for (boards) |name| try writer.print("{s}\n", .{name});
        if (boards.len == 0) try writer.writeAll("(no boards)\n");
        return writer.flush();
    }

    const board = try openBoard(init, state, cmd.board, diagnostic);
    const inherited_peer = Config.nonempty(init.environ_map.get("AGENT_PEER"));
    const self_name: ?[]const u8 = cmd.as orelse if (inherited_peer) |raw| try peerName(arena, "AGENT_PEER", raw, diagnostic) else null;
    switch (cmd.verb) {
        .help, .list => unreachable,
        .post => {
            const text = switch (cmd.text.?) {
                .literal => |text| text,
                .stdin => try readStdin(io, arena),
            };
            if (text.len == 0) return fail(arena, diagnostic, error.MissingMessage, "The message is empty.", .{});
            if (!std.unicode.utf8ValidateSlice(text)) return fail(arena, diagnostic, error.InvalidMessage, "The message is not valid UTF-8 text.", .{});
            const from = self_name orelse "coordinator";
            const message: agent.Board.Message = .{ .to = cmd.to, .kind = cmd.filter.kind orelse .note, .reply_to = cmd.reply_to, .text = text };
            const seq = try board.post(io, gpa, from, message);
            if (json) return store.line(writer, postedRecord(io, arena, gpa, board, seq) orelse agent.Board.BoardRecord{
                .seq = seq,
                .ts_ms = store.now(io),
                .from = from,
                .body = .{ .message = message },
            });
            try writer.print("Posted seq {d} from {s}\n", .{ seq, from });
        },
        .read => return writeRecords(writer, try board.read(io, arena, gpa, cmd.filter), json),
        .wait => {
            var signals: Signals = .{};
            try signals.install();
            defer signals.restore();
            const result = board.wait(io, arena, gpa, .{ .filter = cmd.filter, .timeout = cmd.timeout }, &signals.cancel) catch |err| switch (err) {
                error.WaitTimeout => {
                    output.reported = json;
                    return fail(arena, diagnostic, err, "No matching message arrived before --timeout.", .{});
                },
                error.Cancelled => return fail(arena, diagnostic, err, "Stopped waiting.", .{}),
                else => return err,
            };
            return writeRecords(writer, result, json);
        },
        .status => {
            const status = try boardStatus(io, arena, gpa, state, board);
            return if (json) store.line(writer, status) else formatStatus(writer, status);
        },
        .leave => {
            const name = self_name orelse return fail(arena, diagnostic, error.MissingPeer, "Name the peer with --as NAME, or set AGENT_PEER.", .{});
            // A close that can be retried has to leave the seat in place.
            if (cmd.close) try closePeer(init, output.*, state, board, name, diagnostic);
            const seq = try board.leave(io, gpa, name, cmd.reason);
            try writer.print("Left board {s} as {s} (seq {d})\n", .{ board.name, name, seq });
        },
    }
    try writer.flush();
}

/// Closes the session of the peer that holds `name`. With no session left to
/// close it says so, and the peer can still leave.
fn closePeer(init: std.process.Init, output: Output, state: []const u8, board: agent.Board.Board, name: []const u8, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const fold = try board.foldPeers(init.io, arena, init.gpa);
    const id = for (fold.peers) |peer| {
        if (peer.active and eql(u8, peer.name, name)) break peer.session_id;
    } else {
        const message = try std.fmt.allocPrint(arena, "No active peer @{s} on board {s}, so there is no session to close.", .{ name, board.name });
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

const BoardList = struct { boards: []const []const u8 };
const SecretList = struct { secrets: []const agent.secret.Summary };

fn runSecret(init: std.process.Init, opts: Options, cmd: SecretCommand, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const gpa = init.gpa;
    if (cmd.verb == .help) return Io.File.stdout().writeStreamingAll(io, secret_help);
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const writer = &stdout.interface;
    switch (cmd.verb) {
        .help => unreachable,
        .set => {
            const name = cmd.name.?;
            const prompt = try std.fmt.allocPrint(arena, "Enter secret value for '{s}': ", .{name});
            const value = try agent.secret.readSecretInput(io, gpa, Io.File.stdin(), Io.File.stderr(), prompt);
            defer agent.secret.scrubAndFree(gpa, value);
            try agent.secret.setApiKey(io, gpa, name, value, init.environ_map);
            try writer.print("Stored secret '{s}' in OS keyring.\n", .{name});
            return writer.flush();
        },
        .list => {
            const json = cmd.json or opts.json;
            const summaries = try agent.secret.list(io, gpa, arena, init.environ_map);
            if (json) return store.line(writer, SecretList{ .secrets = summaries });
            if (summaries.len == 0) {
                try writer.writeAll("(no secrets)\n");
                return writer.flush();
            }
            for (summaries) |item| {
                try writer.print("{s}\t{t}\n", .{ item.name, item.kind });
            }
            return writer.flush();
        },
        .delete => {
            const name = cmd.name.?;
            const deleted = try agent.secret.delete(io, gpa, name, init.environ_map);
            if (!deleted) {
                return fail(arena, diagnostic, error.SecretNotFound, "Secret '{s}' was not found in the OS keyring.", .{name});
            }
            try writer.print("Deleted secret '{s}'.\n", .{name});
            return writer.flush();
        },
    }
}

/// The stored form of a message, with its exact timestamp.
fn postedRecord(io: Io, arena: Allocator, gpa: Allocator, board: agent.Board.Board, seq: u64) ?agent.Board.BoardRecord {
    const found = board.read(io, arena, gpa, .{ .after = seq - 1, .all_events = true, .limit = 1 }) catch return null;
    return if (found.records.len == 1 and found.records[0].seq == seq) found.records[0] else null;
}

/// The cursor is the value to pass as the next `--after`.
fn writeRecords(writer: *Io.Writer, result: agent.Board.ReadResult, json: bool) !void {
    for (result.records) |record| try if (json) store.line(writer, record) else formatRecord(writer, record);
    if (json) return store.line(writer, agent.Board.CursorNotice{ .cursor = .{ .seq = result.head_seq } });
    try writer.print("cursor: {d}\n", .{result.head_seq});
    try writer.flush();
}

fn formatRecord(writer: *Io.Writer, record: agent.Board.BoardRecord) !void {
    try writer.print("#{d} {s} ", .{ record.seq, record.from });
    switch (record.body) {
        .message => |m| try writer.print("-> {s} ({t}): {s}\n", .{ m.to orelse "@all", m.kind, m.text }),
        .joined => |j| try writer.print("joined with {s} {s} ({s})\n", .{ j.provider, j.model orelse "default", j.session_id }),
        .turn_started => |t| try writer.print("started {s}\n", .{t.run_id}),
        .turn_finished => |t| try writer.print("finished {s} ({t})\n", .{ t.run_id, t.outcome }),
        .left => |l| try writer.print("left{s}{s}\n", .{ if (l.reason == null) "" else ": ", l.reason orelse "" }),
    }
}

const PeerState = enum { running, stale, idle, pending, closed, left };

const PeerStatus = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    name: []const u8,
    state: PeerState,
    session_id: []const u8,
    provider: []const u8,
    model: ?[]const u8 = null,
    role: ?[]const u8 = null,
    committed_through: u64,
    active_run_id: ?[]const u8 = null,
    last_outcome: ?agent.Board.TurnOutcome = null,
    last_activity_ms: i64,
    events_mtime_ms: ?i64 = null,
    left_reason: ?[]const u8 = null,
};

const BoardStatus = struct {
    board: []const u8,
    head_seq: u64,
    peers: []const PeerStatus,
};

/// A running turn that has written nothing for this long may be dead.
const stale_after_ms = 300_000;

/// `session` is null when its checkpoint cannot be read.
fn derivePeerState(peer: agent.Board.PeerSnapshot, session: ?store.Session, events_mtime_ms: ?i64, now_ms: i64) PeerState {
    if (!peer.active) return .left;
    const saved = session orelse return .closed;
    if (saved.state != .open) return .closed;
    if (saved.pending == null) return .idle;
    if (peer.active_run_id == null) return .pending;
    return if (now_ms - (events_mtime_ms orelse peer.last_activity_ms) > stale_after_ms) .stale else .running;
}

/// Reads checkpoints without their locks, so a running turn never blocks it.
fn boardStatus(io: Io, arena: Allocator, gpa: Allocator, state: []const u8, board: agent.Board.Board) !BoardStatus {
    const fold = try board.foldPeers(io, arena, gpa);
    const now_ms = store.now(io);
    const peers = try arena.alloc(PeerStatus, fold.peers.len);
    for (peers, fold.peers) |*status, peer| {
        const session: ?store.Session = store.readSessionSnapshot(io, gpa, arena, state, peer.session_id) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => null,
        };
        const mtime: ?i64 = if (peer.active_events_path) |path|
            if (Io.Dir.cwd().statFile(io, path, .{})) |stat| stat.mtime.toMilliseconds() else |_| null
        else
            null;
        status.* = .{
            .name = peer.name,
            .state = derivePeerState(peer, session, mtime, now_ms),
            .session_id = peer.session_id,
            .provider = peer.provider,
            .model = peer.model,
            .role = peer.role,
            .committed_through = peer.committed_through,
            .active_run_id = peer.active_run_id,
            .last_outcome = peer.last_outcome,
            .last_activity_ms = peer.last_activity_ms,
            .events_mtime_ms = mtime,
            .left_reason = peer.left_reason,
        };
    }
    return .{ .board = board.name, .head_seq = fold.head_seq, .peers = peers };
}

fn formatStatus(writer: *Io.Writer, status: BoardStatus) !void {
    try writer.print("Board {s}, head seq {d}\n", .{ status.board, status.head_seq });
    if (status.peers.len == 0) try writer.writeAll("(no peers)\n") else {
        const row = "{s:<16} {s:<8} {s:<12} {s:<7} {s:<24} {s}\n";
        try writer.print(row, .{ "PEER", "STATE", "LAST", "PROV", "MODEL", "SESSION" });
        for (status.peers) |peer| try writer.print(row, .{
            peer.name,
            @tagName(peer.state),
            if (peer.last_outcome) |last| @tagName(last) else "-",
            peer.provider,
            peer.model orelse "default",
            peer.session_id,
        });
    }
    try writer.flush();
}

/// The named peer that a turn runs as.
const Seat = struct {
    io: Io,
    gpa: Allocator,
    board: agent.Board.Board,
    name: []const u8,
    /// The active peer's session. Null when this turn has to join.
    session_id: ?[]const u8,
    /// This turn joined, and its session has yet to prove usable.
    joined: bool = false,

    fn find(init: std.process.Init, state: []const u8, name: []const u8, opts: Options, diagnostic: *?[]const u8) !Seat {
        const arena = init.arena.allocator();
        const board = try openBoard(init, state, opts.board, diagnostic);
        const fold = try board.foldPeers(init.io, arena, init.gpa);
        var seat: Seat = .{ .io = init.io, .gpa = init.gpa, .board = board, .name = name, .session_id = null };
        var active: Io.Writer.Allocating = .init(arena);
        for (fold.peers) |peer| {
            if (!peer.active) continue;
            if (eql(u8, peer.name, name)) {
                seat.session_id = peer.session_id;
                return seat;
            }
            try active.writer.print("{s}@{s}", .{ if (active.written().len == 0) "" else ", ", peer.name });
        }
        if (opts.to == null) return seat;
        return fail(arena, diagnostic, error.PeerNotFound, "No active peer @{s} on board {s}. Active peers: {s}. Use --as {s} to join as a new peer.", .{
            name, board.name, if (active.written().len == 0) "none" else active.written(), name,
        });
    }

    fn join(self: *Seat, arena: Allocator, owner: *store.Owner, role: ?[]const u8, diagnostic: *?[]const u8) !void {
        // Peers can look the session up as soon as the board names it.
        try owner.checkpoint();
        const selection = owner.session.selection;
        _ = self.board.join(self.io, self.gpa, self.name, .{
            .session_id = owner.session.id,
            .provider = @tagName(selection.provider),
            .model = selection.model,
            .workdir = selection.workdir,
            .role = role,
        }) catch |err| {
            owner.session.state = .closed;
            owner.session.release = .local;
            owner.checkpoint() catch {};
            if (err == error.PeerAlreadyJoined)
                return fail(arena, diagnostic, err, "Another process just joined board {s} as @{s}. Retry to continue its session, or choose another name.", .{ self.board.name, self.name });
            return fail(arena, diagnostic, err, "Cannot join board {s} as @{s} ({s}).", .{ self.board.name, self.name, @errorName(err) });
        };
        self.joined = true;
    }

    /// Frees the name when the turn that took it left nothing to continue.
    fn abandon(self: *Seat) void {
        if (!self.joined) return;
        self.joined = false;
        _ = self.board.leave(self.io, self.gpa, self.name, "unbound_launch_failure") catch {};
    }

    /// The error for a seat whose session can no longer take a turn.
    fn unusable(self: Seat, arena: Allocator, err: anyerror, what: []const u8, diagnostic: *?[]const u8) anyerror {
        return fail(arena, diagnostic, err, "The session of @{s} on board {s} is {s} ({s}). Run agent board leave --board {s} --as {s}, then use --as {s} to start a new one.", .{
            self.name, self.board.name, what, self.session_id.?, self.board.name, self.name, self.name,
        });
    }

    fn postAnswer(self: Seat, arena: Allocator, output: Output, target: agent.Board.PostAnswer, answer: []const u8, run_path: []const u8) ?u64 {
        const text = agent.Board.truncateUtf8Prefix(answer, 16 * 1024);
        return self.board.post(self.io, self.gpa, self.name, .{
            .to = switch (target) {
                .broadcast => null,
                .peer => |peer| peer,
            },
            .kind = .done,
            .text = text,
            .run_path = run_path,
            .truncated = if (text.len < answer.len) true else null,
        }) catch |err| {
            self.warn(arena, output, "post the answer to", err);
            return null;
        };
    }

    fn finish(self: Seat, arena: Allocator, output: Output, info: agent.Board.TurnFinished) void {
        _ = self.board.recordTurnFinished(self.io, self.gpa, self.name, info) catch |err|
            self.warn(arena, output, "record the end of the turn on", err);
    }

    /// The turn is over, so a board failure must not hide its result.
    fn warn(self: Seat, arena: Allocator, output: Output, what: []const u8, err: anyerror) void {
        const message = std.fmt.allocPrint(arena, "Could not {s} board {s} ({s}). See run.json for the outcome.", .{ what, self.board.name, @errorName(err) }) catch return;
        output.emit(.{ .diagnostic = .{ .message = message } }) catch {};
    }
};

/// How a failed turn ended. A run stays pending when the provider may have
/// acted on it, and a saved answer whose checkpoint failed is just as uncertain.
fn turnOutcome(err: anyerror, attempt: store.Attempt) agent.Board.TurnOutcome {
    if (attempt.owner.session.pending != null or attempt.run.output != null) return .unknown;
    return switch (err) {
        error.CodexFailed,
        error.AppServerFailed,
        error.ClaudeFailed,
        error.AgyFailed,
        error.PiFailed,
        error.MissingStructuredOutput,
        error.MissingAnswer,
        error.TurnInterrupted,
        error.UnsupportedToolFilter,
        => .refused,
        else => .not_started,
    };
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

fn readStdin(io: Io, arena: Allocator) ![]const u8 {
    var buf: [4096]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &buf);
    return input.interface.allocRemaining(arena, .unlimited);
}

fn readPrompt(io: Io, arena: Allocator, opts: Options, diagnostic: *?[]const u8) ![]const u8 {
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

/// Steers or interrupts another process's turn. It reads the session without
/// its lock, which that process holds.
fn control(init: std.process.Init, output: *Output, opts: Options, diagnostic: *?[]const u8) !void {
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
    const receipt = try agent.control.send(io, init.gpa, arena, session_dir, snapshot.pending, action);

    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const writer = &stdout.interface;
    if (opts.json) {
        try store.line(writer, receipt);
    } else {
        if (receipt.detail) |detail|
            try writer.print("{t}: {s}\n", .{ receipt.status, detail })
        else
            try writer.print("{t}\n", .{receipt.status});
        try writer.flush();
    }
    switch (receipt.status) {
        .steered, .interrupted => {},
        .idle => {
            output.reported = true;
            return error.SessionIdle;
        },
        .unsupported, .uncertain => {
            output.reported = true;
            return error.ControlFailed;
        },
    }
}

fn mapToolFilter(filter: ?selection_cli.ToolFilter) ?agent.ToolFilter {
    const f = filter orelse return null;
    return switch (f) {
        .allow => |a| .{ .allow = a.names },
        .deny => |d| .{ .deny = d.names },
    };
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
    if (opts.board_command) |cmd| return runBoard(init, output, opts, cmd, diagnostic);
    if (opts.secret_command) |cmd| return runSecret(init, opts, cmd, diagnostic);
    if (opts.verb) |verb| return discover(init, opts, verb, diagnostic);
    if (opts.create_config) {
        const config_file = try configFile(init, diagnostic);
        const created = try config_file.create(io);
        var buf: [4096]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(io, &buf);
        try stdout.interface.print("{s} {s}\n", .{ if (created) "Created" else "Config already exists at", config_file.path });
        return stdout.interface.flush();
    }
    if (opts.steer or opts.interrupt) return control(init, output, opts, diagnostic);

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
    const id: ?[]const u8 = if (opts.saved) |saved| saved.id else if (seat) |s| s.session_id else null;
    const decision = if (id == null) try resolver.?.fresh(opts.request, .detect(init.environ_map)) else null;
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
    const executable: []const u8 = std.process.executablePathAlloc(io, arena) catch "agent";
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
                return store.line(&stdout.interface, closedEvent(s.*));
            }
            return output.closed(s.*);
        }
        if (s.state != .open) {
            const err = if (s.state == .closed) error.SessionClosed else error.SessionClosing;
            return if (seat) |held| held.unusable(arena, err, "closed", diagnostic) else err;
        }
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
    var access_source: []const u8 = "built-in";
    // A role's tool filter applies to this invocation and is never saved.
    var role_tools: ?selection_cli.ToolFilter = null;
    const selection: store.Selection = if (source) |owner| blk: {
        const saved = owner.session.selection;
        if (opts.harness_args != null)
            return fail(arena, diagnostic, error.HarnessArgsConflict, "--harness-args can only be set when starting a new session. Omit it to reuse the session's saved arguments.", .{});
        const continued = try resolver.?.continued(opts.request, saved);
        turn.access = continued.value;
        access_source = continued.source;
        try store.validateHarnessArgsContinuation(saved, turn.access, opts.harness_args != null);
        role_tools = try resolver.?.roleTools(opts.request.role, saved.provider, turn.access);
        if (!eql(u8, resolved_dir, saved.workdir))
            return fail(arena, diagnostic, error.WorkdirConflict, "Working directory '{f}' conflicts with the saved directory '{f}'. Omit -C to use the saved directory.", .{ escaped(resolved_dir, .lower), escaped(saved.workdir, .lower) });
        try checkProviderHome(init, saved, diagnostic);
        break :blk saved;
    } else blk: {
        const chosen = decision.?;
        turn.access = chosen.access;
        access_source = chosen.access_source;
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
    if (selection.transport == .codex_exec and fork) return error.CodexForkUnsupported;
    if (selection.provider == .agy and fork) return error.AgyForkUnsupported;
    const result_file = if (opts.result_file) |path| try resultPath(io, arena, path, diagnostic) else null;
    const schema = if (opts.schema) |value| try Schema.load(io, arena, value, diagnostic) else null;
    if (schema) |s| if (s == .path) {
        turn.schema_path = s.path;
    };
    turn.prompt = try readPrompt(io, arena, opts, diagnostic);
    // A missing binding fails here, before a fork creates its session. Codex and
    // Claude IDs are UUIDs. An agy conversation ID is opaque. A Pi session also
    // needs its transcript and router.
    var native: ?[36]u8 = null;
    var conversation: ?[]const u8 = null;
    var saved_pi: ?struct { session_id: []const u8, history_path: []const u8, router: agent.PiRouter } = null;
    if (source) |o| {
        const c = o.session.continuation;
        const bound = c.nativeId() orelse return error.MissingBinding;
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
    } else null);
    defer child_env.deinit();
    try child_env.put("AGENT_CALLER", @tagName(selection.provider));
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
    const resume_command = if (seat) |s|
        try peerCommand(arena, executable, state, s.board.name, s.name, turn.access)
    else
        try command(arena, executable, state, "resume", owner.session.id, turn.access);
    if (seat) |*s| if (s.session_id == null) try s.join(arena, owner, opts.request.role, diagnostic);
    const preamble: ?agent.Board.PreambleResult = if (seat) |s| try s.board.buildPreamble(io, arena, init.gpa, .{
        .peer_name = s.name,
        .access = turn.access,
        .post_answer = opts.post_answer,
    }) else null;
    // Install signal handlers before admitting the run so a signal arriving
    // right after admission still writes a finished run.json.
    var signals: Signals = .{};
    try signals.install();
    defer signals.restore();
    if (try signals.cancel.isTriggered()) return error.Cancelled;

    // run.json keeps the user's prompt apart from the board's preamble.
    var provider_turn = turn;
    if (preamble) |p| provider_turn.prompt = try std.fmt.allocPrint(arena, "{s}\n\n{s}", .{ p.text, turn.prompt });
    const session_dir = try std.fs.path.join(arena, &.{ root, owner.session.id });

    var attempt = try owner.beginWithMeta(arena, turn, if (fork) id else null, if (seat) |s| .{
        .preamble = preamble.?.text,
        .board = s.board.name,
        .peer = s.name,
    } else .{});
    defer attempt.dir.close(io);
    const log = attempt.openLog() catch null;
    defer if (log) |file| file.close(io);
    var buf: [4096]u8 = undefined;
    var writer = if (log) |file| file.writerStreaming(io, &buf) else null;
    var sink: Sink = .{ .output = output.*, .attempt = &attempt, .arena = arena, .log = if (writer) |*w| &w.interface else null };
    // A fork needs its parent only until the provider confirms a distinct binding.
    // The selection strings live in the invocation arena, independently of the lock.
    if (fork) {
        sink.parent = source;
        source = null;
    }
    defer sink.releaseParent();
    const paths: RunPaths = RunPaths.init(arena, root, attempt.run) catch |err| {
        attempt.fail(err, .not_started) catch {};
        return err;
    };
    if (output.announce(paths, attempt.run, resume_command, access_source)) |_| {} else |_| {
        sink.stderr_lost = true;
    }
    if (log == null) sink.warn();

    const inline_schema = if (schema) |s| (if (s == .inline_json) s.inline_json else null) else null;
    const outcome = launch: {
        if (signals.cancel.isTriggered() catch false) {
            attempt.fail(error.Cancelled, .not_started) catch {};
            break :launch error.Cancelled;
        }
        if (seat) |s| _ = s.board.recordTurnStarted(io, init.gpa, s.name, .{
            .run_id = attempt.run.id,
            .offered_through = preamble.?.offered_through,
            .events_path = paths.events,
        }) catch |err| {
            attempt.fail(err, .not_started) catch {};
            diagnostic.* = try std.fmt.allocPrint(arena, "Cannot record the turn on board {s} ({s}). The provider was not started.", .{ s.board.name, @errorName(err) });
            break :launch err;
        };
        break :launch execute(io, init.gpa, &harness, provider_turn, inline_schema, &sink, session_dir, init.environ_map, &signals.cancel);
    };
    const next: ?[]const u8 = if (resumable(owner.session)) resume_command else null;
    const execution = outcome catch |err| {
        // Pi and agy have already emitted their specific failure diagnostic.
        const explained = (err == error.MissingApiKey or err == error.InvalidApiKey or err == error.AgyFailed) and sink.failures.items.len > 0;
        if (explained) diagnostic.* = sink.failures.items[sink.failures.items.len - 1];
        const message = explainError(arena, diagnostic.*, err);
        if (seat) |*s| {
            const ended = turnOutcome(err, attempt);
            s.finish(arena, output.*, .{ .run_id = attempt.run.id, .outcome = ended, .run_path = paths.run, .diagnostic = message });
            if (ended == .unknown or owner.session.nativeId() != null) s.joined = false;
            s.abandon();
        }
        if (!sink.stderr_lost) output.finished(attempt.run, next, null, message) catch {};
        output.reported = output.events != .none or explained;
        return err;
    };
    const result = execution.result;
    defer result.deinit(init.gpa);
    const save_error = execution.save_error;
    const resumable_next: ?[]const u8 = if (save_error == null) next else null;
    var posted_seq: ?u64 = null;
    if (seat) |*s| {
        s.joined = false;
        if (opts.post_answer) |target| posted_seq = s.postAnswer(arena, output.*, target, result.output, paths.run);
        if (save_error) |err| {
            const message = std.fmt.allocPrint(arena, "The answer was delivered, but saving the session failed ({s}).", .{@errorName(err)}) catch @errorName(err);
            s.finish(arena, output.*, .{ .run_id = attempt.run.id, .outcome = .unknown, .run_path = paths.run, .diagnostic = message });
        } else {
            s.finish(arena, output.*, .{
                .run_id = attempt.run.id,
                .outcome = .completed,
                .committed_through = preamble.?.offered_through,
                .run_path = paths.run,
            });
        }
    }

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
            .resumable = resumable_next != null,
            .resume_command = resumable_next,
        });
    } else try delivery.writer.print("{s}\n", .{result.output});
    // A watcher can read the file once it sees run_finished. If saving or writing
    // --result-file fails, run_finished says so and the answer still reaches stdout.
    const unsaved: ?anyerror = if (result_file) |path|
        if (writeAtomic(io, Io.Dir.cwd(), path, .default_file, delivery.written())) null else |err| err
    else
        null;
    const final_error: ?anyerror = save_error orelse unsaved;
    if (save_error) |err| {
        const retire = try command(arena, executable, state, "close", owner.session.id, null);
        diagnostic.* = try std.fmt.allocPrint(arena, "The answer was delivered, but saving the session failed ({s}). Retire this session with {s}", .{ @errorName(err), retire });
        output.reported = output.events != .none;
    } else if (unsaved) |err| {
        diagnostic.* = try std.fmt.allocPrint(arena, "Cannot write --result-file '{f}' ({s}). The answer is on stdout and in run.json.", .{ escaped(result_file.?, .lower), @errorName(err) });
        output.reported = output.events != .none;
    }
    if (!sink.stderr_lost) output.finished(attempt.run, resumable_next, posted_seq, if (final_error != null) diagnostic.* else null) catch {};
    try Io.File.stdout().writeStreamingAll(io, delivery.written());
    if (final_error) |err| return err;
}

fn fallbackAccessSource(resolver: selection_cli.Resolver, req: selection_cli.Request) ![]const u8 {
    if (req.access != null) return "--access";
    if (req.role) |role_name| {
        if (Config.map(resolver.config.roles).get(role_name)) |role| {
            if (Config.nonempty(role.access) != null) {
                return resolver.file.key("roles", role_name, ".access");
            }
        }
    }
    if (Config.nonempty(resolver.config.access) != null) return "access";
    return "built-in";
}

fn resumable(session: store.Session) bool {
    return session.state == .open and session.nativeId() != null and session.pending == null;
}

const Execution = struct {
    result: agent.Result,
    save_error: ?anyerror = null,
};

/// Run an admitted turn with signals wired to cancel it, serving `--steer` and
/// `--interrupt` meanwhile, and record the outcome. The caller owns `result`
/// even when `save_error` is non-null.
fn execute(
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
        turn.schema_path = saveSchema(io, sink.arena, attempt.dir, json) catch |err| {
            attempt.fail(err, .not_started) catch {};
            return err;
        };
        attempt.run.schema_path = turn.schema_path;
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
        attempt.run.diagnostic_details = sink.failures.items;
        const kept_total = attempt.run.usage.session_total orelse attempt.owner.session.session_total;
        try attempt.fail(err, switch (err) {
            error.ProviderLaunchFailed, error.PromptTooLarge, error.AgyWorkspaceUnsupported, error.EffortConflict => .not_started,
            error.ThreadBusy, error.ThreadArchived, error.DaemonNotRunning => .not_started,
            error.MissingApiKey, error.InvalidApiKey, error.InvalidBaseUrl, error.InvalidApiKeyEnv, error.MissingApiKeyEnv, error.InvalidSecretName, error.MissingAuthSource, error.KeyringUnavailable, error.KeyringFailed, error.InvalidVault, error.UnsupportedVaultVersion, error.InvalidTokenLimits => .not_started,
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
            error.TurnInterrupted => .{ .refused = if (harness.* == .codex_exec) null else kept_total },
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

fn parseForTest(arena: Allocator, argv: []const [:0]const u8, diagnostic: *?[]const u8) !Options {
    diagnostic.* = null;
    var opts: Options = .{};
    try opts.parse(arena, argv, diagnostic);
    return opts;
}

test "board commands parse and reject options that do not apply" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;

    for ([_][]const [:0]const u8{ &.{"board"}, &.{ "board", "--help" }, &.{ "board", "-h" }, &.{ "board", "wait", "--help" } }) |argv| {
        try testing.expectEqual(BoardVerb.help, (try parseForTest(arena, argv, &diagnostic)).board_command.?.verb);
    }
    for ([_][]const [:0]const u8{ &.{ "--state-dir", "/s", "board", "list" }, &.{ "--state-dir=/s", "board", "list", "--json" } }) |argv| {
        const opts = try parseForTest(arena, argv, &diagnostic);
        try testing.expectEqual(BoardVerb.list, opts.board_command.?.verb);
        try testing.expectEqualStrings("/s", opts.state_dir.?);
    }
    const prompt = try parseForTest(arena, &.{ "--", "board" }, &diagnostic);
    try testing.expect(prompt.board_command == null);
    try testing.expectEqualStrings("board", prompt.prompt.?.text);

    const post = (try parseForTest(arena, &.{ "board", "post", "--board=b", "--as", "@amy", "--to", "bob", "--kind=done", "--reply-to", "4", "--json", "hi" }, &diagnostic)).board_command.?;
    try testing.expectEqualStrings("b", post.board.?);
    try testing.expectEqualStrings("amy", post.as.?);
    try testing.expectEqualStrings("bob", post.to.?);
    try testing.expectEqual(agent.Board.MessageKind.done, post.filter.kind.?);
    try testing.expectEqual(4, post.reply_to.?);
    try testing.expectEqualStrings("hi", post.text.?.literal);
    const broadcast = (try parseForTest(arena, &.{ "board", "post", "--to", "@all", "-" }, &diagnostic)).board_command.?;
    try testing.expect(broadcast.to == null and broadcast.text.? == .stdin);
    const hyphen = (try parseForTest(arena, &.{ "board", "post", "--", "--help" }, &diagnostic)).board_command.?;
    try testing.expectEqualStrings("--help", hyphen.text.?.literal);

    const read = (try parseForTest(arena, &.{ "board", "read", "--after", "3", "--for", "amy", "--from=bob", "--all-events", "--limit", "2" }, &diagnostic)).board_command.?;
    try testing.expectEqualDeep(agent.Board.ReadFilter{ .after = 3, .for_peer = "amy", .from = "bob", .all_events = true, .limit = 2 }, read.filter);
    const wait = (try parseForTest(arena, &.{ "board", "wait", "--timeout", "2m" }, &diagnostic)).board_command.?;
    try testing.expectEqual(120, wait.timeout.?.toSeconds());
    try testing.expectEqual(BoardVerb.status, (try parseForTest(arena, &.{ "board", "status" }, &diagnostic)).board_command.?.verb);
    const leave = (try parseForTest(arena, &.{ "board", "leave", "--as", "amy", "--reason", "done" }, &diagnostic)).board_command.?;
    try testing.expectEqualStrings("done", leave.reason.?);
    try testing.expect(!leave.close);
    const closing = (try parseForTest(arena, &.{ "board", "leave", "--close", "--as", "amy" }, &diagnostic)).board_command.?;
    try testing.expect(closing.close);
    try testing.expectEqualStrings("amy", closing.as.?);

    for ([_]struct { anyerror, []const [:0]const u8 }{
        .{ error.UnexpectedArgument, &.{ "board", "shout" } },
        .{ error.UnexpectedArgument, &.{ "--model", "fable", "board", "list" } },
        .{ error.UnexpectedArgument, &.{ "board", "list", "extra" } },
        .{ error.UnexpectedArgument, &.{ "board", "post", "two", "words" } },
        .{ error.UnexpectedArgument, &.{ "board", "status", "--limit", "2" } },
        .{ error.UnexpectedArgument, &.{ "board", "read", "--json=yes" } },
        .{ error.UnexpectedArgument, &.{ "board", "leave", "--close=yes" } },
        .{ error.UnexpectedArgument, &.{ "board", "post", "--close", "hi" } },
        .{ error.UnknownOption, &.{ "board", "read", "--nope" } },
        .{ error.MissingOptionValue, &.{ "board", "read", "--board", "--json" } },
        .{ error.MissingMessage, &.{ "board", "post" } },
        .{ error.InvalidMessageKind, &.{ "board", "read", "--kind", "loud" } },
        .{ error.InvalidCharacter, &.{ "board", "read", "--after", "x" } },
        .{ error.InvalidDuration, &.{ "board", "wait", "--timeout", "0s" } },
        .{ error.InvalidBoardName, &.{ "board", "read", "--board", "../x" } },
        .{ error.InvalidPeerName, &.{ "board", "read", "--for", "all" } },
    }) |case| {
        try testing.expectError(case[0], parseForTest(arena, case[1], &diagnostic));
        try testing.expect(diagnostic != null);
    }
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
    const seat_only = [_][]const u8{ "AGENT_BOARD", "AGENT_BOARD_DIR", "AGENT_PEER", "AGENT_SESSION_ID" };
    for (seat_only) |name| try source.put(name, "parent");
    try source.put("AGENT_STATE_DIR", "/state");

    var plain = try childEnv(testing.allocator, &source, null);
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
    var seated = try childEnv(testing.allocator, &source, values);
    defer seated.deinit();
    inline for (comptime std.meta.fieldNames(SeatEnv)) |name| {
        try testing.expectEqualStrings(@field(values, name), seated.get(name).?);
    }
}

test "peer state combines the board, the checkpoint and log activity" {
    const testing = std.testing;
    const now_ms = 10 * stale_after_ms;
    const fresh = now_ms - stale_after_ms;
    const old = fresh - 1;
    const idle_peer: agent.Board.PeerSnapshot = .{ .name = "amy", .active = true, .joined_seq = 1, .session_id = "s", .provider = "codex", .workdir = "/w", .last_activity_ms = old };
    var running_peer = idle_peer;
    running_peer.active_run_id = "run_1";
    var recent_peer = running_peer;
    recent_peer.last_activity_ms = fresh;
    var left_peer = idle_peer;
    left_peer.active = false;

    const open: store.Session = .{ .id = "s", .selection = .{ .provider = .codex, .transport = .codex_exec, .provider_home = "/h", .workdir = "/w", .model = null, .effort = null }, .continuation = .init(.codex_exec, null) };
    var pending = open;
    pending.pending = "run_1";
    var closing = pending;
    closing.state = .closing;
    var closed = open;
    closed.state = .closed;

    for ([_]struct { PeerState, agent.Board.PeerSnapshot, ?store.Session, ?i64 }{
        .{ .left, left_peer, open, null },
        .{ .closed, idle_peer, null, null },
        .{ .closed, idle_peer, closed, null },
        .{ .closed, running_peer, closing, fresh },
        .{ .idle, idle_peer, open, null },
        .{ .pending, idle_peer, pending, null },
        .{ .running, running_peer, pending, fresh },
        .{ .stale, recent_peer, pending, old },
        .{ .running, recent_peer, pending, null },
        .{ .stale, running_peer, pending, null },
    }) |case| try testing.expectEqual(case[0], derivePeerState(case[1], case[2], case[3], now_ms));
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
        "--secret=s",
    }) |option| {
        for ([_][]const [:0]const u8{
            &.{ "--resume", "session_1", option, "--interrupt" },
            &.{ "--to", "amy", option, "--steer", "hi" },
        }) |argv| try testing.expectError(error.UnexpectedArgument, parseForTest(arena, argv, &diagnostic));
    }
}

test "secret commands parse and refuse secret values on argv" {
    const testing = std.testing;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var diagnostic: ?[]const u8 = null;

    for ([_][]const [:0]const u8{ &.{"secret"}, &.{ "secret", "--help" }, &.{ "secret", "-h" }, &.{ "secret", "set", "--help" } }) |argv| {
        try testing.expectEqual(SecretVerb.help, (try parseForTest(arena, argv, &diagnostic)).secret_command.?.verb);
    }
    const set = (try parseForTest(arena, &.{ "secret", "set", "diffusion" }, &diagnostic)).secret_command.?;
    try testing.expectEqual(SecretVerb.set, set.verb);
    try testing.expectEqualStrings("diffusion", set.name.?);

    const list = (try parseForTest(arena, &.{ "secret", "list", "--json" }, &diagnostic)).secret_command.?;
    try testing.expectEqual(SecretVerb.list, list.verb);
    try testing.expect(list.json);

    const del = (try parseForTest(arena, &.{ "secret", "delete", "diffusion" }, &diagnostic)).secret_command.?;
    try testing.expectEqual(SecretVerb.delete, del.verb);
    try testing.expectEqualStrings("diffusion", del.name.?);

    const prompt = try parseForTest(arena, &.{ "--", "secret" }, &diagnostic);
    try testing.expect(prompt.secret_command == null);
    try testing.expectEqualStrings("secret", prompt.prompt.?.text);

    // Passing a secret value on argv must be rejected with clear guidance.
    try testing.expectError(error.UnexpectedArgument, parseForTest(arena, &.{ "secret", "set", "diffusion", "sk-never-argv" }, &diagnostic));
    try testing.expect(std.mem.find(u8, diagnostic.?, "Do not pass secret values") != null);
    try testing.expect(std.mem.find(u8, diagnostic.?, "sk-never-argv") == null);

    for ([_]struct { anyerror, []const [:0]const u8 }{
        .{ error.UnexpectedArgument, &.{ "secret", "get", "diffusion" } },
        .{ error.UnexpectedArgument, &.{ "secret", "list", "extra" } },
        .{ error.UnexpectedArgument, &.{ "secret", "set", "diffusion", "--json" } },
        .{ error.UnexpectedArgument, &.{ "--state-dir", "/s", "secret", "list" } },
        .{ error.MissingSecretName, &.{ "secret", "set" } },
        .{ error.MissingSecretName, &.{ "secret", "delete" } },
        .{ error.InvalidSecretName, &.{ "secret", "set", "bad/name" } },
        .{ error.UnknownOption, &.{ "secret", "list", "--nope" } },
    }) |case| {
        try testing.expectError(case[0], parseForTest(arena, case[1], &diagnostic));
        try testing.expect(diagnostic != null);
    }
}

test "Output.announce prints access with source and stamps monotonic ts_ms in events mode" {
    const testing = std.testing;
    const io = testing.io;
    const paths: RunPaths = .{ .session = "/s/session.json", .run = "/s/run.json", .events = "/s/events.jsonl" };
    const sample_run: store.Run = .{
        .id = "run_00000000000000000000000000000000",
        .session_id = "session_00000000000000000000000000000000",
        .forked_from = null,
        .selection = .{ .provider = .claude, .transport = .claude, .provider_home = "/h", .workdir = "/w", .model = "sonnet", .effort = .low },
        .prompt = "hi",
        .access = .@"read-only",
        .idle_timeout_ms = 600_000,
        .schema_path = null,
        .started_ms = 1,
    };

    var plain: Io.Writer.Allocating = .init(testing.allocator);
    defer plain.deinit();
    const plain_out: Output = .{ .io = io, .events = .none, .writer = &plain.writer };
    try plain_out.announce(paths, sample_run, "agent --resume id --access read-only", "--access");
    try testing.expect(std.mem.find(u8, plain.written(), "Access read-only (--access)\n") != null);

    var json_out: Io.Writer.Allocating = .init(testing.allocator);
    defer json_out.deinit();
    const ev_out: Output = .{ .io = io, .events = .action, .writer = &json_out.writer };
    try ev_out.announce(paths, sample_run, "agent --resume id --access read-only", "--access");
    try ev_out.finished(sample_run, "agent --resume id --access read-only", null, null);
    var lines = std.mem.tokenizeScalar(u8, json_out.written(), '\n');
    var prev_ts: i64 = 1_700_000_000_000;
    var count: usize = 0;
    while (lines.next()) |raw| {
        var scratch = std.heap.ArenaAllocator.init(testing.allocator);
        defer scratch.deinit();
        const ev = try Codec(agent.Event).decode(scratch.allocator(), raw, null);
        const ts: i64 = switch (ev) {
            inline else => |p| p.ts_ms,
        };
        try testing.expect(ts > 1_700_000_000_000);
        try testing.expect(ts >= prev_ts);
        prev_ts = ts;
        count += 1;
    }
    try testing.expectEqual(2, count);
}

test "Sink.onEvent survives a broken stderr writer and keeps logging events with timestamps" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const root = try std.fs.path.join(arena, &.{ try tmp.dir.realPathFileAlloc(io, ".", arena), "zig/sessions" });
    var owner = try store.Owner.create(io, arena, root, .{
        .provider = .claude,
        .transport = .claude,
        .provider_home = "/h",
        .workdir = "/w",
        .model = "sonnet",
        .effort = .low,
    });
    defer owner.deinit();
    var attempt = try owner.begin(arena, .{ .prompt = "hi", .access = .full }, null);
    defer attempt.dir.close(io);

    // Fixed zero-capacity writer always returns error.WriteFailed on flush/write.
    var broken_buf: [0]u8 = .{};
    var broken_stderr: Io.Writer = .fixed(&broken_buf);
    var log_out: Io.Writer.Allocating = .init(testing.allocator);
    defer log_out.deinit();
    var sink: Sink = .{
        .output = .{ .io = io, .events = .action, .writer = &broken_stderr },
        .attempt = &attempt,
        .arena = arena,
        .log = &log_out.writer,
    };
    try sink.onEvent(.{ .text = .{ .text = "first" } });
    try testing.expect(sink.stderr_lost);
    try sink.onEvent(.{ .text = .{ .text = "second" } });
    try testing.expectEqual(2, std.mem.countScalar(u8, log_out.written(), '\n'));
    try testing.expect(std.mem.find(u8, log_out.written(), "\"ts_ms\":") != null);
    try testing.expect(std.mem.find(u8, log_out.written(), "\"ts_ms\":0") == null);
}

test "Signals catches SIGHUP when not ignored and preserves SIG.IGN for nohup" {
    const testing = std.testing;
    var saved_hup: std.posix.Sigaction = undefined;
    std.posix.sigaction(.HUP, null, &saved_hup);
    defer std.posix.sigaction(.HUP, &saved_hup, null);

    // Case 1: SIGHUP is default -> Signals installs handler and cancel triggers.
    const dfl: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.DFL },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.HUP, &dfl, null);
    {
        var sigs: Signals = .{};
        try sigs.install();
        defer sigs.restore();
        try testing.expect(sigs.hup_installed);
        try std.posix.raise(.HUP);
        try testing.expect(try sigs.cancel.isTriggered());
    }

    // Case 2: SIGHUP is ignored (nohup) -> Signals leaves it ignored.
    const ign: std.posix.Sigaction = .{
        .handler = .{ .handler = std.posix.SIG.IGN },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.HUP, &ign, null);
    {
        var sigs: Signals = .{};
        try sigs.install();
        defer sigs.restore();
        try testing.expect(!sigs.hup_installed);
        try std.posix.raise(.HUP);
        try testing.expect(!try sigs.cancel.isTriggered());
    }
}
