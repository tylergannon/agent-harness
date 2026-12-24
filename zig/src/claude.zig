const std = @import("std");
const agent = @import("root.zig");
const process = @import("process.zig");
const ws = @import("ws.zig");
const steeringFd = @import("control.zig").steeringFd;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Deadline = Io.Clock.Timestamp;
const Steering = agent.Steering;
const Json = agent.codec.Json;
const posix = std.posix;
const eql = std.mem.eql;

const read_only_tools = [_][]const u8{ "Read", "Glob", "Grep" };
/// The tool Claude answers a JSON schema with.
const structured_output = "StructuredOutput";

/// A cold start can be slow, and nothing has been submitted by then.
const init_timeout: Io.Duration = .fromSeconds(60);
const write_timeout: Io.Duration = .fromSeconds(5);
const interrupt_grace: Io.Duration = .fromSeconds(3);
/// A signal has to end the turn within a second, including the kill that follows.
const cancel_grace: Io.Duration = .fromMilliseconds(400);
/// How long an early steer waits for Claude to reach `status: requesting`.
const early_steer_grace: Io.Duration = .fromSeconds(6);
/// What Claude gets at least to exit once an interrupt has settled the turn.
const exit_grace: Io.Duration = .fromSeconds(1);
/// How often a wait looks for Io cancellation, which has no descriptor.
const poll_interval: Io.Duration = .fromMilliseconds(100);

pub const Claude = struct {
    workdir: []const u8 = ".",
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    /// Optional environment borrowed for the provider's subprocess.
    environ_map: ?*const std.process.Environ.Map = null,
    /// Once Claude binds a session, subsequent turns resume that ID.
    session: union(enum) { fresh, existing: [36]u8, fork: [36]u8 } = .fresh,

    /// Restricts this turn's tools. MCP servers are off under an `allow`.
    tools: ?agent.ToolFilter = null,

    pub fn validate(access: agent.Access, effort: ?agent.Effort) !void {
        if (access == .workspace) return error.ClaudeWorkspaceUnsupported;
        if (effort == .none or effort == .minimal) return error.InvalidEffort;
    }

    /// Also rejects a filter that would allow more than `access` does.
    pub fn validateWithTools(access: agent.Access, effort: ?agent.Effort, tools: ?agent.ToolFilter) !void {
        try validate(access, effort);
        const names = switch (tools orelse return) {
            .allow => |names| names,
            .deny => return,
        };
        for (names) |name| {
            if (std.mem.startsWith(u8, name, "mcp__")) return error.UnsupportedToolFilter;
            if (access == .@"read-only" and !contains(&read_only_tools, name) and !eql(u8, name, structured_output))
                return error.UnsupportedToolFilter;
        }
    }

    pub fn runTurn(self: *Claude, io: Io, gpa: Allocator, turn: agent.Turn, sink: anytype) !agent.Result {
        try validateWithTools(turn.access, self.effort, self.tools);
        var arena_state: ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const schema = if (turn.schema_path) |path| try Io.Dir.cwd().readFileAlloc(io, path, arena, .unlimited) else null;

        var env = if (self.environ_map) |map| try map.clone(gpa) else null;
        defer if (env) |*map| map.deinit();
        if (env) |*map| {
            _ = map.swapRemove("CLAUDECODE");
            _ = map.swapRemove("CLAUDE_CODE_EFFORT_LEVEL");
        }

        // Binding changes the session, and this must not change with it.
        const resumed: ?[36]u8 = if (self.session == .existing) self.session.existing else null;
        var stream: Stream = .{
            .io = io,
            .claude = self,
            .structured = schema != null,
            .prompt = turn.prompt,
            .conversation = if (resumed) |*id| id else "",
        };
        defer if (stream.step) |s| s.arena.deinit();
        errdefer if (stream.result) |result| result.deinit(gpa);
        const term = try converse(io, gpa, .{
            .argv = try self.arguments(arena, turn.access, schema, turn.board_tools),
            .cwd = .{ .path = self.workdir },
            .environ_map = if (env) |*map| map else null,
        }, turn, &stream, sink);
        if (stream.terminationError(term)) |err| return err;
        return stream.result orelse error.IncompleteTurn;
    }

    fn arguments(self: *const Claude, arena: Allocator, access: agent.Access, schema: ?[]const u8, board_tools: ?agent.BoardTools) ![]const []const u8 {
        var args: std.ArrayList([]const u8) = .empty;
        try args.appendSlice(arena, &.{ "claude", "-p", "--verbose", "--output-format", "stream-json", "--input-format", "stream-json", "--include-partial-messages" });
        const read_only = access == .@"read-only";
        const allowed: ?[]const []const u8, const denied: []const []const u8 = if (self.tools) |filter| switch (filter) {
            .allow => |names| .{ names, &.{} },
            .deny => |names| .{ if (read_only) &read_only_tools else null, names },
        } else .{ if (read_only) &read_only_tools else null, &.{} };

        try args.appendSlice(arena, if (read_only) &.{ "--permission-mode", "dontAsk" } else &.{"--dangerously-skip-permissions"});
        if (allowed) |names| {
            var list: []const u8 = try std.mem.join(arena, ",", names);
            if (schema != null and !contains(names, structured_output))
                list = if (names.len == 0) structured_output else try std.mem.concat(arena, u8, &.{ list, ",", structured_output });
            try args.appendSlice(arena, &.{ "--tools", list });
            // dontAsk refuses whatever is not approved in advance. --tools
            // names built-in tools only, so the board's are approved here alone.
            if (read_only) {
                const approved = if (board_tools == null) list else try std.mem.concat(arena, u8, &.{
                    list, if (list.len == 0) "" else ",", "mcp__" ++ agent.BoardTools.server ++ "__" ++ agent.BoardTools.names[0] ++ ",mcp__" ++ agent.BoardTools.server ++ "__" ++ agent.BoardTools.names[1],
                });
                try args.appendSlice(arena, &.{ "--allowed-tools", approved });
            }
            // --tools covers the built-in tools only.
            try args.append(arena, "--strict-mcp-config");
        }
        if (board_tools) |tools| {
            var config: Io.Writer.Allocating = .init(arena);
            try config.writer.writeAll("{\"mcpServers\":{\"" ++ agent.BoardTools.server ++ "\":");
            try tools.writeServerJson(&config.writer);
            try config.writer.writeAll("}}");
            try args.appendSlice(arena, &.{ "--mcp-config", config.written() });
        }
        if (denied.len > 0) try args.appendSlice(arena, &.{ "--disallowed-tools", try std.mem.join(arena, ",", denied) });
        if (self.model) |model| try args.appendSlice(arena, &.{ "--model", model });
        if (self.effort) |effort| try args.appendSlice(arena, &.{ "--effort", @tagName(effort) });
        switch (self.session) {
            .fresh => {},
            .existing => |*id| try args.appendSlice(arena, &.{ "--resume", id }),
            .fork => |*id| try args.appendSlice(arena, &.{ "--resume", id, "--fork-session" }),
        }
        if (schema) |bytes| try args.appendSlice(arena, &.{ "--json-schema", bytes });
        return args.items;
    }

    /// Claude ignores a name it does not know, which would leave a denied tool
    /// enabled. `advertised` lists the tools left after the filter, so a
    /// working deny is missing from it.
    fn misnamedTool(self: *const Claude, advertised: []const []const u8) ?[]const u8 {
        switch (self.tools orelse return null) {
            .allow => |names| for (names) |name| {
                // Only offered together with a schema.
                if (eql(u8, name, structured_output)) continue;
                if (!contains(advertised, nativeName(name))) return name;
            },
            .deny => |names| for (names) |name| {
                for (advertised) |tool| if (std.ascii.eqlIgnoreCase(tool, nativeName(name))) return name;
            },
        }
        return null;
    }

    /// Claude takes either name for this tool and lists it under the older one.
    fn nativeName(name: []const u8) []const u8 {
        return if (eql(u8, name, "Agent")) "Task" else name;
    }
};

fn contains(names: []const []const u8, wanted: []const u8) bool {
    for (names) |name| if (eql(u8, name, wanted)) return true;
    return false;
}

// Outbound frames, one JSON object per line.

const Outbound = union(enum) {
    control_request: struct { request_id: []const u8, request: Request },
    control_response: struct { response: Response },
    user: struct {
        pub const json_schema = .{
            .fields = .{
                .priority = .{ .required = false },
                .origin = .{ .required = false },
            },
        };

        uuid: []const u8,
        session_id: []const u8,
        parent_tool_use_id: ?[]const u8 = null,
        priority: ?[]const u8 = null,
        origin: ?Origin = null,
        message: struct {
            role: enum { user } = .user,
            content: []const Content,
        },
    },

    const Origin = struct { kind: []const u8 };
    const Content = union(enum) { text: struct { text: []const u8 } };

    const Request = union(enum) {
        initialize: struct {},
        interrupt: struct {},

        pub const json_schema = .{ .discriminator = "subtype" };
    };
    const Response = union(enum) {
        @"error": struct { request_id: []const u8, @"error": []const u8 },

        pub const json_schema = .{ .discriminator = "subtype" };
    };

    const initialize_id = "agent-initialize";
    const interrupt_id = "agent-interrupt";
    const initialize: Outbound = .{ .control_request = .{ .request_id = initialize_id, .request = .{ .initialize = .{} } } };
    const interrupt: Outbound = .{ .control_request = .{ .request_id = interrupt_id, .request = .{ .interrupt = .{} } } };

    fn encode(self: Outbound, gpa: Allocator) ![]const u8 {
        var out: Io.Writer.Allocating = .init(gpa);
        defer out.deinit();
        Json(Outbound).encode(&out.writer, self) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => |e| return e,
        };
        out.writer.writeByte('\n') catch return error.OutOfMemory;
        return out.toOwnedSlice();
    }
};

