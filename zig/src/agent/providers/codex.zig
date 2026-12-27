const std = @import("std");
const agent = @import("../root.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const Codex = struct {
    workdir: []const u8 = ".",
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    /// Native arguments borrowed for each turn.
    extra_args: []const []const u8 = &.{},
    /// A shell command Codex runs after each tool call and before the turn
    /// ends. What it prints can hand the model new text.
    mail_hook: ?[]const u8 = null,
    /// Optional environment borrowed for the provider's subprocess.
    environ_map: ?*const std.process.Environ.Map = null,
    thread_id: ?[36]u8 = null,
    session_total: ?agent.Tokens = null,

    pub const threadId = agent.nativeId;

    /// Archive only on explicit request. Dropping a harness leaves its thread resumable.
    pub fn archive(self: *Codex, io: Io) !void {
        const id = self.thread_id orelse return;
        var child = try std.process.spawn(io, .{
            .argv = &.{ "codex", "archive", &id },
            .environ_map = self.environ_map,
            .stdin = .ignore,
            .stdout = .ignore,
            .stderr = .ignore,
        });
        defer child.kill(io);
        switch (try child.wait(io)) {
            .exited => |code| if (code != 0) return error.ArchiveFailed,
            else => return error.ProviderTerminated,
        }
        self.thread_id = null;
        self.session_total = null;
    }

    fn turnArgv(self: *const Codex, arena: Allocator, turn: agent.Turn, effort_buf: *[64]u8) ![]const []const u8 {
        var args: std.ArrayList([]const u8) = .empty;
        const sandbox: []const u8 = switch (turn.access) {
            .full => "danger-full-access",
            .workspace => "workspace-write",
            .@"read-only" => "read-only",
        };
        try args.appendSlice(arena, &.{
            "codex",     "exec",  "--json", "--skip-git-repo-check", "-C", self.workdir,
            "--sandbox", sandbox, "-c",     "approval_policy=never",
        });
        if (self.model) |m| try args.appendSlice(arena, &.{ "--model", m });
        if (self.effort) |effort| {
            const cfg = try std.fmt.bufPrint(effort_buf, "model_reasoning_effort=\"{t}\"", .{effort});
            try args.appendSlice(arena, &.{ "-c", cfg });
        }
        if (turn.schema_path) |path| try args.appendSlice(arena, &.{ "--output-schema", path });
        if (turn.board_tools) |tools| {
            // For this run only. With approval_policy=never a tool call that
            // needs approval is refused, so each board tool is approved here.
            const prefix = "mcp_servers." ++ agent.BoardTools.server;
            var command: Io.Writer.Allocating = .init(arena);
            try command.writer.writeAll(prefix ++ ".command=");
            try agent.codec.Json([]const u8).encode(&command.writer, tools.command[0]);
            var argv: Io.Writer.Allocating = .init(arena);
            try argv.writer.writeAll(prefix ++ ".args=");
            try agent.codec.Json([]const []const u8).encode(&argv.writer, tools.command[1..]);
            try args.appendSlice(arena, &.{ "-c", command.written(), "-c", argv.written() });
            inline for (agent.BoardTools.names) |name|
                try args.appendSlice(arena, &.{ "-c", prefix ++ ".tools." ++ name ++ ".approval_mode=\"approve\"" });
        }
        if (self.mail_hook) |command| {
            // For this run only, like the board tools above.
            inline for (.{ "PostToolUse", "Stop" }) |event| {
                var hook: Io.Writer.Allocating = .init(arena);
                try hook.writer.writeAll("hooks." ++ event ++ "=[{hooks=[{type=\"command\",command=");
                try agent.codec.Json([]const u8).encode(&hook.writer, command);
                try hook.writer.writeAll("}]}]");
                try args.appendSlice(arena, &.{ "-c", hook.written() });
            }
            // Codex skips a hook nobody has reviewed, and a hook that exists
            // for one run has no one to review it.
            try args.append(arena, "--dangerously-bypass-hook-trust");
        }
        try args.appendSlice(arena, self.extra_args);
        if (self.thread_id) |*id| {
            try args.appendSlice(arena, &.{ "resume", "--", id, "-" });
        } else {
            try args.appendSlice(arena, &.{ "--", "-" });
        }
        return args.items;
    }

    pub fn runTurn(self: *Codex, io: Io, gpa: Allocator, turn: agent.Turn, sink: anytype) !agent.Result {
        if (turn.steering) |st| st.decline(io);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        var effort_buf: [64]u8 = undefined;
        const args = try self.turnArgv(arena.allocator(), turn, &effort_buf);
        var stream: Stream = .{ .session = self, .resuming = self.thread_id != null };
        errdefer if (stream.answer) |a| gpa.free(a);
        const previous_total = self.session_total;
        var failure_baseline: ?agent.Tokens = null;
        errdefer self.session_total = failure_baseline;
        const term = @import("../process.zig").run(io, gpa, .{
            .argv = args,
            .environ_map = self.environ_map,
        }, turn, &stream, sink) catch |err| {
            if (err == error.ProviderLaunchFailed) failure_baseline = previous_total;
            return err;
        };
        if (stream.terminationError(term)) |err| {
            if (err == error.ProviderTerminated) {
                failure_baseline = previous_total;
            } else if (stream.schema_rejected and !stream.saw_work) {
                // The API rejected the schema before returning any model work.
                // A bare native resume still has no history to subtract.
                failure_baseline = if (stream.resuming) previous_total else .{
                    .input = 0,
                    .output = 0,
                    .reasoning = 0,
                    .cache = .{ .read = 0, .write = 0 },
                };
            } else if (stream.phase == .fresh) {
                failure_baseline = previous_total;
            }
            return err;
        }
        if (stream.phase != .completed) return error.IncompleteTurn;
        const answer = stream.answer orelse return error.MissingAnswer;
        return .{ .output = answer, .usage = stream.usage };
    }
};

