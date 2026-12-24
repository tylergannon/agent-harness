//! The embedded Pi agent: a tool loop over a Chat Completions router, with no
//! provider process. Its transcript is the session, so a turn that stops early
//! always leaves a history the next turn can continue from.
const std = @import("std");
const agent = @import("root.zig");
const process = @import("process.zig");
const pi_http = @import("pi_http.zig");
const pi_tools = @import("pi_tools.zig");
const pi_history = @import("pi_history.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const HistoryEntry = pi_history.HistoryEntry;

const max_steps = 64;
const id_prefix = "pi_";
const max_id_digits = 64;
/// A rough average. History sizes are counted in bytes.
const chars_per_token = 4;
const poll_interval: Io.Clock.Duration = .{ .raw = .fromMilliseconds(20), .clock = .awake };

pub const Pi = struct {
    workdir: []const u8 = ".",
    model: []const u8 = "",
    router: pi_http.Router = .diffusion,
    /// The transcript. Without one, every turn starts a new conversation.
    history_path: ?[]const u8 = null,
    /// Copied to `history_path` by the next turn, which then clears this.
    fork_from: ?[]const u8 = null,
    /// Restricts the tools that the turn's access offers.
    tools: ?agent.ToolFilter = null,
    /// Pi has no effort setting. Anything but null is refused.
    effort: ?agent.Effort = null,
    /// Supplies the router's API key. `bash` gets a copy without the router's
    /// key variable and `DIFFUSION_API_KEY`. Borrowed.
    environ_map: ?*const std.process.Environ.Map = null,
    id_buf: [id_prefix.len + max_id_digits]u8 = undefined,
    id_len: u8 = 0,

    /// `pi_` and 1 to 64 hex digits. Generated IDs have 32.
    pub fn isSessionId(value: []const u8) bool {
        if (!std.mem.startsWith(u8, value, id_prefix)) return false;
        const digits = value[id_prefix.len..];
        if (digits.len == 0 or digits.len > max_id_digits) return false;
        for (digits) |c| if (!std.ascii.isHex(c)) return false;
        return true;
    }

    /// Null until a turn binds or `setSessionId` succeeds.
    pub fn sessionId(self: *const Pi) ?[]const u8 {
        return if (self.id_len == 0) null else self.id_buf[0..self.id_len];
    }

    pub fn isKnownTool(name: []const u8) bool {
        return pi_tools.ToolSet.parseName(name) != null;
    }

    /// Refuses a filter that names an unknown tool, or one `access` rules out.
    pub fn validateToolFilter(access: agent.Access, filter: ?agent.ToolFilter) !void {
        _ = try pi_tools.resolveTools(access, filter);
    }

    pub fn setSessionId(self: *Pi, id: []const u8) !void {
        if (!isSessionId(id)) return error.InvalidThreadId;
        @memmove(self.id_buf[0..id.len], id);
        self.id_len = @intCast(id.len);
    }

    /// Checks the settings that need neither the environment nor the network.
    pub fn validate(self: *const Pi, access: agent.Access, effort: ?agent.Effort, tools: ?agent.ToolFilter) !pi_tools.ToolSet {
        if (effort != null) return error.InvalidEffort;
        try self.router.validate();
        return pi_tools.resolveTools(access, tools);
    }

    /// `sink` can be called from a worker thread, but never concurrently.
    pub fn runTurn(self: *Pi, io: Io, gpa: Allocator, turn: agent.Turn, sink: anytype) !agent.Result {
        const tool_set = self.validate(turn.access, self.effort, self.tools) catch |err| {
            if (err == error.InvalidEffort) try report(sink, "Pi does not support effort levels. Omit the effort.");
            return err;
        };
        const api_key = self.router.resolveApiKey(io, gpa, self.environ_map) catch |err| {
            const message = switch (err) {
                error.MissingApiKey => try self.router.missingApiKeyMessage(gpa, false),
                error.KeyringUnavailable => try self.router.missingApiKeyMessage(gpa, true),
                error.InvalidApiKey => try self.router.invalidApiKeyMessage(gpa),
                else => return err,
            };
            defer gpa.free(message);
            try report(sink, message);
            return if (err == error.KeyringUnavailable) error.MissingApiKey else err;
        };
        defer agent.secret.scrubAndFree(gpa, api_key);
        if (self.model.len == 0) {
            try report(sink, "Pi needs a model, such as diffusion/deepseek-4.1-flash.");
            return error.InvalidModel;
        }

        var tool_env: ?std.process.Environ.Map = if (self.environ_map) |map| try map.clone(gpa) else null;
        defer if (tool_env) |*env| env.deinit();
        if (tool_env) |*env| {
            if (self.router.api_key_env) |var_name| _ = env.swapRemove(var_name);
            _ = env.swapRemove(pi_http.default_diffusion_api_key_env);
        }

        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const schema_json = if (turn.schema_path) |path| try readSchemaJson(io, gpa, arena, path) else null;
        const instructions = if (schema_json) |schema| try schemaInstructions(arena, schema) else null;
        const tool_defs = if (turn.board_tools == null)
            try tool_set.toolDefs(arena)
        else
            try std.mem.concat(arena, pi_http.ToolDef, &.{ try tool_set.toolDefs(arena), &pi_tools.board_tool_defs });
        // One client for the whole turn, so the CA bundle is scanned once.
        var client: std.http.Client = .{ .allocator = gpa, .io = io };
        defer client.deinit();

        // A bound session that is not being forked has a transcript already.
        const is_resume = self.sessionId() != null and self.fork_from == null;
        if (self.fork_from) |parent| {
            const child = self.history_path orelse @panic("Pi.fork_from needs a history_path to copy to");
            pi_history.forkHistory(io, gpa, parent, child) catch |err| return historyFailed(arena, sink, "copy", parent, err);
        }

        var loop: Loop = .{
            .pi = self,
            .io = io,
            .gpa = gpa,
            .arena = arena,
            .turn = turn,
            .tool_env = if (tool_env) |*env| env else null,
            .bound = self.id_len != 0,
        };
        if (self.history_path) |path| {
            const load = if (is_resume) &pi_history.loadRequired else &pi_history.load;
            const saved = load(io, gpa, arena, path) catch |err| switch (err) {
                error.MissingHistory => return err,
                else => return historyFailed(arena, sink, "read", path, err),
            };
            try loop.entries.appendSlice(arena, saved);
            // A process that was killed can leave unanswered tool calls behind.
            if (settledLen(saved) != saved.len) try loop.settle();
        }
        errdefer loop.abandon();
        if (loop.bound) {
            try loop.record(.{ .user = .{ .text = turn.prompt } });
            try sink.onEvent(agent.Event{ .session_bound = .{ .native_id = self.sessionId().? } });
        } else {
            // Defer persisting and binding a fresh session until step 1 gets HTTP 2xx,
            // so immediate HTTP 400/401/5xx errors do not leave a zombie session.
            try loop.entries.append(arena, .{ .user = .{ .text = turn.prompt } });
        }

        var total: ?agent.Tokens = null;
        var step: u32 = 1;
        while (step <= max_steps) : (step += 1) {
            try loop.attend();
            while (loop.steers.items.len > 0) try loop.record(.{ .user = .{ .text = loop.steers.orderedRemove(0) } });

            var completion = completion: {
                var scratch: std.heap.ArenaAllocator = .init(gpa);
                defer scratch.deinit();
                var relay: Relay(@TypeOf(sink)) = .{ .sink = sink, .loop = &loop, .step = step };
                break :completion pi_http.streamCompletion(&client, gpa, .{
                    .router = self.router,
                    .api_key = api_key,
                    .model = self.model,
                    .messages = try loop.messages(scratch.allocator(), instructions),
                    .tools = tool_defs,
                    .response_schema_json = schema_json,
                    .step = step,
                    .idle_timeout = turn.idle_timeout,
                    .cancel = turn.cancel,
                    .steering = turn.steering,
                }, &relay) catch |err| {
                    if (relay.failure) |failure| return failure;
                    switch (err) {
                        // The next iteration takes the command.
                        error.SteeringPending => continue,
                        error.OutOfMemory, error.Cancelled, error.Canceled, error.IdleTimeout, error.PiFailed => return err,
                        else => {
                            try report(sink, try std.fmt.allocPrint(arena, "The request to Pi router '{s}' failed ({t}). Check its URL and that it is reachable.", .{ self.router.name orelse self.router.base_url, err }));
                            return error.PiFailed;
                        },
                    }
                };
            };
            defer completion.deinit(gpa);

            const final = completion.tool_calls.len == 0;
            if (completion.reasoning.len > 0) try sink.onEvent(agent.Event{ .reasoning = .{ .text = completion.reasoning } });
            if (completion.content.len > 0) try sink.onEvent(agent.Event{ .text = .{ .text = completion.content, .final = final } });
            try sink.onEvent(agent.Event{ .step_streamed = .{ .step = step } });
            if (completion.usage) |tokens| total = if (total) |sum| add(sum, tokens) else tokens;
            const calls = try loop.recordAssistant(completion);
            try sink.onEvent(agent.Event{ .step_ended = .{
                .step = step,
                .finish_reason = completion.finish_reason,
                .tokens = completion.usage,
                .turn = total,
            } });

            for (calls) |call| {
                try loop.attend();
                try sink.onEvent(agent.Event{ .tool_started = .{ .id = call.id, .name = call.name, .input_json = call.arguments } });
                const executed = try loop.execute(tool_set, call, sink);
                defer executed.deinit(gpa);
                try sink.onEvent(agent.Event{ .tool_finished = .{
                    .id = call.id,
                    .ok = executed.ok,
                    .exit_code = executed.exit_code,
                    .output = executed.output,
                    .output_bytes = executed.output.len,
                    .truncated = false,
                } });
                try loop.record(.{ .tool_result = .{
                    .call_id = call.id,
                    .name = call.name,
                    .ok = executed.ok,
                    .output = try arena.dupe(u8, executed.output),
                } });
            }
            if (!final) continue;

            // A steer that arrived with the answer still gets one.
            try loop.attend();
            if (loop.steers.items.len > 0) continue;
            try loop.settle();
            return self.result(gpa, completion.content, turn.schema_path != null, total);
        }
        try report(sink, std.fmt.comptimePrint("Pi stopped after {d} steps without a final answer. Resume the session to continue.", .{max_steps}));
        return error.PiFailed;
    }

    /// The caller owns the result.
    fn result(_: *const Pi, gpa: Allocator, content: []const u8, structured: bool, usage: ?agent.Tokens) !agent.Result {
        const answer = if (structured) stripFence(content) else content;
        if (structured and !try std.json.validate(gpa, answer)) return error.MissingStructuredOutput;
        if (answer.len == 0) return error.MissingAnswer;
        const output = try gpa.dupe(u8, answer);
        errdefer gpa.free(output);
        const tokens = usage orelse return .{ .output = output, .usage = .{} };
        return .{ .output = output, .usage = .{ .turn = tokens } };
    }
};

/// The conversation while a turn runs. Its strings live in `arena`, which only
/// the turn's own thread uses.
const Loop = struct {
    pi: *Pi,
    io: Io,
    gpa: Allocator,
    arena: Allocator,
    turn: agent.Turn,
    /// What `bash` sees.
    tool_env: ?*const std.process.Environ.Map,
    entries: std.ArrayList(HistoryEntry) = .empty,
    /// Accepted steers. They wait for the end of a tool batch, because results
    /// have to follow their calls directly.
    steers: std.ArrayList([]const u8) = .empty,
    /// True once the session is bound and its initial prompt is persisted.
    bound: bool = false,
    /// An interrupt is claimed, and `abandon` answers it.
    interrupted: bool = false,

    fn bindSession(self: *Loop, sink: anytype) !void {
        if (self.bound) return;
        if (self.pi.history_path) |path| try pi_history.replace(self.io, self.gpa, path, self.entries.items);
        if (self.pi.id_len == 0) {
            var bytes: [16]u8 = undefined;
            self.io.random(&bytes);
            const id = std.fmt.bufPrint(&self.pi.id_buf, id_prefix ++ "{x}", .{&bytes}) catch unreachable;
            self.pi.id_len = @intCast(id.len);
        }
        self.pi.fork_from = null;
        self.bound = true;
        // The binding is the caller's cue that a forked parent is free again.
        try sink.onEvent(agent.Event{ .session_bound = .{ .native_id = self.pi.sessionId().? } });
    }

    fn record(self: *Loop, entry: HistoryEntry) !void {
        try self.entries.append(self.arena, entry);
        if (self.bound) {
            if (self.pi.history_path) |path| try pi_history.append(self.io, self.gpa, path, entry);
        }
    }

    /// Copies the tool calls into the history, and returns the copies.
    fn recordAssistant(self: *Loop, completion: pi_http.CompletionResult) ![]const pi_history.ToolCall {
        // Routers reject an assistant message with neither text nor calls.
        if (completion.content.len == 0 and completion.tool_calls.len == 0) return &.{};
        const calls = try self.arena.alloc(pi_history.ToolCall, completion.tool_calls.len);
        for (calls, completion.tool_calls) |*copy, call| copy.* = .{
            .id = try self.arena.dupe(u8, call.id),
            .name = try self.arena.dupe(u8, call.name),
            // Some routers send nothing for a call without arguments.
            .arguments = if (call.arguments.len == 0) "{}" else try self.arena.dupe(u8, call.arguments),
        };
        try self.record(.{ .assistant = .{
            .text = if (completion.content.len == 0) null else try self.arena.dupe(u8, completion.content),
            .reasoning = if (completion.reasoning.len == 0) null else try self.arena.dupe(u8, completion.reasoning),
            .tool_calls = calls,
        } });
        return calls;
    }

    fn messages(self: *const Loop, arena: Allocator, instructions: ?[]const u8) ![]const pi_http.Message {
        const visible = if (self.pi.router.context_window) |tokens|
            try pi_history.trimToContextWindow(arena, self.entries.items, @as(usize, tokens) *| chars_per_token)
        else
            self.entries.items;
        var list: std.ArrayList(pi_http.Message) = try .initCapacity(arena, visible.len + 1);
        if (instructions) |text| list.appendAssumeCapacity(.{ .system = .{ .content = text } });
        for (visible) |entry| list.appendAssumeCapacity(switch (entry) {
            .user => |user| .{ .user = .{ .content = user.text } },
            .assistant => |assistant| assistant: {
                const calls: ?[]const pi_http.WireToolCall = if (assistant.tool_calls.len == 0) null else calls: {
                    const out_calls = try arena.alloc(pi_http.WireToolCall, assistant.tool_calls.len);
                    for (out_calls, assistant.tool_calls) |*out, call| out.* = .{
                        .id = call.id,
                        .function = .{ .name = call.name, .arguments = call.arguments },
                    };
                    break :calls out_calls;
                };
                break :assistant .{ .assistant = .{
                    .content = assistant.text,
                    .reasoning_content = assistant.reasoning,
                    .tool_calls = calls,
                } };
            },
            .tool_result => |tool| .{ .tool = .{
                .content = tool.output,
                .tool_call_id = tool.call_id,
                .name = tool.name,
            } },
        });
        return list.items;
    }

    /// Looks for cancellation and takes a waiting command. A steer is queued,
    /// and an interrupt ends the turn.
    fn attend(self: *Loop) !void {
        try process.checkCancelled(self.turn.cancel);
        const steering = self.turn.steering orelse return;
        switch (steering.take(self.io) orelse return) {
            .steer => |command| {
                errdefer steering.respond(self.io, .{ .status = .uncertain, .detail = "The steer could not be queued." });
                const text = try self.arena.dupe(u8, command.text);
                try self.steers.append(self.arena, try process.sanitizeUtf8(self.arena, text));
                steering.respond(self.io, .{ .status = .steered, .detail = "Queued for next Pi step." });
            },
            .interrupt => {
                self.interrupted = true;
                return error.TurnInterrupted;
            },
        }
    }

    /// Runs a tool while answering commands, since `bash` can take longer than
    /// a steering client waits. Cancelling and interrupting stop the tool.
    fn execute(self: *Loop, tool_set: pi_tools.ToolSet, call: pi_history.ToolCall, sink: anytype) !pi_tools.ExecutionResult {
        var stop: agent.Cancel = try .init();
        defer stop.deinit();
        var done: Io.Event = .unset;
        const Worker = struct {
            fn run(loop: *const Loop, tools: pi_tools.ToolSet, c: pi_history.ToolCall, cancel: *const agent.Cancel, finished: *Io.Event, output: @TypeOf(sink)) anyerror!pi_tools.ExecutionResult {
                defer finished.set(loop.io);
                // A seat's board tools work under any access: they touch the board alone.
                if (loop.turn.board_tools) |seat| {
                    var scratch: std.heap.ArenaAllocator = .init(loop.gpa);
                    defer scratch.deinit();
                    const board: agent.Board.SeatTools = .{ .io = loop.io, .gpa = loop.gpa, .board = try .init(seat.boards_root, seat.board), .peer = seat.peer, .apps = seat.apps };
                    if (try board.call(scratch.allocator(), c.name, c.arguments)) |reply|
                        return .{ .ok = !reply.failed, .output = try loop.gpa.dupe(u8, reply.text) };
                }
                return pi_tools.execute(loop.io, loop.gpa, loop.pi.workdir, loop.turn.access, tools, c.id, c.name, c.arguments, loop.turn.idle_timeout, cancel, loop.tool_env, output);
            }
        };
        var future = try self.io.concurrent(Worker.run, .{ self, tool_set, call, &stop, &done, sink });
        errdefer {
            stop.trigger();
            if (future.await(self.io)) |executed| executed.deinit(self.gpa) else |_| {}
        }
        while (!done.isSet()) {
            try self.attend();
            done.waitTimeout(self.io, .{ .duration = poll_interval }) catch |err| switch (err) {
                error.Timeout => {},
                error.Canceled => return err,
            };
        }
        // The worker has finished, so the errdefer above only repeats this.
        return future.await(self.io);
    }

    /// Drops tool calls without results, keeps accepted steers, and saves.
    fn settle(self: *Loop) !void {
        self.entries.shrinkRetainingCapacity(settledLen(self.entries.items));
        for (self.steers.items) |text| try self.entries.append(self.arena, .{ .user = .{ .text = text } });
        self.steers.clearRetainingCapacity();
        if (self.pi.history_path) |path| try pi_history.replace(self.io, self.gpa, path, self.entries.items);
    }

    /// Leaves the session resumable, whatever ended the turn.
    fn abandon(self: *Loop) void {
        // Only persist settled history if the session actually bound.
        if (self.bound) self.settle() catch {};
        if (self.interrupted) self.turn.steering.?.respond(self.io, .{ .status = .interrupted, .detail = "Turn interrupted gracefully." });
    }
};

/// The length of the history up to an assistant entry whose tool calls lack
/// results. Only the last one can.
fn settledLen(entries: []const HistoryEntry) usize {
    var start = entries.len;
    while (start > 0 and entries[start - 1] == .tool_result) start -= 1;
    if (start == 0 or entries[start - 1] != .assistant) return entries.len;
    return if (entries[start - 1].assistant.tool_calls.len > entries.len - start) start - 1 else entries.len;
}

/// Tells an observer's own failure apart from the router's, and binds fresh
/// sessions on HTTP 2xx before emitting `step_started`.
fn Relay(comptime Sink: type) type {
    return struct {
        sink: Sink,
        loop: *Loop,
        step: u32,
        failure: ?anyerror = null,

        pub fn onResponseStarted(self: *@This()) !void {
            self.loop.bindSession(self.sink) catch |err| {
                self.failure = err;
                return err;
            };
            self.sink.onEvent(agent.Event{ .step_started = .{ .step = self.step, .model = self.loop.pi.model } }) catch |err| {
                self.failure = err;
                return err;
            };
        }

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            self.sink.onEvent(event) catch |err| {
                self.failure = err;
                return err;
            };
        }
    };
}

