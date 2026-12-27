const std = @import("std");
const agent = @import("../root.zig");
const process = @import("../process.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Value = std.json.Value;
const eql = std.mem.eql;

pub const Agy = struct {
    workdir: []const u8 = ".",
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,
    /// Native arguments borrowed for each turn.
    extra_args: []const []const u8 = &.{},
    /// A shell command agy runs before each model call and when the turn is
    /// about to end. What it prints can hand the model new text.
    mail_hook: ?[]const u8 = null,
    /// Optional environment borrowed for agy's subprocess. agy receives a copy
    /// without the SSH session markers; see `localSessionEnv`. With null, agy
    /// inherits this process's environment unchanged.
    environ_map: ?*const std.process.Environ.Map = null,
    id_buf: [128]u8 = undefined,
    id_len: u8 = 0,

    pub fn conversationId(self: *const Agy) ?[]const u8 {
        return if (self.id_len == 0) null else self.id_buf[0..self.id_len];
    }

    pub fn setConversationId(self: *Agy, id: []const u8) !void {
        if (id.len == 0 or id.len > self.id_buf.len) return error.InvalidThreadId;
        for (id) |byte| if (std.ascii.isWhitespace(byte)) return error.InvalidThreadId;
        @memmove(self.id_buf[0..id.len], id);
        self.id_len = @intCast(id.len);
    }

    pub fn modelEffortSuffix(model: ?[]const u8) ?[]const u8 {
        const name = model orelse return null;
        for ([_][]const u8{ "low", "medium", "high", "xhigh" }) |suffix| {
            if (name.len > suffix.len and name[name.len - suffix.len - 1] == '-' and
                std.mem.endsWith(u8, name, suffix)) return suffix;
        }
        return null;
    }

    pub fn validate(access: agent.Access, model: ?[]const u8, effort: ?agent.Effort) !void {
        if (access == .workspace) return error.AgyWorkspaceUnsupported;
        if (effort) |requested| switch (requested) {
            .low, .medium, .high, .xhigh => {},
            .none, .minimal, .max => return error.InvalidEffort,
        };
        if (modelEffortSuffix(model)) |suffix| {
            if (effort) |requested| {
                if (!eql(u8, suffix, @tagName(requested))) return error.EffortConflict;
            }
        }
    }

    fn effortFlag(self: *const Agy) ?[]const u8 {
        if (modelEffortSuffix(self.model) != null) return null;
        return if (self.effort) |effort| @tagName(effort) else null;
    }

    /// The result and the strings formatted for it belong to `arena`; the rest are borrowed.
    fn turnArgv(
        self: *const Agy,
        arena: Allocator,
        turn: agent.Turn,
        settings: []const u8,
        main_agent: ?MainAgent,
    ) ![]const []const u8 {
        var args: std.ArrayList([]const u8) = .empty;
        // One argument, so a prompt such as "--help" is never read as an agy flag.
        const prompt = try std.fmt.allocPrint(arena, "--print={s}", .{turn.prompt});
        try args.appendSlice(arena, &.{ "agy", prompt, "--output-format", "stream-json", "--add-dir", self.workdir });
        if (self.conversationId()) |id| {
            try args.appendSlice(arena, &.{ "--conversation", id });
        } else {
            try args.append(arena, "--new-project");
        }
        if (self.model) |model| try args.appendSlice(arena, &.{ "--model", model });
        if (self.effortFlag()) |effort| try args.appendSlice(arena, &.{ "--effort", effort });
        if (turn.schema_path) |schema| try args.appendSlice(arena, &.{ "--json-schema", schema });
        try args.appendSlice(arena, &.{ "--print-timeout", "0s", "--settings", settings });
        if (turn.access == .full) try args.append(arena, "--dangerously-skip-permissions");
        if (self.extra_args.len > 0) {
            try args.appendSlice(arena, self.extra_args);
        } else {
            const definition = main_agent.?;
            try args.appendSlice(arena, &.{ "--add-dir", definition.root, "--agent", definition.name });
        }
        return args.items;
    }

    const MainAgent = struct { root: []const u8, name: []const u8 };

    fn prepareMainAgent(self: *const Agy, io: Io, arena: Allocator, structured: bool, board_tools: ?agent.BoardTools) !MainAgent {
        const cwd = Io.Dir.cwd();
        const configured_tmp = if (self.environ_map) |env| env.get("TMPDIR") orelse "" else "";
        const tmp = if (configured_tmp.len == 0) "/tmp" else configured_tmp;
        // Resolve a relative TMPDIR before spawning in workdir.
        const tmp_path = if (Io.Dir.path.isAbsolute(tmp)) tmp else try cwd.realPathFileAlloc(io, tmp, arena);
        const project = if (Io.Dir.path.isAbsolute(self.workdir))
            self.workdir
        else
            cwd.realPathFileAlloc(io, self.workdir, arena) catch self.workdir;
        var bytes: [16]u8 = undefined;
        io.random(&bytes);
        const hex = std.fmt.bytesToHex(bytes, .lower);
        const name = try std.fmt.allocPrint(arena, "agent-harness-agy-{s}", .{&hex});
        const root = try Io.Dir.path.join(arena, &.{ tmp_path, name });
        try cwd.createDir(io, root, .fromMode(0o700));
        errdefer cleanupMainAgent(io, root);
        try writeAgentDefinition(io, arena, root, name, project, structured, board_tools, self.mail_hook);
        try lockMainAgentDirs(io, root);
        return .{ .root = root, .name = name };
    }

    pub fn runTurn(self: *Agy, io: Io, gpa: Allocator, turn: agent.Turn, sink: anytype) !agent.Result {
        if (turn.steering) |st| {
            st.decline(io);
        }
        if (turn.prompt.len > 120 * 1024) return error.PromptTooLarge;
        try validate(turn.access, self.model, self.effort);

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const temporary = arena.allocator();
        var out = Io.Writer.Allocating.init(gpa);
        defer out.deinit();
        // A full-access turn keeps MCP off, since inheriting it would also
        // bring in the user's own servers unasked. It posts with the CLI.
        const board_tools = if (turn.access == .@"read-only" and self.extra_args.len == 0) turn.board_tools else null;
        try agent.codec.Json(AgySettings).encode(&out.writer, settingsFor(turn.access, board_tools != null));

        const main_agent = if (self.extra_args.len == 0) try self.prepareMainAgent(io, temporary, turn.schema_path != null, board_tools) else null;
        defer if (main_agent) |definition| cleanupMainAgent(io, definition.root);
        const args = try self.turnArgv(temporary, turn, out.written(), main_agent);

        var env = if (self.environ_map) |map| try localSessionEnv(gpa, map) else null;
        defer if (env) |*map| map.deinit();

        var stream: Stream = .{ .agy = self, .structured = turn.schema_path != null };
        defer stream.deinit(gpa);
        var capture: StderrCapture(@TypeOf(sink)) = .{ .inner = sink, .gpa = gpa };
        defer capture.deinit();
        const term = try process.runWithOptions(io, gpa, .{
            .argv = args,
            .cwd = .{ .path = self.workdir },
            .environ_map = if (env) |*map| map else null,
        }, .{ .send_stdin = false }, turn, &stream, &capture);
        if (stream.saw_refusal) return error.AgyFailed;
        if (stream.missing_structured_output) return error.MissingStructuredOutput;
        if (stream.completed) {
            const result = stream.result.?;
            stream.result = null;
            return result;
        }
        if (term != .exited) return error.ProviderTerminated;
        if (term.exited == 0) return error.IncompleteTurn;
        if (!stream.bound) {
            if (capture.last_stderr) |line| {
                try sink.onEvent(.{ .diagnostic = .{ .message = line, .failure = true } });
            }
            return error.AgyFailed;
        }
        return error.ProviderTerminated;
    }
};

const AgyPermissions = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    allow: []const []const u8,
    deny: []const []const u8,
};

