//! Codex through the machine's shared app-server daemon.
//!
//! Each turn opens its own connection, subscribes to one thread and unsubscribes
//! before closing. Other clients use the same daemon, so nothing here stops it,
//! restarts it, or interrupts a turn this invocation did not start.
const std = @import("std");
const agent = @import("root.zig");
const ws = @import("ws.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const Deadline = Io.Clock.Timestamp;
const Cancel = agent.Cancel;
const Steering = agent.Steering;
const process = @import("process.zig");
const steeringFd = @import("control.zig").steeringFd;
const Json = agent.codec.Json;
const Value = std.json.Value;
const StringSet = std.StringHashMapUnmanaged(void);
const posix = std.posix;
const eql = std.mem.eql;

const request_timeout: Io.Duration = .fromSeconds(30);
/// A frame is written whole or the connection is abandoned, so a write ignores
/// cancellation and has its own limit.
const write_timeout: Io.Duration = .fromSeconds(5);
const attempt_timeout: Io.Duration = .fromSeconds(10);
const steer_timeout: Io.Duration = .fromSeconds(5);
const stop_timeout: Io.Duration = .fromSeconds(3);
const release_timeout: Io.Duration = .fromSeconds(2);
/// A signal has to end the turn within a second. This covers the interrupt, and
/// then again the shell commands it leaves running.
const cancel_timeout: Io.Duration = .fromMilliseconds(400);
const poll_interval: Io.Duration = .fromMilliseconds(100);
const max_attempts = 3;

pub const CodexAppServer = struct {
    workdir: []const u8 = ".",
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    /// Optional environment borrowed for the daemon commands.
    environ_map: ?*const std.process.Environ.Map = null,
    /// Becomes `existing` once a turn binds, so reusing the harness resumes.
    session: union(enum) { fresh, existing: [36]u8, fork: [36]u8 } = .fresh,
    /// Saved cumulative usage for a resumed thread, used when the daemon sends
    /// no earlier baseline (such as after a fork).
    session_total: ?agent.Tokens = null,

    pub fn runTurn(self: *CodexAppServer, io: Io, gpa: Allocator, turn: agent.Turn, sink: anytype) !agent.Result {
        var arena_state: ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const schema = if (turn.schema_path) |path|
            readSchema(io, gpa, path) catch |err| return launchFailure(arena, sink, err, "")
        else
            null;
        defer if (schema) |bytes| gpa.free(bytes);
        // The daemon has its own working directory and requires absolute roots.
        const workdir = try std.fs.path.resolveAlloc(arena, &.{ try std.process.currentPathAlloc(io, arena), self.workdir });
        const socket_path = ws.discoverDaemon(io, gpa, arena, self.environ_map, true, turn.cancel) catch |err|
            return launchFailure(arena, sink, err, "");

        const saved_total = if (self.session == .existing) self.session_total else null;
        var run: Run = .{
            .io = io,
            .gpa = gpa,
            .arena = arena,
            .workdir = workdir,
            .effort = self.effort,
            .environ_map = self.environ_map,
            .turn = turn,
            .socket_path = socket_path,
            .conn = Conn.open(io, gpa, socket_path, within(io, request_timeout), turn.cancel) catch |err|
                return launchFailure(arena, sink, err, ""),
            .stream = .{ .gpa = gpa, .arena = arena, .model = self.model, .usage = .init(self.session == .fresh, saved_total) },
        };
        defer run.deinit();
        run.bind(self) catch |err| return launchFailure(arena, sink, err, run.conn.refusal.items);
        defer run.conn.unsubscribeBestEffort(&run.thread_id);

        const fresh = self.session == .fresh;
        if (self.session == .fork) self.session_total = null;
        self.session = .{ .existing = run.thread_id };
        try sink.onEvent(agent.Event{ .session_bound = .{ .native_id = &run.thread_id } });
        if (!fresh) run.snapshot() catch |err| return launchFailure(arena, sink, err, run.conn.refusal.items);
        defer if (run.stream.usage.sessionTotal()) |total| {
            self.session_total = total;
        };
        return run.execute(schema, sink);
    }

    /// Archive only on explicit request. A stopped daemon stays stopped, and a
    /// thread with a turn in progress is left alone.
    pub fn archive(self: *CodexAppServer, io: Io, gpa: Allocator) !void {
        const id = switch (self.session) {
            .existing => |id| id,
            .fresh, .fork => return error.MissingBinding,
        };
        var arena_state: ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const socket_path = try ws.discoverDaemon(io, gpa, arena, self.environ_map, false, null);
        const end = within(io, request_timeout);
        var conn = try Conn.open(io, gpa, socket_path, end, null);
        defer conn.deinit();
        archiveThread(&conn, arena, &id, end) catch |err| return switch (err) {
            error.RequestRefused => error.ArchiveFailed,
            else => |e| e,
        };
        self.session = .fresh;
        self.session_total = null;
    }

    fn archiveThread(conn: *Conn, arena: Allocator, id: []const u8, end: Deadline) !void {
        try conn.requireUnarchived(arena, id, end, null);
        try requireIdle(try conn.history(arena, id, .notLoaded, null, end, null));
        _ = try conn.expect(struct {}, arena, "thread/archive", ThreadRef{ .threadId = id }, end, null);
    }
};

/// Reports a failure from before the prompt was submitted. `refusal` is the
/// daemon's message when it answered with an error.
fn launchFailure(arena: Allocator, sink: anytype, err: anyerror, refusal: []const u8) !agent.Result {
    switch (err) {
        error.Cancelled,
        error.Canceled,
        error.OutOfMemory,
        error.DaemonNotRunning,
        error.ThreadArchived,
        error.ThreadBusy,
        error.UnexpectedThread,
        => |e| return e,
        else => {},
    }
    if (err == error.RequestRefused and refusal.len > 0) {
        try sink.onEvent(agent.Event{ .diagnostic = .{ .message = refusal, .failure = true } });
        return error.AppServerFailed;
    }
    const message = try std.fmt.allocPrint(arena, "Could not submit the turn to the Codex app-server daemon ({s}).", .{@errorName(err)});
    try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
    return error.ProviderLaunchFailed;
}

fn readSchema(io: Io, gpa: Allocator, path: []const u8) ![]const u8 {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    errdefer gpa.free(bytes);
    if (!try std.json.validate(gpa, bytes)) return error.InvalidOutputSchema;
    return bytes;
}

fn within(io: Io, duration: Io.Duration) Deadline {
    return .fromNow(io, .{ .clock = .awake, .raw = duration });
}

fn pause(io: Io, duration: Io.Duration, cancel: ?*const Cancel) !void {
    Posix.waitReadable(null, io, within(io, duration), cancel, null) catch |err| switch (err) {
        error.Timeout => {},
        else => return err,
    };
}

/// std.Io has no wait covering a socket and the cancellation and steering pipes.
const Posix = struct {
    /// Returns with the stream unread, so Cancelled, Steered and Timeout from
    /// here leave the connection usable.
    fn waitReadable(stream: ?Io.net.Stream, io: Io, deadline: ?Deadline, cancel: ?*const Cancel, steering: ?*const Steering) !void {
        var fds: [3]posix.pollfd = .{
            .{ .fd = if (stream) |s| s.socket.handle else -1, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (cancel) |handle| process.cancelFd(handle) else -1, .events = posix.POLL.IN, .revents = 0 },
            .{ .fd = if (steering) |handle| steeringFd(handle) else -1, .events = posix.POLL.IN, .revents = 0 },
        };
        while (true) {
            const ms: i32 = if (deadline) |end| ms: {
                const ns = end.durationFromNow(io).raw.nanoseconds;
                if (ns <= 0) break :ms 0;
                break :ms @intCast(@min(1 + @divTrunc(ns - 1, std.time.ns_per_ms), std.math.maxInt(i32)));
            } else -1;
            const ready = try posix.poll(&fds, ms);
            if (fds[1].revents != 0) return error.Cancelled;
            if (fds[2].revents != 0) return error.Steered;
            if (fds[0].revents != 0) return;
            if (ready == 0 and ms == 0) return error.Timeout;
        }
    }
};

// Outbound messages. Json writes every typed one. The pinned codec cannot pass
// raw JSON through, so withOutputSchema and refusalReply splice theirs in.

fn Request(comptime Params: type) type {
    return struct { id: u64, method: []const u8, params: Params };
}

fn encode(arena: Allocator, value: anytype) ![]const u8 {
    var out: Io.Writer.Allocating = .init(arena);
    Json(@TypeOf(value)).encode(&out.writer, value) catch |err| switch (err) {
        error.WriteFailed => return error.OutOfMemory,
        else => |e| return e,
    };
    return out.written();
}

/// Adds an already validated schema as the last field of a request's params.
fn withOutputSchema(arena: Allocator, request: []const u8, schema: []const u8) ![]const u8 {
    const closing = "}}"; // params, then the request
    std.debug.assert(std.mem.endsWith(u8, request, closing));
    return std.mem.concat(arena, u8, &.{ request[0 .. request.len - closing.len], ",\"outputSchema\":", schema, closing });
}

/// Declines a server request in the shape its method defines. Turns run with
/// approvals off, so nothing here ever grants one. The ID is echoed verbatim.
fn refusalReply(arena: Allocator, id: []const u8, method: []const u8) ![]const u8 {
    const answer = refusals.get(method) orelse
        "\"error\":{\"code\":-32601,\"message\":\"This client does not handle the request.\"}";
    return std.mem.concat(arena, u8, &.{ "{\"id\":", id, ",", answer, "}" });
}

const refusals: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "item/commandExecution/requestApproval", "\"result\":{\"decision\":\"decline\"}" },
    .{ "item/fileChange/requestApproval", "\"result\":{\"decision\":\"decline\"}" },
    .{ "execCommandApproval", "\"result\":{\"decision\":\"denied\"}" },
    .{ "applyPatchApproval", "\"result\":{\"decision\":\"denied\"}" },
    .{ "item/tool/requestUserInput", "\"result\":{\"answers\":{}}" },
    .{ "mcpServer/elicitation/request", "\"result\":{\"action\":\"decline\"}" },
    .{ "item/permissions/requestApproval", "\"result\":{\"permissions\":{},\"scope\":\"turn\"}" },
});

/// The exact bytes of a top-level field's value.
fn rawField(arena: Allocator, json: []const u8, name: []const u8) !?[]const u8 {
    var scanner: std.json.Scanner = .initCompleteInput(arena, json);
    defer scanner.deinit();
    if (try scanner.next() != .object_begin) return null;
    while (true) {
        const key = switch (try scanner.nextAlloc(arena, .alloc_if_needed)) {
            inline .string, .allocated_string => |key| key,
            else => return null,
        };
        // Peeking moves the cursor past the colon to the value's first byte.
        _ = try scanner.peekNextTokenType();
        const start = scanner.cursor;
        try scanner.skipValue();
        if (eql(u8, key, name)) return json[start..scanner.cursor];
    }
}

const ThreadRef = struct { threadId: []const u8 };

const Sandbox = enum { @"danger-full-access", @"workspace-write", @"read-only" };

const SandboxPolicy = union(enum) {
    dangerFullAccess: struct {},
    workspaceWrite: struct { writableRoots: []const []const u8, networkAccess: bool = false },
    readOnly: struct {},
};

const ThreadParams = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    threadId: ?[]const u8 = null,
    model: ?[]const u8,
    cwd: []const u8,
    approvalPolicy: enum { never } = .never,
    sandbox: Sandbox,
    config: CodingConfig,
    serviceName: ?[]const u8 = null,
    /// Only thread/start accepts this. Other threads report usage through
    /// thread/tokenUsage/updated alone.
    experimentalRawEvents: ?bool = null,
    /// History is read separately, in pages.
    excludeTurns: ?bool = null,
};

const Input = union(enum) { text: struct { text: []const u8 } };

const SteerParams = struct {
    threadId: []const u8,
    /// Codex refuses the steer once another turn runs.
    expectedTurnId: []const u8,
    input: []const Input,
};

const TurnParams = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    threadId: []const u8,
    input: []const Input,
    model: ?[]const u8,
    cwd: []const u8,
    approvalPolicy: enum { never } = .never,
    sandboxPolicy: SandboxPolicy,
    effort: ?agent.Effort,
};