// A reset in even one counter breaks the consecutive snapshot baseline.
fn delta(prev: agent.Tokens, total: agent.Tokens) ?agent.Tokens {
    if (total.input < prev.input or total.output < prev.output or total.reasoning < prev.reasoning or
        total.cache.read < prev.cache.read or total.cache.write < prev.cache.write) return null;
    return .{
        .input = total.input - prev.input,
        .output = total.output - prev.output,
        .reasoning = total.reasoning - prev.reasoning,
        .cache = .{ .read = total.cache.read - prev.cache.read, .write = total.cache.write - prev.cache.write },
    };
}

const Wire = struct {
    type: []const u8,
    thread_id: ?[]const u8 = null,
    message: ?[]const u8 = null,
    @"error": ?struct { message: []const u8 } = null,
    item: ?struct {
        type: []const u8,
        id: []const u8 = "",
        phase: ?[]const u8 = null,
        text: ?[]const u8 = null,
        message: ?[]const u8 = null,
        command: ?[]const u8 = null,
        tool: ?[]const u8 = null,
        server: ?[]const u8 = null,
        arguments: ?std.json.Value = null,
        result: ?std.json.Value = null,
        @"error": ?struct { message: []const u8 } = null,
        aggregated_output: ?[]const u8 = null,
        exit_code: ?i32 = null,
        status: []const u8 = "",
        changes: []const agent.FileChange = &.{},
    } = null,
    usage: ?struct {
        input_tokens: u64 = 0,
        cached_input_tokens: u64 = 0,
        cache_write_input_tokens: u64 = 0,
        output_tokens: u64 = 0,
        reasoning_output_tokens: u64 = 0,
    } = null,
};

const ApiError = struct {
    status: u16,
    @"error": struct { message: []const u8, code: ?[]const u8 = null },

    fn parse(scratch: Allocator, message: []const u8) Allocator.Error!?ApiError {
        // Exec 0.177.3 wraps API errors as JSON inside the diagnostic string.
        return std.json.parseFromSliceLeaky(ApiError, scratch, message, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return null,
        };
    }
};