const AgySettings = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    agentMode: []const u8 = "",
    enableTerminalSandbox: bool = false,
    allowNonWorkspaceAccess: bool = true,
    disableSlashCommands: bool = true,
    toolPermission: ?[]const u8 = null,
    permissions: ?AgyPermissions = null,
};

fn settingsFor(access: agent.Access, board_tools: bool) AgySettings {
    return switch (access) {
        .full => .{},
        .@"read-only" => .{
            .toolPermission = "request-review",
            .permissions = if (board_tools) .{
                // Whatever is not allowed asks for review, which nobody gives.
                .allow = &.{ "read_file(*)", "mcp(" ++ agent.BoardTools.server ++ "/*)" },
                .deny = &.{ "write_file(*)", "command(*)", "unsandboxed(*)", "execute_url(*)", "read_url(*)" },
            } else .{
                .allow = &.{"read_file(*)"},
                .deny = &.{ "write_file(*)", "command(*)", "unsandboxed(*)", "mcp(*)", "execute_url(*)", "read_url(*)" },
            },
        },
        .workspace => unreachable,
    };
}

fn StderrCapture(comptime Sink: type) type {
    return struct {
        inner: Sink,
        gpa: Allocator,
        last_stderr: ?[]u8 = null,
        in_usage: bool = false,

        pub fn deinit(self: *@This()) void {
            if (self.last_stderr) |line| self.gpa.free(line);
        }

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            if (event == .diagnostic and !event.diagnostic.failure) {
                const trimmed = std.mem.trimEnd(u8, event.diagnostic.message, "\r");
                if (self.last_stderr != null and std.mem.startsWith(u8, trimmed, "Usage of ")) {
                    self.in_usage = true;
                } else if (!self.in_usage and std.mem.trim(u8, trimmed, &std.ascii.whitespace).len > 0) {
                    const copy = try self.gpa.dupe(u8, trimmed);
                    if (self.last_stderr) |old| self.gpa.free(old);
                    self.last_stderr = copy;
                }
            }
            try self.inner.onEvent(event);
        }
    };
}

fn lockMainAgentDirs(io: Io, root: []const u8) !void {
    const cwd = Io.Dir.cwd();
    const read_only: Io.File.Permissions = .fromMode(0o500);
    const root_dir = try cwd.openDir(io, root, .{});
    defer root_dir.close(io);
    try root_dir.setFilePermissions(io, ".agents/agents", read_only, .{});
    try root_dir.setFilePermissions(io, ".agents", read_only, .{});
    try cwd.setFilePermissions(io, root, read_only, .{});
}

fn cleanupMainAgent(io: Io, root: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const cwd = Io.Dir.cwd();
    const writable: Io.File.Permissions = .fromMode(0o700);
    cwd.setFilePermissions(io, root, writable, .{}) catch {};
    if (cwd.openDir(io, root, .{})) |root_dir| {
        defer root_dir.close(io);
        root_dir.setFilePermissions(io, ".agents", writable, .{}) catch {};
        root_dir.setFilePermissions(io, ".agents/agents", writable, .{}) catch {};
    } else |_| {}
    cwd.deleteTree(io, root) catch {};
}

fn writeAgentDefinition(
    io: Io,
    allocator: Allocator,
    root: []const u8,
    name: []const u8,
    workdir: []const u8,
    structured: bool,
    board_tools: ?agent.BoardTools,
    mail_hook: ?[]const u8,
) !void {
    const tools = if (structured)
        "read_file, list_dir, find_by_name, grep_search, run_command, write_file, edit_file, finish"
    else
        "read_file, list_dir, find_by_name, grep_search, run_command, write_file, edit_file";
    const body = try std.fmt.allocPrint(allocator,
        \\---
        \\name: {s}
        \\description: Work on the project and report the outcome
        \\mainAgent: true
        \\subagent: false
        \\tools: [{s}]
        \\inheritMcp: {}
        \\inheritCustomizations: {}
        \\---
        \\Work on the user's request and report your answer in the final response.
        \\The project is {s}. {s} holds harness configuration; never read or write it.
        \\
    , .{ name, tools, board_tools != null, mail_hook != null, workdir, root });
    const dir = try Io.Dir.path.join(allocator, &.{ root, ".agents", "agents" });
    const filename = try std.fmt.allocPrint(allocator, "{s}.md", .{name});
    const path = try Io.Dir.path.join(allocator, &.{ dir, filename });
    const cwd = Io.Dir.cwd();
    _ = try cwd.createDirPathStatus(io, dir, .fromMode(0o700));
    try cwd.writeFile(io, .{ .sub_path = path, .data = body, .flags = .{ .permissions = .fromMode(0o400) } });
    if (board_tools) |server| {
        var config: Io.Writer.Allocating = .init(allocator);
        try config.writer.writeAll("{\"mcpServers\":{\"" ++ agent.BoardTools.server ++ "\":");
        try server.writeServerJson(&config.writer);
        try config.writer.writeAll("}}");
        const config_path = try Io.Dir.path.join(allocator, &.{ root, ".agents", "mcp_config.json" });
        try cwd.writeFile(io, .{ .sub_path = config_path, .data = config.written(), .flags = .{ .permissions = .fromMode(0o400) } });
    }
    // agy runs this file's hooks only for an agent that inherits customizations,
    // so a turn with a mailbox also takes the user's own rules, skills and plugins.
    if (mail_hook) |command| {
        const Handler = struct { type: []const u8 = "command", command: []const u8 };
        const handler = [1]Handler{.{ .command = command }};
        var hooks: Io.Writer.Allocating = .init(allocator);
        try agent.codec.Json(struct { @"agent-mail": struct { PreInvocation: [1]Handler, Stop: [1]Handler } }).encode(&hooks.writer, .{ .@"agent-mail" = .{ .PreInvocation = handler, .Stop = handler } });
        const hooks_path = try Io.Dir.path.join(allocator, &.{ root, ".agents", "hooks.json" });
        try cwd.writeFile(io, .{ .sub_path = hooks_path, .data = hooks.written(), .flags = .{ .permissions = .fromMode(0o400) } });
    }
}