/// Claude's stdin. One task owns the pipe and writes queued frames, so a full
/// pipe never keeps the turn from reading Claude's output.
const Input = struct {
    io: Io,
    gpa: Allocator,
    mutex: Io.Mutex = .init,
    ready: Io.Condition = .init,
    frames: std.Deque([]const u8) = .empty,
    /// Ends the input once the queue is empty.
    closed: bool = false,
    failed: bool = false,
    queued: usize = 0,
    written: usize = 0,
    /// Triggered whenever `written` or `failed` changes.
    progress: process.Wake,
    stop: agent.Cancel,
    writer: Io.Group = .init,

    fn init(io: Io, gpa: Allocator) !Input {
        var progress: process.Wake = try .init();
        errdefer progress.deinit();
        return .{ .io = io, .gpa = gpa, .progress = progress, .stop = try .init() };
    }

    /// The task owns `stdin` once this succeeds. Keep the input in place.
    fn start(self: *Input, stdin: Io.File) !void {
        try ws.Posix.setNonblocking(stdin.handle);
        try self.writer.concurrent(self.io, write, .{ self, stdin });
    }

    fn deinit(self: *Input) void {
        self.stop.trigger();
        self.writer.cancel(self.io);
        while (self.frames.popFront()) |frame| self.gpa.free(frame);
        self.frames.deinit(self.gpa);
        self.progress.deinit();
        self.stop.deinit();
        self.* = undefined;
    }

    /// The frame's number, or null when Claude can no longer be reached.
    fn send(self: *Input, frame: Outbound) !?usize {
        const bytes = try frame.encode(self.gpa);
        errdefer self.gpa.free(bytes);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed or self.failed) {
            self.gpa.free(bytes);
            return null;
        }
        try self.frames.pushBack(self.gpa, bytes);
        self.queued += 1;
        self.ready.signal(self.io);
        return self.queued;
    }

    fn close(self: *Input) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.closed = true;
        self.ready.signal(self.io);
    }

    fn delivery(self: *Input, frame: usize) enum { pending, written, failed } {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.written >= frame) return .written;
        return if (self.failed) .failed else .pending;
    }

    fn write(self: *Input, stdin: Io.File) Io.Cancelable!void {
        defer stdin.close(self.io);
        while (try self.next()) |frame| {
            defer self.gpa.free(frame);
            const result = writeFrame(self.io, stdin.handle, frame, &self.stop);
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            defer self.progress.trigger();
            if (result) |_| {
                self.written += 1;
            } else |_| {
                // Claude has left or stopped reading, and may have half a frame.
                self.failed = true;
                return;
            }
        }
    }

    fn next(self: *Input) Io.Cancelable!?[]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        while (true) {
            if (self.frames.popFront()) |frame| return frame;
            if (self.closed) return null;
            try self.ready.wait(self.io, &self.mutex);
        }
    }

    fn writeFrame(io: Io, fd: posix.fd_t, frame: []const u8, stop: *const agent.Cancel) !void {
        const end = within(io, write_timeout);
        var rest = frame;
        while (rest.len > 0) {
            try ws.Posix.waitReady(fd, io, posix.POLL.OUT, end, stop);
            const rc = posix.system.write(fd, rest.ptr, rest.len);
            switch (posix.errno(rc)) {
                .SUCCESS => rest = rest[@intCast(rc)..],
                .INTR, .AGAIN => {},
                .PIPE => return error.BrokenPipe,
                else => |err| return posix.unexpectedErrno(err),
            }
        }
    }
};

/// Complete lines from one of Claude's output pipes.
const Output = struct {
    file: Io.File,
    buf: std.ArrayList(u8) = .empty,
    /// The start of the next line, and how far it was searched for its end.
    start: usize = 0,
    searched: usize = 0,
    ended: bool = false,

    fn poll(self: *const Output) posix.pollfd {
        return .{ .fd = if (self.ended) -1 else self.file.handle, .events = posix.POLL.IN, .revents = 0 };
    }

    fn fill(self: *Output, gpa: Allocator) !void {
        self.buf.replaceRangeAssumeCapacity(0, self.start, &.{});
        self.searched -= self.start;
        self.start = 0;
        try self.buf.ensureUnusedCapacity(gpa, 64 * 1024);
        const n = try posix.read(self.file.handle, self.buf.unusedCapacitySlice());
        self.buf.items.len += n;
        self.ended = n == 0;
    }

    /// Valid until the next fill.
    fn next(self: *Output) ?[]const u8 {
        const end = std.mem.findScalarPos(u8, self.buf.items, self.searched, '\n') orelse {
            self.searched = self.buf.items.len;
            return null;
        };
        defer {
            self.start = end + 1;
            self.searched = self.start;
        }
        return self.buf.items[self.start..end];
    }

    fn rest(self: *const Output) []const u8 {
        return self.buf.items[self.start..];
    }
};

/// Answers steers and interrupts on the turn's own thread, one at a time.
const Control = struct {
    io: Io,
    gpa: Allocator,
    steering: ?*Steering,
    input: *Input,
    stream: *Stream,
    state: union(enum) {
        ready,
        /// A claimed steer waiting for Claude to reach `status: requesting`.
        waiting_live: struct { text: []const u8, deadline: Deadline },
        /// Legacy Claude (< 2.1.286): waiting for interrupt to settle before sending steer.
        interrupting_steer: struct { text: []const u8, deadline: Deadline },
        /// A claimed steer whose frame is queued on stdin.
        steering: struct { frame: usize, text: []const u8, prev_uuid: ?[36]u8 },
        /// An interrupt waiting for Claude's result. `caller` is false for signal/idle stops.
        interrupting: struct { deadline: Deadline, caller: bool, fallback_err: anyerror },
        /// The interrupt was answered. Claude has until then to exit.
        settled: Deadline,
    } = .ready,
    /// How the turn ended once an interrupt settles it.
    stopped: error{ TurnInterrupted, TurnTimedOut, Cancelled } = error.TurnInterrupted,

    /// No claimed command goes unanswered, whatever ended the turn.
    fn deinit(self: *Control) void {
        switch (self.state) {
            .waiting_live, .interrupting_steer => self.respond(.uncertain, "Claude stopped before it confirmed the command."),
            .steering => |s| {
                self.gpa.free(s.text);
                self.respond(.uncertain, "Claude stopped before it confirmed the command.");
            },
            .interrupting => |i| {
                if (i.caller) self.respond(.uncertain, "Claude stopped before it confirmed the command.") else self.state = .ready;
            },
            .ready, .settled => {},
        }
    }

    fn respond(self: *Control, status: agent.control.ReceiptStatus, detail: []const u8) void {
        self.steering.?.respond(self.io, .{ .status = status, .detail = detail });
        self.state = .ready;
    }

    fn isStopping(self: *const Control) bool {
        return self.state == .interrupting or self.state == .settled;
    }

    fn hasCaller(self: *const Control) bool {
        return switch (self.state) {
            .interrupting => |i| i.caller,
            else => true,
        };
    }

    fn fallbackError(self: *const Control) anyerror {
        return switch (self.state) {
            .interrupting => |i| i.fallback_err,
            else => error.Cancelled,
        };
    }

    fn deadline(self: *const Control) ?Deadline {
        return switch (self.state) {
            .waiting_live => |w| w.deadline,
            .interrupting_steer => |w| w.deadline,
            .interrupting => |i| i.deadline,
            .settled => |end| end,
            .ready, .steering => null,
        };
    }

    /// Initiates a graceful interrupt on behalf of a signal or idle timeout (no steering caller).
    fn stopFor(self: *Control, fallback_err: error{ Cancelled, IdleTimeout }) !void {
        const sent = try self.input.send(.interrupt) != null;
        const grace = switch (fallback_err) {
            // Nobody continues a turn that a signal stopped. The interrupt
            // lets Claude end the command it is running.
            error.Cancelled => grace: {
                self.stopped = error.Cancelled;
                break :grace cancel_grace;
            },
            error.IdleTimeout => grace: {
                self.stopped = error.TurnTimedOut;
                break :grace interrupt_grace;
            },
        };
        self.stream.interrupt = .requested;
        self.state = .{ .interrupting = .{
            .deadline = within(self.io, if (sent) grace else .zero),
            .caller = false,
            .fallback_err = fallback_err,
        } };
    }

    /// Settles any in-flight or waiting steer when a matching result has already arrived.
    fn settleCompleted(self: *Control, sink: anytype) !void {
        switch (self.state) {
            .steering => |s| {
                const text = s.text;
                defer self.gpa.free(text);
                self.respond(.steered, "Sent to active Claude stream (model consumption is asynchronous).");
                try emitSteerSent(self.gpa, text, sink);
            },
            .waiting_live, .interrupting_steer => self.respond(.idle, "Turn already finished."),
            .ready => if (self.steering) |steering| if (steering.take(self.io) != null) {
                self.respond(.idle, "Turn already finished.");
            },
            .interrupting, .settled => {},
        }
    }

    /// InterruptIgnored leaves the interrupt claimed until Claude is stopped.
    fn advance(self: *Control, sink: anytype) !void {
        switch (self.state) {
            .ready => if (self.steering) |steering| if (steering.take(self.io)) |action| switch (action) {
                .steer => |command| try self.steer(command.text),
                .interrupt => try self.interrupt(),
            },
            .waiting_live => |w| {
                if (self.stream.hasEnded()) {
                    self.respond(.idle, "Turn already finished.");
                } else if (self.stream.live) {
                    try self.deliverSteer(w.text);
                } else if (expired(self.io, w.deadline)) {
                    self.respond(.uncertain, "Turn is not yet accepting steers.");
                }
            },
            .interrupting_steer => |w| {
                if (self.stream.hasEnded()) {
                    self.stream.interrupt = .none;
                    self.respond(.idle, "Turn already finished.");
                } else if (self.stream.interrupt == .steer_interrupted) {
                    self.stream.interrupt = .none;
                    try self.sendSteerFrame(w.text, false);
                } else if (expired(self.io, w.deadline)) {
                    self.stream.interrupt = .none;
                    self.respond(.uncertain, "Claude did not settle interrupt before steer.");
                }
            },
            .steering => |s| switch (self.input.delivery(s.frame)) {
                .pending => {},
                .failed => {
                    self.stream.last_uuid = s.prev_uuid;
                    self.gpa.free(s.text);
                    self.respond(.uncertain, "Claude stopped reading its input before the steer was sent.");
                },
                .written => {
                    const text = s.text;
                    defer self.gpa.free(text);
                    self.respond(.steered, "Sent to active Claude stream (model consumption is asynchronous).");
                    try emitSteerSent(self.gpa, text, sink);
                },
            },
            .interrupting => |i| if (self.stream.interrupt == .settled) {
                if (i.caller) self.respond(.interrupted, "Turn interrupted gracefully.");
                const soonest = within(self.io, exit_grace);
                self.state = .{ .settled = if (i.deadline.compare(.lt, soonest)) soonest else i.deadline };
            } else if (expired(self.io, i.deadline)) return error.InterruptIgnored,
            .settled => |end| if (expired(self.io, end)) return self.stopped,
        }
    }

    fn steer(self: *Control, text: []const u8) !void {
        if (self.stream.hasEnded()) return self.respond(.idle, "Turn already finished.");
        if (!self.stream.live) {
            self.state = .{ .waiting_live = .{ .text = text, .deadline = within(self.io, early_steer_grace) } };
            return;
        }
        try self.deliverSteer(text);
    }

    fn deliverSteer(self: *Control, text: []const u8) !void {
        if (self.stream.legacy_claude) {
            errdefer self.respond(.uncertain, "The steer could not be sent.");
            const sent = try self.input.send(.interrupt) != null;
            if (!sent) return self.respond(.uncertain, "Claude has stopped reading its input.");
            self.stream.interrupt = .steer_interrupt;
            self.state = .{ .interrupting_steer = .{ .text = text, .deadline = within(self.io, interrupt_grace) } };
            return;
        }
        try self.sendSteerFrame(text, true);
    }

    fn sendSteerFrame(self: *Control, text: []const u8, with_priority: bool) !void {
        errdefer self.respond(.uncertain, "The steer could not be sent.");
        var arena: ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const clean = try process.sanitizeUtf8(arena.allocator(), text);
        const owned = try self.gpa.dupe(u8, clean);
        errdefer self.gpa.free(owned);
        const prev_uuid = self.stream.last_uuid;
        const uuid = newUuid(self.stream.io);
        const frame = try self.input.send(self.stream.steerFrame(&uuid, &.{.{ .text = .{ .text = owned } }}, with_priority)) orelse {
            self.gpa.free(owned);
            return self.respond(.uncertain, "Claude has stopped reading its input.");
        };
        self.stream.last_uuid = uuid;
        self.stream.saw_requesting = false;
        self.state = .{ .steering = .{ .frame = frame, .text = owned, .prev_uuid = prev_uuid } };
    }

    fn interrupt(self: *Control) !void {
        errdefer self.respond(.uncertain, "The interrupt could not be sent.");
        if (self.stream.hasEnded()) return self.respond(.idle, "Turn already finished.");
        if (!self.stream.submitted) {
            self.respond(.interrupted, "Turn interrupted before the prompt was sent.");
            self.state = .{ .settled = within(self.io, .zero) };
            return;
        }
        const sent = try self.input.send(.interrupt) != null;
        self.stream.interrupt = .requested;
        self.state = .{ .interrupting = .{
            .deadline = within(self.io, if (sent) interrupt_grace else .zero),
            .caller = true,
            .fallback_err = error.Cancelled,
        } };
    }
};