/// Turns off every configured integration and leaves the shell. A loaded thread
/// keeps its config between clients, so all three ways to open one send this.
const CodingConfig = struct {
    @"agents.enabled": bool = false,
    @"features.hooks": bool = false,
    @"features.apps": bool = false,
    @"features.plugins": bool = false,
    @"features.browser_use": bool = false,
    @"features.browser_use_external": bool = false,
    @"features.in_app_browser": bool = false,
    @"features.image_generation": bool = false,
    @"features.multi_agent": bool = false,
    @"features.multi_agent_v2": bool = false,
    @"features.shell_tool": bool = true,
    @"features.skill_mcp_dependency_install": bool = false,
    web_search: enum { disabled } = .disabled,
    mcp_servers: agent.codec.Map(DisabledServer) = .{},
    plugins: agent.codec.Map(DisabledPlugin) = .{},

    /// Codex requires a transport even for a disabled server. This placeholder
    /// avoids sending back configured commands or credentials. The one server
    /// that is ever enabled is the seat's own board.
    const DisabledServer = struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        command: []const u8 = "false",
        args: ?[]const []const u8 = null,
        enabled: bool = false,
        tools: ?agent.codec.Map(ToolPolicy) = null,
    };
    /// A turn never waits for approval, so a tool that needs one is refused.
    const ToolPolicy = struct { approval_mode: []const u8 = "approve" };

    /// Adds the seat's board tools to what the thread may use.
    fn withBoardTools(self: CodingConfig, arena: Allocator, tools: agent.BoardTools) !CodingConfig {
        const Entry = agent.codec.Map(DisabledServer).Entry;
        var policies: [agent.BoardTools.names.len]agent.codec.Map(ToolPolicy).Entry = undefined;
        for (&policies, agent.BoardTools.names) |*policy, name| policy.* = .{ .key = name, .value = .{} };
        var servers: std.ArrayList(Entry) = .empty;
        for (self.mcp_servers.entries) |entry| {
            if (!eql(u8, entry.key, agent.BoardTools.server)) try servers.append(arena, entry);
        }
        try servers.append(arena, .{ .key = agent.BoardTools.server, .value = .{
            .command = tools.command[0],
            .args = tools.command[1..],
            .enabled = true,
            .tools = .{ .entries = try arena.dupe(agent.codec.Map(ToolPolicy).Entry, &policies) },
        } });
        var result = self;
        result.mcp_servers = .{ .entries = servers.items };
        return result;
    }
    const DisabledPlugin = struct { enabled: bool = false };

    /// The parts of config/read that name what to disable.
    const Effective = struct {
        config: struct { mcp_servers: ?Value = null, plugins: ?Value = null },
    };

    fn init(arena: Allocator, effective: Effective) !CodingConfig {
        return .{
            .mcp_servers = .{ .entries = try disable(DisabledServer, arena, effective.config.mcp_servers) },
            .plugins = .{ .entries = try disable(DisabledPlugin, arena, effective.config.plugins) },
        };
    }

    fn disable(comptime T: type, arena: Allocator, configured: ?Value) ![]const agent.codec.Map(T).Entry {
        const names = switch (configured orelse .null) {
            .null => return &.{},
            .object => |object| object.keys(),
            // Continuing would leave integrations enabled.
            else => return error.InvalidResponse,
        };
        const entries = try arena.alloc(agent.codec.Map(T).Entry, names.len);
        for (entries, names) |*entry, name| entry.* = .{ .key = name, .value = .{} };
        return entries;
    }
};

// Inbound messages.

const parse_options: std.json.ParseOptions = .{ .ignore_unknown_fields = true };

fn Reply(comptime T: type) type {
    return union(enum) { ok: T, err: RpcError };
}

const RpcError = struct { code: i64, message: []const u8 };

/// The reply is owned by `arena`, independently of the frame.
fn parseReply(comptime T: type, arena: Allocator, json: []const u8) !Reply(T) {
    var options = parse_options;
    options.allocate = .alloc_always;
    const reply = std.json.parseFromSliceLeaky(struct { result: ?T = null, @"error": ?RpcError = null }, arena, json, options) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        else => return error.InvalidResponse,
    };
    if (reply.@"error") |e| return .{ .err = e };
    return .{ .ok = reply.result orelse return error.InvalidResponse };
}

const ThreadReply = struct {
    thread: struct {
        id: []const u8,
        path: ?[]const u8 = null,
        status: ?struct { type: []const u8 } = null,
    },
    /// The model Codex selected. thread/read leaves it out.
    model: ?[]const u8 = null,

    /// The daemon has no archived flag. It moves the thread's rollout instead.
    fn requireUnarchived(self: ThreadReply) error{ThreadArchived}!void {
        if (std.mem.find(u8, self.thread.path orelse "", "/archived_sessions/") != null) return error.ThreadArchived;
    }
};

const TurnReply = struct { turn: struct { id: []const u8 } };

const NativeTurn = struct {
    id: []const u8,
    status: []const u8,
    items: []const HistoryItem = &.{},
    @"error": ?struct { message: []const u8 } = null,

    const HistoryItem = struct {
        type: []const u8,
        id: []const u8 = "",
        text: ?[]const u8 = null,
        phase: ?[]const u8 = null,
        content: ?Value = null,
    };

    fn asks(self: NativeTurn, prompt: []const u8) bool {
        for (self.items) |item| {
            if (!eql(u8, item.type, "userMessage")) continue;
            const content = item.content orelse continue;
            if (content != .array) continue;
            for (content.array.items) |part| {
                if (part != .object) continue;
                const text = part.object.get("text") orelse continue;
                if (text == .string and eql(u8, text.string, prompt)) return true;
            }
        }
        return false;
    }

    fn ending(self: NativeTurn, arena: Allocator) !?Ending {
        return .parse(arena, self.status, if (self.@"error") |e| e.message else null);
    }
};

/// How Codex says a turn ended.
const Ending = union(enum) {
    completed,
    interrupted,
    failed: []const u8,

    fn parse(arena: Allocator, status: []const u8, message: ?[]const u8) !?Ending {
        if (eql(u8, status, "inProgress")) return null;
        if (eql(u8, status, "completed")) return .completed;
        if (eql(u8, status, "interrupted")) return .interrupted;
        return try fail(arena, message orelse "The turn failed without a message.");
    }

    /// Codex passes on an API error as JSON inside its message.
    fn fail(arena: Allocator, message: []const u8) !Ending {
        const ApiError = struct { @"error": struct { message: []const u8 } };
        const api = std.json.parseFromSliceLeaky(ApiError, arena, message, parse_options) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return .{ .failed = try arena.dupe(u8, message) },
        };
        return .{ .failed = try arena.dupe(u8, api.@"error".message) };
    }
};

const TurnPage = struct { data: []const NativeTurn, nextCursor: ?[]const u8 = null };

const History = struct {
    turns: std.ArrayList(NativeTurn) = .empty,
    cursor: ?[]const u8 = null,
    seen: StringSet = .empty,

    /// Takes one reply and returns whether another page follows.
    fn append(self: *History, arena: Allocator, reply: Reply(TurnPage)) !bool {
        const page = switch (reply) {
            .ok => |page| page,
            .err => |e| {
                // A thread has no rollout to page through before its first turn.
                if (e.code == -32600 and std.mem.find(u8, e.message, "not materialized yet") != null) return false;
                return error.RequestRefused;
            },
        };
        try self.turns.appendSlice(arena, page.data);
        const next = page.nextCursor orelse return false;
        if (next.len == 0) return false;
        if ((try self.seen.getOrPut(arena, next)).found_existing) return error.HistoryStalled;
        self.cursor = next;
        return true;
    }
};

fn requireIdle(turns: []const NativeTurn) error{ThreadBusy}!void {
    for (turns) |turn| if (eql(u8, turn.status, "inProgress")) return error.ThreadBusy;
}

/// The turn `id`, or without one the only turn that is new since `before` and
/// asks exactly `prompt`. Two candidates cannot be told apart.
fn findTurn(turns: []const NativeTurn, id: ?[]const u8, before: *const StringSet, prompt: []const u8) ?NativeTurn {
    if (id) |known| {
        for (turns) |turn| if (eql(u8, turn.id, known)) return turn;
        return null;
    }
    var found: ?NativeTurn = null;
    for (turns) |turn| {
        if (before.contains(turn.id) or !turn.asks(prompt)) continue;
        if (found != null) return null;
        found = turn;
    }
    return found;
}

/// One initialized connection, used by one caller.
const Conn = struct {
    io: Io,
    gpa: Allocator,
    socket: ws.WsClient,
    next_id: u64 = 1,
    /// Set once a frame may be partly read or written. Nothing more can be
    /// exchanged on this connection.
    broken: bool = false,
    frame: std.ArrayList(u8) = .empty,
    /// Notifications that arrived while waiting for a reply.
    queue: std.Deque([]const u8) = .empty,
    /// The queued notification `next` returned last.
    current: ?[]const u8 = null,
    /// The message of the last request the daemon refused.
    refusal: std.ArrayList(u8) = .empty,
    /// Backs one parsed frame.
    scratch: ArenaAllocator,

    const Message = struct {
        json: []const u8,
        id: ?Value,
        method: ?[]const u8,

        fn parse(scratch: Allocator, json: []const u8) !Message {
            const Envelope = struct { id: ?Value = null, method: ?[]const u8 = null };
            const envelope = std.json.parseFromSliceLeaky(Envelope, scratch, json, parse_options) catch |err| switch (err) {
                error.OutOfMemory => |e| return e,
                else => return error.InvalidResponse,
            };
            return .{ .json = json, .id = envelope.id, .method = envelope.method };
        }
    };

    fn open(io: Io, gpa: Allocator, socket_path: []const u8, end: Deadline, cancel: ?*const Cancel) !Conn {
        var self: Conn = .{
            .io = io,
            .gpa = gpa,
            .socket = try .connect(io, gpa, socket_path, end.durationFromNow(io).raw, cancel),
            .scratch = .init(gpa),
        };
        errdefer self.deinit();
        var arena: ArenaAllocator = .init(gpa);
        defer arena.deinit();
        _ = try self.expect(struct {}, arena.allocator(), "initialize", InitializeParams{
            .clientInfo = .{ .name = "agent-harness", .title = "Agent Harness", .version = "dev" },
            .capabilities = .{ .experimentalApi = true },
        }, end, cancel);
        try self.write(try encode(arena.allocator(), Initialized{}));
        return self;
    }

    const Initialized = struct { method: []const u8 = "initialized", params: struct {} = .{} };
    const InitializeParams = struct {
        clientInfo: struct { name: []const u8, title: []const u8, version: []const u8 },
        capabilities: struct { experimentalApi: bool },
    };

    fn deinit(self: *Conn) void {
        self.socket.deinit(self.io);
        self.frame.deinit(self.gpa);
        while (self.queue.popFront()) |json| self.gpa.free(json);
        self.queue.deinit(self.gpa);
        if (self.current) |json| self.gpa.free(json);
        self.refusal.deinit(self.gpa);
        self.scratch.deinit();
        self.* = undefined;
    }

    fn write(self: *Conn, json: []const u8) !void {
        if (self.broken) return error.Closed;
        errdefer self.broken = true;
        try self.socket.writeText(self.io, json, write_timeout, null);
    }

    fn takeId(self: *Conn) u64 {
        defer self.next_id += 1;
        return self.next_id;
    }

    fn send(self: *Conn, arena: Allocator, method: []const u8, params: anytype) !u64 {
        const id = self.takeId();
        try self.write(try encode(arena, Request(@TypeOf(params)){ .id = id, .method = method, .params = params }));
        return id;
    }

    /// The daemon's answer, which can be a refusal.
    fn call(self: *Conn, comptime T: type, arena: Allocator, method: []const u8, params: anytype, end: Deadline, cancel: ?*const Cancel) !Reply(T) {
        return self.wait(T, arena, try self.send(arena, method, params), end, cancel);
    }

    /// The daemon's result. A refusal's message is kept in `refusal`.
    fn expect(self: *Conn, comptime T: type, arena: Allocator, method: []const u8, params: anytype, end: Deadline, cancel: ?*const Cancel) !T {
        return self.accept(T, try self.call(T, arena, method, params, end, cancel));
    }

    fn accept(self: *Conn, comptime T: type, reply: Reply(T)) !T {
        switch (reply) {
            .ok => |result| return result,
            .err => |e| {
                self.refusal.clearRetainingCapacity();
                try self.refusal.appendSlice(self.gpa, e.message);
                return error.RequestRefused;
            },
        }
    }

    /// Waits for the reply to `id`, holding notifications for `next`.
    fn wait(self: *Conn, comptime T: type, arena: Allocator, id: u64, end: Deadline, cancel: ?*const Cancel) !Reply(T) {
        while (true) {
            const message = try self.read(end, cancel, null);
            if (message.method != null) {
                const copy = try self.gpa.dupe(u8, message.json);
                errdefer self.gpa.free(copy);
                try self.queue.pushBack(self.gpa, copy);
            } else if (message.id) |got| {
                if (got == .integer and got.integer == id) return parseReply(T, arena, message.json);
            }
        }
    }

    /// The next notification or refused request, valid until the next call.
    /// Fails with Steered when a command arrives first.
    fn next(self: *Conn, end: ?Deadline, cancel: ?*const Cancel, steering: ?*const Steering) !Message {
        if (self.current) |json| self.gpa.free(json);
        self.current = self.queue.popFront();
        if (self.current) |json| return self.parse(json);
        while (true) {
            const message = try self.read(end, cancel, steering);
            // A late reply has nobody waiting for it.
            if (message.method != null) return message;
        }
    }

    fn read(self: *Conn, end: ?Deadline, cancel: ?*const Cancel, steering: ?*const Steering) !Message {
        if (self.broken) return error.Closed;
        while (true) {
            // Give up between frames where possible, which keeps the connection usable.
            if (cancel) |handle| if (try handle.isTriggered()) return error.Cancelled;
            if (end) |d| if (d.durationFromNow(self.io).raw.nanoseconds <= 0) return error.Timeout;
            if (steering) |handle| {
                var fds: [1]posix.pollfd = .{.{ .fd = steeringFd(handle), .events = posix.POLL.IN, .revents = 0 }};
                if (try posix.poll(&fds, 0) != 0 and fds[0].revents != 0) return error.Steered;
            }
            if (self.socket.bufferedLen() == 0) try Posix.waitReadable(self.socket.stream, self.io, end, cancel, steering);
            const got_text = read: {
                errdefer self.broken = true;
                const timeout = if (end) |d| d.durationFromNow(self.io).raw else null;
                break :read try self.socket.readText(self.io, self.gpa, &self.frame, timeout, cancel);
            };
            if (!got_text) continue;
            errdefer self.broken = true;
            const message = try self.parse(self.frame.items);
            if (message.id != null) if (message.method) |method| {
                const scratch = self.scratch.allocator();
                const id = try rawField(scratch, message.json, "id") orelse return error.InvalidResponse;
                try self.write(try refusalReply(scratch, id, method));
            };
            return message;
        }
    }

    fn parse(self: *Conn, json: []const u8) !Message {
        _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        return .parse(self.scratch.allocator(), json);
    }

    fn requireUnarchived(self: *Conn, arena: Allocator, thread_id: []const u8, end: Deadline, cancel: ?*const Cancel) !void {
        const Params = struct { threadId: []const u8, includeTurns: bool = false };
        const reply = try self.expect(ThreadReply, arena, "thread/read", Params{ .threadId = thread_id }, end, cancel);
        try reply.requireUnarchived();
    }

    /// The thread's turns, newest first. Reading stops early at a turn in
    /// `known`, since everything after it is older.
    fn history(
        self: *Conn,
        arena: Allocator,
        thread_id: []const u8,
        view: View,
        known: ?*const StringSet,
        end: Deadline,
        cancel: ?*const Cancel,
    ) ![]const NativeTurn {
        var pages: History = .{};
        while (true) {
            const reply = try self.call(TurnPage, arena, "thread/turns/list", TurnsParams{
                .threadId = thread_id,
                .itemsView = view,
                .cursor = pages.cursor,
            }, end, cancel);
            const start = pages.turns.items.len;
            const more = pages.append(arena, reply) catch |err| {
                if (reply == .err) _ = try self.accept(TurnPage, reply);
                return err;
            };
            if (!more) return pages.turns.items;
            if (known) |ids| for (pages.turns.items[start..]) |turn| {
                if (ids.contains(turn.id)) return pages.turns.items;
            };
        }
    }

    const View = enum { notLoaded, full };
    const TurnsParams = struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        threadId: []const u8,
        limit: u32 = 100,
        itemsView: View,
        sortDirection: enum { desc } = .desc,
        cursor: ?[]const u8,
    };

    /// Runs before the socket closes, whatever ended the turn. The turn already
    /// has its outcome, so a failure here is dropped.
    fn unsubscribeBestEffort(self: *Conn, thread_id: []const u8) void {
        if (self.broken) return;
        var arena: ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        const end = within(self.io, release_timeout);
        _ = self.call(struct {}, arena.allocator(), "thread/unsubscribe", ThreadRef{ .threadId = thread_id }, end, null) catch {};
    }
};