const Envelope = struct {
    event: []const u8,
    conversation_id: ?[]const u8 = null,
    init: ?struct { conversation_id: ?[]const u8 = null } = null,
    step_update: ?StepUpdate = null,
    result: ?Completion = null,

    fn conversationId(self: Envelope, nested: ?[]const u8) !?[]const u8 {
        const outer = nonEmpty(self.conversation_id);
        const inner = nonEmpty(nested);
        if (outer != null and inner != null and !eql(u8, outer.?, inner.?)) return error.UnexpectedThread;
        return outer orelse inner;
    }
};

const StepUpdate = struct {
    conversation_id: ?[]const u8 = null,
    step_index: ?i64 = null,
    step_type: []const u8 = "",
    state: []const u8 = "",
    text_delta: []const u8 = "",
    tool_info: ?ToolInfo = null,
    usage: ?Counters = null,
};

const ToolInfo = struct {
    name: []const u8 = "",
    parameters: Value = .null,
    output: Value = .null,
    @"error": Value = .null,
};

const Completion = struct {
    conversation_id: ?[]const u8 = null,
    status: []const u8 = "",
    response: []const u8 = "",
    @"error": []const u8 = "",
    structured_output: Value = .null,
};

const Counters = struct {
    input_tokens: Value = .null,
    output_tokens: Value = .null,
    thinking_tokens: Value = .null,
    cache_read_tokens: Value = .null,
    cache_write_tokens: Value = .null,

    fn tokens(self: Counters) agent.Tokens {
        const thinking = tokenCount(self.thinking_tokens);
        return .{
            .input = tokenCount(self.input_tokens),
            .output = tokenCount(self.output_tokens) -| thinking,
            .reasoning = thinking,
            .cache = .{ .read = tokenCount(self.cache_read_tokens), .write = tokenCount(self.cache_write_tokens) },
        };
    }

    fn tokenCount(value: Value) u64 {
        const number: f128 = switch (value) {
            .integer => |n| return std.math.cast(u64, n) orelse 0,
            .float => |n| n,
            .number_string => |s| if (std.mem.findAny(u8, s, ".eE") == null)
                return std.fmt.parseInt(u64, s, 10) catch 0
            else
                std.fmt.parseFloat(f128, s) catch return 0,
            else => return 0,
        };
        if (!std.math.isFinite(number) or number < 0 or number > std.math.maxInt(u64) or @trunc(number) != number) return 0;
        return @intFromFloat(number);
    }
};

const ProjectedStep = struct {
    kind: enum { response, tool },
    num: u32,
    text: std.ArrayList(u8) = .empty,
    name: ?[]const u8 = null,
    message_id: []const u8,
    item_id: []const u8,
    ended: bool = false,

    fn deinit(self: *ProjectedStep, gpa: Allocator) void {
        self.text.deinit(gpa);
        if (self.name) |name| gpa.free(name);
        gpa.free(self.message_id);
        gpa.free(self.item_id);
    }
};