fn emitSteerSent(gpa: Allocator, text: []const u8, sink: anytype) !void {
    const message = try std.fmt.allocPrint(gpa, "Steer sent: {s}", .{text});
    defer gpa.free(message);
    try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message } });
}

fn ignoredStderr(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "[claude-code:unrecognized_model]");
}

fn within(io: Io, duration: Io.Duration) Deadline {
    return .fromNow(io, .{ .clock = .awake, .raw = duration });
}

fn expired(io: Io, end: Deadline) bool {
    return end.durationFromNow(io).raw.nanoseconds <= 0;
}

/// Runs one turn over stream-json in both directions and reads Claude's output
/// to its end. The outcome is in `stream`.
fn converse(io: Io, gpa: Allocator, options: std.process.SpawnOptions, turn: agent.Turn, stream: *Stream, sink: anytype) !std.process.Child.Term {
    try process.checkCancelled(turn.cancel);
    var spawn = options;
    spawn.stdin = .pipe;
    spawn.stdout = .pipe;
    spawn.stderr = .pipe;
    spawn.pgid = 0;
    var child = try process.spawnProvider(io, gpa, spawn, sink);
    const pgid = child.id.?;
    var finished = false;
    defer process.cleanup(io, &child, if (finished) null else pgid);

    var input: Input = try .init(io, gpa);
    defer input.deinit();
    try input.start(child.stdin.?);
    child.stdin = null; // The writer owns this handle from here on.
    stream.input = &input;
    defer stream.input = null;
    var control: Control = .{ .io = io, .gpa = gpa, .steering = turn.steering, .input = &input, .stream = stream };
    defer control.deinit();

    var out: Output = .{ .file = child.stdout.? };
    defer out.buf.deinit(gpa);
    var err: Output = .{ .file = child.stderr.? };
    defer err.buf.deinit(gpa);
    var scratch: ArenaAllocator = .init(gpa);
    defer scratch.deinit();

    _ = try input.send(.initialize);
    const init_end = within(io, init_timeout);
    var idle = process.idleDeadline(io, turn.idle_timeout);
    while (true) {
        try io.checkCancel();
        if (stream.result != null) {
            try control.settleCompleted(sink);
            return .{ .exited = 0 };
        }
        if (!control.isStopping()) {
            if (process.checkCancelled(turn.cancel)) {} else |e| {
                if (e == error.Cancelled and stream.submitted and !stream.hasEnded() and control.state == .ready) {
                    try control.stopFor(error.Cancelled);
                } else {
                    return e;
                }
            }
        } else if (control.state == .settled) {
            process.checkCancelled(turn.cancel) catch return control.stopped;
        }
        control.advance(sink) catch |e| {
            if (e != error.InterruptIgnored) return e;
            const fallback = control.fallbackError();
            process.Posix.terminate(io, &child, pgid);
            finished = true;
            if (control.hasCaller()) {
                control.respond(.uncertain, "Interrupt sent; child required forced termination.");
            } else {
                control.state = .ready;
            }
            return fallback;
        };
        if (out.ended and err.ended) break;

        const stopping = control.isStopping();
        var end = within(io, poll_interval);
        if (control.deadline()) |d| end = earlier(end, d);
        if (!stopping) {
            if (stream.hasOpenTool()) {
                idle = process.idleDeadline(io, turn.idle_timeout);
            } else if (idle) |d| {
                if (expired(io, d)) {
                    if (stream.submitted and !stream.hasEnded() and control.state == .ready) {
                        try control.stopFor(error.IdleTimeout);
                        continue;
                    }
                    return error.IdleTimeout;
                }
                end = earlier(end, d);
            }
            if (!stream.submitted) {
                if (expired(io, init_end)) {
                    try sink.onEvent(agent.Event{ .diagnostic = .{ .message = "Claude did not finish starting within 60 seconds.", .failure = true } });
                    return error.ClaudeFailed;
                }
                end = earlier(end, init_end);
            }
        }
        var fds = [_]posix.pollfd{
            out.poll(),
            err.poll(),
            .{ .fd = input.progress.pollFd(), .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (!stopping) if (turn.cancel) |cancel| process.cancelFd(cancel) else -1 else -1, .events = posix.POLL.IN, .revents = 0 },
            // A command that arrives behind a claimed one waits its turn.
            .{ .fd = if (control.state == .ready) if (turn.steering) |steering| steeringFd(steering) else -1 else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        const remaining = @max(0, end.durationFromNow(io).raw.nanoseconds);
        _ = try posix.poll(&fds, @intCast(std.math.divCeil(i96, remaining, std.time.ns_per_ms) catch unreachable));
        if (fds[2].revents != 0) input.progress.drain();
        if (fds[0].revents != 0 or fds[1].revents != 0) idle = process.idleDeadline(io, turn.idle_timeout);
        if (fds[1].revents != 0) {
            try err.fill(gpa);
            while (err.next()) |line| {
                if (!ignoredStderr(line)) try process.emitDiagnostic(&scratch, line, sink);
            }
            if (err.ended and err.rest().len > 0 and !ignoredStderr(err.rest())) {
                try process.emitDiagnostic(&scratch, err.rest(), sink);
            }
        }
        if (fds[0].revents != 0) {
            try out.fill(gpa);
            while (out.next()) |line| {
                try stream.onLine(gpa, scratch.allocator(), line, sink);
                _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
                if (stream.result != null) break;
            }
        }
    }
    if (control.state == .settled) {
        _ = process.waitForExit(io, &child, control.deadline(), null) catch return control.stopped;
        finished = true;
        return control.stopped;
    }
    if (out.rest().len > 0) return error.IncompleteTurn;
    const term = try process.waitForExit(io, &child, idle, turn.cancel);
    finished = true;
    return term;
}

fn earlier(a: Deadline, b: Deadline) Deadline {
    return if (b.compare(.lt, a)) b else a;
}

const Counters = struct {
    input_tokens: ?u64 = null,
    output_tokens: ?u64 = null,
    cache_read_input_tokens: ?u64 = null,
    cache_creation_input_tokens: ?u64 = null,
    output_tokens_details: ?struct { thinking_tokens: u64 = 0 } = null,

    // message_start supplies the prompt counts. A delta replaces only
    // the counters it contains, with output still inclusive of thinking.
    fn update(self: *Counters, newer: Counters) void {
        inline for (@typeInfo(Counters).@"struct".field_names) |f| {
            if (@field(newer, f)) |value| @field(self, f) = value;
        }
    }

    fn tokens(self: Counters) agent.Tokens {
        const thinking = if (self.output_tokens_details) |d| d.thinking_tokens else 0;
        return .{
            .input = self.input_tokens orelse 0,
            .output = (self.output_tokens orelse 0) -| thinking,
            .reasoning = thinking,
            .cache = .{ .read = self.cache_read_input_tokens orelse 0, .write = self.cache_creation_input_tokens orelse 0 },
        };
    }
};

const Partial = struct {
    type: []const u8,
    message: ?struct { id: []const u8, model: []const u8, usage: Counters = .{} } = null,
    index: usize = 0,
    content_block: ?struct { type: []const u8, id: ?[]const u8 = null, name: ?[]const u8 = null } = null,
    delta: struct {
        text: ?[]const u8 = null,
        thinking: ?[]const u8 = null,
        partial_json: ?[]const u8 = null,
        stop_reason: ?[]const u8 = null,
    } = .{},
    usage: Counters = .{},
};

// Only pending tool IDs and the stop reason have to outlive the line buffer. The
// assistant frames already carry complete blocks, including tool input.
const Step = struct {
    arena: std.heap.ArenaAllocator,
    num: u32,
    index: ?usize = null,
    pending: std.StringHashMapUnmanaged(void) = .empty,
    usage: Counters,
    reason: ?[]const u8 = null,
    streamed: bool = false,

    fn accept(self: *Step, part: Partial, sink: anytype) !void {
        if (part.content_block) |block| {
            self.index = part.index;
            const kind: agent.PartKind = if (eql(u8, block.type, "text"))
                .text
            else if (eql(u8, block.type, "thinking"))
                .reasoning
            else if (eql(u8, block.type, "tool_use"))
                .tool_input
            else
                return;
            try sink.onEvent(agent.Event{ .part_started = .{
                .step = self.num,
                .index = part.index,
                .kind = kind,
                .id = block.id,
                .name = block.name,
            } });
        } else if (eql(u8, part.type, "content_block_delta")) {
            const d = part.delta;
            try sink.onEvent(agent.Event{ .part_delta = .{
                .step = self.num,
                .index = part.index,
                .kind = if (d.text != null) .text else if (d.thinking != null) .reasoning else .tool_input,
                .delta = d.text orelse d.thinking orelse d.partial_json orelse return,
            } });
        } else if (eql(u8, part.type, "message_delta")) {
            if (part.delta.stop_reason) |reason| self.reason = try self.arena.allocator().dupe(u8, reason);
            self.usage.update(part.usage);
        } else if (eql(u8, part.type, "message_stop")) {
            self.streamed = true;
            try sink.onEvent(agent.Event{ .step_streamed = .{ .step = self.num } });
        }
    }
};

const Block = struct {
    type: []const u8,
    text: []const u8 = "",
    thinking: []const u8 = "",
    id: []const u8 = "",
    name: []const u8 = "",
    input: std.json.Value = .null,
    tool_use_id: []const u8 = "",
    is_error: bool = false,
    content: std.json.Value = .null,

    fn inputString(self: Block, key: []const u8) ?[]const u8 {
        if (self.input != .object) return null;
        const value = self.input.object.get(key) orelse return null;
        return if (value == .string) value.string else null;
    }
};

const Message = struct {
    message: struct { content: []const Block },
    tool_use_result: FileResult = .{},

    fn emit(self: Message, scratch: Allocator, step: ?*Step, parent: ?[]const u8, from_user: bool, raw: agent.Event, sink: anytype) !void {
        for (self.message.content, 0..) |block, i| {
            const index = if (self.message.content.len > 1) i else if (step) |s| s.index else null;
            const event: agent.Event = if (eql(u8, block.type, "text") and !from_user)
                .{ .text = .{ .text = block.text, .index = index, .parent = parent } }
            else if (eql(u8, block.type, "thinking") and !from_user)
                .{ .reasoning = .{ .text = block.thinking, .index = index, .parent = parent } }
            else if (eql(u8, block.type, "tool_use"))
                .{ .tool_started = .{
                    .id = block.id,
                    .name = block.name,
                    .description = block.inputString("description"),
                    .path = block.inputString("file_path"),
                    .input_json = try std.json.Stringify.valueAlloc(scratch, block.input, .{}),
                    .index = index,
                    .parent = parent,
                } }
            else if (eql(u8, block.type, "tool_result"))
                .{ .tool_finished = .{
                    .id = block.tool_use_id,
                    .ok = !block.is_error,
                    .output = switch (block.content) {
                        .string => |text| text,
                        .null => "",
                        else => try std.json.Stringify.valueAlloc(scratch, block.content, .{}),
                    },
                    .parent = parent,
                } }
            else
                raw;
            try sink.onEvent(event);
            if (parent != null) continue;
            if (step) |s| switch (event) {
                .tool_started => |call| {
                    const arena = s.arena.allocator();
                    try s.pending.put(arena, try arena.dupe(u8, call.id), {});
                },
                .tool_finished => |result| _ = s.pending.remove(result.id),
                else => {},
            };
            if (event == .tool_finished and event.tool_finished.ok and self.message.content.len == 1) {
                const change = self.tool_use_result.change orelse continue;
                try sink.onEvent(agent.Event{ .file_change = .{
                    .id = block.tool_use_id,
                    .status = "completed",
                    .changes = &.{change},
                } });
            }
        }
    }
};

// Claude attaches file metadata to the tool result, so no tool arguments
// or paths have to survive across callbacks. Other tools can return scalars.
const FileResult = struct {
    change: ?agent.FileChange = null,

    pub fn jsonParse(allocator: Allocator, source: anytype, opts: std.json.ParseOptions) std.json.ParseError(@TypeOf(source.*))!FileResult {
        if (try source.peekNextTokenType() != .object_begin) {
            try source.skipValue();
            return .{};
        }
        const file = try std.json.innerParse(struct {
            filePath: ?[]const u8 = null,
            type: []const u8 = "",
            oldString: ?[]const u8 = null,
        }, allocator, source, opts);
        const path = file.filePath orelse return .{};
        const kind: []const u8 = if (eql(u8, file.type, "create"))
            "add"
        else if (file.oldString != null or eql(u8, file.type, "update"))
            "update"
        else
            return .{};
        return .{ .change = .{ .path = path, .kind = kind } };
    }
};

const Completion = struct {
    is_error: bool = false,
    result: ?[]const u8 = null,
    structured_output: ?std.json.Value = null,
    errors: []const []const u8 = &.{},
    startup_failure_reason: ?[]const u8 = null,
    terminal_reason: ?[]const u8 = null,
    user_message_uuids: ?[]const []const u8 = null,
    usage: ?Counters = null,

    fn report(self: Completion) agent.Usage {
        return .{ .turn = if (self.usage) |u| u.tokens() else null };
    }
};

fn newUuid(io: ?Io) [36]u8 {
    var bytes: [16]u8 = undefined;
    if (io) |handle| {
        handle.random(&bytes);
    } else {
        @memset(&bytes, 0);
    }
    bytes[6] = (bytes[6] & 0x0f) | 0x40;
    bytes[8] = (bytes[8] & 0x3f) | 0x80;
    var buf: [36]u8 = undefined;
    _ = std.fmt.bufPrint(&buf, "{x}-{x}-{x}-{x}-{x}", .{
        bytes[0..4], bytes[4..6], bytes[6..8], bytes[8..10], bytes[10..16],
    }) catch unreachable;
    return buf;
}

fn parseLeadingUint(text: []const u8) ?u32 {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    if (end == 0) return null;
    return std.fmt.parseInt(u32, text[0..end], 10) catch null;
}

fn isLegacyClaudeVersion(version: ?[]const u8) bool {
    const raw = version orelse return false;
    var parts = std.mem.splitScalar(u8, raw, '.');
    const major = parseLeadingUint(parts.next() orelse return false) orelse return false;
    const minor = parseLeadingUint(parts.next() orelse return false) orelse return false;
    const patch = parseLeadingUint(parts.next() orelse return false) orelse return false;
    if (major != 2) return major < 2;
    if (minor != 1) return minor < 1;
    return patch < 286;
}

const Stream = struct {
    io: ?Io = null,
    claude: *Claude,
    structured: bool,
    bound: bool = false,
    next_step: u32 = 0,
    step: ?Step = null,
    /// The matched final answer.
    result: ?agent.Result = null,
    saw_refusal: bool = false,
    /// Null when Claude is not there to be answered.
    input: ?*Input = null,
    prompt: []const u8 = "",
    /// Goes with every message of the turn: the resumed ID, or empty when
    /// Claude is to choose one.
    conversation: []const u8 = "",
    /// UUID of the latest user message (initial prompt or steer) sent to Claude.
    last_uuid: ?[36]u8 = null,
    /// Claude is ready and the prompt is on its way.
    submitted: bool = false,
    /// Claude is working on the prompt and takes further messages.
    live: bool = false,
    /// Saw `status: requesting` for the latest submitted message (fallback for Claude < 2.1.286).
    saw_requesting: bool = false,
    /// True when `system/init` reported Claude Code older than 2.1.286.
    legacy_claude: bool = false,
    interrupt: enum { none, requested, settled, steer_interrupt, steer_interrupted } = .none,
    /// Accumulated turn tokens from skipped cut-off results before a steer's answer.
    prior_usage: ?agent.Tokens = null,

    fn hasEnded(self: *const Stream) bool {
        return self.result != null or self.saw_refusal;
    }

    fn hasOpenTool(self: *const Stream) bool {
        return if (self.step) |*s| s.pending.count() > 0 else false;
    }

    fn clearStep(self: *Stream) void {
        if (self.step) |s| s.arena.deinit();
        self.step = null;
    }

    fn addPriorUsage(self: *Stream, usage: ?Counters) void {
        const counters = usage orelse return;
        const tokens = counters.tokens();
        self.prior_usage = if (self.prior_usage) |before| plus(before, tokens) else tokens;
    }

    fn userFrame(self: *const Stream, uuid: []const u8, content: []const Outbound.Content) Outbound {
        return .{ .user = .{
            .uuid = uuid,
            .session_id = self.conversation,
            .message = .{ .content = content },
        } };
    }

    fn steerFrame(self: *const Stream, uuid: []const u8, content: []const Outbound.Content, with_priority: bool) Outbound {
        return .{ .user = .{
            .uuid = uuid,
            .session_id = self.conversation,
            .priority = if (with_priority) "now" else null,
            .origin = if (with_priority) .{ .kind = "human" } else null,
            .message = .{ .content = content },
        } };
    }

    fn send(self: *Stream, frame: Outbound) !void {
        // If Claude has left, its exit explains why.
        if (self.input) |input| _ = try input.send(frame);
    }

    /// Lets Claude exit once it has read what is already queued.
    fn finish(self: *Stream) void {
        self.live = false;
        if (self.input) |input| input.close();
    }

    fn terminationError(self: *const Stream, term: std.process.Child.Term) ?error{ ClaudeFailed, ProviderTerminated } {
        if (term != .exited) return error.ProviderTerminated;
        if (self.saw_refusal) return error.ClaudeFailed;
        if (term.exited != 0) return if (!self.bound) error.ClaudeFailed else error.ProviderTerminated;
        return null;
    }

    pub fn onLine(self: *Stream, gpa: Allocator, scratch: Allocator, line: []const u8, sink: anytype) !void {
        if (self.hasEnded() or self.interrupt == .settled) return;
        const Header = struct {
            type: []const u8,
            subtype: []const u8 = "",
            session_id: ?[]const u8 = null,
            parent_tool_use_id: ?[]const u8 = null,
            event: ?Partial = null,
        };
        const opts: std.json.ParseOptions = .{ .ignore_unknown_fields = true, .parse_numbers = false };
        const msg = std.json.parseFromSliceLeaky(Header, scratch, line, opts) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                const clean = try process.sanitizeUtf8(scratch, line);
                return sink.onEvent(agent.Event{ .diagnostic = .{ .message = clean } });
            },
        };
        const raw: agent.Event = .{ .raw_native = .{ .json = line } };
        if (eql(u8, msg.type, "control_response")) return self.onResponse(scratch, line, sink);
        if (eql(u8, msg.type, "control_request")) {
            // Claude would wait for an answer. Turns run without approvals.
            const request = try std.json.parseFromSliceLeaky(struct { request_id: []const u8 }, scratch, line, opts);
            try self.send(.{ .control_response = .{ .response = .{ .@"error" = .{
                .request_id = request.request_id,
                .@"error" = "unsupported control request",
            } } } });
            return sink.onEvent(raw);
        }
        const from_user = eql(u8, msg.type, "user");
        const is_message = eql(u8, msg.type, "assistant") or from_user;
        if (msg.parent_tool_use_id) |parent| {
            if (!is_message) return sink.onEvent(raw);
            const frame = try std.json.parseFromSliceLeaky(Message, scratch, line, opts);
            return frame.emit(scratch, null, parent, from_user, raw, sink);
        }
        if (eql(u8, msg.type, "system") and eql(u8, msg.subtype, "init")) {
            const id = try agent.nativeId(msg.session_id orelse return error.MissingThread);
            if (self.bound) {
                if (!eql(u8, &id, &self.claude.session.existing)) return error.UnexpectedThread;
                return sink.onEvent(raw);
            }
            try self.checkTools(scratch, line, opts, sink);
            const init = try std.json.parseFromSliceLeaky(struct { claude_code_version: ?[]const u8 = null }, scratch, line, opts);
            self.legacy_claude = isLegacyClaudeVersion(init.claude_code_version);
            switch (self.claude.session) {
                .fresh => {},
                .existing => |expected| if (!eql(u8, &expected, &id)) return error.UnexpectedThread,
                .fork => |parent| if (eql(u8, &parent, &id)) return error.UnexpectedThread,
            }
            self.claude.session = .{ .existing = id };
            self.bound = true;
            return sink.onEvent(agent.Event{ .session_bound = .{ .native_id = &self.claude.session.existing } });
        }
        if (self.bound) {
            if (msg.session_id) |id| if (!eql(u8, id, &self.claude.session.existing)) return error.UnexpectedThread;
        }
        if (self.bound and eql(u8, msg.type, "system") and eql(u8, msg.subtype, "status")) {
            const status = try std.json.parseFromSliceLeaky(struct { status: ?[]const u8 = null }, scratch, line, opts);
            if (!self.hasEnded() and eql(u8, status.status orelse "", "requesting")) {
                self.live = true;
                self.saw_requesting = true;
            }
        }
        if (eql(u8, msg.type, "result") and self.interrupt == .requested) {
            // Whatever it says, the turn is over and Claude has recorded it.
            self.interrupt = .settled;
            return self.finish();
        }
        if (eql(u8, msg.type, "result") and self.interrupt == .steer_interrupt) {
            const end = std.json.parseFromSliceLeaky(Completion, scratch, line, opts) catch null;
            if (end) |e| self.addPriorUsage(e.usage);
            self.clearStep();
            self.interrupt = .steer_interrupted;
            return sink.onEvent(raw);
        }
        if (eql(u8, msg.type, "result")) {
            const end = try std.json.parseFromSliceLeaky(Completion, scratch, line, opts);
            if (end.terminal_reason) |reason| if (std.mem.startsWith(u8, reason, "aborted_")) {
                self.addPriorUsage(end.usage);
                self.clearStep();
                return sink.onEvent(raw);
            };
            if (end.is_error or !eql(u8, msg.subtype, "success")) {
                if (end.startup_failure_reason) |reason| {
                    try sink.onEvent(agent.Event{ .diagnostic = .{ .message = reason, .failure = true } });
                }
                for (end.errors) |message| try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
                if (end.result) |message| try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
                self.saw_refusal = true;
                return self.finish();
            }
            if (end.user_message_uuids) |uuids| {
                if (uuids.len == 0) {
                    // Background task follow-up; ignore.
                    self.clearStep();
                    return sink.onEvent(raw);
                }
                if (self.last_uuid) |*wanted| {
                    if (!contains(uuids, wanted)) {
                        self.addPriorUsage(end.usage);
                        self.clearStep();
                        return sink.onEvent(raw);
                    }
                }
            } else if (self.submitted and !self.saw_requesting) {
                self.clearStep();
                return sink.onEvent(raw);
            }
            if (!self.bound) return error.UnexpectedTurn;
            if (msg.session_id == null) return error.MissingThread;
            const output = if (self.structured)
                try std.json.Stringify.valueAlloc(gpa, end.structured_output orelse return error.MissingStructuredOutput, .{})
            else
                try gpa.dupe(u8, end.result orelse return error.MissingAnswer);
            errdefer gpa.free(output);
            var usage = end.report();
            if (usage.turn) |now| {
                if (self.prior_usage) |before| usage.turn = plus(now, before);
            }
            self.result = .{ .output = output, .usage = usage };
            self.clearStep();
            return self.finish();
        }
        if (!is_message and msg.event == null) return sink.onEvent(raw);
        if (!self.bound) return error.UnexpectedTurn;
        if (msg.event) |part| {
            if (eql(u8, part.type, "message_start")) {
                const message = part.message orelse return error.UnexpectedTurn;
                if (self.step != null) return error.UnexpectedTurn;
                self.next_step += 1;
                try sink.onEvent(agent.Event{ .step_started = .{
                    .step = self.next_step,
                    .message_id = message.id,
                    .model = message.model,
                } });
                self.step = .{ .arena = .init(gpa), .num = self.next_step, .usage = message.usage };
                return;
            }
            if (self.step) |*step| try step.accept(part, sink);
        } else {
            const frame = try std.json.parseFromSliceLeaky(Message, scratch, line, opts);
            try frame.emit(scratch, if (self.step) |*s| s else null, null, from_user, raw, sink);
        }
        // The last tool result can precede or follow message_stop.
        if (self.step) |*step| {
            if (!step.streamed or step.pending.count() != 0) return;
            try sink.onEvent(agent.Event{ .step_ended = .{
                .step = step.num,
                .finish_reason = step.reason,
                .tokens = step.usage.tokens(),
            } });
            step.arena.deinit();
            self.step = null;
        }
    }

    fn onResponse(self: *Stream, scratch: Allocator, line: []const u8, sink: anytype) !void {
        const Frame = struct {
            response: struct { subtype: []const u8, request_id: []const u8, @"error": ?[]const u8 = null },
        };
        const response = (try std.json.parseFromSliceLeaky(Frame, scratch, line, .{ .ignore_unknown_fields = true })).response;
        if (self.submitted or !eql(u8, response.request_id, Outbound.initialize_id)) return;
        if (!eql(u8, response.subtype, "success")) {
            const message = try std.fmt.allocPrint(scratch, "Claude refused to start: {s}", .{response.@"error" orelse "no reason given"});
            try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
            return error.ClaudeFailed;
        }
        const uuid = newUuid(self.io);
        self.last_uuid = uuid;
        self.saw_requesting = false;
        try self.send(self.userFrame(&uuid, &.{.{ .text = .{ .text = self.prompt } }}));
        self.submitted = true;
    }

    fn checkTools(self: *Stream, scratch: Allocator, line: []const u8, opts: std.json.ParseOptions, sink: anytype) !void {
        const init = try std.json.parseFromSliceLeaky(struct { tools: ?[]const []const u8 = null }, scratch, line, opts);
        const name = self.claude.misnamedTool(init.tools orelse return) orelse return;
        const message = try std.fmt.allocPrint(scratch, "Configured tool '{s}' {s} The tools are: {s}.", .{
            name,
            if (self.claude.tools.? == .allow) "was not advertised by Claude init.tools." else "is not denied, since Claude init.tools still advertises it. Check its spelling.",
            try std.mem.join(scratch, ", ", init.tools.?),
        });
        try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
        return error.UnsupportedToolFilter;
    }
};