const Stream = struct {
    session: *Codex,
    resuming: bool,
    phase: enum { fresh, bound, running, completed } = .fresh,
    step: u32 = 0,
    answer: ?[]const u8 = null,
    usage: agent.Usage = .{},
    saw_work: bool = false,
    saw_failure: bool = false,
    schema_rejected: bool = false,
    open_tools: usize = 0,

    pub fn isComplete(self: *const Stream) bool {
        return self.phase == .completed;
    }

    pub fn hasPendingTools(self: *const Stream) bool {
        return self.open_tools > 0;
    }

    fn terminationError(self: *const Stream, term: std.process.Child.Term) ?error{ CodexFailed, ProviderTerminated } {
        if (term == .exited and (self.saw_failure or (term.exited != 0 and self.phase == .fresh))) return error.CodexFailed;
        if (!term.success()) return error.ProviderTerminated;
        return null;
    }

    pub fn onLine(self: *Stream, gpa: Allocator, scratch: Allocator, line: []const u8, sink: anytype) !void {
        const event = try self.parse(gpa, scratch, line);
        try sink.onEvent(event);
        if (event != .raw_native) try sink.onEvent(agent.Event{ .raw_native = .{ .json = line } });
    }

    fn parse(self: *Stream, gpa: Allocator, scratch: Allocator, line: []const u8) !agent.Event {
        const msg = try std.json.parseFromSliceLeaky(Wire, scratch, line, .{ .ignore_unknown_fields = true });
        if (eql(u8, msg.type, "thread.started")) {
            const id = try Codex.threadId(msg.thread_id orelse return error.MissingThread);
            if (self.phase != .fresh) return error.UnexpectedThread;
            if (self.session.thread_id) |expected| {
                if (!eql(u8, &expected, &id)) return error.UnexpectedThread;
            }
            self.session.thread_id = id;
            self.phase = .bound;
            return .{ .session_bound = .{ .native_id = &self.session.thread_id.? } };
        }
        if (eql(u8, msg.type, "turn.started")) {
            if (self.phase != .bound) return error.UnexpectedTurn;
            self.phase = .running;
            self.step += 1;
            return .{ .step_started = .{ .step = self.step } };
        }
        if (eql(u8, msg.type, "turn.completed")) {
            if (self.phase != .running) return error.UnexpectedTurn;
            self.phase = .completed;
            self.open_tools = 0;
            // Codex exec 0.177.3 includes all prior turns on resume.
            if (msg.usage) |u| self.usage.session_total = .{
                .input = u.input_tokens -| u.cached_input_tokens,
                .output = u.output_tokens -| u.reasoning_output_tokens,
                .reasoning = u.reasoning_output_tokens,
                .cache = .{ .read = u.cached_input_tokens, .write = u.cache_write_input_tokens },
            };
            if (self.usage.session_total) |total| {
                self.usage.turn = if (!self.resuming) total else if (self.session.session_total) |prev| delta(prev, total) else null;
            }
            self.session.session_total = self.usage.session_total;
            return .{ .step_ended = .{ .step = self.step, .turn = self.usage.turn, .session_total = self.usage.session_total } };
        }
        const failed = eql(u8, msg.type, "turn.failed");
        if (failed or eql(u8, msg.type, "error")) {
            if (failed) self.saw_failure = true;
            const message = if (msg.@"error") |e| e.message else msg.message orelse line;
            if (try ApiError.parse(scratch, message)) |api| {
                if (failed) {
                    self.schema_rejected = api.status == 400 and eql(u8, api.@"error".code orelse "", "invalid_json_schema");
                }
                return .{ .diagnostic = .{ .message = api.@"error".message, .failure = true } };
            }
            return .{ .diagnostic = .{ .message = message, .failure = true } };
        }
        if (msg.item) |item| {
            const done = eql(u8, msg.type, "item.completed");
            // Codex can emit diagnostic items before starting the turn.
            if (done and eql(u8, item.type, "error")) {
                return .{ .diagnostic = .{ .message = item.message orelse line } };
            }
            if (self.phase != .running) return error.UnexpectedTurn;
            self.saw_work = true;
            if (done and eql(u8, item.type, "agent_message")) {
                const text = item.text orelse return error.MissingAnswer;
                const copy = try gpa.dupe(u8, text);
                if (self.answer) |old| gpa.free(old);
                self.answer = copy;
                const phase = item.phase orelse "";
                const final: ?bool = if (eql(u8, phase, "final_answer")) true else if (eql(u8, phase, "commentary")) false else null;
                return .{ .text = .{ .text = text, .final = final } };
            }
            if (done and eql(u8, item.type, "reasoning")) {
                return .{ .reasoning = .{ .text = item.text orelse "" } };
            }
            if (eql(u8, item.type, "file_change")) return .{ .file_change = .{
                .id = item.id,
                .status = item.status,
                .changes = item.changes,
            } };
            const command = eql(u8, item.type, "command_execution");
            const mcp = eql(u8, item.type, "mcp_tool_call");
            if (command or mcp or eql(u8, item.type, "tool_call")) {
                if (eql(u8, msg.type, "item.started")) {
                    self.open_tools += 1;
                    const name = if (command)
                        "command"
                    else if (mcp)
                        item.tool orelse item.server orelse "mcp"
                    else
                        item.tool orelse item.type;
                    const description = if (!mcp) item.command else if (item.tool != null) item.server else null;
                    const arguments = if (command) null else item.arguments;
                    return .{ .tool_started = .{
                        .id = item.id,
                        .name = name,
                        .description = description,
                        .input_json = if (arguments) |args| try std.json.Stringify.valueAlloc(scratch, args, .{}) else null,
                    } };
                }
                if (done) {
                    self.open_tools -|= 1;
                    return .{ .tool_finished = .{
                        .id = item.id,
                        .ok = if (item.exit_code) |code| code == 0 else eql(u8, item.status, "completed"),
                        .exit_code = item.exit_code,
                        .output = item.aggregated_output orelse item.text orelse if (command)
                            ""
                        else if (item.result) |res|
                            try std.json.Stringify.valueAlloc(scratch, res, .{})
                        else if (item.@"error") |err|
                            err.message
                        else
                            "",
                    } };
                }
            }
        }
        return .{ .raw_native = .{ .json = line } };
    }
};

