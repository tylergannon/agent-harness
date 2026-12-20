const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const eql = std.mem.eql;

const help =
    \\Usage: agent [options] PROMPT
    \\  --provider NAME       codex (default) or claude
    \\  --resume ID           Continue a native conversation
    \\  --fork ID             Branch a Claude conversation
    \\  --close ID            Archive a native Codex thread and exit
    \\  --model NAME          Native model ID or catalog family
    \\  --effort LEVEL        Model reasoning effort
    \\  --access LEVEL        full, read-only or workspace (Codex only)
    \\  --idle-timeout TIME   Silence on both pipes (default 10m, units s/m/h)
    \\  --output-schema PATH  Forward a JSON schema to the provider
    \\  --events              Write JSONL events to stderr
    \\  -C DIR                Work in DIR
    \\Use - for a prompt from stdin.
    \\
;

const Provider = enum { codex, claude };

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

const Sink = struct {
    events: bool,
    provider: Provider = .codex,
    writer: *Io.Writer,

    pub fn onEvent(self: Sink, event: agent.Event) !void {
        if (self.events) {
            try agent.codec.Codec(agent.Event).encode(self.writer, event);
            try self.writer.writeByte('\n');
        } else switch (event) {
            .session_bound => |bound| try self.writer.print("Resume with --provider {t} --resume {s}\n", .{ self.provider, bound.native_id }),
            .diagnostic => |d| try self.writer.print("{s}\n", .{d.message}),
            else => return,
        }
        try self.writer.flush();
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
    var sink: Sink = .{ .events = false, .writer = &stderr.interface };
    run(init, &sink) catch |err| {
        sink.onEvent(.{ .diagnostic = .{ .message = @errorName(err) } }) catch {};
        return 1;
    };
    return 0;
}

fn run(init: std.process.Init, sink: *Sink) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(arena);
    defer args.deinit();
    _ = args.next();
    var workdir: []const u8 = ".";
    var model: ?[]const u8 = null;
    var effort: ?agent.Effort = null;
    var id: ?[36]u8 = null;
    var fork = false;
    var close = false;
    var turn: agent.Turn = .{ .access = .full, .idle_timeout = .fromSeconds(600), .prompt = "" };
    var access: ?agent.Access = null;
    while (args.next()) |arg| {
        if (eql(u8, arg, "--help")) return Io.File.stdout().writeStreamingAll(io, help);
        if (eql(u8, arg, "--events")) {
            sink.events = true;
            continue;
        }
        if (eql(u8, arg, "--") or eql(u8, arg, "-") or !std.mem.startsWith(u8, arg, "-")) {
            turn.prompt = if (eql(u8, arg, "--")) args.next() orelse return error.MissingPrompt else arg;
            if (args.next() != null) return error.UnexpectedArgument;
            break;
        }
        const value = args.next() orelse return error.MissingOptionValue;
        if (eql(u8, arg, "--provider")) {
            sink.provider = std.meta.stringToEnum(Provider, value) orelse return error.UnknownProvider;
        } else if (eql(u8, arg, "--resume") or eql(u8, arg, "--fork") or eql(u8, arg, "--close")) {
            if (id != null) return error.UnexpectedArgument;
            id = try agent.nativeId(value);
            fork = eql(u8, arg, "--fork");
            close = eql(u8, arg, "--close");
        } else if (eql(u8, arg, "--model")) {
            model = value;
        } else if (eql(u8, arg, "--effort")) {
            effort = std.meta.stringToEnum(agent.Effort, value) orelse return error.InvalidEffort;
        } else if (eql(u8, arg, "--access")) {
            access = std.meta.stringToEnum(agent.Access, value) orelse return error.InvalidAccess;
        } else if (eql(u8, arg, "--idle-timeout")) {
            turn.idle_timeout = try duration(value);
        } else if (eql(u8, arg, "--output-schema")) {
            turn.schema_path = value;
        } else if (eql(u8, arg, "-C")) {
            workdir = value;
        } else return error.UnknownOption;
    }
    if (close) {
        if (sink.provider != .codex) return error.ClaudeArchiveUnsupported;
        if (turn.prompt.len != 0) return error.UnexpectedArgument;
        var codex: agent.Codex = .{ .thread_id = id };
        return codex.archive(io);
    }
    if (fork and sink.provider != .claude) return error.CodexForkUnsupported;
    if (eql(u8, turn.prompt, "-")) {
        var buf: [4096]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(io, &buf);
        turn.prompt = try input.interface.allocRemaining(arena, .unlimited);
    }
    if (turn.prompt.len == 0) return error.MissingPrompt;
    const config = try Config.load(init);
    turn.access = access orelse config.access;
    const default_model = switch (sink.provider) {
        .codex => config.providers.codex,
        .claude => config.providers.claude,
    };
    if (model orelse default_model) |m| model = try config.model(arena, sink.provider, m);
    var harness: agent.AgentHarness = switch (sink.provider) {
        .codex => .{ .codex_exec = .{ .workdir = workdir, .model = model, .effort = effort, .thread_id = id } },
        .claude => .{ .claude = .{
            .workdir = workdir,
            .model = model,
            .effort = effort,
            .session = if (id) |native| (if (fork) .{ .fork = native } else .{ .existing = native }) else .fresh,
        } },
    };
    const result = try harness.runTurn(io, init.gpa, turn, sink);
    defer result.deinit(init.gpa);
    try Io.File.stdout().writeStreamingAll(io, result.output);
    try Io.File.stdout().writeStreamingAll(io, "\n");
}