fn plus(a: agent.Tokens, b: agent.Tokens) agent.Tokens {
    return .{
        .input = a.input +| b.input,
        .output = a.output +| b.output,
        .reasoning = a.reasoning +| b.reasoning,
        .cache = .{ .read = a.cache.read +| b.cache.read, .write = a.cache.write +| b.cache.write },
    };
}

test "Claude distinguishes pre-protocol refusal from a bound crash and signal death" {
    var claude: Claude = .{};
    var stream: Stream = .{ .claude = &claude, .structured = false };
    const Failure = @TypeOf(stream.terminationError(.{ .exited = 0 }));

    try std.testing.expectEqual(@as(Failure, error.ClaudeFailed), stream.terminationError(.{ .exited = 1 }));
    stream.bound = true;
    try std.testing.expectEqual(@as(Failure, error.ProviderTerminated), stream.terminationError(.{ .exited = 1 }));
    try std.testing.expectEqual(@as(Failure, null), stream.terminationError(.{ .exited = 0 }));
    stream.saw_refusal = true;
    try std.testing.expectEqual(@as(Failure, error.ClaudeFailed), stream.terminationError(.{ .exited = 0 }));
    try std.testing.expectEqual(@as(Failure, error.ClaudeFailed), stream.terminationError(.{ .exited = 1 }));

    for ([_]bool{ false, true }) |bound| {
        stream.bound = bound;
        for ([_]bool{ false, true }) |refusal| {
            stream.saw_refusal = refusal;
            try std.testing.expectEqual(@as(Failure, error.ProviderTerminated), stream.terminationError(.{ .signal = .TERM }));
        }
    }
}