fn report(sink: anytype, message: []const u8) !void {
    try sink.onEvent(agent.Event{ .diagnostic = .{ .message = message, .failure = true } });
}

/// Nothing was sent, so this counts as a refusal and not as an unknown outcome.
fn historyFailed(arena: Allocator, sink: anytype, what: []const u8, path: []const u8, err: anyerror) anyerror {
    if (err == error.OutOfMemory or err == error.Canceled) return err;
    try report(sink, try std.fmt.allocPrint(arena, "Could not {s} the Pi history {s} ({t}).", .{ what, path, err }));
    return error.PiFailed;
}

fn readSchemaJson(io: Io, gpa: Allocator, arena: Allocator, path: []const u8) ![]const u8 {
    const raw = try Io.Dir.cwd().readFileAlloc(io, path, gpa, .unlimited);
    defer gpa.free(raw);
    const trimmed = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (!try std.json.validate(gpa, trimmed)) return error.InvalidSchema;
    return arena.dupe(u8, trimmed);
}

fn schemaInstructions(arena: Allocator, schema: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "Your final answer must be one JSON document that matches this JSON Schema. Reply with only the JSON, without prose or a code fence.\n\n{s}", .{schema});
}

/// Models often fence JSON in spite of the instructions.
fn stripFence(text: []const u8) []const u8 {
    const fence = "```";
    const trimmed = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (trimmed.len < 2 * fence.len or !std.mem.startsWith(u8, trimmed, fence) or !std.mem.endsWith(u8, trimmed, fence)) return trimmed;
    const inner = trimmed[fence.len .. trimmed.len - fence.len];
    const body = if (std.ascii.startsWithIgnoreCase(inner, "json")) inner["json".len..] else inner;
    return std.mem.trim(u8, body, &std.ascii.whitespace);
}