test "Codex puts extra args before the fresh delimiter and the resume subcommand" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    const id = "01234567-89ab-cdef-0123-456789abcdef";
    const turn: agent.Turn = .{ .prompt = "hello", .access = .full };
    var codex: Codex = .{ .extra_args = &.{ "--color", "never" } };
    var effort_buf: [64]u8 = undefined;

    const fresh = try codex.turnArgv(arena, turn, &effort_buf);
    const fresh_tail: []const []const u8 = &.{ "--color", "never", "--", "-" };
    try std.testing.expectEqualDeep(fresh_tail, fresh[fresh.len - fresh_tail.len ..]);

    codex.thread_id = try Codex.threadId(id);
    const resumed = try codex.turnArgv(arena, turn, &effort_buf);
    const resumed_tail: []const []const u8 = &.{ "--color", "never", "resume", "--", id, "-" };
    try std.testing.expectEqualDeep(resumed_tail, resumed[resumed.len - resumed_tail.len ..]);
}

test "Codex distinguishes pre-protocol and explicit refusals from crashes" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var codex: Codex = .{};
    var stream: Stream = .{ .session = &codex, .resuming = false };
    const Failure = @TypeOf(stream.terminationError(.{ .exited = 0 }));

    try std.testing.expectEqual(@as(Failure, error.CodexFailed), stream.terminationError(.{ .exited = 1 }));
    _ = try stream.parse(gpa, scratch.allocator(),
        \\{"type":"error","message":"provider error"}
    );
    try std.testing.expectEqual(@as(Failure, null), stream.terminationError(.{ .exited = 0 }));
    try std.testing.expectEqual(@as(Failure, error.CodexFailed), stream.terminationError(.{ .exited = 1 }));
    try std.testing.expectEqual(@as(Failure, error.ProviderTerminated), stream.terminationError(.{ .signal = .TERM }));

    _ = try stream.parse(gpa, scratch.allocator(),
        \\{"type":"thread.started","thread_id":"01234567-89ab-cdef-0123-456789abcdef"}
    );
    try std.testing.expectEqual(@as(Failure, error.ProviderTerminated), stream.terminationError(.{ .exited = 1 }));
    try std.testing.expectEqual(@as(Failure, error.ProviderTerminated), stream.terminationError(.{ .signal = .TERM }));

    _ = try stream.parse(gpa, scratch.allocator(),
        \\{"type":"turn.failed","error":{"message":"request refused"}}
    );
    try std.testing.expectEqual(@as(Failure, error.CodexFailed), stream.terminationError(.{ .exited = 0 }));
    try std.testing.expectEqual(@as(Failure, error.CodexFailed), stream.terminationError(.{ .exited = 1 }));
    try std.testing.expectEqual(@as(Failure, error.ProviderTerminated), stream.terminationError(.{ .signal = .TERM }));
}