test "a fork retains its new ID and only the terminal structured answer and turn counts" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var claude: Claude = .{ .session = .{ .fork = try agent.nativeId("11111111-1111-4111-8111-111111111111") } };
    var stream: Stream = .{ .claude = &claude, .structured = true };
    defer if (stream.result) |r| r.deinit(gpa);
    const sink = struct {
        pub fn onEvent(_: @This(), _: agent.Event) !void {}
    }{};
    const lines = [_][]const u8{
        \\{"type":"system","subtype":"init","session_id":"22222222-2222-4222-8222-222222222222"}
        ,
        \\{"type":"assistant","message":{"content":[{"type":"text","text":"Working"}],"usage":{"output_tokens":30}}}
        ,
        \\{"type":"result","subtype":"success","session_id":"22222222-2222-4222-8222-222222222222","result":"done","structured_output":{"rate":0.0500},"usage":{"input_tokens":2,"cache_creation_input_tokens":30633,"output_tokens":271,"output_tokens_details":{"thinking_tokens":166}},"modelUsage":{"first":{"inputTokens":2,"outputTokens":271,"thinkingTokens":166,"costUSD":0.25},"second":{"inputTokens":5,"outputTokens":4}}}
        ,
    };
    for (lines) |line| {
        const bytes = try scratch.allocator().dupe(u8, line);
        try stream.onLine(gpa, scratch.allocator(), bytes, sink);
        _ = scratch.reset(.free_all);
    }
    try std.testing.expectEqualStrings("22222222-2222-4222-8222-222222222222", &claude.session.existing);
    const result = stream.result.?;
    try std.testing.expectEqualStrings("{\"rate\":0.0500}", result.output);
    try std.testing.expect(result.usage.session_total == null);
    try std.testing.expectEqual(105, result.usage.turn.?.output);
    try std.testing.expectEqual(166, result.usage.turn.?.reasoning);
    try std.testing.expectEqual(30633, result.usage.turn.?.cache.write);
}