fn add(a: agent.Tokens, b: agent.Tokens) agent.Tokens {
    return .{
        .input = a.input +| b.input,
        .output = a.output +| b.output,
        .reasoning = a.reasoning +| b.reasoning,
        .cache = .{ .read = a.cache.read +| b.cache.read, .write = a.cache.write +| b.cache.write },
    };
}

const testing = std.testing;
const test_gpa = testing.allocator;

test "Pi validates settings before a turn" {
    const pi: Pi = .{};
    try testing.expectEqual(7, (try pi.validate(.full, null, null)).count());
    try testing.expectEqual(4, (try pi.validate(.@"read-only", null, null)).count());
    for (std.enums.values(agent.Effort)) |effort| try testing.expectError(error.InvalidEffort, pi.validate(.full, effort, null));
    try testing.expectError(error.UnsupportedToolFilter, pi.validate(.full, null, .{ .allow = &.{"Read"} }));
    try testing.expectError(error.UnsupportedToolFilter, pi.validate(.@"read-only", null, .{ .allow = &.{"bash"} }));
    try testing.expectError(error.InvalidBaseUrl, (Pi{ .router = .{ .base_url = "http://example.com", .api_key_env = "KEY" } }).validate(.full, null, null));
}

test "Pi session IDs" {
    var pi: Pi = .{};
    try testing.expectEqual(null, pi.sessionId());
    for ([_][]const u8{ "", "pi_", "pi_xyz", "PI_0a", "0a", "pi_" ++ @as([65]u8, @splat('0')) }) |id| {
        try testing.expectError(error.InvalidThreadId, pi.setSessionId(id));
    }
    try testing.expectEqual(null, pi.sessionId());
    for ([_][]const u8{ "pi_0a", "pi_" ++ @as([32]u8, @splat('f')), "pi_" ++ @as([64]u8, @splat('0')) }) |id| {
        try pi.setSessionId(id);
        try testing.expectEqualStrings(id, pi.sessionId().?);
    }
}

