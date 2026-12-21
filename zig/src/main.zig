const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const eql = std.mem.eql;

const help =
    \\Usage: agent [options] PROMPT  |  agent [--state-dir DIR] --close ID
    \\  --provider NAME       codex (default) or claude
    \\  --resume ID           Continue a harness session
    \\  --fork ID             Branch a Claude conversation
    \\  --close ID            Retire a harness session and exit
    \\  --state-dir DIR       State root (AGENT_STATE_DIR or ~/.agent)
    \\  --model NAME          Native model ID or catalog family
    \\  --effort LEVEL        Model reasoning effort
    \\  --access LEVEL        full, read-only or workspace (Codex only)
    \\  --idle-timeout TIME   Silence on both pipes (default 10m, units s/m/h)
    \\  --output-schema PATH  Forward a JSON schema to the provider
    \\  --events              Write JSONL events to stderr
    \\  -C DIR                Work in DIR
    \\Use - for a prompt from stdin. IDs are session_... values, not native UUIDs.
    \\Access is resolved anew each turn (flag, config, then full).
    \\
;

const store = @import("store.zig");
const Provider = store.Provider;

const Config = struct {
    providers: struct { codex: ?[]const u8 = null, claude: ?[]const u8 = null } = .{},
    aliases: std.json.ArrayHashMap([]const u8) = .{},
    access: agent.Access = .full,

    fn load(init: std.process.Init) !Config {
        const arena = init.arena.allocator();
        const home = init.environ_map.get("HOME") orelse return .{};
        const path = try std.fs.path.join(arena, &.{ home, ".agent/config.json" });
        const data = Io.Dir.cwd().readFileAlloc(init.io, path, arena, .unlimited) catch |err| switch (err) {
            error.FileNotFound => return .{},
            else => return err,
        };
        return std.json.parseFromSliceLeaky(Config, arena, data, .{ .ignore_unknown_fields = true });
    }

    fn model(self: Config, arena: std.mem.Allocator, provider: Provider, name: []const u8) ![]const u8 {
        if (self.aliases.map.get(name)) |pin| return pin;
        const Catalog = struct {
            families: []const struct {
                name: []const u8,
                latest: []const u8,
                members: []const struct { version: []const u8, provider: []const u8, id: []const u8 },
            },
        };
        const catalog = try std.json.parseFromSliceLeaky(Catalog, arena, @embedFile("catalog"), .{ .ignore_unknown_fields = true });
        for (catalog.families) |family| {
            if (!eql(u8, name, family.name)) continue;
            for (family.members) |member| {
                if (!eql(u8, member.version, family.latest)) continue;
                if (!eql(u8, member.provider, @tagName(provider))) return error.ModelProviderMismatch;
                return member.id;
            }
        }
        return name;
    }
};

const Notice = union(enum) {
    run_started: struct {
        session_id: []const u8,
        run_id: []const u8,
        session_path: []const u8,
        run_path: []const u8,
        events_path: []const u8,
        resume_command: []const u8,
    },
    session_bound: struct { session_id: []const u8 },
    tool_started: struct { id: []const u8, name: []const u8, path: ?[]const u8, description: ?[]const u8 },
    tool_finished: struct { id: []const u8, ok: bool },
    session_closed: struct { session_id: []const u8, release: store.Release, warning: ?[]const u8 },
};

fn command(arena: std.mem.Allocator, state: []const u8, verb: []const u8, id: []const u8) ![]const u8 {
    const escaped = try std.mem.replaceOwned(u8, arena, state, "'", "'\\''");
    return std.fmt.allocPrint(arena, "agent --state-dir '{s}' --{s} {s}", .{ escaped, verb, id });
}