test "a multi-block assistant frame emits each content index" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var claude: Claude = .{};
    var stream: Stream = .{ .claude = &claude, .structured = false, .bound = true };
    defer if (stream.step) |step| step.arena.deinit();
    var sink = struct {
        count: usize = 0,

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            const index = switch (event) {
                .text => |part| part.index,
                .reasoning => |part| part.index,
                .tool_started => |part| part.index,
                .step_started => |part| {
                    try std.testing.expectEqual(1, part.step);
                    try std.testing.expectEqualStrings("msg", part.message_id.?);
                    return;
                },
                .part_started => |part| {
                    try std.testing.expectEqual(1, part.step);
                    try std.testing.expectEqual(7, part.index);
                    return;
                },
                .part_delta => |part| {
                    try std.testing.expectEqual(1, part.step);
                    try std.testing.expectEqualStrings("Working", part.delta);
                    return;
                },
                else => return error.UnexpectedEvent,
            };
            try std.testing.expectEqual(@as(?usize, self.count), index);
            self.count += 1;
        }
    }{};
    const lines = [_][]const u8{
        \\{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg","model":"test"}}}
        ,
        \\{"type":"stream_event","event":{"type":"content_block_start","index":7,"content_block":{"type":"text"}}}
        ,
        \\{"type":"stream_event","event":{"type":"content_block_delta","index":7,"delta":{"text":"Working"}}}
        ,
        \\{"type":"assistant","message":{"id":"msg","content":[{"type":"text","text":"Working"},{"type":"thinking","thinking":"Plan"},{"type":"tool_use","id":"read","name":"Read","input":{}}]}}
        ,
    };
    for (lines) |line| try stream.onLine(gpa, scratch.allocator(), line, &sink);
    try std.testing.expectEqual(3, sink.count);
}

test "a failed tool result does not report a file change" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var claude: Claude = .{};
    var stream: Stream = .{ .claude = &claude, .structured = false, .bound = true };
    var sink = struct {
        seen: bool = false,

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            try std.testing.expect(event == .tool_finished);
            try std.testing.expect(!event.tool_finished.ok);
            try std.testing.expectEqualStrings("denied", event.tool_finished.output);
            self.seen = true;
        }
    }{};
    try stream.onLine(gpa, scratch.allocator(),
        \\{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"edit","is_error":true,"content":"denied"}]},"tool_use_result":{"type":"create","filePath":"summary.md"}}
    , &sink);
    try std.testing.expect(sink.seen);
}

test "a delegated result ends its streamed step even after the line buffer is reused" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var claude: Claude = .{};
    var stream: Stream = .{ .claude = &claude, .structured = false, .bound = true };
    defer if (stream.step) |step| step.arena.deinit();
    var sink = struct {
        saw_child: bool = false,
        ended: bool = false,

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            switch (event) {
                .step_started, .tool_started => {},
                .step_streamed => |step| try std.testing.expectEqual(1, step.step),
                .tool_finished => |result| {
                    if (std.mem.eql(u8, result.id, "child")) {
                        try std.testing.expectEqualStrings("parent", result.parent.?);
                        self.saw_child = true;
                    } else {
                        try std.testing.expectEqualStrings("parent", result.id);
                        try std.testing.expectEqual(@as(?[]const u8, null), result.parent);
                    }
                },
                .step_ended => |step| {
                    try std.testing.expectEqual(1, step.step);
                    try std.testing.expectEqualStrings("tool_use", step.finish_reason.?);
                    try std.testing.expectEqual(9, step.tokens.?.input);
                    try std.testing.expectEqual(7, step.tokens.?.output);
                    self.ended = true;
                },
                else => return error.UnexpectedEvent,
            }
        }
    }{};
    const lines = [_][]const u8{
        \\{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg","model":"test","usage":{"input_tokens":9}}}}
        ,
        \\{"type":"assistant","message":{"id":"msg","content":[{"type":"tool_use","id":"parent","name":"Agent","input":{}}]}}
        ,
        \\{"type":"stream_event","event":{"type":"message_delta","usage":{"output_tokens":7},"delta":{"stop_reason":"tool_use"}}}
        ,
        \\{"type":"stream_event","event":{"type":"message_stop"}}
        ,
        \\{"type":"user","parent_tool_use_id":"parent","message":{"content":[{"type":"tool_result","tool_use_id":"child","content":"ok"}]},"tool_use_result":{"type":"create","filePath":"summary.md"}}
        ,
        \\{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"parent","content":"verified"}]}}
        ,
    };
    for (lines) |line| {
        try std.testing.expect(!sink.ended);
        const bytes = try scratch.allocator().dupe(u8, line);
        try stream.onLine(gpa, scratch.allocator(), bytes, &sink);
        _ = scratch.reset(.free_all);
    }
    try std.testing.expect(sink.saw_child);
    try std.testing.expect(sink.ended);
}

test "a failed allocation at any point frees the step and the answer once" {
    const run = struct {
        fn run(gpa: Allocator) !void {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            var claude: Claude = .{};
            var stream: Stream = .{ .claude = &claude, .structured = false };
            // The same cleanup as runTurn, whose caller frees a returned result.
            defer if (stream.step) |s| s.arena.deinit();
            defer if (stream.result) |r| r.deinit(gpa);
            const sink = struct {
                pub fn onEvent(_: @This(), _: agent.Event) !void {}
            }{};
            const lines = [_][]const u8{
                \\{"type":"system","subtype":"init","session_id":"22222222-2222-4222-8222-222222222222"}
                ,
                \\{"type":"stream_event","event":{"type":"message_start","message":{"id":"msg","model":"test","usage":{"input_tokens":9}}}}
                ,
                \\{"type":"assistant","message":{"id":"msg","content":[{"type":"tool_use","id":"write","name":"Write","input":{"file_path":"a","content":"x\ny"}}]}}
                ,
                \\{"type":"stream_event","event":{"type":"message_delta","usage":{"output_tokens":7},"delta":{"stop_reason":"tool_use"}}}
                ,
                \\{"type":"stream_event","event":{"type":"message_stop"}}
                ,
                \\{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"write","content":[{"type":"text","text":"ok"}]}]},"tool_use_result":{"type":"create","filePath":"a"}}
                ,
                \\{"type":"result","subtype":"success","session_id":"22222222-2222-4222-8222-222222222222","result":"done","usage":{"input_tokens":2},"modelUsage":{"first":{"inputTokens":2,"outputTokens":271},"second":{"inputTokens":5,"outputTokens":4}}}
                ,
            };
            for (lines) |line| {
                const bytes = try scratch.allocator().dupe(u8, line);
                try stream.onLine(gpa, scratch.allocator(), bytes, sink);
                _ = scratch.reset(.free_all);
            }
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{});
}

const testing = std.testing;
const test_session = "22222222-2222-4222-8222-222222222222";

const Quiet = struct {
    pub fn onEvent(_: Quiet, _: agent.Event) !void {}
};

fn testValue(args: []const []const u8, flag: []const u8) ?[]const u8 {
    for (args, 0..) |arg, i| if (eql(u8, arg, flag)) return args[i + 1];
    return null;
}

test "a tool filter never allows more than the access does" {
    const rejected = [_]struct { agent.Access, []const []const u8 }{
        .{ .full, &.{ "Read", "mcp__files__write" } },
        .{ .@"read-only", &.{"mcp__files__read"} },
        .{ .@"read-only", &.{ "Read", "Bash" } },
        .{ .@"read-only", &.{"Write"} },
        .{ .@"read-only", &.{"Read,Bash"} },
    };
    for (rejected) |case| {
        try testing.expectError(error.UnsupportedToolFilter, Claude.validateWithTools(case[0], null, .{ .allow = case[1] }));
        // Rejected before anything is launched.
        var claude: Claude = .{ .tools = .{ .allow = case[1] }, .workdir = "/nonexistent" };
        try testing.expectError(error.UnsupportedToolFilter, claude.runTurn(testing.io, testing.allocator, .{ .prompt = "", .access = case[0] }, Quiet{}));
    }
    try Claude.validateWithTools(.@"read-only", null, .{ .allow = &.{ "Read", "Glob", "Grep", "StructuredOutput" } });
    try Claude.validateWithTools(.@"read-only", null, .{ .deny = &.{"Bash"} });
    try Claude.validateWithTools(.full, .high, .{ .allow = &.{"Bash"} });
    try testing.expectError(error.InvalidEffort, Claude.validateWithTools(.full, .none, null));
}

test "a tool filter becomes native options" {
    const all = "Read,Glob,Grep";
    const Case = struct {
        access: agent.Access = .full,
        tools: ?agent.ToolFilter = null,
        schema: ?[]const u8 = null,
        available: ?[]const u8 = null,
        approved: ?[]const u8 = null,
        denied: ?[]const u8 = null,
    };
    for ([_]Case{
        .{},
        .{ .schema = "{}" },
        .{ .tools = .{ .allow = &.{} }, .available = "" },
        .{ .tools = .{ .allow = &.{} }, .schema = "{}", .available = "StructuredOutput" },
        .{ .tools = .{ .allow = &.{ "Read", "Bash" } }, .available = "Read,Bash" },
        .{ .tools = .{ .allow = &.{ "StructuredOutput", "Read" } }, .schema = "{}", .available = "StructuredOutput,Read" },
        .{ .tools = .{ .deny = &.{} } },
        .{ .tools = .{ .deny = &.{"Bash"} }, .denied = "Bash" },
        .{ .tools = .{ .deny = &.{ "Bash", "Write" } }, .schema = "{}", .denied = "Bash,Write" },
        .{ .access = .@"read-only", .available = all, .approved = all },
        .{ .access = .@"read-only", .schema = "{}", .available = all ++ ",StructuredOutput", .approved = all ++ ",StructuredOutput" },
        .{ .access = .@"read-only", .tools = .{ .allow = &.{} }, .available = "", .approved = "" },
        .{ .access = .@"read-only", .tools = .{ .allow = &.{} }, .schema = "{}", .available = "StructuredOutput", .approved = "StructuredOutput" },
        .{ .access = .@"read-only", .tools = .{ .allow = &.{"Read"} }, .available = "Read", .approved = "Read" },
        .{ .access = .@"read-only", .tools = .{ .deny = &.{"Grep"} }, .schema = "{}", .available = all ++ ",StructuredOutput", .approved = all ++ ",StructuredOutput", .denied = "Grep" },
    }) |case| {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const claude: Claude = .{ .tools = case.tools };
        const args = try claude.arguments(arena.allocator(), case.access, case.schema, null);
        try testing.expectEqualDeep(case.available, testValue(args, "--tools"));
        try testing.expectEqualDeep(case.approved, testValue(args, "--allowed-tools"));
        try testing.expectEqualDeep(case.denied, testValue(args, "--disallowed-tools"));
        try testing.expectEqual(case.available != null, contains(args, "--strict-mcp-config"));
        try testing.expectEqualDeep(case.schema, testValue(args, "--json-schema"));
    }
}