test "Pi settles a history at its last answered call" {
    const calls: []const pi_history.ToolCall = &.{ .{ .id = "a", .name = "ls", .arguments = "{}" }, .{ .id = "b", .name = "ls", .arguments = "{}" } };
    const answered: HistoryEntry = .{ .tool_result = .{ .call_id = "a", .name = "ls", .ok = true, .output = "" } };
    const entries = [_]HistoryEntry{ .{ .user = .{ .text = "hi" } }, .{ .assistant = .{ .tool_calls = calls } }, answered, answered, .{ .assistant = .{ .text = "done" } } };
    for ([_]usize{ 0, 1, 1, 1, 4, 5 }, 0..) |expected, len| try testing.expectEqual(expected, settledLen(entries[0..len]));
}

test "Pi strips one code fence" {
    for ([_][2][]const u8{
        .{ " {\"a\":1}\n", "{\"a\":1}" },
        .{ "```json\n{\"a\":1}\n```\n", "{\"a\":1}" },
        .{ "```\n[1]\n```", "[1]" },
        .{ "```json {} ```", "{}" },
        .{ "```", "```" },
        .{ "```json\n{}", "```json\n{}" },
    }) |case| try testing.expectEqualStrings(case[1], stripFence(case[0]));
}

/// Records what a turn emitted, and wakes a test at the event it waits for.
const TestSink = struct {
    arena: std.heap.ArenaAllocator = .init(test_gpa),
    bound: usize = 0,
    steps: usize = 0,
    steps_ended: usize = 0,
    diagnostic: []const u8 = "",
    text: []const u8 = "",
    final: ?bool = null,
    tool_output: []const u8 = "",
    first_delta: Io.Event = .unset,
    tool_running: Io.Event = .unset,

    fn deinit(self: *TestSink) void {
        self.arena.deinit();
    }

    pub fn onEvent(self: *TestSink, event: agent.Event) !void {
        const arena = self.arena.allocator();
        switch (event) {
            .session_bound => self.bound += 1,
            .step_started => self.steps += 1,
            .step_ended => self.steps_ended += 1,
            .part_delta => self.first_delta.set(testing.io),
            .tool_started => self.tool_running.set(testing.io),
            .text => |text| {
                self.text = try arena.dupe(u8, text.text);
                self.final = text.final;
            },
            .tool_finished => |tool| self.tool_output = try arena.dupe(u8, tool.output),
            .diagnostic => |diagnostic| {
                try testing.expect(diagnostic.failure);
                self.diagnostic = try arena.dupe(u8, diagnostic.message);
            },
            else => {},
        }
    }
};