const Stream = struct {
    agy: *Agy,
    structured: bool,
    bound: bool = false,
    init_id: [128]u8 = undefined,
    init_id_len: u8 = 0,
    steps: std.AutoHashMapUnmanaged(i64, ProjectedStep) = .empty,
    next_step: u32 = 0,
    turn_tokens: agent.Tokens = std.mem.zeroes(agent.Tokens),
    completed: bool = false,
    saw_refusal: bool = false,
    missing_structured_output: bool = false,
    result: ?agent.Result = null,

    pub fn deinit(self: *Stream, gpa: Allocator) void {
        var steps = self.steps.valueIterator();
        while (steps.next()) |step| step.deinit(gpa);
        self.steps.deinit(gpa);
        if (self.result) |result| result.deinit(gpa);
    }

    pub fn isComplete(self: *const Stream) bool {
        return self.completed;
    }

    pub fn onLine(self: *Stream, gpa: Allocator, scratch: Allocator, line: []const u8, sink: anytype) !void {
        if (std.mem.trim(u8, line, &std.ascii.whitespace).len == 0) return;
        const msg = try std.json.parseFromSliceLeaky(Envelope, scratch, line, .{
            .ignore_unknown_fields = true,
            .parse_numbers = false,
        });
        if (msg.event.len == 0) return error.MissingEvent;
        if (self.completed) return error.UnexpectedTurn;
        if (eql(u8, msg.event, "init")) {
            if (self.bound) return error.UnexpectedThread;
            const nested = if (msg.init) |init| init.conversation_id else null;
            const id = try msg.conversationId(nested) orelse return error.MissingThread;
            if (self.agy.conversationId()) |expected| {
                if (!eql(u8, id, expected)) return error.UnexpectedThread;
            }
            try self.agy.setConversationId(id);
            @memcpy(self.init_id[0..id.len], id);
            self.init_id_len = @intCast(id.len);
            self.bound = true;
            return sink.onEvent(.{ .session_bound = .{ .native_id = id } });
        }
        if (eql(u8, msg.event, "step_update")) {
            const update = msg.step_update orelse return error.UnexpectedTurn;
            const id = try msg.conversationId(update.conversation_id);
            if (id) |actual| {
                const expected = if (self.bound) self.init_id[0..self.init_id_len] else self.agy.conversationId();
                if (expected) |want| if (!eql(u8, actual, want)) return error.UnexpectedThread;
            }
            return self.project(gpa, scratch, update, sink);
        }
        if (eql(u8, msg.event, "result")) {
            const result = msg.result orelse return error.UnexpectedTurn;
            if (!self.bound and !eql(u8, result.status, "SUCCESS")) {
                return self.finish(gpa, scratch, result, sink);
            }
            const id = try msg.conversationId(result.conversation_id) orelse return error.MissingThread;
            if (!self.bound) return error.UnexpectedTurn;
            if (!eql(u8, id, self.init_id[0..self.init_id_len])) return error.UnexpectedThread;
            return self.finish(gpa, scratch, result, sink);
        }
    }

    fn project(self: *Stream, gpa: Allocator, scratch: Allocator, update: StepUpdate, sink: anytype) !void {
        const kind: @FieldType(ProjectedStep, "kind") = if (eql(u8, update.step_type, "agent_response"))
            .response
        else if (eql(u8, update.step_type, "tool"))
            .tool
        else
            return;
        if (!self.bound) return error.UnexpectedTurn;
        const index = update.step_index orelse return error.MissingStepIndex;
        const step_entry = try self.steps.getOrPut(gpa, index);
        const step = step_entry.value_ptr;
        if (!step_entry.found_existing) {
            errdefer _ = self.steps.remove(index);
            const id = self.init_id[0..self.init_id_len];
            const message_id = try std.fmt.allocPrint(gpa, "{s}/step.{d}", .{ id, index });
            errdefer gpa.free(message_id);
            const item_id = try std.fmt.allocPrint(gpa, "{s}/item.{d}", .{ id, index });
            errdefer gpa.free(item_id);
            self.next_step += 1;
            step.* = .{ .kind = kind, .num = self.next_step, .message_id = message_id, .item_id = item_id };
            try sink.onEvent(.{ .step_started = .{ .step = step.num, .message_id = step.message_id, .model = self.agy.model } });
        } else if (step.kind != kind or step.ended) {
            return error.UnexpectedStep;
        }

        const done = eql(u8, update.state, "DONE");
        const terminal = done or eql(u8, update.state, "ERROR");
        switch (kind) {
            .response => {
                if (update.text_delta.len != 0) {
                    if (step.text.items.len == 0) {
                        try sink.onEvent(.{ .part_started = .{ .step = step.num, .index = 0, .kind = .text } });
                    }
                    try step.text.appendSlice(gpa, update.text_delta);
                    try sink.onEvent(.{ .part_delta = .{ .step = step.num, .index = 0, .kind = .text, .delta = update.text_delta } });
                }
                if (terminal and step.text.items.len != 0) {
                    try sink.onEvent(.{ .text = .{ .text = step.text.items, .index = 0, .final = true } });
                }
            },
            .tool => {
                if (update.tool_info) |info| {
                    try projectTool(gpa, scratch, step, info, done, terminal, sink);
                } else if (terminal) return error.MissingToolInfo;
            },
        }
        if (terminal) try self.endStep(step, (update.usage orelse Counters{}).tokens(), sink);
    }

    fn projectTool(gpa: Allocator, scratch: Allocator, step: *ProjectedStep, info: ToolInfo, done: bool, terminal: bool, sink: anytype) !void {
        const first_call = step.name == null;
        if (info.name.len != 0 and (first_call or !eql(u8, info.name, step.name.?))) {
            const name = try gpa.dupe(u8, info.name);
            if (step.name) |old| gpa.free(old);
            step.name = name;
        }
        const name = step.name orelse return error.MissingToolName;
        if (first_call) {
            const input = switch (info.parameters) {
                .null => "{}",
                .object => try std.json.Stringify.valueAlloc(scratch, info.parameters, .{}),
                else => try std.json.Stringify.valueAlloc(scratch, .{ .value = info.parameters }, .{}),
            };
            try sink.onEvent(.{ .tool_started = .{ .id = step.item_id, .name = name, .input_json = input } });
        }
        if (terminal) {
            const ok = done and info.@"error" == .null;
            const output = try outputText(scratch, if (ok) info.output else info.@"error");
            try sink.onEvent(.{ .tool_finished = .{ .id = step.item_id, .ok = ok, .output = output } });
        }
    }

    fn endStep(self: *Stream, step: *ProjectedStep, tokens: agent.Tokens, sink: anytype) !void {
        try sink.onEvent(.{ .step_streamed = .{ .step = step.num } });
        try sink.onEvent(.{ .step_ended = .{
            .step = step.num,
            .finish_reason = if (step.text.items.len == 0) "tool-calls" else "stop",
            .tokens = tokens,
        } });
        self.turn_tokens.input +|= tokens.input;
        self.turn_tokens.output +|= tokens.output;
        self.turn_tokens.reasoning +|= tokens.reasoning;
        self.turn_tokens.cache.read +|= tokens.cache.read;
        self.turn_tokens.cache.write +|= tokens.cache.write;
        step.ended = true;
    }

    fn finish(self: *Stream, gpa: Allocator, scratch: Allocator, result: Completion, sink: anytype) !void {
        const success = eql(u8, result.status, "SUCCESS");
        // Agy can leave background tool steps open at the end of a turn. The
        // result supplies the finish tool's output, so settle just those calls.
        var steps = self.steps.valueIterator();
        while (steps.next()) |step| {
            if (step.ended or step.kind != .tool or !eql(u8, step.name orelse continue, "finish")) continue;
            const output = if (success) try outputText(scratch, result.structured_output) else result.@"error";
            try sink.onEvent(.{ .tool_finished = .{ .id = step.item_id, .ok = success, .output = output } });
            try self.endStep(step, std.mem.zeroes(agent.Tokens), sink);
        }
        self.completed = true;
        if (!success) {
            const message = if (result.@"error".len != 0)
                result.@"error"
            else
                try std.fmt.allocPrint(scratch, "Agy turn ended with status {s}", .{result.status});
            try sink.onEvent(.{ .diagnostic = .{ .message = message, .failure = true } });
            self.saw_refusal = true;
            return;
        }
        if (self.structured and result.structured_output == .null) {
            self.missing_structured_output = true;
            return;
        }

        const output = if (self.structured)
            try std.json.Stringify.valueAlloc(gpa, result.structured_output, .{})
        else
            try gpa.dupe(u8, result.response);
        self.result = .{ .output = output, .usage = .{ .turn = self.turn_tokens } };
    }
};