test "Codex emits numbered steps, answer phases, and tool details" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const allocator = scratch.allocator();
    var session: Codex = .{};
    var stream: Stream = .{ .session = &session, .resuming = false, .phase = .bound };
    defer if (stream.answer) |answer| gpa.free(answer);

    try std.testing.expectEqual(0, stream.step);
    const start = try stream.parse(gpa, allocator,
        \\{"type":"turn.started"}
    );
    try std.testing.expectEqual(1, start.step_started.step);

    const commentary = try stream.parse(gpa, allocator,
        \\{"type":"item.completed","item":{"type":"agent_message","text":"Checking files","phase":"commentary"}}
    );
    try std.testing.expectEqual(@as(?bool, false), commentary.text.final);

    const command_start = try stream.parse(gpa, allocator,
        \\{"type":"item.started","item":{"type":"command_execution","id":"cmd","command":"cat README.md"}}
    );
    try std.testing.expectEqualStrings("command", command_start.tool_started.name);
    try std.testing.expectEqualStrings("cat README.md", command_start.tool_started.description.?);
    const command_end = try stream.parse(gpa, allocator,
        \\{"type":"item.completed","item":{"type":"command_execution","id":"cmd","status":"completed","exit_code":2,"aggregated_output":"failed"}}
    );
    try std.testing.expectEqual(@as(?i32, 2), command_end.tool_finished.exit_code);
    try std.testing.expect(!command_end.tool_finished.ok);
    try std.testing.expectEqualStrings("failed", command_end.tool_finished.output);

    const mcp_start = try stream.parse(gpa, allocator,
        \\{"type":"item.started","item":{"type":"mcp_tool_call","id":"mcp","server":"files","tool":"search","arguments":{"query":{"path":"README.md"}}}}
    );
    try std.testing.expectEqualStrings("search", mcp_start.tool_started.name);
    try std.testing.expectEqualStrings("files", mcp_start.tool_started.description.?);
    try std.testing.expectEqualStrings("{\"query\":{\"path\":\"README.md\"}}", mcp_start.tool_started.input_json.?);
    const mcp_end = try stream.parse(gpa, allocator,
        \\{"type":"item.completed","item":{"type":"mcp_tool_call","id":"mcp","status":"completed","result":{"found":true}}}
    );
    try std.testing.expect(mcp_end.tool_finished.ok);
    try std.testing.expectEqualStrings("{\"found\":true}", mcp_end.tool_finished.output);

    const final = try stream.parse(gpa, allocator,
        \\{"type":"item.completed","item":{"type":"agent_message","text":"Explicit final","phase":"final_answer"}}
    );
    try std.testing.expectEqual(@as(?bool, true), final.text.final);
    const unmarked = try stream.parse(gpa, allocator,
        \\{"type":"item.completed","item":{"type":"agent_message","text":"Last message"}}
    );
    try std.testing.expectEqual(@as(?bool, null), unmarked.text.final);
    try std.testing.expectEqualStrings("Last message", stream.answer.?);

    const end = try stream.parse(gpa, allocator,
        \\{"type":"turn.completed"}
    );
    try std.testing.expectEqual(start.step_started.step, end.step_ended.step);
}