/// One turn, across every connection it takes to finish it.
const Run = struct {
    io: Io,
    gpa: Allocator,
    /// Lives as long as the turn.
    arena: Allocator,
    workdir: []const u8,
    effort: ?agent.Effort,
    environ_map: ?*const std.process.Environ.Map,
    turn: agent.Turn,
    socket_path: []const u8,
    conn: Conn,
    /// Whether `conn` receives the thread's notifications.
    subscribed: bool = false,
    config: CodingConfig = .{},
    thread_id: [36]u8 = undefined,
    /// Turns that were there before this one.
    before: StringSet = .empty,
    /// The turn/start request on the current connection.
    start_id: ?u64 = null,
    /// Null until Codex acknowledges the turn.
    turn_id: ?[]const u8 = null,
    /// Reconnections since the last event of the turn.
    attempts: u8 = 0,
    stream: Stream,

    const Recovery = union(enum) { live, ended: Ending };

    fn deinit(self: *Run) void {
        self.conn.deinit();
        self.stream.deinit();
    }

    fn threadParams(self: *const Run) ThreadParams {
        return .{
            .model = self.stream.model,
            .cwd = self.workdir,
            .sandbox = switch (self.turn.access) {
                .full => .@"danger-full-access",
                .workspace => .@"workspace-write",
                .@"read-only" => .@"read-only",
            },
            .config = self.config,
        };
    }

    fn bind(self: *Run, harness: *const CodexAppServer) !void {
        const end = within(self.io, request_timeout);
        const cancel = self.turn.cancel;
        const ConfigParams = struct { cwd: []const u8 };
        self.config = try .init(self.arena, try self.conn.expect(CodingConfig.Effective, self.arena, "config/read", ConfigParams{ .cwd = self.workdir }, end, cancel));
        if (self.turn.board_tools) |tools| self.config = try self.config.withBoardTools(self.arena, tools);

        const reply = switch (harness.session) {
            .fresh => reply: {
                var params = self.threadParams();
                params.serviceName = "agent-harness";
                params.experimentalRawEvents = true;
                break :reply try self.conn.expect(ThreadReply, self.arena, "thread/start", params, end, cancel);
            },
            .existing => |id| try self.attach(self.arena, "thread/resume", &id, end),
            .fork => |id| try self.attach(self.arena, "thread/fork", &id, end),
        };
        self.thread_id = agent.nativeId(reply.thread.id) catch return error.UnexpectedThread;
        switch (harness.session) {
            .fresh => {},
            .existing => |id| if (!eql(u8, &id, &self.thread_id)) return error.UnexpectedThread,
            .fork => |id| if (eql(u8, &id, &self.thread_id)) return error.UnexpectedThread,
        }
        self.subscribed = true;
        self.stream.model = reply.model orelse self.stream.model;
    }

    /// Resumes or forks a thread. The daemon refuses both on an archived one,
    /// and unarchiving would leave a ghost thread loaded, so check first.
    fn attach(self: *Run, arena: Allocator, method: []const u8, id: []const u8, end: Deadline) !ThreadReply {
        try self.conn.requireUnarchived(arena, id, end, self.turn.cancel);
        var params = self.threadParams();
        params.threadId = id;
        params.excludeTurns = true;
        return self.conn.expect(ThreadReply, arena, method, params, end, self.turn.cancel);
    }

    /// Notes the turns already there, so that a turn whose acknowledgement gets
    /// lost can be told apart from them.
    fn snapshot(self: *Run) !void {
        const turns = try self.conn.history(self.arena, &self.thread_id, .notLoaded, null, within(self.io, request_timeout), self.turn.cancel);
        try requireIdle(turns);
        for (turns) |turn| try self.before.put(self.arena, turn.id, {});
    }

    fn encodeStart(self: *Run, schema: ?[]const u8) ![]const u8 {
        const id = self.conn.takeId();
        self.start_id = id;
        const request = try encode(self.arena, Request(TurnParams){ .id = id, .method = "turn/start", .params = .{
            .threadId = &self.thread_id,
            .input = &.{.{ .text = .{ .text = self.turn.prompt } }},
            .model = self.stream.model,
            .cwd = self.workdir,
            .sandboxPolicy = switch (self.turn.access) {
                .full => .{ .dangerFullAccess = .{} },
                .workspace => .{ .workspaceWrite = .{ .writableRoots = &.{self.workdir} } },
                .@"read-only" => .{ .readOnly = .{} },
            },
            .effort = self.effort,
        } });
        return if (schema) |json| withOutputSchema(self.arena, request, json) else request;
    }

    fn start(self: *Run, request: []const u8) !void {
        try self.conn.write(request);
        try self.acknowledge(within(self.io, request_timeout), self.turn.cancel);
    }

    fn acknowledge(self: *Run, end: Deadline, cancel: ?*const Cancel) !void {
        const reply = try self.conn.accept(TurnReply, try self.conn.wait(TurnReply, self.arena, self.start_id.?, end, cancel));
        self.turn_id = reply.turn.id;
    }

    fn execute(self: *Run, schema: ?[]const u8, sink: anytype) !agent.Result {
        const request = self.encodeStart(schema) catch |err| return launchFailure(self.arena, sink, err, "");
        // Codex may have the prompt from here on, so nothing below sends it again.
        var lost: ?anyerror = null;
        self.start(request) catch |err| switch (err) {
            error.RequestRefused => return self.conclude(.{ .failed = self.conn.refusal.items }, sink),
            error.Cancelled => return self.abandon(error.Cancelled, sink),
            error.OutOfMemory => |e| {
                _ = self.stop(quiet);
                return e;
            },
            else => |e| lost = e,
        };

        var idle = self.idleDeadline();
        while (true) {
            if (lost) |cause| {
                lost = null;
                self.stream.connectionLost(sink, self.arena, cause) catch |err| {
                    _ = self.stop(quiet);
                    return err;
                };
                const recovery = self.recover() catch |err| switch (err) {
                    error.Cancelled => return self.abandon(error.Cancelled, sink),
                    error.OutOfMemory => |e| {
                        _ = self.stop(quiet);
                        return e;
                    },
                    // On its own this error means that the prompt never ran.
                    error.ThreadArchived => {
                        try sink.onEvent(agent.Event{ .diagnostic = .{ .message = "The Codex thread was archived while this turn was running, so the outcome of the turn is unknown.", .failure = true } });
                        return error.ProviderTerminated;
                    },
                    else => |e| return e,
                };
                switch (recovery) {
                    .live => idle = self.idleDeadline(),
                    .ended => |ending| return self.conclude(ending, sink),
                }
            }
            if (self.turn.steering) |steering| if (steering.take(self.io)) |action| {
                switch (action) {
                    .interrupt => return self.softInterrupt(steering, sink),
                    .steer => |steer| self.sendSteer(steering, steer.text, sink) catch |err| switch (err) {
                        error.Cancelled => return self.abandon(error.Cancelled, sink),
                        error.ConnectionLost => lost = err,
                        else => |e| {
                            _ = self.stop(quiet);
                            return e;
                        },
                    },
                }
                idle = self.idleDeadline();
                continue;
            };
            const message = self.conn.next(idle, self.turn.cancel, self.turn.steering) catch |err| switch (err) {
                error.Steered => continue,
                error.Cancelled => return self.abandon(error.Cancelled, sink),
                error.Timeout => return self.abandon(error.IdleTimeout, sink),
                error.OutOfMemory => |e| {
                    _ = self.stop(quiet);
                    return e;
                },
                else => |e| {
                    lost = e;
                    continue;
                },
            };
            const progress = self.advance(message, sink) catch |err| {
                // The observer failed, or memory ran out. Nobody is left to
                // take the answer.
                _ = self.stop(quiet);
                return err;
            };
            switch (progress) {
                .other_turn => {},
                .running => {
                    self.attempts = 0;
                    idle = self.idleDeadline();
                },
                .ended => |e| return self.conclude(e, sink),
            }
        }
    }

    fn advance(self: *Run, message: Conn.Message, sink: anytype) !Stream.Progress {
        return self.stream.advance(self.conn.scratch.allocator(), message, &self.thread_id, self.turn_id.?, sink);
    }

    fn idleDeadline(self: *const Run) ?Deadline {
        return if (self.turn.idle_timeout) |timeout| within(self.io, timeout) else null;
    }

    /// Closes the step and turns Codex's own verdict into the outcome.
    fn conclude(self: *Run, ending: Ending, sink: anytype) !agent.Result {
        try self.stream.close(@tagName(ending), sink);
        switch (ending) {
            .completed => return self.stream.result(),
            .interrupted => return error.Cancelled,
            .failed => |message| {
                try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
                return error.AppServerFailed;
            },
        }
    }

    /// Adds to the running turn and answers the claimed command either way. The
    /// turn goes on unless this fails.
    fn sendSteer(self: *Run, steering: *Steering, text: []const u8, sink: anytype) !void {
        const receipt = self.requestSteer(text) catch |err| {
            steering.respond(self.io, .{ .status = .uncertain, .detail = "Codex did not confirm the steer, so its outcome is unknown." });
            switch (err) {
                error.OutOfMemory, error.Cancelled => |e| return e,
                // A late reply is ignored, and the turn goes on.
                error.Timeout => if (!self.conn.broken) return,
                else => {},
            }
            return error.ConnectionLost;
        };
        steering.respond(self.io, receipt);
        if (receipt.status == .steered)
            try sink.onEvent(agent.Event{ .diagnostic = .{ .message = "Steer sent to active turn." } });
    }

    fn requestSteer(self: *Run, text: []const u8) !agent.control.ControlReceipt {
        const turn_id = self.turn_id orelse return .{ .status = .uncertain, .detail = "Turn has not started yet." };
        var arena: ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        // Notifications that arrive before the reply stay queued for the turn.
        _ = self.conn.expect(struct {}, arena.allocator(), "turn/steer", SteerParams{
            .threadId = &self.thread_id,
            .expectedTurnId = turn_id,
            .input = &.{.{ .text = .{ .text = try process.sanitizeUtf8(arena.allocator(), text) } }},
        }, within(self.io, steer_timeout), self.turn.cancel) catch |err| switch (err) {
            error.RequestRefused => {
                const reason = self.conn.refusal.items;
                // Nothing runs any more, or another client's turn does.
                if (std.mem.find(u8, reason, "no active turn") != null or std.mem.find(u8, reason, "expected active turn id") != null)
                    return .{ .status = .idle, .detail = "Turn already finished." };
                return .{ .status = .uncertain, .detail = reason };
            },
            else => |e| return e,
        };
        return .{ .status = .steered, .detail = "Sent to active codex app-server turn." };
    }

    /// Interrupts the turn for a claimed command. Once Codex confirms how the
    /// turn ended, the thread can be resumed.
    fn softInterrupt(self: *Run, steering: *Steering, sink: anytype) !agent.Result {
        const ending = self.stop(sink) orelse {
            steering.respond(self.io, .{ .status = .uncertain, .detail = "Interrupt sent; turn did not settle within 3s grace." });
            return error.ProviderTerminated;
        };
        if (ending == .interrupted) self.stopCommands();
        steering.respond(self.io, switch (ending) {
            .interrupted => .{ .status = .interrupted, .detail = "Turn interrupted gracefully." },
            .completed => .{ .status = .idle, .detail = "Turn completed before interrupt took effect." },
            .failed => .{ .status = .idle, .detail = "Turn failed before interrupt took effect." },
        });
        if (ending != .interrupted) return self.conclude(ending, sink);
        self.stream.close("interrupted", sink) catch {};
        return error.TurnInterrupted;
    }

    /// Stops the turn for the caller. An answer that Codex finished in the
    /// meantime wins over `cause`.
    fn abandon(self: *Run, cause: error{ Cancelled, IdleTimeout }, sink: anytype) !agent.Result {
        const ending = switch (cause) {
            error.Cancelled => self.interrupt(within(self.io, cancel_timeout), sink) catch return error.Cancelled,
            error.IdleTimeout => self.stop(sink) orelse return error.ProviderTerminated,
        };
        if (ending != .interrupted) return self.conclude(ending, sink);
        self.stopCommands();
        self.stream.close("interrupted", sink) catch {};
        const message = switch (cause) {
            error.Cancelled => "Stopped by a signal",
            error.IdleTimeout => "Stopped after --idle-timeout",
        };
        sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } }) catch {};
        return switch (cause) {
            error.Cancelled => error.Cancelled,
            error.IdleTimeout => error.TurnTimedOut,
        };
    }

    /// The daemon keeps an interrupted turn's shell commands running for the
    /// thread's next turn. Whoever stopped the turn wants them gone too.
    /// This touches only this thread, and the turn has ended whatever the reply.
    fn stopCommands(self: *Run) void {
        _ = self.conn.expect(struct {}, self.arena, "thread/backgroundTerminals/clean", .{
            .threadId = @as([]const u8, &self.thread_id),
        }, within(self.io, cancel_timeout), null) catch {};
    }

    /// Interrupts the turn and returns how it ended, or null if that stays
    /// unconfirmed. This has its own time budget, since the caller's is spent.
    fn stop(self: *Run, sink: anytype) ?Ending {
        if (self.interrupt(within(self.io, stop_timeout), sink)) |ending| return ending else |_| {}
        // The notification can go missing while history records the outcome.
        return self.recorded(within(self.io, release_timeout)) catch null;
    }

    fn interrupt(self: *Run, end: Deadline, sink: anytype) !Ending {
        if (self.conn.broken) try self.reopen(end, null);
        if (self.turn_id == null) {
            if (self.start_id != null) {
                self.acknowledge(end, null) catch |err| switch (err) {
                    error.RequestRefused => return .interrupted, // It never ran.
                    else => return err,
                };
            } else {
                _ = try self.locate(self.arena, end, null) orelse return error.TurnNotFound;
            }
        }
        const Params = struct { threadId: []const u8, turnId: []const u8 };
        _ = try self.conn.send(self.arena, "turn/interrupt", Params{ .threadId = &self.thread_id, .turnId = self.turn_id.? });
        if (!self.subscribed) return self.recorded(end);

        var showing = true;
        while (true) {
            const message = try self.conn.next(end, null, null);
            const progress = if (showing) self.advance(message, sink) catch {
                showing = false;
                continue;
            } else try self.advance(message, quiet);
            if (progress == .ended) return progress.ended;
        }
    }

    /// Polls history until it records how the turn ended.
    fn recorded(self: *Run, end: Deadline) !Ending {
        while (true) {
            if (self.conn.broken) try self.reopen(end, null);
            var arena: ArenaAllocator = .init(self.gpa);
            defer arena.deinit();
            const native = try self.locate(arena.allocator(), end, null) orelse return error.TurnNotFound;
            if (try native.ending(self.arena)) |ending| {
                try self.stream.seed(native);
                return ending;
            }
            try pause(self.io, poll_interval, null);
        }
    }

    /// This turn in the thread's history. Fills in a lost turn ID.
    fn locate(self: *Run, arena: Allocator, end: Deadline, cancel: ?*const Cancel) !?NativeTurn {
        const turns = try self.conn.history(arena, &self.thread_id, .full, &self.before, end, cancel);
        const native = findTurn(turns, self.turn_id, &self.before, self.turn.prompt) orelse return null;
        if (self.turn_id == null) self.turn_id = try self.arena.dupe(u8, native.id);
        return native;
    }

    /// Replaces the connection. The new one has no subscription, and usage
    /// reported in between is gone.
    fn reopen(self: *Run, end: Deadline, cancel: ?*const Cancel) !void {
        const conn: Conn = try .open(self.io, self.gpa, self.socket_path, end, cancel);
        self.conn.deinit();
        self.conn = conn;
        self.subscribed = false;
        self.start_id = null;
        self.stream.usage.interrupted();
    }

    /// Finds out what became of the turn after losing its connection.
    fn recover(self: *Run) !Recovery {
        while (self.attempts < max_attempts) {
            self.attempts += 1;
            if (self.attempts > 1) try pause(self.io, .fromSeconds(self.attempts - 1), self.turn.cancel);
            const recovery = self.reattach() catch |err| switch (err) {
                error.Cancelled, error.OutOfMemory, error.ThreadArchived => |e| return e,
                else => continue,
            };
            return recovery orelse continue;
        }
        return error.ProviderTerminated;
    }

    /// Null when history does not settle the turn yet.
    fn reattach(self: *Run) !?Recovery {
        const cancel = self.turn.cancel;
        self.socket_path = try ws.discoverDaemon(self.io, self.gpa, self.arena, self.environ_map, true, cancel);
        const end = within(self.io, attempt_timeout);
        try self.reopen(end, cancel);
        var arena: ArenaAllocator = .init(self.gpa);
        defer arena.deinit();
        // Subscribe before reading history. A turn that ends in between is then
        // either in the history or in the queue.
        const thread = (try self.attach(arena.allocator(), "thread/resume", &self.thread_id, end)).thread;
        self.subscribed = true;
        const native = try self.locate(arena.allocator(), end, cancel) orelse return null;
        try self.stream.seed(native);
        if (try native.ending(self.arena)) |ending| {
            // History can record the end of a turn before its last message.
            if (ending == .completed and self.stream.answer.isBlank() and self.attempts < max_attempts) return null;
            return .{ .ended = ending };
        }
        // Without an active thread no process is left to finish the turn.
        const status = thread.status orelse return null;
        return if (eql(u8, status.type, "active")) .live else null;
    }
};