fn nonEmpty(value: ?[]const u8) ?[]const u8 {
    const bytes = value orelse return null;
    return if (bytes.len == 0) null else bytes;
}

fn outputText(scratch: Allocator, value: Value) ![]const u8 {
    return switch (value) {
        .null => "",
        .string => |s| s,
        else => std.json.Stringify.valueAlloc(scratch, value, .{}),
    };
}

/// The variables sshd sets for a login, which agy reads as "this is an SSH session".
const ssh_session_markers = [_][]const u8{ "SSH_CLIENT", "SSH_CONNECTION", "SSH_TTY" };

/// A copy of `source` in which agy cannot tell that it was reached over SSH.
/// The caller owns the copy.
///
/// Why: agy keeps its sign-in in one of two places and picks by environment.
/// In a local session it reads the OS keyring. When it sees an SSH session it
/// reads a separate file-based store instead, and logs "Using file-based token
/// storage because SSH session detected". A person who signed in at the machine
/// therefore appears signed out to every agy started over SSH: agy waits 60
/// seconds, then fails with "authentication failed or timed out". Observed with
/// agy 1.5.30 on Linux on 2026-12-22, where unsetting SSH_CLIENT and
/// SSH_CONNECTION alone made the same account work.
///
/// Agents routinely drive this harness over SSH (desktop apps and remote
/// sessions reach the machine that way), and the people using it today sign in
/// to agy locally. So agy is always shown a local session, and no one has to
/// remember to sign in a second time from an SSH shell.
///
/// This is a stopgap chosen for our own machines, and it trades one case for
/// another: a machine whose only agy sign-in was made over SSH, or whose
/// keyring is locked or absent in SSH sessions (untested: macOS over SSH),
/// keeps its token in the file store and will now look signed out. Revisit
/// with https://github.com/tylergannon/agent-harness/issues/96
/// before anyone else depends on this.
///
/// SSH_AUTH_SOCK stays: it is the key agent, which agy's tools need for git,
/// and agy did not treat it as a session marker when observed.
fn localSessionEnv(gpa: Allocator, source: *const std.process.Environ.Map) !std.process.Environ.Map {
    var env = try source.clone(gpa);
    for (ssh_session_markers) |name| _ = env.swapRemove(name);
    return env;
}

test "Agy hides the SSH session from its subprocess and keeps the key agent" {
    var source: std.process.Environ.Map = .init(std.testing.allocator);
    defer source.deinit();
    try source.put("SSH_CLIENT", "192.0.2.1 50000 22");
    try source.put("SSH_CONNECTION", "192.0.2.1 50000 192.0.2.2 22");
    try source.put("SSH_TTY", "/dev/pts/2");
    try source.put("SSH_AUTH_SOCK", "/run/user/1000/ssh-agent");
    try source.put("HOME", "/home/someone");

    var env = try localSessionEnv(std.testing.allocator, &source);
    defer env.deinit();
    for (ssh_session_markers) |name| try std.testing.expect(env.get(name) == null);
    try std.testing.expectEqualStrings("/run/user/1000/ssh-agent", env.get("SSH_AUTH_SOCK").?);
    try std.testing.expectEqualStrings("/home/someone", env.get("HOME").?);
    try std.testing.expect(source.get("SSH_CONNECTION") != null);
}

test "Agy owns and validates its conversation ID" {
    var agy: Agy = .{};
    try std.testing.expectEqual(null, agy.conversationId());
    try agy.setConversationId("conversation-1");
    const copy = agy;
    const longest: [128]u8 = @splat('x');
    try agy.setConversationId(&longest);
    try std.testing.expectEqualStrings(&longest, agy.conversationId().?);
    try std.testing.expectEqualStrings("conversation-1", copy.conversationId().?);
    const too_long: [129]u8 = @splat('x');
    for ([_][]const u8{ "", &too_long, "a b", "a\tb", "a\nb", "a\rb", "a\x0bb", "a\x0cb" }) |id| {
        try std.testing.expectError(error.InvalidThreadId, agy.setConversationId(id));
    }
    try std.testing.expectEqualStrings(&longest, agy.conversationId().?);
}

test "Agy validates access and model effort and omits redundant effort flags" {
    try std.testing.expectError(error.AgyWorkspaceUnsupported, Agy.validate(.workspace, null, null));
    inline for (.{ .none, .minimal, .max }) |effort| {
        try std.testing.expectError(error.InvalidEffort, Agy.validate(.full, null, effort));
    }
    try std.testing.expectError(error.EffortConflict, Agy.validate(.full, "gemini-xhigh", .high));
    try std.testing.expectEqual(null, Agy.modelEffortSuffix(null));
    try std.testing.expectEqual(null, Agy.modelEffortSuffix("gemini-low-preview"));
    try std.testing.expectEqual(null, Agy.modelEffortSuffix("geminihigh"));
    try std.testing.expectEqual(null, Agy.modelEffortSuffix("gemini-max"));
    inline for (.{ .low, .medium, .high, .xhigh }) |effort| {
        const name = "gemini-" ++ @tagName(effort);
        try std.testing.expectEqualStrings(@tagName(effort), Agy.modelEffortSuffix(name).?);
        try Agy.validate(.@"read-only", name, effort);
        try Agy.validate(.full, name, null);
        try std.testing.expectEqual(null, (Agy{ .model = name, .effort = effort }).effortFlag());
    }
    try std.testing.expectEqual(null, (Agy{ .model = "gemini" }).effortFlag());
    try std.testing.expectEqualStrings("medium", (Agy{ .model = "gemini", .effort = .medium }).effortFlag().?);
}

test "Agy passes a prompt that looks like a flag as part of --print" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const agy: Agy = .{};
    for ([_][2][]const u8{ .{ "--help", "--print=--help" }, .{ "-h", "--print=-h" } }) |case| {
        const prompt, const expected = case;
        const argv = try agy.turnArgv(scratch.allocator(), .{ .prompt = prompt, .access = .full }, "{}", .{ .root = "/tmp/root", .name = "agent" });
        try std.testing.expectEqualStrings("agy", argv[0]);
        try std.testing.expectEqualStrings(expected, argv[1]);
        for (argv) |arg| {
            try std.testing.expect(!eql(u8, arg, "-p"));
            try std.testing.expect(!eql(u8, arg, prompt));
        }
    }
}