test "Codex resume reports cumulative tokens, with a delta only from a known baseline" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var session: Codex = .{};
    const initial =
        \\{"type":"turn.completed","usage":{"input_tokens":52250,"cached_input_tokens":47100,"output_tokens":317}}
    ;
    const resumed =
        \\{"type":"turn.completed","usage":{"input_tokens":70254,"cached_input_tokens":64839,"output_tokens":345}}
    ;
    var first: Stream = .{ .session = &session, .resuming = false, .phase = .running, .step = 1 };
    const a = (try first.parse(gpa, scratch.allocator(), initial)).step_ended;
    try std.testing.expectEqual(5150, a.turn.?.input);

    var next: Stream = .{ .session = &session, .resuming = true, .phase = .running, .step = 1 };
    const b = (try next.parse(gpa, scratch.allocator(), resumed)).step_ended;
    try std.testing.expectEqual(265, b.turn.?.input);
    try std.testing.expectEqual(28, b.turn.?.output);
    try std.testing.expectEqual(17739, b.turn.?.cache.read);

    try std.testing.expect(delta(b.session_total.?, a.session_total.?) == null);
    session.session_total = null;
    var detached: Stream = .{ .session = &session, .resuming = true, .phase = .running, .step = 1 };
    const c = (try detached.parse(gpa, scratch.allocator(), resumed)).step_ended;
    try std.testing.expect(c.turn == null);
    try std.testing.expectEqual(345, c.session_total.?.output);
}

test "the last completed answer and native ID survive reuse of the line buffer" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var session: Codex = .{};
    var stream: Stream = .{ .session = &session, .resuming = false };
    defer if (stream.answer) |a| gpa.free(a);
    const lines = [_][]const u8{
        \\{"type":"thread.started","thread_id":"01234567-89ab-cdef-0123-456789abcdef"}
        ,
        \\{"type":"turn.started"}
        ,
        \\{"type":"item.completed","item":{"type":"agent_message","text":"Checking files"}}
        ,
        \\{"type":"item.completed","item":{"type":"agent_message","text":"Answer\n42"}}
        ,
        \\{"type":"turn.completed"}
        ,
    };
    for (lines) |line| {
        const bytes = try scratch.allocator().dupe(u8, line);
        _ = try stream.parse(gpa, scratch.allocator(), bytes);
        _ = scratch.reset(.free_all);
    }
    try std.testing.expectEqualStrings("01234567-89ab-cdef-0123-456789abcdef", &session.thread_id.?);
    try std.testing.expectEqualStrings("Answer\n42", stream.answer.?);
    try std.testing.expect(stream.isComplete());
}

test "Codex tracks open tools and completion for idle timeout suppression and early exit" {
    const gpa = std.testing.allocator;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const alloc = scratch.allocator();
    var session: Codex = .{};
    var stream: Stream = .{ .session = &session, .resuming = false, .phase = .bound };

    try std.testing.expect(!stream.isComplete());
    try std.testing.expect(!stream.hasPendingTools());
    _ = try stream.parse(gpa, alloc,
        \\{"type":"turn.started"}
    );
    _ = try stream.parse(gpa, alloc,
        \\{"type":"item.started","item":{"type":"command_execution","id":"c1","command":"sleep 20"}}
    );
    try std.testing.expect(stream.hasPendingTools());
    _ = try stream.parse(gpa, alloc,
        \\{"type":"item.completed","item":{"type":"command_execution","id":"c1","status":"completed","exit_code":0}}
    );
    try std.testing.expect(!stream.hasPendingTools());
    _ = try stream.parse(gpa, alloc,
        \\{"type":"turn.completed"}
    );
    try std.testing.expect(stream.isComplete());
}