const Output = struct {
    events: bool = false,
    writer: *Io.Writer,

    fn diagnostic(self: Output, message: []const u8) !void {
        if (self.events) return store.line(self.writer, agent.Event{ .diagnostic = .{ .message = message } });
        try self.writer.print("{s}\n", .{message});
        try self.writer.flush();
    }

    fn announce(self: Output, arena: std.mem.Allocator, state: []const u8, root: []const u8, r: store.Run) !void {
        const base = try std.fs.path.join(arena, &.{ root, r.session_id });
        const dir = try std.fs.path.join(arena, &.{ base, "runs", r.id });
        const notice: Notice = .{ .run_started = .{
            .session_id = r.session_id,
            .run_id = r.id,
            .session_path = try std.fs.path.join(arena, &.{ base, "session.json" }),
            .run_path = try std.fs.path.join(arena, &.{ dir, "run.json" }),
            .events_path = try std.fs.path.join(arena, &.{ dir, "events.jsonl" }),
            .resume_command = try command(arena, state, "resume", r.session_id),
        } };
        if (self.events) return store.line(self.writer, notice);
        const n = notice.run_started;
        try self.writer.print("Session {s}  {s}\nRun {s}  {s}\nEvents {s}\nResume with {s}\n", .{ n.session_id, n.session_path, n.run_id, n.run_path, n.events_path, n.resume_command });
        try self.writer.flush();
    }

    fn closed(self: Output, s: store.Session) !void {
        const warning: ?[]const u8 = if (s.release == .unconfirmed) "Native release unconfirmed. Prior work may still be running." else null;
        if (self.events) return store.line(self.writer, Notice{ .session_closed = .{ .session_id = s.id, .release = s.release, .warning = warning } });
        try self.writer.print("Closed {s} ({t})\n", .{ s.id, s.release });
        if (warning) |message| try self.diagnostic(message);
        try self.writer.flush();
    }
};

const Sink = struct {
    output: Output,
    attempt: *store.Attempt,
    log: ?*Io.Writer,
    parent: ?store.Owner = null,

    fn releaseParent(self: *Sink) void {
        if (self.parent) |parent| parent.deinit();
        self.parent = null;
    }

    fn warn(self: *Sink) void {
        self.log = null;
        self.attempt.run.storage_warning = true;
        self.output.diagnostic("Incomplete events.jsonl. See run.json for the outcome.") catch {};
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
            else => {},
        }
        if (self.log) |writer| store.line(writer, event) catch self.warn();
        if (event == .diagnostic) return self.output.diagnostic(event.diagnostic.message);
        if (!self.output.events) return;

        // Print complete actions. Native frames, fragments and the delegated
        // conversation belong in the private log.
        const writer = self.output.writer;
        switch (event) {
            .session_bound => try store.line(writer, Notice{ .session_bound = .{ .session_id = self.attempt.run.session_id } }),
            .raw_native, .part_started, .part_delta, .step_streamed, .tool_progress => {},
            .tool_started => |call| try store.line(writer, Notice{ .tool_started = .{
                .id = call.id,
                .name = call.name,
                .path = call.path,
                .description = call.description,
            } }),
            .tool_finished => |result| {
                if (self.attempt.run.selection.provider == .claude) {
                    try store.line(writer, Notice{ .tool_finished = .{ .id = result.id, .ok = result.ok } });
                } else try store.line(writer, event);
            },
            .reasoning => |r| if (r.text.len != 0) try store.line(writer, event),
            else => try store.line(writer, event),
        }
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
    return .fromSeconds(count * scale);
}

pub fn main(init: std.process.Init) u8 {
    var buffer: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(init.io, &buffer);
    var output: Output = .{ .writer = &stderr.interface };
    run(init, &output) catch |err| {
        output.diagnostic(@errorName(err)) catch {};
        return 1;
    };
    return 0;
}

fn canonicalDir(init: std.process.Init, path: []const u8) ![]const u8 {
    const dir = try Io.Dir.cwd().openDir(init.io, path, .{});
    defer dir.close(init.io);
    return dir.realPathFileAlloc(init.io, ".", init.arena.allocator());
}

fn providerHome(init: std.process.Init, provider: Provider) ![]const u8 {
    const arena = init.arena.allocator();
    const home = init.environ_map.get("HOME") orelse return error.MissingHome;
    const path = switch (provider) {
        .codex => init.environ_map.get("CODEX_HOME") orelse try std.fs.path.join(arena, &.{ home, ".codex" }),
        .claude => init.environ_map.get("CLAUDE_CONFIG_DIR") orelse try std.fs.path.join(arena, &.{ home, ".claude" }),
    };
    return canonicalDir(init, path) catch |err| switch (err) {
        error.FileNotFound => std.fs.path.resolveAlloc(arena, &.{ try canonicalDir(init, "."), path }),
        else => err,
    };
}