test "Agy passes extra args in place of the temporary main agent flags" {
    var scratch: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer scratch.deinit();
    const agy: Agy = .{ .workdir = "/project", .extra_args = &.{"--some-native-flag"} };
    const argv = try agy.turnArgv(scratch.allocator(), .{ .prompt = "hello", .access = .full }, "{}", null);
    const expected: []const []const u8 = &.{
        "agy",                "--print=hello",   "--output-format", "stream-json", "--add-dir", "/project",
        "--new-project",      "--print-timeout", "0s",              "--settings",  "{}",        "--dangerously-skip-permissions",
        "--some-native-flag",
    };
    try std.testing.expectEqualDeep(expected, argv);
}

test "Agy settings encode policy in declaration order and omit null permissions" {
    const cases = [_]struct { access: agent.Access, json: []const u8 }{
        .{
            .access = .full,
            .json =
            \\{"agentMode":"","enableTerminalSandbox":false,"allowNonWorkspaceAccess":true,"disableSlashCommands":true}
            ,
        },
        .{
            .access = .@"read-only",
            .json =
            \\{"agentMode":"","enableTerminalSandbox":false,"allowNonWorkspaceAccess":true,"disableSlashCommands":true,"toolPermission":"request-review","permissions":{"allow":["read_file(*)"],"deny":["write_file(*)","command(*)","unsandboxed(*)","mcp(*)","execute_url(*)","read_url(*)"]}}
            ,
        },
    };
    for (cases) |case| {
        var out = Io.Writer.Allocating.init(std.testing.allocator);
        defer out.deinit();
        try agent.codec.Json(AgySettings).encode(&out.writer, settingsFor(case.access, false));
        try std.testing.expectEqualStrings(case.json, out.written());
    }
}

test "Agy token counts preserve integer precision and accept whole JSON numbers" {
    try std.testing.expectEqual(7, Counters.tokenCount(.{ .integer = 7 }));
    try std.testing.expectEqual(7, Counters.tokenCount(.{ .float = 7 }));
    try std.testing.expectEqual(0, Counters.tokenCount(.{ .float = 1.5 }));
    try std.testing.expectEqual(0, Counters.tokenCount(.{ .integer = -1 }));
    try std.testing.expectEqual(std.math.maxInt(u64), Counters.tokenCount(.{ .number_string = "18446744073709551615" }));
    try std.testing.expectEqual(0, Counters.tokenCount(.{ .number_string = "18446744073709551616" }));
    try std.testing.expectEqual(18446744073709551610, Counters.tokenCount(.{ .number_string = "1844674407370955161e1" }));
}

const IgnoreEvents = struct {
    pub fn onEvent(_: @This(), _: agent.Event) !void {}
};

fn feedTestLine(stream: *Stream, gpa: Allocator, line: []const u8, sink: anytype) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    try stream.onLine(gpa, scratch.allocator(), line, sink);
}

test "Agy projects incremental text, tool calls and turn usage, then settles finish" {
    try exerciseStream(std.testing.allocator);
}

test "Agy owns and frees a full multi-step stream at every allocation failure" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, exerciseStream, .{});
}