const test_key = "loopback-test-key";
const test_limit: Io.Timeout = .{ .duration = .{ .raw = .fromSeconds(5), .clock = .awake } };

/// A loopback router that answers each request with the next scripted reply.
const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    listener: Io.net.Server,
    root: []const u8,
    url: []const u8,
    sink: TestSink = .{},
    /// Only the server task allocates here while a turn runs.
    server_arena: std.heap.ArenaAllocator = .init(test_gpa),
    bodies: std.ArrayList([]const u8) = .empty,

    const Reply = union(enum) {
        /// The `delta` object of one chunk.
        delta: []const u8,
        /// Streams some text and then waits for the client to hang up.
        hang,
        failure,
        bad_request,
    };

    fn init(self: *Fixture) !void {
        const io = testing.io;
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        self.* = .{ .tmp = tmp, .arena = .init(test_gpa), .env = .init(test_gpa), .listener = undefined, .root = undefined, .url = undefined };
        errdefer self.arena.deinit();
        errdefer self.env.deinit();
        try self.env.put("PI_TEST_KEY", test_key);
        self.root = try tmp.dir.realPathFileAlloc(io, ".", self.arena.allocator());
        self.listener = try (try Io.net.IpAddress.parseIp4("127.0.0.1", 0)).listen(io, .{});
        errdefer self.listener.deinit(io);
        self.url = try std.fmt.allocPrint(self.arena.allocator(), "http://127.0.0.1:{d}/v1", .{self.listener.socket.address.getPort()});
    }

    fn deinit(self: *Fixture) void {
        self.sink.deinit();
        self.listener.deinit(testing.io);
        self.env.deinit();
        self.server_arena.deinit();
        self.arena.deinit();
        self.tmp.cleanup();
    }

    fn path(self: *Fixture, name: []const u8) ![]const u8 {
        return std.fs.path.join(self.arena.allocator(), &.{ self.root, name });
    }

    fn pi(self: *Fixture) !Pi {
        return .{
            .workdir = self.root,
            .model = "fixture",
            .router = .{ .name = "loopback", .base_url = self.url, .api_key_env = "PI_TEST_KEY" },
            .history_path = try self.path("session/pi/history.jsonl"),
            .environ_map = &self.env,
        };
    }

    fn history(self: *Fixture, file: []const u8) ![]const HistoryEntry {
        return pi_history.load(testing.io, test_gpa, self.arena.allocator(), file);
    }

    /// Runs a turn against the scripted replies, which it has to use up.
    fn run(self: *Fixture, harness: *Pi, turn: agent.Turn, replies: []const Reply) !agent.Result {
        const io = testing.io;
        self.bodies.clearRetainingCapacity();
        var server = try io.concurrent(serve, .{ self, replies });
        defer server.cancel(io) catch {};
        const outcome = harness.runTurn(io, test_gpa, turn, &self.sink);
        errdefer if (outcome) |result| result.deinit(test_gpa) else |_| {};
        if (outcome) |_| try server.await(io) else |_| {}
        return outcome;
    }

    fn serve(self: *Fixture, replies: []const Reply) !void {
        for (replies) |reply| try self.answer(reply);
    }

    fn answer(self: *Fixture, reply: Reply) !void {
        const io = testing.io;
        const arena = self.server_arena.allocator();
        const stream = try self.listener.accept(io);
        defer stream.close(io);
        var read_buffer: [4096]u8 = undefined;
        var write_buffer: [4096]u8 = undefined;
        var input = stream.reader(io, &read_buffer);
        var output = stream.writer(io, &write_buffer);
        var http: std.http.Server = .init(&input.interface, &output.interface);
        var incoming = try http.receiveHead();
        const length = incoming.head.content_length orelse return error.MissingContentLength;
        var body_buffer: [1024]u8 = undefined;
        try self.bodies.append(arena, try (try incoming.readerExpectContinue(&body_buffer)).readAllocAll(arena, @intCast(length)));

        const writer = &output.interface;
        if (reply == .failure) return incoming.respond("overloaded", .{ .status = .service_unavailable, .keep_alive = false });
        if (reply == .bad_request) return incoming.respond("bad model", .{ .status = .bad_request, .keep_alive = false });
        try writer.writeAll("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\nconnection: close\r\n\r\n");
        switch (reply) {
            .delta => |delta| try writer.print(
                "data: {{\"choices\":[{{\"delta\":{s},\"finish_reason\":\"stop\"}}],\"usage\":{{\"prompt_tokens\":10,\"completion_tokens\":2}}}}\n\ndata: [DONE]\n\n",
                .{delta},
            ),
            .hang => try writer.writeAll("data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n"),
            .failure, .bad_request => unreachable,
        }
        try writer.flush();
        if (reply == .hang) _ = input.interface.discardRemaining() catch {};
    }

    /// The request body at `index` contains every one of `parts`.
    fn expectSent(self: *Fixture, index: usize, parts: []const []const u8) !void {
        for (parts) |part| {
            if (std.mem.find(u8, self.bodies.items[index], part) != null) continue;
            std.debug.print("missing {s} in request {d}: {s}\n", .{ part, index, self.bodies.items[index] });
            return error.TestExpectedContains;
        }
    }
};