const Options = struct {
    provider: ?Provider = null,
    workdir: ?[]const u8 = null,
    model: ?[]const u8 = null,
    effort: ?agent.Effort = null,

    fn resolve(self: Options, init: std.process.Init, config: Config, saved: ?store.Selection) !store.Selection {
        const arena = init.arena.allocator();
        if (saved) |s| {
            if (self.provider) |p| if (p != s.provider) return error.ProviderConflict;
            if (self.model) |m| {
                const requested = try config.model(arena, s.provider, m);
                if (!eql(u8, requested, s.model orelse return error.ModelConflict)) return error.ModelConflict;
            }
            if (self.effort != null and self.effort != s.effort) return error.EffortConflict;
            if (!eql(u8, try canonicalDir(init, self.workdir orelse s.workdir), s.workdir)) return error.WorkdirConflict;
            if (!eql(u8, try providerHome(init, s.provider), s.provider_home)) return error.ProviderHomeConflict;
            return s;
        }
        const provider = self.provider orelse .codex;
        const name = self.model orelse switch (provider) {
            .codex => config.providers.codex,
            .claude => config.providers.claude,
        };
        return .{
            .provider = provider,
            .transport = if (provider == .codex) .codex_exec else .claude,
            .model = if (name) |m| try config.model(arena, provider, m) else null,
            .effort = self.effort,
            .workdir = try canonicalDir(init, self.workdir orelse "."),
            .provider_home = try providerHome(init, provider),
        };
    }
};