const Quiet = struct {
    pub fn onEvent(_: Quiet, _: agent.Event) error{}!void {}
};
const quiet: Quiet = .{};

/// What a notification says about this turn.
const Note = union(enum) {
    started,
    text_delta: Delta,
    reasoning_delta: Delta,
    /// A new paragraph of the reasoning summary.
    reasoning_part: struct { itemId: []const u8, summaryIndex: i64 },
    item_started: Item,
    item_completed: Item,
    response: ?Counters,
    /// The thread's total so far.
    token_usage: Counters,
    /// The thread's total as of an earlier turn.
    earlier_usage: Counters,
    failure: struct { @"error": struct { message: []const u8 }, willRetry: bool = false },
    completed: struct { status: []const u8, @"error": ?struct { message: []const u8 } = null },
    /// The connection already declined this request.
    refused: []const u8,
    other,

    /// `last` is one model call rather than the turn, so only the total counts.
    const ThreadUsage = struct { tokenUsage: struct { total: Counters } };
    const Delta = struct { itemId: []const u8, delta: []const u8 };

    const Item = struct {
        type: []const u8,
        id: []const u8,
        text: ?[]const u8 = null,
        phase: ?[]const u8 = null,
        summary: ?Value = null,
        content: ?Value = null,
        command: ?[]const u8 = null,
        aggregatedOutput: ?[]const u8 = null,
        exitCode: ?i32 = null,
        server: ?[]const u8 = null,
        namespace: ?[]const u8 = null,
        tool: ?[]const u8 = null,
        arguments: ?Value = null,
        result: ?Value = null,
        contentItems: ?Value = null,
        @"error": ?Value = null,
        success: ?bool = null,
        status: ?[]const u8 = null,
        query: ?[]const u8 = null,
        changes: []const struct { path: []const u8, kind: Value } = &.{},

        const Kind = enum { text, reasoning, tool, file_change, other };
        const kinds: std.StaticStringMap(Kind) = .initComptime(.{
            .{ "agentMessage", .text },
            .{ "reasoning", .reasoning },
            .{ "fileChange", .file_change },
            .{ "commandExecution", .tool },
            .{ "mcpToolCall", .tool },
            .{ "dynamicToolCall", .tool },
            .{ "collabAgentToolCall", .tool },
            .{ "subAgentActivity", .tool },
            .{ "webSearch", .tool },
            .{ "imageView", .tool },
            .{ "sleep", .tool },
            .{ "imageGeneration", .tool },
        });

        fn kind(self: Item) Kind {
            return kinds.get(self.type) orelse .other;
        }

        fn isFinal(self: Item) bool {
            return eql(u8, self.phase orelse "", "final_answer");
        }

        /// The summary, or the raw reasoning of a model without summaries.
        fn reasoningText(self: Item, scratch: Allocator) ![]const u8 {
            const summary = try paragraphs(scratch, self.summary);
            return if (summary.len > 0) summary else paragraphs(scratch, self.content);
        }

        fn paragraphs(scratch: Allocator, value: ?Value) ![]const u8 {
            const parts = value orelse return "";
            if (parts != .array) return "";
            var text: std.ArrayList(u8) = .empty;
            for (parts.array.items) |part| {
                if (part != .string or part.string.len == 0) continue;
                if (text.items.len > 0) try text.appendSlice(scratch, "\n\n");
                try text.appendSlice(scratch, part.string);
            }
            return text.items;
        }

        fn toolCall(self: Item, scratch: Allocator) !agent.ToolCall {
            const command = eql(u8, self.type, "commandExecution");
            return .{
                .id = self.id,
                .name = if (command) "command" else if (self.kind() == .file_change) "file_change" else self.tool orelse self.type,
                .description = self.command orelse self.server orelse self.namespace orelse self.query,
                .path = if (self.changes.len == 1) self.changes[0].path else null,
                .input_json = if (self.arguments) |args| try std.json.Stringify.valueAlloc(scratch, args, .{}) else null,
            };
        }

        fn toolResult(self: Item, scratch: Allocator) !agent.ToolResult {
            const status = self.status orelse "completed";
            const ok = if (self.@"error" != null)
                false
            else if (self.exitCode) |code|
                code == 0
            else
                self.success orelse (!eql(u8, status, "failed") and !eql(u8, status, "declined"));
            return .{
                .id = self.id,
                .ok = ok,
                .exit_code = self.exitCode,
                .output = if (self.aggregatedOutput) |output|
                    output
                else if (self.@"error") |failure|
                    try message(scratch, failure)
                else if (self.result orelse self.contentItems) |value|
                    try std.json.Stringify.valueAlloc(scratch, value, .{})
                else
                    "",
            };
        }

        fn message(scratch: Allocator, failure: Value) ![]const u8 {
            if (failure == .object) if (failure.object.get("message")) |text| if (text == .string) return text.string;
            return std.json.Stringify.valueAlloc(scratch, failure, .{});
        }

        fn fileChanges(self: Item, scratch: Allocator) ![]const agent.FileChange {
            const changes = try scratch.alloc(agent.FileChange, self.changes.len);
            for (changes, self.changes) |*change, native| {
                const kind_name = if (native.kind == .object) native.kind.object.get("type") orelse native.kind else native.kind;
                change.* = .{ .path = native.path, .kind = if (kind_name == .string) kind_name.string else "" };
            }
            return changes;
        }
    };

    /// Null for another thread or turn. The note borrows `scratch` and the message.
    fn parse(scratch: Allocator, message: Conn.Message, thread_id: []const u8, turn_id: []const u8) Allocator.Error!?Note {
        const Address = struct {
            threadId: ?[]const u8 = null,
            turnId: ?[]const u8 = null,
            turn: ?struct { id: []const u8 = "" } = null,
        };
        const address = try params(Address, scratch, message.json) orelse return null;
        if (!eql(u8, address.threadId orelse return null, thread_id)) return null;
        // turn/started and turn/completed name the turn in a nested object.
        const id = address.turnId orelse if (address.turn) |turn| turn.id else return null;
        const method = message.method.?;
        if (!eql(u8, id, turn_id)) {
            if (!eql(u8, method, "thread/tokenUsage/updated")) return null;
            const value = try params(ThreadUsage, scratch, message.json) orelse return null;
            return .{ .earlier_usage = value.tokenUsage.total };
        }
        if (message.id != null) return .{ .refused = method };
        // An item or counter in an unexpected shape still reaches raw_native. It
        // is no reason to give up on the turn.
        return switch (methods.get(method) orelse return .other) {
            .started => .started,
            inline .text_delta, .reasoning_delta, .reasoning_part, .failure => |tag| if (try params(@FieldType(Note, @tagName(tag)), scratch, message.json)) |value|
                @unionInit(Note, @tagName(tag), value)
            else
                .other,
            inline .item_started, .item_completed => |tag| if (try params(struct { item: Item }, scratch, message.json)) |value|
                @unionInit(Note, @tagName(tag), value.item)
            else
                .other,
            .response => .{ .response = if (try params(struct { usage: ?Counters = null }, scratch, message.json)) |value| value.usage else null },
            .token_usage => if (try params(ThreadUsage, scratch, message.json)) |value|
                .{ .token_usage = value.tokenUsage.total }
            else
                .other,
            .completed => .{ .completed = if (try params(struct { turn: @FieldType(Note, "completed") }, scratch, message.json)) |value|
                value.turn
            else
                .{ .status = "" } },
            .earlier_usage, .refused, .other => unreachable,
        };
    }

    const methods: std.StaticStringMap(std.meta.Tag(Note)) = .initComptime(.{
        .{ "turn/started", .started },
        .{ "item/agentMessage/delta", .text_delta },
        .{ "item/reasoning/summaryTextDelta", .reasoning_delta },
        .{ "item/reasoning/summaryPartAdded", .reasoning_part },
        .{ "item/started", .item_started },
        .{ "item/completed", .item_completed },
        .{ "rawResponse/completed", .response },
        .{ "thread/tokenUsage/updated", .token_usage },
        .{ "error", .failure },
        .{ "turn/completed", .completed },
    });

    fn params(comptime T: type, scratch: Allocator, json: []const u8) Allocator.Error!?T {
        const message = std.json.parseFromSliceLeaky(struct { params: T }, scratch, json, parse_options) catch |err| switch (err) {
            error.OutOfMemory => |e| return e,
            else => return null,
        };
        return message.params;
    }
};