fn toolCall(comptime name: []const u8, comptime arguments: []const u8) Fixture.Reply {
    return .{ .delta = "{\"tool_calls\":[{\"index\":0,\"id\":\"call-" ++ name ++ "\",\"function\":{\"name\":\"" ++ name ++ "\",\"arguments\":\"" ++ arguments ++ "\"}}]}" };
}

test "Pi names the variable of a missing or invalid API key" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var pi = try f.pi();
    for ([_]struct { ?[]const u8, anyerror, []const u8 }{
        .{ null, error.MissingApiKey, "PI_TEST_KEY is not set (required by Pi router 'loopback')" },
        .{ "bad\nkey", error.InvalidApiKey, "PI_TEST_KEY contains invalid control characters" },
    }) |case| {
        const value, const expected, const prose = case;
        _ = f.env.swapRemove("PI_TEST_KEY");
        if (value) |key| try f.env.put("PI_TEST_KEY", key);
        try testing.expectError(expected, pi.runTurn(testing.io, test_gpa, .{ .prompt = "hi", .access = .full }, &f.sink));
        try testing.expect(std.mem.find(u8, f.sink.diagnostic, prose) != null);
        try testing.expect(std.mem.find(u8, f.sink.diagnostic, @errorName(expected)) == null);
    }
    pi.effort = .low;
    try testing.expectError(error.InvalidEffort, pi.runTurn(testing.io, test_gpa, .{ .prompt = "hi", .access = .full }, &f.sink));
    try testing.expectEqual(0, f.sink.bound);
    try testing.expectEqual(null, pi.sessionId());
}

test "Pi runs tools over several steps, saves the history and resumes" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var pi = try f.pi();
    const first = try f.run(&pi, .{ .prompt = "Write a note.", .access = .workspace }, &.{
        .{ .delta =
        \\{"reasoning_content":"Plan.","content":"Working.","tool_calls":[{"index":0,"id":"w","function":{"name":"write","arguments":"{\"path\":\"note\",\"content\":\"kiwi\"}"}},{"index":1,"id":"l","function":{"name":"ls"}}]}
        },
        toolCall("read", "{\\\"path\\\":\\\"note\\\"}"),
        .{ .delta = "{\"content\":\"It says kiwi.\"}" },
    });
    defer first.deinit(test_gpa);
    try testing.expectEqualStrings("It says kiwi.", first.output);
    try testing.expectEqual(30, first.usage.turn.?.input);
    try testing.expectEqual(6, first.usage.turn.?.output);
    try testing.expectEqual(3, f.sink.steps);
    try testing.expectEqual(3, f.sink.steps_ended);
    try testing.expectEqual(true, f.sink.final.?);
    try testing.expectEqualStrings("kiwi", f.sink.tool_output);
    try f.expectSent(0, &.{ "\"model\":\"fixture\"", "Write a note.", "\"name\":\"bash\"", "\"additionalProperties\":false" });
    try f.expectSent(1, &.{ "\"reasoning_content\":\"Plan.\"", "\"tool_call_id\":\"w\"", "\"tool_call_id\":\"l\"" });
    try f.expectSent(2, &.{ "\"tool_call_id\":\"call-read\"", "\"content\":\"kiwi\"" });

    const id = pi.sessionId().?;
    try testing.expectEqual(35, id.len);
    try testing.expect(Pi.isSessionId(id));
    const path = pi.history_path.?;
    const saved = try f.history(path);
    try testing.expectEqual(7, saved.len);
    try testing.expectEqualStrings("Write a note.", saved[0].user.text);
    try testing.expectEqualStrings("{}", saved[1].assistant.tool_calls[1].arguments);
    try testing.expectEqualStrings("It says kiwi.", saved[6].assistant.text.?);
    const bytes = try Io.Dir.cwd().readFileAlloc(testing.io, path, f.arena.allocator(), .unlimited);
    try testing.expect(std.mem.find(u8, bytes, test_key) == null);

    var resumed = try f.pi();
    try resumed.setSessionId(id);
    const second = try f.run(&resumed, .{ .prompt = "Again?", .access = .@"read-only" }, &.{.{ .delta = "{\"content\":\"Still kiwi.\"}" }});
    defer second.deinit(test_gpa);
    try testing.expectEqualStrings(id, resumed.sessionId().?);
    try f.expectSent(0, &.{ "Write a note.", "It says kiwi.", "Again?" });
    try testing.expect(std.mem.find(u8, f.bodies.items[0], "\"name\":\"bash\"") == null);
    try testing.expectEqual(9, (try f.history(path)).len);
}