test "a misspelled tool stops the turn before it is bound" {
    // Claude leaves out what was denied, and lists Agent as Task.
    const cases = [_]struct { agent.ToolFilter, []const u8, ?[]const u8 }{
        .{ .{ .deny = &.{"bash"} }, "[\"Bash\",\"Read\"]", "'bash' is not denied" },
        .{ .{ .deny = &.{"Bash"} }, "[\"Read\"]", null },
        .{ .{ .deny = &.{"Agent"} }, "[\"Read\",\"Task\"]", "'Agent' is not denied" },
        .{ .{ .deny = &.{"Bash(git push:*)"} }, "[\"Bash\"]", null },
        .{ .{ .allow = &.{ "Read", "bash" } }, "[\"Read\"]", "'bash' was not advertised by Claude init.tools" },
        .{ .{ .allow = &.{ "Read", "Agent", "StructuredOutput" } }, "[\"Read\",\"Task\"]", null },
        .{ .{ .allow = &.{} }, "[]", null },
    };
    const Sink = struct {
        failure: [256]u8 = undefined,
        len: usize = 0,

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            if (event != .diagnostic) return;
            try testing.expect(event.diagnostic.failure);
            self.len = @min(event.diagnostic.message.len, self.failure.len);
            @memcpy(self.failure[0..self.len], event.diagnostic.message[0..self.len]);
        }
    };
    for (cases) |case| {
        var arena: ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        var claude: Claude = .{ .tools = case[0] };
        var stream: Stream = .{ .claude = &claude, .structured = false };
        var sink: Sink = .{};
        const line = try std.mem.concat(arena.allocator(), u8, &.{ "{\"type\":\"system\",\"subtype\":\"init\",\"session_id\":\"" ++ test_session ++ "\",\"tools\":", case[1], "}" });
        const outcome = stream.onLine(testing.allocator, arena.allocator(), line, &sink);
        if (case[2]) |message| {
            try testing.expectError(error.UnsupportedToolFilter, outcome);
            try testing.expect(std.mem.find(u8, sink.failure[0..sink.len], message) != null);
        } else try outcome;
        try testing.expectEqual(case[2] == null, stream.bound);
    }
}

test "outbound frames match the stream-json protocol" {
    const gpa = testing.allocator;
    var claude: Claude = .{};
    const fresh: Stream = .{ .claude = &claude, .structured = false };
    const resumed: Stream = .{ .claude = &claude, .structured = false, .conversation = test_session };
    const uuid = "33333333-3333-4333-8333-333333333333";
    const cases = [_]struct { Outbound, []const u8 }{
        .{
            .initialize,
            \\{"type":"control_request","request_id":"agent-initialize","request":{"subtype":"initialize"}}
        },
        .{
            .interrupt,
            \\{"type":"control_request","request_id":"agent-interrupt","request":{"subtype":"interrupt"}}
        },
        .{
            .{ .control_response = .{ .response = .{ .@"error" = .{ .request_id = "r\"1", .@"error" = "unsupported control request" } } } },
            \\{"type":"control_response","response":{"subtype":"error","request_id":"r\"1","error":"unsupported control request"}}
        },
        .{
            fresh.userFrame(uuid, &.{.{ .text = .{ .text = "a\nb" } }}),
            \\{"type":"user","uuid":"33333333-3333-4333-8333-333333333333","session_id":"","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"text","text":"a\nb"}]}}
        },
        .{
            resumed.userFrame(uuid, &.{.{ .text = .{ .text = "go" } }}),
            \\{"type":"user","uuid":"33333333-3333-4333-8333-333333333333","session_id":"22222222-2222-4222-8222-222222222222","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"text","text":"go"}]}}
        },
        .{
            resumed.steerFrame(uuid, &.{.{ .text = .{ .text = "pivot" } }}, true),
            \\{"type":"user","uuid":"33333333-3333-4333-8333-333333333333","session_id":"22222222-2222-4222-8222-222222222222","parent_tool_use_id":null,"priority":"now","origin":{"kind":"human"},"message":{"role":"user","content":[{"type":"text","text":"pivot"}]}}
        },
    };
    for (cases) |case| {
        const frame = try case[0].encode(gpa);
        defer gpa.free(frame);
        try testing.expect(std.mem.endsWith(u8, frame, "\n"));
        try testing.expectEqualStrings(case[1], frame[0 .. frame.len - 1]);
    }
}

test "user-role text frames emit raw_native instead of assistant text" {
    const gpa = testing.allocator;
    var scratch: ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var claude: Claude = .{};
    var stream: Stream = .{ .claude = &claude, .structured = false, .bound = true };
    var sink = struct {
        texts: usize = 0,
        raws: usize = 0,
        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            switch (event) {
                .text => self.texts += 1,
                .raw_native => self.raws += 1,
                else => return error.UnexpectedEvent,
            }
        }
    }{};
    const lines = [_][]const u8{
        \\{"type":"user","message":{"role":"user","content":[{"type":"text","text":"subagent prompt"}]}}
        ,
        \\{"type":"user","parent_tool_use_id":"tool_1","message":{"role":"user","content":[{"type":"text","text":"delegated prompt"}]}}
        ,
        \\{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"assistant reply"}]}}
        ,
    };
    for (lines) |line| try stream.onLine(gpa, scratch.allocator(), line, &sink);
    try testing.expectEqual(1, sink.texts);
    try testing.expectEqual(2, sink.raws);
}

test "non-JSON stdout line emits a non-failure diagnostic without failing the turn" {
    const gpa = testing.allocator;
    var scratch: ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var claude: Claude = .{};
    var stream: Stream = .{ .claude = &claude, .structured = false, .bound = true };
    var sink = struct {
        saw_warning: bool = false,
        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            switch (event) {
                .diagnostic => |d| {
                    try testing.expect(!d.failure);
                    if (std.mem.find(u8, d.message, "ExperimentalWarning") != null) self.saw_warning = true;
                },
                else => {},
            }
        }
    }{};
    try stream.onLine(gpa, scratch.allocator(), "(node:1234) ExperimentalWarning: noise", &sink);
    try testing.expect(sink.saw_warning);
}

test "Claude version comparison identifies legacy releases before 2.1.286" {
    try testing.expect(!isLegacyClaudeVersion(null));
    try testing.expect(!isLegacyClaudeVersion("2.1.346"));
    try testing.expect(!isLegacyClaudeVersion("2.1.286"));
    try testing.expect(!isLegacyClaudeVersion("2.2.0"));
    try testing.expect(!isLegacyClaudeVersion("3.0.0"));
    try testing.expect(isLegacyClaudeVersion("2.1.285"));
    try testing.expect(isLegacyClaudeVersion("2.1.285-beta.1"));
    try testing.expect(isLegacyClaudeVersion("2.0.99"));
    try testing.expect(isLegacyClaudeVersion("1.9.999"));
}

/// Runs a shell script in Claude's place and sends it one command.
const TestTurn = struct {
    steering: Steering,
    action: ?agent.control.ControlAction = null,
    /// Send the command as soon as Claude works on the prompt, not at once.
    when_live: bool = true,
    caller: ?std.Thread = null,
    buffer: [Steering.max_detail]u8 = undefined,
    receipt: ?agent.control.ControlReceipt = null,
    texts: usize = 0,
    steer_diag: [128]u8 = undefined,
    steer_diag_len: usize = 0,
    unrecognized_model_seen: bool = false,
    other_stderr_seen: bool = false,

    /// Replies and frames shared by the scripts.
    const prelude =
        \\fail() { echo "$1" >&2; exit 9; }
        \\want() { IFS= read -r line || fail "no $1"; case "$line" in *"$1"*) ;; *) fail "expected $1, got $line";; esac; }
        \\extract_uuid() { printf '%s\n' "$1" | sed -n 's/.*"uuid":"\([^"]*\)".*/\1/p'; }
        \\want_user() { IFS= read -r line || fail "no $1"; case "$line" in *"$1"*) ;; *) fail "expected $1, got $line";; esac; LAST_UUID=$(extract_uuid "$line"); }
        \\ready() { want '"subtype":"initialize"'; echo '{"type":"control_response","response":{"subtype":"success","request_id":"agent-initialize","response":{"commands":[]}}}'; }
        \\init() { echo '{"type":"system","subtype":"init","session_id":"22222222-2222-4222-8222-222222222222","tools":["Read"],"claude_code_version":"2.1.346"}'; }
        \\live() { echo '{"type":"system","subtype":"status","status":"requesting","session_id":"22222222-2222-4222-8222-222222222222"}'; }
        \\text() { echo '{"type":"assistant","message":{"content":[{"type":"text","text":"working"}]}}'; }
        \\result() { echo '{"type":"result","subtype":"success","session_id":"22222222-2222-4222-8222-222222222222","result":"'$1'","user_message_uuids":["'"$LAST_UUID"'"],"usage":{"input_tokens":1,"output_tokens":2}}'; }
        \\eof() { if IFS= read -r line; then fail "unexpected $line"; fi; }
        \\
    ;

    fn call(self: *TestTurn) void {
        self.receipt = self.steering.request(testing.io, self.action.?, &self.buffer) catch unreachable;
    }

    pub fn onEvent(self: *TestTurn, event: agent.Event) !void {
        switch (event) {
            .text => self.texts += 1,
            .raw_native => |raw| if (self.when_live and self.action != null and self.caller == null and std.mem.find(u8, raw.json, "requesting") != null) {
                self.caller = try std.Thread.spawn(.{}, call, .{self});
            },
            .diagnostic => |d| {
                if (std.mem.startsWith(u8, d.message, "Steer sent:")) {
                    self.steer_diag_len = @min(d.message.len, self.steer_diag.len);
                    @memcpy(self.steer_diag[0..self.steer_diag_len], d.message[0..self.steer_diag_len]);
                }
                if (std.mem.find(u8, d.message, "unrecognized_model") != null) self.unrecognized_model_seen = true;
                if (eql(u8, d.message, "real stderr note")) self.other_stderr_seen = true;
                if (std.mem.startsWith(u8, d.message, "expected") or std.mem.startsWith(u8, d.message, "unexpected") or std.mem.startsWith(u8, d.message, "no ")) std.debug.print("script: {s}\n", .{d.message});
            },
            else => {},
        }
    }

    /// Runs like runTurn does, apart from the program.
    fn run(self: *TestTurn, script: []const u8, turn: agent.Turn) !agent.Result {
        const gpa = testing.allocator;
        var arena: ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var claude: Claude = .{};
        var stream: Stream = .{ .io = testing.io, .claude = &claude, .structured = false, .prompt = turn.prompt };
        defer if (stream.step) |s| s.arena.deinit();
        errdefer if (stream.result) |result| result.deinit(gpa);
        if (!self.when_live and self.action != null) self.caller = try std.Thread.spawn(.{}, call, .{self});
        defer {
            self.steering.close(testing.io);
            if (self.caller) |thread| thread.join();
        }
        var steered = turn;
        steered.steering = &self.steering;
        const term = try converse(testing.io, gpa, .{
            .argv = &.{ "/bin/sh", "-c", try std.mem.concat(arena.allocator(), u8, &.{ prelude, script }) },
        }, steered, &stream, self);
        if (stream.terminationError(term)) |err| return err;
        return stream.result orelse error.IncompleteTurn;
    }
};

const test_turn: agent.Turn = .{ .prompt = "go", .access = .full, .idle_timeout = .fromSeconds(20) };