/// Codex's own counters. Cache reads and writes are part of the input, and
/// reasoning is part of the output.
const Counters = struct {
    inputTokens: u64 = 0,
    cachedInputTokens: u64 = 0,
    cacheWriteInputTokens: u64 = 0,
    outputTokens: u64 = 0,
    reasoningOutputTokens: u64 = 0,

    fn plus(a: Counters, b: Counters) Counters {
        return .{
            .inputTokens = a.inputTokens +| b.inputTokens,
            .cachedInputTokens = a.cachedInputTokens +| b.cachedInputTokens,
            .cacheWriteInputTokens = a.cacheWriteInputTokens +| b.cacheWriteInputTokens,
            .outputTokens = a.outputTokens +| b.outputTokens,
            .reasoningOutputTokens = a.reasoningOutputTokens +| b.reasoningOutputTokens,
        };
    }

    /// Null if a counter went backwards, which leaves nothing to compare.
    fn since(self: Counters, earlier: Counters) ?Counters {
        var used: Counters = undefined;
        inline for (@typeInfo(Counters).@"struct".field_names) |name| {
            @field(used, name) = std.math.sub(u64, @field(self, name), @field(earlier, name)) catch return null;
        }
        return used;
    }

    fn tokens(self: Counters) agent.Tokens {
        return .{
            .input = self.inputTokens -| self.cachedInputTokens -| self.cacheWriteInputTokens,
            .output = self.outputTokens -| self.reasoningOutputTokens,
            .reasoning = self.reasoningOutputTokens,
            .cache = .{ .read = self.cachedInputTokens, .write = self.cacheWriteInputTokens },
        };
    }

    fn fromTokens(t: agent.Tokens) Counters {
        return .{
            .inputTokens = t.input +| t.cache.read +| t.cache.write,
            .cachedInputTokens = t.cache.read,
            .cacheWriteInputTokens = t.cache.write,
            .outputTokens = t.output +| t.reasoning,
            .reasoningOutputTokens = t.reasoning,
        };
    }
};

/// A turn's usage, as far as Codex reported all of it. Totals with a model call
/// missing are left out rather than reported short.
const Usage = struct {
    fresh: bool,
    /// The thread's counters before this turn. A resumed thread's arrive with
    /// the subscription. A fork's never do.
    baseline: ?Counters,
    /// The last saved thread total from a prior turn, used when `baseline` is
    /// absent (for example, resuming a forked thread).
    saved: ?Counters = null,
    /// The thread's counters since, from thread/tokenUsage/updated. Codex
    /// repeats an unchanged total, even when a turn made no model call.
    total: ?Counters = null,
    /// The sum of rawResponse/completed, which only a new thread's first
    /// connection gets.
    responses: ?Counters = null,
    responses_complete: bool = true,
    reconnected: bool = false,

    fn init(fresh: bool, saved: ?agent.Tokens) Usage {
        return .{
            .fresh = fresh,
            .baseline = if (fresh) .{} else null,
            .saved = if (!fresh) (if (saved) |t| Counters.fromTokens(t) else null) else null,
        };
    }

    fn response(self: *Usage, usage: ?Counters) void {
        if (usage) |counters| {
            self.responses = counters.plus(self.responses orelse .{});
        } else self.responses_complete = false;
    }

    /// Anything reported while disconnected is gone. The next total covers it.
    fn interrupted(self: *Usage) void {
        self.responses_complete = false;
        self.reconnected = true;
        self.total = null;
    }

    fn turn(self: Usage) ?agent.Tokens {
        if (self.responses_complete) if (self.responses) |counters| return counters.tokens();
        const total = self.total orelse return null;
        const earlier = self.baseline orelse self.saved orelse return null;
        const used = total.since(earlier) orelse return null;
        return used.tokens();
    }

    fn sessionTotal(self: Usage) ?agent.Tokens {
        if (self.total) |total| return total.tokens();
        if (self.reconnected) return null;
        if (self.fresh) return self.turn();
        return if (self.baseline orelse self.saved) |total| total.tokens() else null;
    }
};

/// The answer so far. Codex's declared final answer wins, then the message that
/// appeared last, whatever order they completed in.
const Answer = struct {
    text: ?[]const u8 = null,
    index: usize = 0,
    final: bool = false,

    fn offer(self: *Answer, gpa: Allocator, text: []const u8, index: usize, final: bool) !void {
        if (self.text != null) {
            if (self.final and !final) return;
            if (self.final == final and index < self.index) return;
        }
        const copy = try gpa.dupe(u8, text);
        if (self.text) |old| gpa.free(old);
        self.* = .{ .text = copy, .index = index, .final = final };
    }

    fn isBlank(self: Answer) bool {
        return std.mem.trim(u8, self.text orelse "", &std.ascii.whitespace).len == 0;
    }
};

/// Projects a turn onto agent events. Like exec, a turn is one step.
const Stream = struct {
    gpa: Allocator,
    /// Holds item IDs.
    arena: Allocator,
    /// The model Codex reported, or the one requested.
    model: ?[]const u8,
    step: enum { pending, open, closed } = .pending,
    items: std.StringArrayHashMapUnmanaged(ItemState) = .empty,
    parts: usize = 0,
    answer: Answer = .{},
    usage: Usage,

    const step_number = 1;

    const Progress = union(enum) { other_turn, running, ended: Ending };

    const ItemState = struct {
        /// Order of first appearance among text and reasoning. Unused by tools.
        index: usize = 0,
        started: bool = false,
        done: bool = false,
        tool: bool = false,
    };

    fn deinit(self: *Stream) void {
        if (self.answer.text) |text| self.gpa.free(text);
    }

    /// Valid until the next item is added.
    fn part(self: *Stream, id: []const u8) !*ItemState {
        const count = self.items.count();
        const state = try self.tool(id);
        if (self.items.count() != count) {
            state.index = self.parts;
            self.parts += 1;
        }
        return state;
    }

    fn tool(self: *Stream, id: []const u8) !*ItemState {
        if (self.items.getPtr(id)) |state| return state;
        const entry = try self.items.getOrPutValue(self.arena, try self.arena.dupe(u8, id), .{});
        return entry.value_ptr;
    }

    /// Takes one message: first what it says about the outcome, then its events.
    fn advance(self: *Stream, scratch: Allocator, message: Conn.Message, thread_id: []const u8, turn_id: []const u8, sink: anytype) !Progress {
        const note = try Note.parse(scratch, message, thread_id, turn_id) orelse return .other_turn;
        try self.observe(note);
        if (note == .earlier_usage) return .other_turn;
        const ending: ?Ending = switch (note) {
            .completed => |turn| try .parse(self.arena, turn.status, if (turn.@"error") |e| e.message else null),
            .failure => |failure| if (failure.willRetry) null else try .fail(self.arena, failure.@"error".message),
            else => null,
        };
        try self.display(scratch, note, message.method.?, message.json, sink);
        return if (ending) |e| .{ .ended = e } else .running;
    }

    fn observe(self: *Stream, note: Note) !void {
        switch (note) {
            .text_delta, .reasoning_delta => |delta| _ = try self.part(delta.itemId),
            .item_started => |item| if (item.kind() == .text) {
                _ = try self.part(item.id);
            },
            .item_completed => |item| if (item.kind() == .text) {
                const state = try self.part(item.id);
                try self.answer.offer(self.gpa, item.text orelse "", state.index, item.isFinal());
            },
            .response => |usage| self.usage.response(usage),
            .token_usage => |total| self.usage.total = total,
            .earlier_usage => |total| if (self.usage.baseline == null) {
                self.usage.baseline = total;
            },
            else => {},
        }
    }

    /// Takes the answer from history. The tools and usage recorded there may
    /// have been reported already, so they are left out.
    fn seed(self: *Stream, native: NativeTurn) !void {
        for (native.items) |item| {
            if (!eql(u8, item.type, "agentMessage")) continue;
            const state = try self.part(item.id);
            try self.answer.offer(self.gpa, item.text orelse "", state.index, eql(u8, item.phase orelse "", "final_answer"));
        }
    }

    fn display(self: *Stream, scratch: Allocator, note: Note, method: []const u8, json: []const u8, sink: anytype) !void {
        switch (note) {
            .started => try self.openStep(sink),
            .text_delta => |delta| try self.showDelta(.text, delta.itemId, delta.delta, sink),
            .reasoning_delta => |delta| try self.showDelta(.reasoning, delta.itemId, delta.delta, sink),
            // Matches the break that the completed summary has between parts.
            .reasoning_part => |added| if (added.summaryIndex > 0) try self.showDelta(.reasoning, added.itemId, "\n\n", sink),
            .item_started => |item| switch (item.kind()) {
                .text => _ = try self.openPart(.text, item.id, sink),
                .reasoning => {},
                .tool, .file_change => try self.startTool(scratch, item, sink),
                .other => {},
            },
            .item_completed => |item| try self.showItem(scratch, item, sink),
            .failure => |failure| if (failure.willRetry) {
                try sink.onEvent(agent.Event{ .diagnostic = .{ .message = failure.@"error".message } });
            },
            .refused => |refused_method| {
                const text = try std.fmt.allocPrint(scratch, "Declined a request from Codex ({s}). Turns run without approvals.", .{refused_method});
                try sink.onEvent(agent.Event{ .diagnostic = .{ .message = text } });
            },
            .response, .token_usage, .earlier_usage, .completed, .other => {},
        }
        const suppress_raw = switch (note) {
            .text_delta, .reasoning_delta, .reasoning_part => true,
            else => std.mem.startsWith(u8, method, "rawResponseItem/"),
        };
        if (!suppress_raw) try sink.onEvent(agent.Event{ .raw_native = .{ .json = json } });
    }

    fn openStep(self: *Stream, sink: anytype) !void {
        if (self.step != .pending) return;
        self.step = .open;
        try sink.onEvent(agent.Event{ .step_started = .{ .step = step_number, .model = self.model } });
    }

    /// A delta can arrive before its item starts, so either one opens the part.
    fn openPart(self: *Stream, kind: agent.PartKind, id: []const u8, sink: anytype) !*ItemState {
        try self.openStep(sink);
        const state = try self.part(id);
        if (!state.started) {
            state.started = true;
            try sink.onEvent(agent.Event{ .part_started = .{ .step = step_number, .index = state.index, .kind = kind, .id = id } });
        }
        return state;
    }

    fn showDelta(self: *Stream, kind: agent.PartKind, id: []const u8, text: []const u8, sink: anytype) !void {
        const state = try self.openPart(kind, id, sink);
        if (state.done) return;
        try sink.onEvent(agent.Event{ .part_delta = .{ .step = step_number, .index = state.index, .kind = kind, .delta = text } });
    }

    fn startTool(self: *Stream, scratch: Allocator, item: Note.Item, sink: anytype) !void {
        try self.openStep(sink);
        const state = try self.tool(item.id);
        if (state.started) return;
        state.started = true;
        state.tool = true;
        try sink.onEvent(agent.Event{ .tool_started = try item.toolCall(scratch) });
    }

    fn showItem(self: *Stream, scratch: Allocator, item: Note.Item, sink: anytype) !void {
        switch (item.kind()) {
            .text => {
                const state = try self.openPart(.text, item.id, sink);
                if (state.done) return;
                state.done = true;
                const commentary = eql(u8, item.phase orelse "", "commentary");
                try sink.onEvent(agent.Event{ .text = .{
                    .text = item.text orelse "",
                    .index = state.index,
                    .final = if (item.isFinal()) true else if (commentary) false else null,
                } });
            },
            .reasoning => {
                const text = try item.reasoningText(scratch);
                // Codex completes an empty item when it keeps the reasoning private.
                if (text.len == 0 and !self.items.contains(item.id)) return;
                const state = try self.openPart(.reasoning, item.id, sink);
                if (state.done) return;
                state.done = true;
                try sink.onEvent(agent.Event{ .reasoning = .{ .text = text, .index = state.index } });
            },
            .tool, .file_change => {
                try self.startTool(scratch, item, sink);
                const state = try self.tool(item.id);
                if (state.done) return;
                state.done = true;
                if (item.kind() == .file_change) try sink.onEvent(agent.Event{ .file_change = .{
                    .id = item.id,
                    .status = item.status orelse "",
                    .changes = try item.fileChanges(scratch),
                } });
                try sink.onEvent(agent.Event{ .tool_finished = try item.toolResult(scratch) });
            },
            .other => {},
        }
    }

    fn connectionLost(_: *const Stream, sink: anytype, arena: Allocator, cause: anyerror) !void {
        const message = try std.fmt.allocPrint(arena, "Lost the connection to the Codex app-server daemon ({s}). Reconnecting to the same turn.", .{@errorName(cause)});
        try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message } });
    }

    fn close(self: *Stream, reason: []const u8, sink: anytype) !void {
        if (self.step != .open) return;
        self.step = .closed;
        var it = self.items.iterator();
        while (it.next()) |entry| {
            const state = entry.value_ptr;
            if (state.tool and state.started and !state.done) {
                state.done = true;
                try sink.onEvent(agent.Event{ .tool_finished = .{
                    .id = entry.key_ptr.*,
                    .ok = false,
                    .output = "",
                } });
            }
        }
        // The model call that failed or was cut short went uncounted.
        const turn = if (eql(u8, reason, "completed")) self.usage.turn() else null;
        try sink.onEvent(agent.Event{ .step_streamed = .{ .step = step_number } });
        try sink.onEvent(agent.Event{ .step_ended = .{
            .step = step_number,
            .finish_reason = reason,
            .tokens = turn,
            .turn = turn,
            .session_total = self.usage.sessionTotal(),
        } });
    }

    /// The caller owns the result, including the answer.
    fn result(self: *Stream) !agent.Result {
        if (self.answer.isBlank()) return error.MissingAnswer;
        const usage: agent.Usage = .{ .turn = self.usage.turn(), .session_total = self.usage.sessionTotal() };
        defer self.answer.text = null;
        return .{ .output = self.answer.text.?, .usage = usage };
    }
};