test "Pi forks a history once and leaves the parent alone" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var parent = try f.pi();
    (try f.run(&parent, .{ .prompt = "root", .access = .full }, &.{.{ .delta = "{\"content\":\"one\"}" }})).deinit(test_gpa);
    var child = try f.pi();
    child.fork_from = parent.history_path;
    child.history_path = try f.path("child/pi/history.jsonl");
    (try f.run(&child, .{ .prompt = "branch", .access = .full }, &.{.{ .delta = "{\"content\":\"two\"}" }})).deinit(test_gpa);
    try f.expectSent(0, &.{ "root", "one", "branch" });
    try testing.expectEqual(null, child.fork_from);
    try testing.expect(!std.mem.eql(u8, parent.sessionId().?, child.sessionId().?));
    (try f.run(&child, .{ .prompt = "more", .access = .full }, &.{.{ .delta = "{\"content\":\"three\"}" }})).deinit(test_gpa);
    (try f.run(&parent, .{ .prompt = "other", .access = .full }, &.{.{ .delta = "{\"content\":\"four\"}" }})).deinit(test_gpa);
    const parent_history = try f.history(parent.history_path.?);
    const child_history = try f.history(child.history_path.?);
    try testing.expectEqual(4, parent_history.len);
    try testing.expectEqual(6, child_history.len);
    try testing.expectEqualStrings("other", parent_history[2].user.text);
    try testing.expectEqualStrings("branch", child_history[2].user.text);

    var orphan = try f.pi();
    orphan.fork_from = try f.path("absent");
    const bound = f.sink.bound;
    try testing.expectError(error.PiFailed, orphan.runTurn(testing.io, test_gpa, .{ .prompt = "x", .access = .full }, &f.sink));
    try testing.expectEqual(bound, f.sink.bound);
    try testing.expect(std.mem.find(u8, f.sink.diagnostic, "Could not copy") != null);
}

/// Sends a command once `ready` is set, and expects its receipt.
fn sendCommand(steering: *agent.Steering, ready: *Io.Event, action: agent.control.ControlAction, expected: agent.control.ReceiptStatus) !void {
    try ready.waitTimeout(testing.io, test_limit);
    var detail: [agent.Steering.max_detail]u8 = undefined;
    try testing.expectEqual(expected, (try steering.request(testing.io, action, &detail)).status);
}

/// Runs a turn while another task steers or interrupts it.
fn runCommanded(f: *Fixture, pi: *Pi, ready: *Io.Event, action: agent.control.ControlAction, expected: agent.control.ReceiptStatus, replies: []const Fixture.Reply) !agent.Result {
    const io = testing.io;
    var steering: agent.Steering = try .init();
    defer steering.deinit();
    var commander = try io.concurrent(sendCommand, .{ &steering, ready, action, expected });
    var pending = true;
    defer if (pending) commander.cancel(io) catch {};
    defer steering.close(io);
    const outcome = f.run(pi, .{ .prompt = "Begin.", .access = .full, .steering = &steering }, replies);
    steering.close(io);
    errdefer if (outcome) |result| result.deinit(test_gpa) else |_| {};
    pending = false;
    try commander.await(io);
    return outcome;
}

test "Pi takes a steer while the router is streaming" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var pi = try f.pi();
    const result = try runCommanded(&f, &pi, &f.sink.first_delta, .{ .steer = .{ .text = "Turn left." } }, .steered, &.{ .hang, .{ .delta = "{\"content\":\"Left.\"}" } });
    defer result.deinit(test_gpa);
    try testing.expectEqualStrings("Left.", result.output);
    try f.expectSent(1, &.{ "Begin.", "Turn left." });
    const saved = try f.history(pi.history_path.?);
    try testing.expectEqual(3, saved.len);
    try testing.expectEqualStrings("Turn left.", saved[1].user.text);
}

test "Pi takes a steer during a tool and sends it after the results" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var pi = try f.pi();
    const result = try runCommanded(&f, &pi, &f.sink.tool_running, .{ .steer = .{ .text = "Turn left." } }, .steered, &.{ toolCall("bash", "{\\\"command\\\":\\\"sleep 0.3\\\"}"), .{ .delta = "{\"content\":\"Left.\"}" } });
    defer result.deinit(test_gpa);
    const saved = try f.history(pi.history_path.?);
    try testing.expectEqual(5, saved.len);
    try testing.expect(saved[2] == .tool_result);
    try testing.expectEqualStrings("Turn left.", saved[3].user.text);
}

test "Pi interrupts a stream or a tool and stays resumable" {
    for ([_]bool{ false, true }) |in_tool| {
        var f: Fixture = undefined;
        try f.init();
        defer f.deinit();
        var pi = try f.pi();
        const start = Io.Clock.awake.now(testing.io);
        const ready = if (in_tool) &f.sink.tool_running else &f.sink.first_delta;
        const reply: Fixture.Reply = if (in_tool) toolCall("bash", "{\\\"command\\\":\\\"sleep 30\\\"}") else .hang;
        try testing.expectError(error.TurnInterrupted, runCommanded(&f, &pi, ready, .{ .interrupt = .{} }, .interrupted, &.{reply}));
        try testing.expect(start.durationTo(Io.Clock.awake.now(testing.io)).toSeconds() < 5);
        const saved = try f.history(pi.history_path.?);
        try testing.expectEqual(1, saved.len);
        try testing.expectEqualStrings("Begin.", saved[0].user.text);

        const result = try f.run(&pi, .{ .prompt = "Continue.", .access = .full }, &.{.{ .delta = "{\"content\":\"Done.\"}" }});
        defer result.deinit(test_gpa);
        try f.expectSent(0, &.{ "Begin.", "Continue." });
    }
}

test "Pi cancels a turn and keeps its settled history" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var pi = try f.pi();
    var cancel: agent.Cancel = try .init();
    defer cancel.deinit();
    const Task = struct {
        fn run(ready: *Io.Event, handle: *const agent.Cancel) !void {
            try ready.waitTimeout(testing.io, test_limit);
            handle.trigger();
        }
    };
    var task = try testing.io.concurrent(Task.run, .{ &f.sink.tool_running, &cancel });
    defer task.cancel(testing.io) catch {};
    try testing.expectError(error.Cancelled, f.run(&pi, .{ .prompt = "Begin.", .access = .full, .cancel = &cancel }, &.{toolCall("bash", "{\\\"command\\\":\\\"sleep 30\\\"}")}));
    try testing.expectEqual(1, (try f.history(pi.history_path.?)).len);
}