fn run(init: std.process.Init, output: *Output) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(arena);
    defer args.deinit();
    _ = args.next();
    var opts: Options = .{};
    var state_dir: ?[]const u8 = null;
    var id: ?[]const u8 = null;
    var fork = false;
    var close = false;
    var has_prompt = false;
    var has_timeout = false;
    var turn: agent.Turn = .{ .access = .full, .idle_timeout = .fromSeconds(600), .prompt = "" };
    var access: ?agent.Access = null;
    while (args.next()) |arg| {
        if (eql(u8, arg, "--help")) return Io.File.stdout().writeStreamingAll(io, help);
        if (eql(u8, arg, "--events")) {
            output.events = true;
            continue;
        }
        if (eql(u8, arg, "--") or eql(u8, arg, "-") or !std.mem.startsWith(u8, arg, "-")) {
            has_prompt = true;
            turn.prompt = if (eql(u8, arg, "--")) args.next() orelse return error.MissingPrompt else arg;
            if (args.next() != null) return error.UnexpectedArgument;
            break;
        }
        const value = args.next() orelse return error.MissingOptionValue;
        if (eql(u8, arg, "--provider")) {
            opts.provider = std.meta.stringToEnum(Provider, value) orelse return error.UnknownProvider;
        } else if (eql(u8, arg, "--resume") or eql(u8, arg, "--fork") or eql(u8, arg, "--close")) {
            if (id != null) return error.UnexpectedArgument;
            id = value;
            fork = eql(u8, arg, "--fork");
            close = eql(u8, arg, "--close");
        } else if (eql(u8, arg, "--state-dir")) {
            state_dir = value;
        } else if (eql(u8, arg, "--model")) {
            opts.model = value;
        } else if (eql(u8, arg, "--effort")) {
            opts.effort = std.meta.stringToEnum(agent.Effort, value) orelse return error.InvalidEffort;
        } else if (eql(u8, arg, "--access")) {
            access = std.meta.stringToEnum(agent.Access, value) orelse return error.InvalidAccess;
        } else if (eql(u8, arg, "--idle-timeout")) {
            has_timeout = true;
            turn.idle_timeout = try duration(value);
        } else if (eql(u8, arg, "--output-schema")) {
            turn.schema_path = value;
        } else if (eql(u8, arg, "-C")) {
            opts.workdir = value;
        } else return error.UnknownOption;
    }
    const home = init.environ_map.get("HOME") orelse return error.MissingHome;
    if (close and (has_prompt or has_timeout or access != null or opts.model != null or opts.workdir != null or opts.effort != null or turn.schema_path != null)) return error.UnexpectedArgument;
    const requested = state_dir orelse init.environ_map.get("AGENT_STATE_DIR") orelse try std.fs.path.join(arena, &.{ home, ".agent" });
    if (requested.len == 0) return error.InvalidStateDir;
    const state = try std.fs.path.resolveAlloc(arena, &.{ try canonicalDir(init, "."), requested });
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
    var source: ?store.Owner = if (id) |key| try store.Owner.open(io, arena, root, key) else null;
    defer if (source) |owner| owner.deinit();
    if (source) |*owner| {
        const s = &owner.session;
        if (close) {
            if (opts.provider) |p| if (p != s.selection.provider) return error.ProviderConflict;
            if (s.state != .closed and s.selection.provider == .codex and s.native_id != null and
                !eql(u8, try providerHome(init, .codex), s.selection.provider_home)) return error.ProviderHomeConflict;
            owner.retire() catch |err| {
                try output.diagnostic("Native release unconfirmed. Retry --close explicitly.");
                return err;
            };
            return output.closed(s.*);
        }
        if (s.state == .closed) return error.SessionClosed;
        if (s.state == .closing) return error.SessionClosing;
        if (s.pending) |pending| {
            const path = try std.fs.path.join(arena, &.{ root, s.id, "runs", pending });
            const retire = try command(arena, state, "close", s.id);
            try output.diagnostic(try std.fmt.allocPrint(arena, "Unresolved run at {s}. To retire this session use {s}", .{ path, retire }));
            return error.SessionPending;
        }
    }
    if (eql(u8, turn.prompt, "-")) {
        var buf: [4096]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(io, &buf);
        turn.prompt = try input.interface.allocRemaining(arena, .unlimited);
    }
    if (turn.prompt.len == 0) return error.MissingPrompt;
    const config = try Config.load(init);
    turn.access = access orelse config.access;
    const selection = try opts.resolve(init, config, if (source) |o| o.session.selection else null);
    if (selection.provider == .codex and fork) return error.CodexForkUnsupported;
    if (selection.provider == .claude) try agent.Claude.validate(turn.access, selection.effort);
    if (turn.schema_path) |path| {
        const schema = try Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false });
        schema.close(io);
        turn.schema_path = try Io.Dir.cwd().realPathFileAlloc(io, path, arena);
    }
    const native = if (source) |o| try agent.nativeId(o.session.native_id orelse return error.MissingBinding) else null;
    var harness: agent.AgentHarness = switch (selection.transport) {
        .codex_exec => .{ .codex_exec = .{
            .workdir = selection.workdir,
            .model = selection.model,
            .effort = selection.effort,
            .thread_id = native,
            .session_total = if (source) |o| o.session.session_total else null,
        } },
        .claude => .{ .claude = .{
            .workdir = selection.workdir,
            .model = selection.model,
            .effort = selection.effort,
            .session = if (native) |uuid| (if (fork) .{ .fork = uuid } else .{ .existing = uuid }) else .fresh,
        } },
    };
    var fresh = if (source == null or fork) try store.Owner.create(io, arena, root, selection) else null;
    defer if (fresh) |o| o.deinit();
    const owner = if (fresh) |*o| o else &source.?;
    var attempt = try owner.begin(arena, turn, if (fork) id else null);
    defer attempt.dir.close(io);
    const log = attempt.openLog() catch null;
    defer if (log) |file| file.close(io);
    var buf: [4096]u8 = undefined;
    var writer = if (log) |file| file.writerStreaming(io, &buf) else null;
    var sink: Sink = .{ .output = output.*, .attempt = &attempt, .log = if (writer) |*w| &w.interface else null };
    // A fork needs its parent only until Claude confirms a distinct binding.
    // The selection strings live in the invocation arena, independently of the lock.
    if (fork) {
        sink.parent = source;
        source = null;
    }
    defer sink.releaseParent();
    output.announce(arena, state, root, attempt.run) catch |err| {
        try attempt.fail(err, .not_started);
        return err;
    };
    if (log == null) sink.warn();
    const result = harness.runTurn(io, init.gpa, turn, &sink) catch |err| {
        try attempt.fail(err, switch (err) {
            error.ProviderLaunchFailed => .not_started,
            // The provider exited or sent its terminal error. Anything the
            // harness stopped itself can still be running remotely.
            error.CodexFailed, error.ClaudeFailed => .refused,
            else => .unknown,
        });
        return err;
    };
    defer result.deinit(init.gpa);
    try attempt.finish(result);
    try Io.File.stdout().writeStreamingAll(io, result.output);
    try Io.File.stdout().writeStreamingAll(io, "\n");
}