const testing = std.testing;
const test_thread = "01234567-89ab-cdef-0123-456789abcdef";

const TestSink = struct {
    arena: Allocator,
    events: std.ArrayList([]const u8) = .empty,
    raw: usize = 0,

    pub fn onEvent(self: *TestSink, event: agent.Event) !void {
        if (event == .raw_native) {
            self.raw += 1;
        } else try self.events.append(self.arena, try encode(self.arena, event));
    }
};

fn testStream(gpa: Allocator, arena: Allocator, fresh: bool) Stream {
    return .{ .gpa = gpa, .arena = arena, .model = "m", .usage = .init(fresh, null) };
}

/// Adds the address every notification of the turn carries.
fn testMessage(arena: Allocator, method: []const u8, fields: []const u8) !Conn.Message {
    return .parse(arena, try std.fmt.allocPrint(arena,
        \\{{"method":"{s}","params":{{"threadId":"{s}","turnId":"turn",{s}}}}}
    , .{ method, test_thread, fields }));
}

fn testAdvance(stream: *Stream, arena: Allocator, sink: anytype, method: []const u8, fields: []const u8) !Stream.Progress {
    return stream.advance(arena, try testMessage(arena, method, fields), test_thread, "turn", sink);
}

test "an output schema becomes the last field of turn/start" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const request = try encode(arena, Request(TurnParams){ .id = 7, .method = "turn/start", .params = .{
        .threadId = test_thread,
        .input = &.{.{ .text = .{ .text = "say \"}}\"\n" } }},
        .model = null,
        .cwd = "/w",
        .sandboxPolicy = .{ .workspaceWrite = .{ .writableRoots = &.{"/w"} } },
        .effort = .low,
    } });
    try testing.expect(try std.json.validate(arena, request));
    const spliced = try withOutputSchema(arena, request, "{\"type\":\"object\",\"properties\":{}}\n");
    const root = (try std.json.parseFromSliceLeaky(Value, arena, spliced, .{})).object;
    try testing.expectEqual(7, root.get("id").?.integer);
    const params = root.get("params").?.object;
    try testing.expectEqualStrings("object", params.get("outputSchema").?.object.get("type").?.string);
    try testing.expectEqualStrings("say \"}}\"\n", params.get("input").?.array.items[0].object.get("text").?.string);
    try testing.expectEqualStrings("workspaceWrite", params.get("sandboxPolicy").?.object.get("type").?.string);
    try testing.expectEqualStrings("low", params.get("effort").?.string);
    try testing.expect(!params.contains("model"));
}

test "the coding config disables every configured integration without echoing it" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const reply = try parseReply(CodingConfig.Effective, arena,
        \\{"id":2,"result":{"config":{"model":"m","mcp_servers":{"we\"ird":{"command":"run","env":{"TOKEN":"hunter2"}},"docs":{"url":"u"}},"plugins":{"p@market":{"enabled":true}}},"origins":{}}}
    );
    const json = try encode(arena, try CodingConfig.init(arena, reply.ok));
    try testing.expect(std.mem.find(u8, json, "hunter2") == null);
    const config = (try std.json.parseFromSliceLeaky(Value, arena, json, .{})).object;
    const servers = config.get("mcp_servers").?.object;
    try testing.expectEqual(2, servers.count());
    try testing.expectEqualStrings("false", servers.get("we\"ird").?.object.get("command").?.string);
    try testing.expect(!servers.get("docs").?.object.get("enabled").?.bool);
    try testing.expect(!config.get("plugins").?.object.get("p@market").?.object.get("enabled").?.bool);
    try testing.expect(config.get("features.shell_tool").?.bool);
    try testing.expect(!config.get("features.hooks").?.bool);
    try testing.expectEqualStrings("disabled", config.get("web_search").?.string);

    const none = try encode(arena, try CodingConfig.init(arena, .{ .config = .{} }));
    try testing.expectStringEndsWith(none, "\"mcp_servers\":{},\"plugins\":{}}");
    try testing.expectError(error.InvalidResponse, CodingConfig.init(arena, .{ .config = .{ .plugins = .{ .bool = true } } }));
}

test "a refusal echoes the request ID verbatim in the shape its method expects" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "\"req-\\u00e9\\\"1\"", "0", "-42", "123456789012345678901234567890", "1.50" }) |id| {
        const request = try std.fmt.allocPrint(arena, "{{ \"method\" : \"execCommandApproval\", \"params\":{{\"id\":9}}, \"id\" : {s} }}", .{id});
        const raw = (try rawField(arena, request, "id")).?;
        try testing.expectEqualStrings(id, raw);
        const reply = try refusalReply(arena, raw, "execCommandApproval");
        try testing.expectEqualStrings(try std.mem.concat(arena, u8, &.{ "{\"id\":", id, ",\"result\":{\"decision\":\"denied\"}}" }), reply);
    }
    for (refusals.keys()) |method| {
        const root = try std.json.parseFromSliceLeaky(Value, arena, try refusalReply(arena, "1", method), .{});
        try testing.expect(root.object.get("result").? == .object);
    }
    const unknown = try std.json.parseFromSliceLeaky(Value, arena, try refusalReply(arena, "1", "item/tool/call"), .{});
    try testing.expectEqual(-32601, unknown.object.get("error").?.object.get("code").?.integer);
}

test "a delta opens its step and part before the item starts" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sink: TestSink = .{ .arena = arena };
    var stream = testStream(testing.allocator, arena, true);
    defer stream.deinit();
    for ([_][2][]const u8{
        .{ "item/agentMessage/delta", "\"itemId\":\"a\",\"delta\":\"He\"" },
        .{ "item/started", "\"item\":{\"type\":\"agentMessage\",\"id\":\"a\",\"text\":\"\"}" },
        .{ "item/reasoning/summaryTextDelta", "\"itemId\":\"r\",\"delta\":\"one\",\"summaryIndex\":0" },
        .{ "item/reasoning/summaryPartAdded", "\"itemId\":\"r\",\"summaryIndex\":1" },
        .{ "item/completed", "\"item\":{\"type\":\"reasoning\",\"id\":\"r\",\"summary\":[\"one\",\"two\"],\"content\":[]}" },
        .{ "item/completed", "\"item\":{\"type\":\"agentMessage\",\"id\":\"a\",\"text\":\"Hello\",\"phase\":\"commentary\"}" },
        .{ "item/agentMessage/delta", "\"itemId\":\"a\",\"delta\":\"late\"" },
        .{ "item/completed", "\"item\":{\"type\":\"agentMessage\",\"id\":\"a\",\"text\":\"Hello\"}" },
        // An item in a shape this client does not know is still passed on raw.
        .{ "item/completed", "\"item\":{\"type\":7}" },
        // Raw response item frames are not logged as raw_native.
        .{ "rawResponseItem/completed", "\"item\":{\"type\":\"message\"}" },
    }) |frame| try testing.expect(try testAdvance(&stream, arena, &sink, frame[0], frame[1]) == .running);
    const expected = [_][]const u8{
        \\{"type":"step_started","ts_ms":0,"step":1,"model":"m"}
        ,
        \\{"type":"part_started","ts_ms":0,"step":1,"index":0,"kind":"text","id":"a"}
        ,
        \\{"type":"part_delta","ts_ms":0,"step":1,"index":0,"kind":"text","delta":"He"}
        ,
        \\{"type":"part_started","ts_ms":0,"step":1,"index":1,"kind":"reasoning","id":"r"}
        ,
        \\{"type":"part_delta","ts_ms":0,"step":1,"index":1,"kind":"reasoning","delta":"one"}
        ,
        \\{"type":"part_delta","ts_ms":0,"step":1,"index":1,"kind":"reasoning","delta":"\n\n"}
        ,
        \\{"type":"reasoning","ts_ms":0,"text":"one\n\ntwo","index":1}
        ,
        \\{"type":"text","ts_ms":0,"text":"Hello","index":0,"final":false}
        ,
    };
    try testing.expectEqual(expected.len, sink.events.items.len);
    for (expected, sink.events.items) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectEqual(5, sink.raw);
}

test "private reasoning leaves no dangling part and close finishes open tools" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sink: TestSink = .{ .arena = arena };
    var stream = testStream(testing.allocator, arena, true);
    defer stream.deinit();
    for ([_][2][]const u8{
        .{ "turn/started", "\"turn\":{\"id\":\"turn\"}" },
        .{ "item/started", "\"item\":{\"type\":\"reasoning\",\"id\":\"r-private\"}" },
        .{ "item/completed", "\"item\":{\"type\":\"reasoning\",\"id\":\"r-private\",\"summary\":[],\"content\":[]}" },
        .{ "item/started", "\"item\":{\"type\":\"reasoning\",\"id\":\"r-text\"}" },
        .{ "item/completed", "\"item\":{\"type\":\"reasoning\",\"id\":\"r-text\",\"summary\":[\"thought\"],\"content\":[]}" },
        .{ "item/started", "\"item\":{\"type\":\"commandExecution\",\"id\":\"cmd-open\",\"command\":\"sleep 12\",\"status\":\"inProgress\"}" },
    }) |frame| _ = try testAdvance(&stream, arena, &sink, frame[0], frame[1]);
    try stream.close("interrupted", &sink);
    const expected = [_][]const u8{
        \\{"type":"step_started","ts_ms":0,"step":1,"model":"m"}
        ,
        \\{"type":"part_started","ts_ms":0,"step":1,"index":0,"kind":"reasoning","id":"r-text"}
        ,
        \\{"type":"reasoning","ts_ms":0,"text":"thought","index":0}
        ,
        \\{"type":"tool_started","ts_ms":0,"id":"cmd-open","name":"command","description":"sleep 12"}
        ,
        \\{"type":"tool_finished","ts_ms":0,"id":"cmd-open","ok":false,"output":""}
        ,
        \\{"type":"step_streamed","ts_ms":0,"step":1}
        ,
        \\{"type":"step_ended","ts_ms":0,"step":1,"finish_reason":"interrupted"}
        ,
    };
    try testing.expectEqual(expected.len, sink.events.items.len);
    for (expected, sink.events.items) |want, got| try testing.expectEqualStrings(want, got);
}

test "tools report their call, result and file changes" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sink: TestSink = .{ .arena = arena };
    var stream = testStream(testing.allocator, arena, true);
    defer stream.deinit();
    for ([_][2][]const u8{
        .{ "item/started", "\"item\":{\"type\":\"commandExecution\",\"id\":\"c\",\"command\":\"ls\",\"status\":\"inProgress\",\"exitCode\":null}" },
        .{ "item/completed", "\"item\":{\"type\":\"commandExecution\",\"id\":\"c\",\"command\":\"ls\",\"status\":\"failed\",\"exitCode\":2,\"aggregatedOutput\":\"no\"}" },
        .{ "item/started", "\"item\":{\"type\":\"mcpToolCall\",\"id\":\"m\",\"server\":\"files\",\"tool\":\"find\",\"arguments\":{\"q\":[1]},\"status\":\"inProgress\"}" },
        .{ "item/completed", "\"item\":{\"type\":\"mcpToolCall\",\"id\":\"m\",\"server\":\"files\",\"tool\":\"find\",\"status\":\"failed\",\"error\":{\"message\":\"gone\"}}" },
        // Only the completion of this one arrives.
        .{ "item/completed", "\"item\":{\"type\":\"fileChange\",\"id\":\"f\",\"status\":\"completed\",\"changes\":[{\"path\":\"/a\",\"kind\":{\"type\":\"update\",\"move_path\":null},\"diff\":\"\"}]}" },
    }) |frame| _ = try testAdvance(&stream, arena, &sink, frame[0], frame[1]);
    const expected = [_][]const u8{
        \\{"type":"step_started","ts_ms":0,"step":1,"model":"m"}
        ,
        \\{"type":"tool_started","ts_ms":0,"id":"c","name":"command","description":"ls"}
        ,
        \\{"type":"tool_finished","ts_ms":0,"id":"c","ok":false,"exit_code":2,"output":"no"}
        ,
        \\{"type":"tool_started","ts_ms":0,"id":"m","name":"find","description":"files","input_json":"{\"q\":[1]}"}
        ,
        \\{"type":"tool_finished","ts_ms":0,"id":"m","ok":false,"output":"gone"}
        ,
        \\{"type":"tool_started","ts_ms":0,"id":"f","name":"file_change","path":"/a"}
        ,
        \\{"type":"file_change","ts_ms":0,"id":"f","status":"completed","changes":[{"path":"/a","kind":"update"}]}
        ,
        \\{"type":"tool_finished","ts_ms":0,"id":"f","ok":true,"output":""}
        ,
    };
    try testing.expectEqual(expected.len, sink.events.items.len);
    for (expected, sink.events.items) |want, got| try testing.expectEqualStrings(want, got);
}