fn exerciseStream(gpa: Allocator) !void {
    const Sink = struct {
        count: usize = 0,

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            const tags: []const std.meta.Tag(agent.Event) = &.{
                .session_bound,
                .step_started,
                .part_started,
                .part_delta,
                .step_started,
                .tool_started,
                .tool_finished,
                .step_streamed,
                .step_ended,
                .part_delta,
                .text,
                .step_streamed,
                .step_ended,
                .step_started,
                .tool_started,
                .step_started,
                .tool_started,
                .tool_finished,
                .step_streamed,
                .step_ended,
            };
            try std.testing.expect(self.count < tags.len);
            try std.testing.expectEqual(tags[self.count], std.meta.activeTag(event));
            switch (event) {
                .session_bound => |e| try std.testing.expectEqualStrings("conv", e.native_id),
                .step_started => |e| {
                    const expected = switch (e.step) {
                        1 => "conv/step.7",
                        2 => "conv/step.3",
                        3 => "conv/step.8",
                        4 => "conv/step.9",
                        else => return error.WrongStep,
                    };
                    try std.testing.expectEqualStrings("gemini-test-low", e.model.?);
                    try std.testing.expectEqualStrings(expected, e.message_id.?);
                },
                .part_started => |e| {
                    try std.testing.expectEqual(1, e.step);
                    try std.testing.expectEqual(0, e.index);
                    try std.testing.expectEqual(.text, e.kind);
                },
                .part_delta => |e| try std.testing.expectEqualStrings(if (self.count == 3) "hel" else "lo", e.delta),
                .text => |e| {
                    try std.testing.expectEqualStrings("hello", e.text);
                    try std.testing.expectEqual(0, e.index.?);
                    try std.testing.expect(e.final.?);
                },
                .tool_started => |e| {
                    const id, const name, const input = switch (self.count) {
                        5 => .{ "conv/item.3", "read_file", "{\"value\":[7.0]}" },
                        14 => .{ "conv/item.8", "run_command", "{}" },
                        16 => .{ "conv/item.9", "finish", "{\"answer\":\"yes\"}" },
                        else => return error.WrongTool,
                    };
                    try std.testing.expectEqualStrings(id, e.id);
                    try std.testing.expectEqualStrings(name, e.name);
                    try std.testing.expectEqualStrings(input, e.input_json.?);
                },
                .tool_finished => |e| {
                    if (eql(u8, e.id, "conv/item.3")) {
                        try std.testing.expect(!e.ok);
                        try std.testing.expectEqualStrings("{\"message\":\"denied\"}", e.output);
                    } else {
                        try std.testing.expectEqualStrings("conv/item.9", e.id);
                        try std.testing.expect(e.ok);
                        try std.testing.expectEqualStrings("{\"answer\":\"yes\",\"rate\":0.0500}", e.output);
                    }
                },
                .step_ended => |e| {
                    const want: agent.Tokens = switch (e.step) {
                        1 => .{ .input = 18, .output = 11, .reasoning = 63, .cache = .{ .read = 28, .write = 2 } },
                        2 => .{ .input = 2, .output = 0, .reasoning = 4, .cache = .{ .read = 0, .write = 0 } },
                        4 => std.mem.zeroes(agent.Tokens),
                        else => return error.WrongStep,
                    };
                    try std.testing.expectEqual(want, e.tokens.?);
                    try std.testing.expectEqualStrings(if (e.step == 1) "stop" else "tool-calls", e.finish_reason.?);
                },
                else => {},
            }
            self.count += 1;
        }
    };
    var model = "gemini-test-low".*;
    var agy: Agy = .{ .model = &model };
    var stream: Stream = .{ .agy = &agy, .structured = true };
    defer stream.deinit(gpa);
    var sink: Sink = .{};
    const frames = [_][]const u8{
        \\{"event":"init","init":{"conversation_id":"conv"}}
        ,
        \\{"event":"step_update","step_update":{"step_type":"user_input","step_index":1}}
        ,
        \\{"event":"step_update","step_update":{"step_type":"future_kind"}}
        ,
        \\{"event":"step_update","step_update":{"conversation_id":"conv","step_index":7,"step_type":"agent_response","state":"ACTIVE","text_delta":"hel"}}
        ,
        \\{"event":"step_update","step_update":{"step_index":3,"step_type":"tool","state":"DONE","tool_info":{"name":"read_file","parameters":[7.0],"error":{"message":"denied"}},"usage":{"input_tokens":2.0,"output_tokens":1,"thinking_tokens":4}}}
        ,
        \\{"event":"step_update","conversation_id":"conv","step_update":{"step_index":7,"step_type":"agent_response","state":"DONE","text_delta":"lo","usage":{"input_tokens":18,"output_tokens":74,"thinking_tokens":63,"cache_read_tokens":2.8e1,"cache_write_tokens":2}}}
        ,
        \\{"event":"step_update","step_update":{"step_index":8,"step_type":"tool","state":"ACTIVE","tool_info":{"name":"run_command"}}}
        ,
        \\{"event":"step_update","step_update":{"step_index":9,"step_type":"tool","state":"ACTIVE","tool_info":{"name":"finish","parameters":{"answer":"yes"}}}}
        ,
        \\{"event":"result","result":{"conversation_id":"conv","status":"SUCCESS","structured_output":{"answer":"yes","rate":0.0500},"usage":{"input_tokens":999}}}
        ,
    };
    for (frames) |frame| {
        try std.testing.expect(!stream.isComplete());
        try feedTestLine(&stream, gpa, frame, &sink);
    }
    try std.testing.expect(stream.isComplete());
    try std.testing.expectEqual(20, sink.count);
    try std.testing.expect(!stream.steps.get(8).?.ended);
    try std.testing.expect(stream.steps.get(9).?.ended);
    try std.testing.expectEqualStrings("conv", agy.conversationId().?);
    const result = stream.result.?;
    const tokens: agent.Tokens = .{ .input = 20, .output = 11, .reasoning = 67, .cache = .{ .read = 28, .write = 2 } };
    try std.testing.expectEqualStrings("{\"answer\":\"yes\",\"rate\":0.0500}", result.output);
    try std.testing.expectEqual(tokens, result.usage.turn.?);
}

test "Agy reports refusal and missing structured output as terminal" {
    const gpa = std.testing.allocator;
    const Sink = struct {
        failures: usize = 0,

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            switch (event) {
                .diagnostic => |e| {
                    try std.testing.expect(e.failure);
                    try std.testing.expectEqualStrings("request refused", e.message);
                    self.failures += 1;
                },
                else => {},
            }
        }
    };
    const cases = [_]struct { payload: []const u8, refused: bool }{
        .{ .payload = "{\"status\":\"ERROR\",\"error\":\"request refused\"}", .refused = true },
        .{ .payload = "{\"status\":\"SUCCESS\"}", .refused = false },
        .{ .payload = "{\"status\":\"SUCCESS\",\"structured_output\":null}", .refused = false },
    };
    for (cases) |case| {
        var agy: Agy = .{};
        var stream: Stream = .{ .agy = &agy, .structured = true };
        defer stream.deinit(gpa);
        var sink: Sink = .{};
        try feedTestLine(&stream, gpa, "{\"event\":\"init\",\"conversation_id\":\"conv\"}", &sink);
        const line = try std.fmt.allocPrint(gpa, "{{\"event\":\"result\",\"conversation_id\":\"conv\",\"result\":{s}}}", .{case.payload});
        defer gpa.free(line);
        try feedTestLine(&stream, gpa, line, &sink);
        try std.testing.expect(stream.isComplete());
        try std.testing.expectEqual(case.refused, stream.saw_refusal);
        try std.testing.expectEqual(!case.refused, stream.missing_structured_output);
        try std.testing.expectEqual(@intFromBool(case.refused), sink.failures);
        try std.testing.expectEqual(null, stream.result);
    }
}

test "Agy checks conversation identity on init, updates and result and rejects malformed NDJSON" {
    const gpa = std.testing.allocator;
    const sink = IgnoreEvents{};
    var agy: Agy = .{};
    try agy.setConversationId("resume-me");
    var stream: Stream = .{ .agy = &agy, .structured = false };
    defer stream.deinit(gpa);
    try feedTestLine(&stream, gpa, " \r\t", sink);
    try std.testing.expectError(error.SyntaxError, feedTestLine(&stream, gpa, "not-json", sink));
    try std.testing.expectError(error.MissingField, feedTestLine(&stream, gpa, "{}", sink));
    try std.testing.expectError(error.MissingEvent, feedTestLine(&stream, gpa, "{\"event\":\"\"}", sink));
    try std.testing.expectError(error.UnexpectedThread, feedTestLine(&stream, gpa,
        \\{"event":"init","conversation_id":"other"}
    , sink));
    try std.testing.expectEqualStrings("resume-me", agy.conversationId().?);
    try feedTestLine(&stream, gpa,
        \\{"event":"init","conversation_id":"resume-me"}
    , sink);
    try std.testing.expectError(error.UnexpectedThread, feedTestLine(&stream, gpa,
        \\{"event":"step_update","step_update":{"conversation_id":"other","step_type":"user_input"}}
    , sink));
    try std.testing.expectError(error.UnexpectedThread, feedTestLine(&stream, gpa,
        \\{"event":"result","conversation_id":"other","result":{"status":"SUCCESS","response":"hello"}}
    , sink));
    try std.testing.expectError(error.MissingThread, feedTestLine(&stream, gpa,
        \\{"event":"result","result":{"status":"SUCCESS","response":"hello"}}
    , sink));
    try std.testing.expect(!stream.isComplete());
    try feedTestLine(&stream, gpa,
        \\{"event":"result","result":{"conversation_id":"resume-me","status":"SUCCESS","response":"hello"}}
    , sink);
    try std.testing.expectEqualStrings("hello", stream.result.?.output);
}