test "steer sends priority now, skips aborted_streaming and earlier uuid, and records Steer sent diagnostic" {
    var turn: TestTurn = .{ .steering = try .init(), .action = .{ .steer = .{ .text = "turn left" } } };
    defer turn.steering.deinit();
    const result = try turn.run(
        \\ready
        \\want_user '"session_id":"","parent_tool_use_id":null,"message":{"role":"user","content":[{"type":"text","text":"go"}]}'
        \\FIRST_UUID="$LAST_UUID"
        \\init
        \\echo '{"type":"control_request","request_id":"ask-1","request":{"subtype":"can_use_tool"}}'
        \\want '"subtype":"error","request_id":"ask-1","error":"unsupported control request"'
        \\live
        \\want_user '"priority":"now","origin":{"kind":"human"},"message":{"role":"user","content":[{"type":"text","text":"turn left"}]}'
        \\STEER_UUID="$LAST_UUID"
        \\text
        \\echo '{"type":"result","subtype":"success","terminal_reason":"aborted_streaming","session_id":"22222222-2222-4222-8222-222222222222","result":"cut","user_message_uuids":["'"$FIRST_UUID"'"],"usage":{"input_tokens":1,"output_tokens":2}}'
        \\echo '{"type":"result","subtype":"success","session_id":"22222222-2222-4222-8222-222222222222","result":"bg","user_message_uuids":[],"usage":{"input_tokens":1,"output_tokens":99}}'
        \\text
        \\LAST_UUID="$STEER_UUID"; result second
        \\sleep 30
    , test_turn);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("second", result.output);
    try testing.expectEqual(4, result.usage.turn.?.output);
    try testing.expectEqual(2, turn.texts);
    try testing.expectEqual(.steered, turn.receipt.?.status);
    try testing.expectEqualStrings("Steer sent: turn left", turn.steer_diag[0..turn.steer_diag_len]);
}

test "matching result ends turn immediately even with lingering child and drops unrecognized_model stderr" {
    var turn: TestTurn = .{ .steering = try .init() };
    defer turn.steering.deinit();
    const start = Io.Clock.awake.now(testing.io);
    const result = try turn.run(
        \\echo '[claude-code:unrecognized_model] noisy line' >&2
        \\echo 'real stderr note' >&2
        \\ready
        \\want_user 'go'
        \\init; live
        \\sleep 30 &
        \\echo '{"type":"result","subtype":"success","session_id":"22222222-2222-4222-8222-222222222222","result":"bg","user_message_uuids":[],"usage":{"input_tokens":1,"output_tokens":1}}'
        \\result ok
        \\sleep 30
    , test_turn);
    defer result.deinit(testing.allocator);
    const elapsed = start.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds;
    try testing.expect(elapsed < 4 * std.time.ns_per_s);
    try testing.expectEqualStrings("ok", result.output);
    try testing.expect(!turn.unrecognized_model_seen);
    try testing.expect(turn.other_stderr_seen);
}

test "legacy Claude (< 2.1.286) steers via interrupt first and ends at result after requesting" {
    var turn: TestTurn = .{ .steering = try .init(), .action = .{ .steer = .{ .text = "pivot" } } };
    defer turn.steering.deinit();
    const result = try turn.run(
        \\ready
        \\want_user 'go'
        \\echo '{"type":"system","subtype":"init","session_id":"22222222-2222-4222-8222-222222222222","tools":["Read"],"claude_code_version":"2.1.200"}'
        \\live
        \\want '"request_id":"agent-interrupt","request":{"subtype":"interrupt"}'
        \\echo '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["aborted"],"session_id":"22222222-2222-4222-8222-222222222222"}'
        \\want_user '"message":{"role":"user","content":[{"type":"text","text":"pivot"}]}'
        \\live
        \\echo '{"type":"result","subtype":"success","session_id":"22222222-2222-4222-8222-222222222222","result":"pivoted","usage":{"input_tokens":1,"output_tokens":3}}'
    , test_turn);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("pivoted", result.output);
    try testing.expectEqual(.steered, turn.receipt.?.status);
}

test "an interrupt that Claude settles keeps the session" {
    var turn: TestTurn = .{ .steering = try .init(), .action = .{ .interrupt = .{} } };
    defer turn.steering.deinit();
    try testing.expectError(error.TurnInterrupted, turn.run(
        \\ready; want_user go; init; live
        \\want '"request_id":"agent-interrupt","request":{"subtype":"interrupt"}'
        \\echo '{"type":"control_response","response":{"subtype":"success","request_id":"agent-interrupt"}}'
        \\echo '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["aborted"],"session_id":"22222222-2222-4222-8222-222222222222"}'
        \\eof
        \\exit 1
    , test_turn));
    try testing.expectEqual(.interrupted, turn.receipt.?.status);
    try testing.expectEqualStrings("Turn interrupted gracefully.", turn.receipt.?.detail.?);
}

test "an interrupt that Claude ignores ends in termination" {
    var turn: TestTurn = .{ .steering = try .init(), .action = .{ .interrupt = .{} } };
    defer turn.steering.deinit();
    const start = Io.Clock.awake.now(testing.io);
    try testing.expectError(error.Cancelled, turn.run("ready; want_user go; init; live; exec sleep 30", test_turn));
    const elapsed = start.durationTo(Io.Clock.awake.now(testing.io)).nanoseconds;
    try testing.expect(elapsed >= interrupt_grace.nanoseconds and elapsed < 6 * std.time.ns_per_s);
    try testing.expectEqual(.uncertain, turn.receipt.?.status);
    try testing.expectEqualStrings("Interrupt sent; child required forced termination.", turn.receipt.?.detail.?);
}

test "commands before Claude has the prompt wait for live on steer and interrupt immediately" {
    {
        var turn: TestTurn = .{ .steering = try .init(), .action = .{ .interrupt = .{} }, .when_live = false };
        defer turn.steering.deinit();
        try testing.expectError(error.TurnInterrupted, turn.run("sleep 0.5; ready; want_user go; init; live; result done; eof", test_turn));
        try testing.expectEqual(.interrupted, turn.receipt.?.status);
    }
    {
        var turn: TestTurn = .{ .steering = try .init(), .action = .{ .steer = .{ .text = "early" } }, .when_live = false };
        defer turn.steering.deinit();
        const result = try turn.run(
            \\sleep 0.3; ready; want_user go; FIRST_UUID="$LAST_UUID"; init; live
            \\want_user '"priority":"now","origin":{"kind":"human"},"message":{"role":"user","content":[{"type":"text","text":"early"}]}'
            \\STEER_UUID="$LAST_UUID"
            \\echo '{"type":"result","subtype":"error_during_execution","is_error":true,"terminal_reason":"aborted_streaming","session_id":"22222222-2222-4222-8222-222222222222","user_message_uuids":["'"$FIRST_UUID"'"],"errors":["[ede_diagnostic] result_type=user last_content_type=n/a stop_reason=null"]}'
            \\LAST_UUID="$STEER_UUID"; result steered_early
        , test_turn);
        defer result.deinit(testing.allocator);
        try testing.expectEqualStrings("steered_early", result.output);
        try testing.expectEqual(.steered, turn.receipt.?.status);
        try testing.expectEqualStrings("Steer sent: early", turn.steer_diag[0..turn.steer_diag_len]);
    }
}

test "silent open tool call does not trigger idle timeout on Claude" {
    var turn: TestTurn = .{ .steering = try .init() };
    defer turn.steering.deinit();
    var short = test_turn;
    short.idle_timeout = .fromMilliseconds(400);
    const result = try turn.run(
        \\ready; want_user go; init; live
        \\echo '{"type":"stream_event","event":{"type":"message_start","message":{"id":"m1","model":"test"}}}'
        \\echo '{"type":"assistant","message":{"id":"m1","content":[{"type":"tool_use","id":"t1","name":"Bash","input":{"command":"sleep 1"}}]}}'
        \\echo '{"type":"stream_event","event":{"type":"message_stop"}}'
        \\sleep 1.2
        \\echo '{"type":"user","message":{"content":[{"type":"tool_result","tool_use_id":"t1","content":"ok"}]}}'
        \\result after_tool
    , short);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("after_tool", result.output);
}

test "signal cancel and idle timeout send interrupt and settle to their own errors" {
    {
        var cancel: agent.Cancel = try .init();
        defer cancel.deinit();
        var turn: TestTurn = .{ .steering = try .init() };
        defer turn.steering.deinit();
        var t = test_turn;
        t.cancel = &cancel;
        const trigger = try std.Thread.spawn(.{}, struct {
            fn f(c: *const agent.Cancel) void {
                testing.io.sleep(.fromMilliseconds(300), .awake) catch {};
                c.trigger();
            }
        }.f, .{&cancel});
        defer trigger.join();
        try testing.expectError(error.Cancelled, turn.run(
            \\ready; want_user go; init; live
            \\want '"request_id":"agent-interrupt","request":{"subtype":"interrupt"}'
            \\echo '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["aborted"],"session_id":"22222222-2222-4222-8222-222222222222"}'
            \\eof
        , t));
    }
    {
        var turn: TestTurn = .{ .steering = try .init() };
        defer turn.steering.deinit();
        var t = test_turn;
        t.idle_timeout = .fromMilliseconds(300);
        try testing.expectError(error.TurnTimedOut, turn.run(
            \\ready; want_user go; init; live
            \\want '"request_id":"agent-interrupt","request":{"subtype":"interrupt"}'
            \\echo '{"type":"result","subtype":"error_during_execution","is_error":true,"errors":["aborted"],"session_id":"22222222-2222-4222-8222-222222222222"}'
            \\eof
        , t));
    }
}

test "a refused initialization reports Claude's reason" {
    var turn: TestTurn = .{ .steering = try .init() };
    defer turn.steering.deinit();
    try testing.expectError(error.ClaudeFailed, turn.run(
        \\want initialize
        \\echo '{"type":"control_response","response":{"subtype":"error","request_id":"agent-initialize","error":"no"}}'
        \\eof
    , test_turn));
}

test "a large prompt and a large output do not block each other" {
    const prompt = try testing.allocator.alloc(u8, 200_000);
    defer testing.allocator.free(prompt);
    @memset(prompt, 'q');
    var turn: TestTurn = .{ .steering = try .init() };
    defer turn.steering.deinit();
    var large = test_turn;
    large.prompt = prompt;
    const result = try turn.run(
        \\ready
        \\i=0; while [ $i -lt 5000 ]; do echo '{"type":"system","subtype":"noise","padding":"0123456789012345678901234567890123456789"}'; i=$((i+1)); done
        \\IFS= read -r line; [ ${#line} -gt 200000 ] || fail "expected all of the prompt"
        \\LAST_UUID=$(extract_uuid "$line")
        \\init; live; result done
    , large);
    defer result.deinit(testing.allocator);
    try testing.expectEqualStrings("done", result.output);
}