test "only this turn's messages count, and its ending may name it in a nested object" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var stream = testStream(testing.allocator, arena, true);
    defer stream.deinit();
    const cases = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "other", "turn", "other_turn" },
        .{ test_thread, "older", "other_turn" },
        .{ test_thread, "turn", "ended" },
    };
    for (cases) |case| {
        const json = try std.fmt.allocPrint(arena, "{{\"method\":\"turn/completed\",\"params\":{{\"threadId\":\"{s}\",\"turn\":{{\"id\":\"{s}\",\"status\":\"completed\"}}}}}}", .{ case[0], case[1] });
        const progress = try stream.advance(arena, try .parse(arena, json), test_thread, "turn", quiet);
        try testing.expectEqualStrings(case[2], @tagName(progress));
    }
    try testing.expect(try testAdvance(&stream, arena, quiet, "error", "\"error\":{\"message\":\"busy\"},\"willRetry\":true") == .running);
    const failed = try testAdvance(&stream, arena, quiet, "error", "\"error\":{\"message\":\"{\\\"error\\\":{\\\"message\\\":\\\"bad schema\\\"}}\"},\"willRetry\":false");
    try testing.expectEqualStrings("bad schema", failed.ended.failed);
}

test "the declared final answer wins, then the message that appeared last" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const started = "\"item\":{\"type\":\"agentMessage\",\"id\":\"ID\",\"text\":\"\"}";
    for ([_]struct { phase: []const u8, want: []const u8 }{
        .{ .phase = "\"final_answer\"", .want = "first" },
        .{ .phase = "null", .want = "second" },
    }) |case| {
        var stream = testStream(testing.allocator, arena, true);
        defer stream.deinit();
        try testing.expectError(error.MissingAnswer, stream.result());
        for ([_][]const u8{ "1", "2" }) |id| _ = try testAdvance(&stream, arena, quiet, "item/started", try std.mem.replaceOwned(u8, arena, started, "ID", id));
        // The second message completes first.
        _ = try testAdvance(&stream, arena, quiet, "item/completed", "\"item\":{\"type\":\"agentMessage\",\"id\":\"2\",\"text\":\"second\"}");
        _ = try testAdvance(&stream, arena, quiet, "item/completed", try std.fmt.allocPrint(arena, "\"item\":{{\"type\":\"agentMessage\",\"id\":\"1\",\"text\":\"first\",\"phase\":{s}}}", .{case.phase}));
        const result = try stream.result();
        defer result.deinit(testing.allocator);
        try testing.expectEqualStrings(case.want, result.output);
        try testing.expect(result.usage.turn == null);
    }
}

/// `last` never matches the total, as it covers one model call only.
fn testUsage(arena: Allocator, turn_id: []const u8, input: u64, cached: u64, output: u64) !Conn.Message {
    return .parse(arena, try std.fmt.allocPrint(arena,
        \\{{"method":"thread/tokenUsage/updated","params":{{"threadId":"{s}","turnId":"{s}","tokenUsage":{{"total":{{"totalTokens":0,"inputTokens":{d},"cachedInputTokens":{d},"cacheWriteInputTokens":10,"outputTokens":{d},"reasoningOutputTokens":5}},"last":{{"inputTokens":1,"outputTokens":1}}}}}}}}
    , .{ test_thread, turn_id, input, cached, output }));
}

test "usage comes from complete reports only, measured from the thread's baseline" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const response = "\"responseId\":\"r\",\"usage\":{\"inputTokens\":100,\"cachedInputTokens\":25,\"cacheWriteInputTokens\":5,\"outputTokens\":30,\"reasoningOutputTokens\":10}";
    {
        // Both model calls reported themselves.
        var stream = testStream(testing.allocator, arena, true);
        _ = try testAdvance(&stream, arena, quiet, "rawResponse/completed", response);
        _ = try testAdvance(&stream, arena, quiet, "rawResponse/completed", response);
        try testing.expectEqualDeep(agent.Tokens{ .input = 140, .output = 40, .reasoning = 20, .cache = .{ .read = 50, .write = 10 } }, stream.usage.turn());
        try testing.expectEqualDeep(stream.usage.turn(), stream.usage.sessionTotal());
        // A third did not, so the sum would fall short.
        _ = try testAdvance(&stream, arena, quiet, "rawResponse/completed", "\"responseId\":\"r\",\"usage\":null");
        try testing.expect(stream.usage.turn() == null and stream.usage.sessionTotal() == null);
    }
    {
        // A resumed thread replays its last total first, then again under the new turn.
        var stream = testStream(testing.allocator, arena, false);
        for ([_]struct { []const u8, u64, u64, u64 }{
            .{ "older", 1000, 900, 50 }, .{ "turn", 1000, 900, 50 },  .{ "turn", 1100, 950, 60 },
            .{ "turn", 1100, 950, 60 },  .{ "turn", 1300, 1050, 90 },
        }) |u| _ = try stream.advance(arena, try testUsage(arena, u[0], u[1], u[2], u[3]), test_thread, "turn", quiet);
        try testing.expectEqualDeep(agent.Tokens{ .input = 150, .output = 40, .reasoning = 0, .cache = .{ .read = 150, .write = 0 } }, stream.usage.turn());
        try testing.expectEqualDeep(agent.Tokens{ .input = 240, .output = 85, .reasoning = 5, .cache = .{ .read = 1050, .write = 10 } }, stream.usage.sessionTotal());
        // The next total covers calls made while disconnected.
        stream.usage.interrupted();
        try testing.expect(stream.usage.turn() == null and stream.usage.sessionTotal() == null);
        _ = try stream.advance(arena, try testUsage(arena, "turn", 1300, 1050, 95), test_thread, "turn", quiet);
        try testing.expectEqual(45, stream.usage.turn().?.output);
        // A counter that went backwards leaves nothing to subtract.
        _ = try stream.advance(arena, try testUsage(arena, "turn", 10, 0, 10), test_thread, "turn", quiet);
        try testing.expect(stream.usage.turn() == null);
    }
    {
        // A fork gets no baseline, so only the thread's total is known.
        var stream = testStream(testing.allocator, arena, false);
        _ = try stream.advance(arena, try testUsage(arena, "turn", 100, 95, 5), test_thread, "turn", quiet);
        try testing.expect(stream.usage.turn() == null);
        // Cached reads and writes together exceed the input here.
        try testing.expectEqual(0, stream.usage.sessionTotal().?.input);
        try testing.expectEqual(0, stream.usage.sessionTotal().?.output);
    }
    {
        // A resumed forked thread uses its saved session_total when no baseline arrives.
        const saved: agent.Tokens = .{ .input = 190, .output = 45, .reasoning = 5, .cache = .{ .read = 800, .write = 10 } };
        var stream: Stream = .{ .gpa = testing.allocator, .arena = arena, .model = "m", .usage = .init(false, saved) };
        _ = try stream.advance(arena, try testUsage(arena, "turn", 1300, 1000, 80), test_thread, "turn", quiet);
        try testing.expectEqualDeep(agent.Tokens{ .input = 100, .output = 30, .reasoning = 0, .cache = .{ .read = 200, .write = 0 } }, stream.usage.turn());
        try testing.expectEqualDeep(agent.Tokens{ .input = 290, .output = 75, .reasoning = 5, .cache = .{ .read = 1000, .write = 10 } }, stream.usage.sessionTotal());
    }
}

test "history pages stop at a repeated cursor and tolerate only an unmaterialized thread" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const pages = struct {
        fn reply(a: Allocator, json: []const u8) !Reply(TurnPage) {
            return parseReply(TurnPage, a, json);
        }
    };
    var history: History = .{};
    try testing.expect(try history.append(arena, try pages.reply(arena, "{\"result\":{\"data\":[{\"id\":\"a\",\"status\":\"completed\",\"items\":[]}],\"nextCursor\":\"x\"}}")));
    try testing.expect(try history.append(arena, try pages.reply(arena, "{\"result\":{\"data\":[],\"nextCursor\":\"y\"}}")));
    try testing.expectEqualStrings("y", history.cursor.?);
    for ([_][]const u8{ "y", "x" }) |cursor| {
        const json = try std.fmt.allocPrint(arena, "{{\"result\":{{\"data\":[],\"nextCursor\":\"{s}\"}}}}", .{cursor});
        try testing.expectError(error.HistoryStalled, history.append(arena, try pages.reply(arena, json)));
    }
    try requireIdle(history.turns.items);
    try testing.expect(!try history.append(arena, try pages.reply(arena, "{\"result\":{\"data\":[{\"id\":\"b\",\"status\":\"inProgress\"}],\"nextCursor\":null}}")));
    try testing.expectError(error.ThreadBusy, requireIdle(history.turns.items));

    const refused = "{{\"id\":3,\"error\":{{\"code\":{d},\"message\":\"{s}\"}}}}";
    try testing.expect(!try history.append(arena, try pages.reply(arena, try std.fmt.allocPrint(arena, refused, .{ -32600, "thread t is not materialized yet" }))));
    for ([_]struct { i64, []const u8 }{ .{ -32600, "invalid cursor" }, .{ -32603, "not materialized yet" } }) |case| {
        try testing.expectError(error.RequestRefused, history.append(arena, try pages.reply(arena, try std.fmt.allocPrint(arena, refused, case))));
    }

    for ([_]struct { []const u8, bool }{ .{ "/h/.codex/archived_sessions/r.jsonl", true }, .{ "/h/.codex/sessions/r.jsonl", false } }) |case| {
        const thread = (try parseReply(ThreadReply, arena, try std.fmt.allocPrint(arena, "{{\"result\":{{\"thread\":{{\"id\":\"t\",\"path\":\"{s}\"}}}}}}", .{case[0]}))).ok;
        if (case[1]) try testing.expectError(error.ThreadArchived, thread.requireUnarchived()) else try thread.requireUnarchived();
    }
}

const test_history =
    \\{"result":{"data":[
    \\{"id":"n2","status":"completed","items":[{"type":"userMessage","id":"u","content":[{"type":"text","text":"do it"}]}]},
    \\{"id":"n1","status":"completed","items":[{"type":"userMessage","id":"u","content":[{"type":"image","url":"x"},{"type":"text","text":"Board notes\n\ndo it"}]},{"type":"commandExecution","id":"c","aggregatedOutput":"x"},{"type":"agentMessage","id":"m1","text":"the answer","phase":"final_answer"},{"type":"agentMessage","id":"m2","text":"a remark"}]},
    \\{"id":"old","status":"completed","items":[{"type":"userMessage","id":"u","content":[{"type":"text","text":"Board notes\n\ndo it"}]}]}
    \\]}}
;

test "a lost acknowledgement is matched to the one new turn with this exact prompt" {
    var arena_state: ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const turns = (try parseReply(TurnPage, arena, test_history)).ok.data;
    var before: StringSet = .empty;
    try testing.expect(findTurn(turns, null, &before, "Board notes\n\ndo it") == null); // two match
    try before.put(arena, "old", {});
    try testing.expectEqualStrings("n1", findTurn(turns, null, &before, "Board notes\n\ndo it").?.id);
    try testing.expectEqualStrings("n2", findTurn(turns, null, &before, "do it").?.id);
    try testing.expect(findTurn(turns, null, &before, "do") == null);
    try testing.expectEqualStrings("n2", findTurn(turns, "n2", &before, "unrelated").?.id);
    try testing.expect(findTurn(turns, "missing", &before, "do it") == null);
}