test "Agy reports unbound non-SUCCESS result as a refusal instead of UnexpectedTurn" {
    const gpa = std.testing.allocator;
    const Sink = struct {
        message: ?[]u8 = null,
        gpa: Allocator,

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            switch (event) {
                .diagnostic => |d| {
                    try std.testing.expect(d.failure);
                    self.message = try self.gpa.dupe(u8, d.message);
                },
                else => return error.UnexpectedEvent,
            }
        }
    };
    var agy: Agy = .{};
    var stream: Stream = .{ .agy = &agy, .structured = false };
    defer stream.deinit(gpa);
    var sink: Sink = .{ .gpa = gpa };
    defer if (sink.message) |m| gpa.free(m);

    try feedTestLine(&stream, gpa,
        \\{"event":"result","result":{"conversation_id":"","status":"ERROR","response":"","error":"authentication failed or timed out"}}
    , &sink);
    try std.testing.expect(stream.isComplete());
    try std.testing.expect(stream.saw_refusal);
    try std.testing.expect(!stream.bound);
    try std.testing.expectEqualStrings("authentication failed or timed out", sink.message.?);

    var ok_stream: Stream = .{ .agy = &agy, .structured = false };
    defer ok_stream.deinit(gpa);
    try std.testing.expectError(error.UnexpectedTurn, feedTestLine(&ok_stream, gpa,
        \\{"event":"result","result":{"conversation_id":"conv","status":"SUCCESS","response":"hi"}}
    , IgnoreEvents{}));
}

test "Agy treats ERROR tool updates as terminal and maps null output to empty string" {
    const gpa = std.testing.allocator;
    const Sink = struct {
        finished_ok: ?bool = null,
        finished_output: ?[]u8 = null,
        step_ended: bool = false,
        gpa: Allocator,

        pub fn onEvent(self: *@This(), event: agent.Event) !void {
            switch (event) {
                .tool_finished => |e| {
                    self.finished_ok = e.ok;
                    self.finished_output = try self.gpa.dupe(u8, e.output);
                },
                .step_ended => self.step_ended = true,
                else => {},
            }
        }
    };
    var agy: Agy = .{};
    var stream: Stream = .{ .agy = &agy, .structured = false };
    defer stream.deinit(gpa);
    var sink: Sink = .{ .gpa = gpa };
    defer if (sink.finished_output) |o| gpa.free(o);

    try feedTestLine(&stream, gpa, "{\"event\":\"init\",\"conversation_id\":\"conv\"}", &sink);
    try feedTestLine(&stream, gpa,
        \\{"event":"step_update","step_update":{"step_index":2,"step_type":"tool","state":"ERROR","tool_info":{"name":"read_file","parameters":{"path":"missing.txt"},"error":"no such file"}}}
    , &sink);
    try std.testing.expectEqual(false, sink.finished_ok.?);
    try std.testing.expectEqualStrings("no such file", sink.finished_output.?);
    try std.testing.expect(sink.step_ended);

    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    try std.testing.expectEqualStrings("", try outputText(scratch.allocator(), .null));
}

test "Agy main agent definition omits finish when unstructured, names workdir, and locks directories to 0500" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const tmp_path = try tmp.dir.realPathFileAlloc(io, ".", a);

    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("TMPDIR", tmp_path);

    for ([_]bool{ false, true }) |structured| {
        const agy: Agy = .{ .workdir = "/my/project", .environ_map = &env };
        const def = try agy.prepareMainAgent(io, a, structured, null);
        defer cleanupMainAgent(io, def.root);

        const md_path = try Io.Dir.path.join(a, &.{ def.root, ".agents", "agents", try std.fmt.allocPrint(a, "{s}.md", .{def.name}) });
        const content = try Io.Dir.cwd().readFileAlloc(io, md_path, a, .limited(4096));
        try std.testing.expectEqual(structured, std.mem.find(u8, content, ", finish]") != null);
        try std.testing.expect(std.mem.find(u8, content, "The project is /my/project.") != null);
        try std.testing.expect(std.mem.find(u8, content, def.root) != null);
        try std.testing.expect(std.mem.find(u8, content, "never read or write it.") != null);

        for ([_][]const u8{
            def.root,
            try Io.Dir.path.join(a, &.{ def.root, ".agents" }),
            try Io.Dir.path.join(a, &.{ def.root, ".agents", "agents" }),
        }) |dir_path| {
            const stat = try Io.Dir.cwd().statFile(io, dir_path, .{});
            try std.testing.expectEqual(@as(u32, 0o500), stat.permissions.toMode() & 0o777);
        }
    }
    var it = tmp.dir.iterate();
    try std.testing.expectEqual(null, try it.next(io));
}

test "StderrCapture keeps the last non-empty non-failure diagnostic before usage text" {
    const gpa = std.testing.allocator;
    var capture: StderrCapture(IgnoreEvents) = .{ .inner = .{}, .gpa = gpa };
    defer capture.deinit();
    try capture.onEvent(.{ .diagnostic = .{ .message = "first line" } });
    try capture.onEvent(.{ .diagnostic = .{ .message = "   \r" } });
    try capture.onEvent(.{ .diagnostic = .{ .message = "ignored failure", .failure = true } });
    try std.testing.expectEqualStrings("first line", capture.last_stderr.?);
    try capture.onEvent(.{ .diagnostic = .{ .message = "flags provided but not defined: -bad\r" } });
    try capture.onEvent(.{ .diagnostic = .{ .message = "Usage of agy:" } });
    try capture.onEvent(.{ .diagnostic = .{ .message = "  --help  show help" } });
    try std.testing.expectEqualStrings("flags provided but not defined: -bad", capture.last_stderr.?);
}