test "Pi returns structured output and refuses anything else" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "schema.json", .data = "{\"type\":\"object\",\"title\":\"Fruit\"}" });
    const turn: agent.Turn = .{ .prompt = "Name a fruit.", .access = .full, .schema_path = try f.path("schema.json") };
    var pi = try f.pi();
    for ([_][]const u8{ "{\\\"n\\\":1}", "```json\\n{\\\"n\\\":1}\\n```" }) |content| {
        const delta = try std.fmt.allocPrint(f.arena.allocator(), "{{\"content\":\"{s}\"}}", .{content});
        const result = try f.run(&pi, turn, &.{.{ .delta = delta }});
        defer result.deinit(test_gpa);
        try testing.expectEqualStrings("{\"n\":1}", result.output);
        try f.expectSent(0, &.{ "\"role\":\"system\"", "Fruit" });
    }
    try testing.expectError(error.MissingStructuredOutput, f.run(&pi, turn, &.{.{ .delta = "{\"content\":\"A kiwi.\"}" }}));
    // The instructions are not part of the history, and the answer is.
    const saved = try f.history(pi.history_path.?);
    try testing.expectEqual(6, saved.len);
    try testing.expectEqualStrings("A kiwi.", saved[5].assistant.text.?);
}

test "Pi runs bash with the caller's environment" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.env.put("AGENT_BOARD", "parser");
    try f.env.put("AGENT_PEER", "amy");
    var pi = try f.pi();
    const result = try f.run(&pi, .{ .prompt = "Who?", .access = .full }, &.{ toolCall("bash", "{\\\"command\\\":\\\"echo $AGENT_BOARD/$AGENT_PEER\\\"}"), .{ .delta = "{\"content\":\"amy\"}" } });
    defer result.deinit(test_gpa);
    try testing.expectEqualStrings("parser/amy\n", f.sink.tool_output);
}

test "Pi keeps router keys out of bash and leaves the caller's environment alone" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    try f.env.put("DIFFUSION_API_KEY", "diffusion-secret");
    try f.env.put("AGENT_BOARD", "parser");
    try f.env.put("AGENT_PEER", "amy");
    var pi = try f.pi();
    const command = "echo ${PI_TEST_KEY-unset} ${DIFFUSION_API_KEY-unset} $AGENT_BOARD $AGENT_PEER";
    const result = try f.run(&pi, .{ .prompt = "Look.", .access = .full }, &.{ toolCall("bash", "{\\\"command\\\":\\\"" ++ command ++ "\\\"}"), .{ .delta = "{\"content\":\"Done.\"}" } });
    defer result.deinit(test_gpa);
    try testing.expectEqualStrings("unset unset parser amy\n", f.sink.tool_output);
    try testing.expectEqualStrings(test_key, f.env.get("PI_TEST_KEY").?);
    try testing.expectEqualStrings("diffusion-secret", f.env.get("DIFFUSION_API_KEY").?);
}

test "Pi refuses to resume a session whose history is gone" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var first = try f.pi();
    (try f.run(&first, .{ .prompt = "hi", .access = .full }, &.{.{ .delta = "{\"content\":\"one\"}" }})).deinit(test_gpa);
    const path = first.history_path.?;
    try Io.Dir.cwd().deleteFile(testing.io, path);

    var resumed = try f.pi();
    try resumed.setSessionId(first.sessionId().?);
    // Nothing serves here: a request would fail as `PiFailed` instead.
    resumed.router.base_url = "http://127.0.0.1:1/v1";
    const bound = f.sink.bound;
    for ([_]*Pi{ &resumed, &first }) |harness| {
        try testing.expectError(error.MissingHistory, harness.runTurn(testing.io, test_gpa, .{ .prompt = "again", .access = .full }, &f.sink));
        try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(testing.io, path, .{}));
    }
    try testing.expectEqual(bound, f.sink.bound);
}

test "Pi explains router failures and does not bind a failed first turn" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var pi = try f.pi();
    const turn: agent.Turn = .{ .prompt = "hi", .access = .full };
    // Immediate HTTP 400 on a fresh turn must not bind or write history.
    try testing.expectError(error.PiFailed, f.run(&pi, turn, &.{.bad_request}));
    try testing.expect(std.mem.find(u8, f.sink.diagnostic, "HTTP 400") != null);
    try testing.expectEqual(@as(?[]const u8, null), pi.sessionId());
    try testing.expectEqual(@as(usize, 0), f.sink.bound);
    try testing.expectEqual(@as(usize, 0), (try f.history(pi.history_path.?)).len);

    // Transient HTTP 503 exhausts retries without binding a fresh session.
    try testing.expectError(error.PiFailed, f.run(&pi, turn, &.{ .failure, .failure, .failure }));
    try testing.expect(std.mem.find(u8, f.sink.diagnostic, "HTTP 503") != null);
    try testing.expectEqual(@as(?[]const u8, null), pi.sessionId());

    // HTTP 200 with an empty answer binds the session and records the prompt.
    try testing.expectError(error.MissingAnswer, f.run(&pi, turn, &.{.{ .delta = "{}" }}));
    try testing.expect(pi.sessionId() != null);
    try testing.expectEqual(@as(usize, 1), f.sink.bound);

    // Subsequent failure on the already-bound session keeps the prompt.
    pi.router.base_url = "http://127.0.0.1:1/v1";
    try testing.expectError(error.PiFailed, pi.runTurn(testing.io, test_gpa, turn, &f.sink));
    try testing.expect(std.mem.find(u8, f.sink.diagnostic, "router 'loopback' failed (ConnectionRefused)") != null);
    try testing.expectEqual(2, (try f.history(pi.history_path.?)).len);
}

test "Pi stops at the step limit" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    var pi = try f.pi();
    const replies: [max_steps]Fixture.Reply = @splat(toolCall("ls", "{}"));
    try testing.expectError(error.PiFailed, f.run(&pi, .{ .prompt = "Loop.", .access = .full }, &replies));
    try testing.expectEqual(max_steps, f.sink.steps);
    try testing.expect(std.mem.find(u8, f.sink.diagnostic, "64 steps") != null);
    try testing.expectEqual(1 + 2 * max_steps, (try f.history(pi.history_path.?)).len);
}