/// A turn that loses its connection, takes its answer so far from history and
/// then finishes live.
fn testRecoveredTurn(gpa: Allocator) !void {
    var arena_state: ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sink: TestSink = .{ .arena = arena };
    var stream = testStream(gpa, arena, true);
    defer stream.deinit();
    _ = try testAdvance(&stream, arena, &sink, "item/agentMessage/delta", "\"itemId\":\"m0\",\"delta\":\"Hm\"");
    _ = try testAdvance(&stream, arena, &sink, "item/completed", "\"item\":{\"type\":\"agentMessage\",\"id\":\"m0\",\"text\":\"Hm\"}");

    stream.usage.interrupted();
    var history: History = .{};
    _ = try history.append(arena, try parseReply(TurnPage, arena, test_history));
    var before: StringSet = .empty;
    try before.put(arena, "old", {});
    const shown = sink.events.items.len;
    try stream.seed(findTurn(history.turns.items, null, &before, "Board notes\n\ndo it").?);
    try testing.expectEqual(shown, sink.events.items.len);

    _ = try testAdvance(&stream, arena, &sink, "item/completed", "\"item\":{\"type\":\"commandExecution\",\"id\":\"c\",\"command\":\"ls\",\"status\":\"completed\",\"exitCode\":0}");
    _ = try stream.advance(arena, try testUsage(arena, "turn", 50, 20, 30), test_thread, "turn", &sink);
    const progress = try testAdvance(&stream, arena, &sink, "turn/completed", "\"turn\":{\"id\":\"turn\",\"status\":\"completed\"}");
    try testing.expect(progress.ended == .completed);
    try stream.close("completed", &sink);
    const result = try stream.result();
    defer result.deinit(gpa);
    try testing.expectEqualStrings("the answer", result.output);
    try testing.expectEqual(25, result.usage.turn.?.output);
}

test "projection and recovery release everything when memory runs out" {
    try testing.checkAllAllocationFailures(testing.allocator, testRecoveredTurn, .{});
}

/// The daemon's end of a turn that is steered or interrupted.
const TestDaemon = struct {
    stream: Io.net.Stream,
    script: Script,
    /// The client asked to stop the thread's shell commands.
    cleaned: bool = false,
    failure: ?anyerror = null,

    const Script = enum { steered, ping_then_steered, steer_refused, steer_too_late, interrupted, completed_first, unsettled };
    const answer = "\"item\":{\"type\":\"agentMessage\",\"id\":\"a\",\"text\":\"done\"}";

    fn run(self: *TestDaemon) void {
        defer self.stream.close(testing.io);
        while (self.serve()) |_| {} else |err| switch (err) {
            error.Closed, error.ConnectionResetByPeer => {},
            else => self.failure = err,
        }
    }

    fn serve(self: *TestDaemon) !void {
        var arena_state: ArenaAllocator = .init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const Call = struct { id: u64, method: []const u8, params: Value };
        const call = try std.json.parseFromSliceLeaky(Call, arena, try self.receive(arena), .{});
        const params = call.params.object;
        if (eql(u8, call.method, "turn/start")) {
            try self.reply(arena, call.id, "\"result\":{\"turn\":{\"id\":\"turn\"}}");
            try self.notify(arena, "turn/started", "\"turn\":{\"id\":\"turn\"}");
            if (self.script == .ping_then_steered) {
                try ws.Posix.writeAll(self.stream.socket.handle, testing.io, "\x89\x04ping", null, null);
                const pong = try self.receiveFrame(arena);
                try testing.expectEqual(@as(u8, 0x8a), pong.opcode);
                try testing.expectEqualStrings("ping", pong.payload);
            }
            return;
        }
        if (eql(u8, call.method, "thread/turns/list"))
            return self.reply(arena, call.id, "\"result\":{\"data\":[{\"id\":\"turn\",\"status\":\"inProgress\"}]}");
        try testing.expectEqualStrings(test_thread, params.get("threadId").?.string);
        if (eql(u8, call.method, "thread/backgroundTerminals/clean")) {
            self.cleaned = true;
            return self.reply(arena, call.id, "\"result\":{}");
        }
        // Traffic from the running turn precedes the answer.
        try self.notify(arena, "item/completed", answer);
        if (eql(u8, call.method, "turn/steer")) {
            try testing.expectEqualStrings("turn", params.get("expectedTurnId").?.string);
            try testing.expectEqualStrings("turn left", params.get("input").?.array.items[0].object.get("text").?.string);
            try self.reply(arena, call.id, switch (self.script) {
                .steered, .ping_then_steered => "\"result\":{\"turnId\":\"turn\"}",
                .steer_refused => "\"error\":{\"code\":-32600,\"message\":\"cannot steer a review turn\"}",
                else => "\"error\":{\"code\":-32600,\"message\":\"no active turn to steer\"}",
            });
            return self.finish(arena, "completed");
        }
        try testing.expectEqualStrings("turn/interrupt", call.method);
        try testing.expectEqualStrings("turn", params.get("turnId").?.string);
        try self.reply(arena, call.id, "\"result\":{}");
        switch (self.script) {
            .unsettled => {},
            .completed_first => try self.finish(arena, "completed"),
            else => try self.finish(arena, "interrupted"),
        }
    }

    fn finish(self: *TestDaemon, arena: Allocator, status: []const u8) !void {
        try self.notify(arena, "turn/completed", try std.fmt.allocPrint(arena, "\"turn\":{{\"id\":\"turn\",\"status\":\"{s}\"}}", .{status}));
    }

    fn notify(self: *TestDaemon, arena: Allocator, method: []const u8, fields: []const u8) !void {
        try self.write((try testMessage(arena, method, fields)).json);
    }

    fn reply(self: *TestDaemon, arena: Allocator, id: u64, outcome: []const u8) !void {
        try self.write(try std.fmt.allocPrint(arena, "{{\"id\":{d},{s}}}", .{ id, outcome }));
    }

    fn write(self: *TestDaemon, json: []const u8) !void {
        var header: [4]u8 = .{ 0x81, 126, 0, 0 };
        std.mem.writeInt(u16, header[2..4], @intCast(json.len), .big);
        const short = [2]u8{ 0x81, @truncate(json.len) };
        const fd = self.stream.socket.handle;
        try ws.Posix.writeAll(fd, testing.io, if (json.len < 126) &short else &header, null, null);
        try ws.Posix.writeAll(fd, testing.io, json, null, null);
    }

    fn receive(self: *TestDaemon, arena: Allocator) ![]const u8 {
        return (try self.receiveFrame(arena)).payload;
    }

    fn receiveFrame(self: *TestDaemon, arena: Allocator) !struct { opcode: u8, payload: []const u8 } {
        var small: [2]u8 = undefined;
        try self.readExact(&small);
        const len: usize = switch (small[1] & 0x7f) {
            126 => len: {
                var bytes: [2]u8 = undefined;
                try self.readExact(&bytes);
                break :len std.mem.readInt(u16, &bytes, .big);
            },
            127 => return error.MessageTooLarge,
            else => |len| len,
        };
        var mask: [4]u8 = undefined;
        try self.readExact(&mask);
        const text = try arena.alloc(u8, len);
        try self.readExact(text);
        for (text, 0..) |*byte, i| byte.* ^= mask[i % mask.len];
        return .{ .opcode = small[0], .payload = text };
    }

    fn readExact(self: *TestDaemon, out: []u8) !void {
        var rest = out;
        while (rest.len > 0) {
            const n = try ws.Posix.read(self.stream.socket.handle, testing.io, rest, within(testing.io, .fromSeconds(20)), null);
            if (n == 0) return error.Closed;
            rest = rest[n..];
        }
    }
};

const TestCaller = struct {
    steering: *Steering,
    action: agent.control.ControlAction,
    buffer: [Steering.max_detail]u8 = undefined,
    receipt: agent.control.ControlReceipt = undefined,

    fn run(self: *TestCaller) void {
        self.receipt = self.steering.request(testing.io, self.action, &self.buffer) catch unreachable;
    }
};

test "a running turn answers steers and interrupts" {
    const io = testing.io;
    const gpa = testing.allocator;
    const Case = struct { TestDaemon.Script, agent.control.ReceiptStatus, []const u8, ?anyerror };
    for ([_]Case{
        .{ .steered, .steered, "Sent to active codex app-server turn.", null },
        .{ .ping_then_steered, .steered, "Sent to active codex app-server turn.", null },
        .{ .steer_refused, .uncertain, "cannot steer a review turn", null },
        .{ .steer_too_late, .idle, "Turn already finished.", null },
        .{ .interrupted, .interrupted, "Turn interrupted gracefully.", error.TurnInterrupted },
        .{ .completed_first, .idle, "Turn completed before interrupt took effect.", null },
        .{ .unsettled, .uncertain, "Interrupt sent; turn did not settle within 3s grace.", error.ProviderTerminated },
    }) |case| {
        const script, const status, const detail, const failure = case;
        var arena_state: ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var fds: [2]posix.fd_t = undefined;
        try testing.expectEqual(.SUCCESS, posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds)));
        var streams: [2]Io.net.Stream = undefined;
        for (&streams, fds) |*stream, fd| {
            stream.* = .{ .socket = .{ .handle = fd, .address = .{ .ip4 = .loopback(0) } } };
            try ws.Posix.setNonblocking(fd);
        }
        var steering: Steering = try .init();
        defer steering.deinit();
        var daemon: TestDaemon = .{ .stream = streams[1], .script = script };
        const daemon_thread = try std.Thread.spawn(.{}, TestDaemon.run, .{&daemon});
        var caller: TestCaller = .{ .steering = &steering, .action = switch (script) {
            .steered, .ping_then_steered, .steer_refused, .steer_too_late => .{ .steer = .{ .text = "turn left" } },
            else => .{ .interrupt = .{} },
        } };
        const caller_thread = try std.Thread.spawn(.{}, struct {
            fn delayed(c: *TestCaller, wait_ms: bool) void {
                if (wait_ms) testing.io.sleep(.fromMilliseconds(30), .awake) catch {};
                c.run();
            }
        }.delayed, .{ &caller, script == .ping_then_steered });

        var sink: TestSink = .{ .arena = arena };
        const outcome = outcome: {
            var run: Run = .{
                .io = io,
                .gpa = gpa,
                .arena = arena,
                .workdir = "/w",
                .effort = null,
                .environ_map = null,
                .turn = .{ .prompt = "go", .access = .@"read-only", .idle_timeout = .fromSeconds(10), .steering = &steering },
                .socket_path = "/nonexistent",
                .conn = .{ .io = io, .gpa = gpa, .socket = .{ .stream = streams[0], .gpa = gpa }, .scratch = .init(gpa) },
                .subscribed = true,
                .thread_id = test_thread.*,
                .stream = testStream(gpa, arena, true),
            };
            defer run.deinit();
            break :outcome run.execute(null, &sink);
        };
        steering.close(io);
        caller_thread.join();
        daemon_thread.join();
        if (daemon.failure) |err| return err;

        try testing.expectEqual(status, caller.receipt.status);
        try testing.expectEqualStrings(detail, caller.receipt.detail.?);
        try testing.expectEqual(script == .interrupted, daemon.cleaned);
        if (failure) |err| {
            try testing.expectError(err, outcome);
        } else {
            const result = try outcome;
            defer result.deinit(gpa);
            try testing.expectEqualStrings("done", result.output);
        }
        const noted = for (sink.events.items) |event| {
            if (std.mem.find(u8, event, "Steer sent to active turn.") != null) break true;
        } else false;
        try testing.expectEqual(script == .steered or script == .ping_then_steered, noted);
    }
}

test "a signal or idle timeout confirms the interrupt with a diagnostic" {
    const io = testing.io;
    const gpa = testing.allocator;
    for ([_]struct { signal: bool, want_msg: []const u8 }{
        .{ .signal = true, .want_msg = "Stopped by a signal" },
        .{ .signal = false, .want_msg = "Stopped after --idle-timeout" },
    }) |case| {
        var arena_state: ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        var fds: [2]posix.fd_t = undefined;
        try testing.expectEqual(.SUCCESS, posix.errno(posix.system.socketpair(posix.AF.UNIX, posix.SOCK.STREAM, 0, &fds)));
        var streams: [2]Io.net.Stream = undefined;
        for (&streams, fds) |*stream, fd| {
            stream.* = .{ .socket = .{ .handle = fd, .address = .{ .ip4 = .loopback(0) } } };
            try ws.Posix.setNonblocking(fd);
        }
        var daemon: TestDaemon = .{ .stream = streams[1], .script = .interrupted };
        const daemon_thread = try std.Thread.spawn(.{}, TestDaemon.run, .{&daemon});
        var cancel: Cancel = try .init();
        defer cancel.deinit();
        const trigger_thread = if (case.signal) try std.Thread.spawn(.{}, struct {
            fn fire(c: *const Cancel) void {
                testing.io.sleep(.fromMilliseconds(30), .awake) catch {};
                c.trigger();
            }
        }.fire, .{&cancel}) else null;

        var sink: TestSink = .{ .arena = arena };
        const outcome = outcome: {
            var run: Run = .{
                .io = io,
                .gpa = gpa,
                .arena = arena,
                .workdir = "/w",
                .effort = null,
                .environ_map = null,
                .turn = .{
                    .prompt = "go",
                    .access = .@"read-only",
                    .idle_timeout = if (case.signal) .fromSeconds(10) else .fromMilliseconds(40),
                    .cancel = &cancel,
                },
                .socket_path = "/nonexistent",
                .conn = .{ .io = io, .gpa = gpa, .socket = .{ .stream = streams[0], .gpa = gpa }, .scratch = .init(gpa) },
                .subscribed = true,
                .thread_id = test_thread.*,
                .stream = testStream(gpa, arena, true),
            };
            defer run.deinit();
            break :outcome run.execute(null, &sink);
        };
        if (trigger_thread) |t| t.join();
        daemon_thread.join();
        if (daemon.failure) |err| return err;

        try testing.expectError(if (case.signal) error.Cancelled else error.TurnTimedOut, outcome);
        try testing.expect(daemon.cleaned);
        const saw_diag = for (sink.events.items) |event| {
            if (std.mem.find(u8, event, case.want_msg) != null and std.mem.find(u8, event, "\"failure\":true") != null) break true;
        } else false;
        try testing.expect(saw_diag);
    }
}
