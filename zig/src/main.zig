const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const eql = std.mem.eql;
const escaped = std.ascii.hexEscape;

const help =
    \\Usage: agent [options] PROMPT
    \\       agent --explain [selection options]
    \\       agent --create-config
    \\       agent [--state-dir DIR] --close ID
    \\  --provider NAME       Use Codex exec (codex) or Claude Code (claude)
    \\  --model NAME          Native model ID or catalog family, e.g. fable or astra-6.3
    \\  --role NAME           Select a role from ~/.agent/config.json
    \\  --effort LEVEL        Model reasoning effort ("" uses the provider default)
    \\  --access LEVEL        full, read-only or workspace (Codex only)
    \\  --explain             Print the fresh selection and its sources as JSON
    \\  --create-config       Create the private starter at ~/.agent/config.json once
    \\  --resume ID           Continue a harness session
    \\  --fork ID             Branch a Claude conversation
    \\  --close ID            Retire a harness session and exit
    \\  --state-dir DIR       State root (AGENT_STATE_DIR or ~/.agent)
    \\  --idle-timeout TIME   Silence on both pipes (default 10m, units s/m/h)
    \\  --output-schema PATH  Forward a JSON schema to the provider
    \\  --events              Write JSONL events to stderr
    \\  -C DIR                Work in DIR
    \\Use - for a prompt from stdin, or -- - for a literal hyphen. IDs are session_... values, not native UUIDs.
    \\Fresh model order: --model, role model, explicit provider default, caller, global default.
    \\Access is resolved anew each turn in order: --access, role, home config, full.
    \\Resume and fork keep the saved model and effort. Role tool filters are unsupported.
    \\
;

const store = @import("store.zig");
const Provider = store.Provider;

const Config = @import("config.zig");
const Catalog = @import("catalog.zig");
const selection_cli = @import("selection.zig");

test {
    _ = selection_cli;
    _ = Catalog;
    _ = Config;
}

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
    diagnostic: struct { message: []const u8 },
};

fn command(arena: std.mem.Allocator, executable: []const u8, state: []const u8, verb: []const u8, id: []const u8) ![]const u8 {
    const escaped_executable = try std.mem.replaceOwned(u8, arena, executable, "'", "'\\''");
    const escaped_state = try std.mem.replaceOwned(u8, arena, state, "'", "'\\''");
    return std.fmt.allocPrint(arena, "'{s}' --state-dir '{s}' --{s} {s}", .{ escaped_executable, escaped_state, verb, id });
}

test "session handoff quotes executable and state paths" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const actual = try command(arena.allocator(), "/opt/team's tools/agent", "/var/team's state", "resume", "session_0123456789abcdef");
    try std.testing.expectEqualStrings("'/opt/team'\\''s tools/agent' --state-dir '/var/team'\\''s state' --resume session_0123456789abcdef", actual);
}

const Output = struct {
    events: bool = false,
    writer: *Io.Writer,

    fn diagnostic(self: Output, message: []const u8) !void {
        if (self.events) return store.line(self.writer, Notice{ .diagnostic = .{ .message = message } });
        try self.writer.print("{s}\n", .{message});
        try self.writer.flush();
    }

    fn announce(self: Output, arena: std.mem.Allocator, executable: []const u8, state: []const u8, root: []const u8, r: store.Run) ![]const u8 {
        const base = try std.fs.path.join(arena, &.{ root, r.session_id });
        const dir = try std.fs.path.join(arena, &.{ base, "runs", r.id });
        const notice: Notice = .{ .run_started = .{
            .session_id = r.session_id,
            .run_id = r.id,
            .session_path = try std.fs.path.join(arena, &.{ base, "session.json" }),
            .run_path = try std.fs.path.join(arena, &.{ dir, "run.json" }),
            .events_path = try std.fs.path.join(arena, &.{ dir, "events.jsonl" }),
            .resume_command = try command(arena, executable, state, "resume", r.session_id),
        } };
        const n = notice.run_started;
        if (self.events) {
            try store.line(self.writer, notice);
        } else {
            try self.writer.print("Session {s}  {s}\nRun {s}  {s}\nEvents {s}\n", .{ n.session_id, n.session_path, n.run_id, n.run_path, n.events_path });
            try self.writer.flush();
        }
        return n.resume_command;
    }

    fn resumeHandoff(self: Output, session: store.Session, resume_command: []const u8, access: agent.Access) !void {
        if (self.events or session.state != .open or session.native_id == null or session.pending != null) return;
        try self.writer.print("Resume with {s}\n", .{resume_command});
        if (access != .full) {
            try self.writer.print("This turn used {t} access. Resume resolves access from the next invocation's flags, role and configuration.\n", .{access});
        }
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
    arena: std.mem.Allocator,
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
    if (count == 0) return error.InvalidDuration;
    return .fromSeconds(count * scale);
}

test "idle timeout must be positive" {
    for ([_][]const u8{ "0s", "0m", "0h" }) |value| try std.testing.expectError(error.InvalidDuration, duration(value));
    try std.testing.expectEqual(120, (try duration("2m")).toSeconds());
}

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
    @"-C",
};

fn fail(arena: std.mem.Allocator, diagnostic: *?[]const u8, err: anytype, comptime fmt: []const u8, args: anytype) (@TypeOf(err) || std.mem.Allocator.Error) {
    diagnostic.* = try std.fmt.allocPrint(arena, fmt, args);
    return err;
}

pub fn main(init: std.process.Init) u8 {
    var buffer: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(init.io, &buffer);
    var output: Output = .{ .writer = &stderr.interface };
    var diagnostic: ?[]const u8 = null;
    run(init, &output, &diagnostic) catch |err| {
        output.diagnostic(diagnostic orelse switch (err) {
            error.MissingPrompt => "Supply a quoted prompt, or use - to read it from stdin.",
            error.MissingHome => "Set HOME to locate ~/.agent/config.json and the default state directory.",
            error.InvalidStateDir => "Supply a nonempty --state-dir or AGENT_STATE_DIR.",
            error.CodexForkUnsupported => "--fork is available for Claude sessions.",
            else => @errorName(err),
        }) catch {};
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
    diagnostic.* = try std.fmt.allocPrint(init.arena.allocator(), "ProviderHomeConflict. Restore the original provider home with {s}.", .{providerHomeVariable(saved.provider)});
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

fn run(init: std.process.Init, output: *Output, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var args = try init.minimal.args.iterateAllocator(arena);
    defer args.deinit();
    _ = args.next();
    var opts: selection_cli.Request = .{};
    var workdir: ?[]const u8 = null;
    var state_dir: ?[]const u8 = null;
    var id: ?[]const u8 = null;
    var fork = false;
    var close = false;
    var explain = false;
    var create_config = false;
    var has_prompt = false;
    var prompt_from_stdin = false;
    var has_timeout = false;
    var turn: agent.Turn = .{ .access = .full, .idle_timeout = .fromSeconds(600), .prompt = "" };
    while (args.next()) |arg| {
        if (eql(u8, arg, "--help")) return Io.File.stdout().writeStreamingAll(io, help);
        if (eql(u8, arg, "--events")) {
            output.events = true;
            continue;
        }
        if (eql(u8, arg, "--explain")) {
            explain = true;
            continue;
        }
        if (eql(u8, arg, "--create-config")) {
            create_config = true;
            continue;
        }
        if (eql(u8, arg, "--") or eql(u8, arg, "-") or !std.mem.startsWith(u8, arg, "-")) {
            has_prompt = true;
            prompt_from_stdin = eql(u8, arg, "-");
            turn.prompt = if (eql(u8, arg, "--")) args.next() orelse return error.MissingPrompt else arg;
            if (args.next()) |extra| return fail(arena, diagnostic, error.UnexpectedArgument, "Unexpected argument '{f}' after the prompt. Quote a multiword prompt and put options before it.", .{escaped(extra, .lower)});
            break;
        }
        const option = std.meta.stringToEnum(ValueOption, arg) orelse
            return fail(arena, diagnostic, error.UnknownOption, "Unknown option '{f}'. See --help.", .{escaped(arg, .lower)});
        const value = args.next() orelse
            return fail(arena, diagnostic, error.MissingOptionValue, "{t} requires a value.", .{option});
        switch (option) {
            .@"--provider" => opts.provider = std.meta.stringToEnum(Catalog.Route, value) orelse
                return fail(arena, diagnostic, error.UnknownProvider, "Unknown provider '{f}'. Choose codex or claude.", .{escaped(value, .lower)}),
            .@"--resume", .@"--fork", .@"--close" => {
                if (id != null) return fail(arena, diagnostic, error.UnexpectedArgument, "Choose one of --resume, --fork or --close.", .{});
                id = value;
                fork = option == .@"--fork";
                close = option == .@"--close";
            },
            .@"--state-dir" => state_dir = value,
            .@"--model" => opts.model = value,
            .@"--role" => opts.role = value,
            .@"--effort" => opts.effort = value,
            .@"--access" => opts.access = std.meta.stringToEnum(agent.Access, value) orelse
                return fail(arena, diagnostic, error.InvalidAccess, "Unknown access level '{f}'. Choose full, workspace (Codex only) or read-only.", .{escaped(value, .lower)}),
            .@"--idle-timeout" => {
                has_timeout = true;
                turn.idle_timeout = duration(value) catch |err|
                    return fail(arena, diagnostic, err, "Invalid --idle-timeout '{f}'. Use a positive whole number of seconds, minutes or hours, such as 10m.", .{escaped(value, .lower)});
            },
            .@"--output-schema" => turn.schema_path = value,
            .@"-C" => workdir = value,
        }
    }
    const home = Config.nonempty(init.environ_map.get("HOME"));
    const turn_options = has_prompt or has_timeout or opts.access != null or opts.role != null or
        opts.model != null or workdir != null or opts.effort != null or turn.schema_path != null;
    if (create_config) {
        if (explain or id != null or turn_options or opts.provider != null or state_dir != null or output.events)
            return fail(arena, diagnostic, error.UnexpectedArgument, "Run --create-config on its own.", .{});
        const config_file = try Config.File.init(home orelse return error.MissingHome, arena, diagnostic);
        const created = try config_file.create(io);
        var buf: [4096]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(io, &buf);
        try stdout.interface.print("{s} {s}\n", .{ if (created) "Created" else "Config already exists at", config_file.path });
        return stdout.interface.flush();
    }
    if (explain and (id != null or has_prompt or has_timeout or turn.schema_path != null or workdir != null))
        return fail(arena, diagnostic, error.UnexpectedArgument, "--explain previews a fresh selection. Pass selection options only.", .{});
    if (close and turn_options)
        return fail(arena, diagnostic, error.UnexpectedArgument, "--close takes a session ID. Omit the prompt and turn options.", .{});
    if (!explain and !close and !has_prompt) return error.MissingPrompt;
    const resolver: ?selection_cli.Resolver = if (close) null else try .load(try Config.File.init(home orelse return error.MissingHome, arena, diagnostic), io, init.gpa);
    const decision = if (id == null) try resolver.?.fresh(opts, .detect(init.environ_map)) else null;
    if (explain) {
        var buf: [4096]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(io, &buf);
        return store.line(&stdout.interface, decision.?);
    }
    const requested = state_dir orelse init.environ_map.get("AGENT_STATE_DIR") orelse
        try std.fs.path.join(arena, &.{ home orelse return error.MissingHome, ".agent" });
    if (requested.len == 0) return error.InvalidStateDir;
    const state = try resolvePath(io, arena, requested);
    const root = try std.fs.path.join(arena, &.{ state, "zig/sessions" });
    const executable: []const u8 = std.process.executablePathAlloc(io, arena) catch "agent";
    var source: ?store.Owner = if (id) |key| store.Owner.open(io, arena, init.gpa, root, key) catch |err| switch (err) {
        error.FileNotFound => return fail(arena, diagnostic, err, "Cannot find session {s} or its checkpoint under '{f}'. Check the ID and use the session's original --state-dir.", .{ key, escaped(root, .lower) }),
        error.InvalidSessionId => return fail(arena, diagnostic, err, "Invalid session ID '{f}'. Use the session_… ID printed by agent.", .{escaped(key, .lower)}),
        else => return err,
    } else null;
    defer if (source) |owner| owner.deinit();
    if (source) |*owner| {
        const s = &owner.session;
        if (close) {
            if (opts.provider) |p| if (!eql(u8, @tagName(p), @tagName(s.selection.provider))) return error.ProviderConflict;
            if (s.state != .closed and s.selection.provider == .codex and s.native_id != null) {
                try checkProviderHome(init, s.selection, diagnostic);
            }
            var retire_env = try childEnv(init.gpa, init.environ_map);
            defer retire_env.deinit();
            owner.retire(&retire_env) catch |err| {
                try output.diagnostic("Native release unconfirmed. Retry --close explicitly.");
                return err;
            };
            return output.closed(s.*);
        }
        if (s.state == .closed) return error.SessionClosed;
        if (s.state == .closing) return error.SessionClosing;
        if (s.pending) |pending| {
            const path = try std.fs.path.join(arena, &.{ root, s.id, "runs", pending });
            const retire = try command(arena, executable, state, "close", s.id);
            try output.diagnostic(try std.fmt.allocPrint(arena, "Unresolved run at {s}. To retire this session use {s}", .{ path, retire }));
            return error.SessionPending;
        }
    }
    const dir = workdir orelse if (source) |owner| owner.session.selection.workdir else ".";
    const resolved_dir = canonicalDir(io, arena, dir) catch |err|
        return fail(arena, diagnostic, err, "Cannot open working directory '{f}' ({s}).", .{ escaped(dir, .lower), @errorName(err) });
    const selection: store.Selection = if (source) |owner| blk: {
        const saved = owner.session.selection;
        turn.access = try resolver.?.continued(opts, saved);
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
    if (prompt_from_stdin) {
        var buf: [4096]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(io, &buf);
        turn.prompt = try input.interface.allocRemaining(arena, .unlimited);
    }
    if (turn.prompt.len == 0) return error.MissingPrompt;
    if (turn.schema_path) |path| {
        const schema = Io.Dir.cwd().openFile(io, path, .{ .allow_directory = false }) catch |err|
            return fail(arena, diagnostic, err, "Cannot open --output-schema file '{f}' ({s}).", .{ escaped(path, .lower), @errorName(err) });
        schema.close(io);
        turn.schema_path = try Io.Dir.cwd().realPathFileAlloc(io, path, arena);
    }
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
    const resume_command = output.announce(arena, executable, state, root, attempt.run) catch |err| {
        try attempt.fail(err, .not_started);
        return err;
    };
    if (log == null) sink.warn();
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
    const result = harness.runTurn(io, init.gpa, turn, &sink) catch |err| {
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
        output.resumeHandoff(owner.session, resume_command, turn.access) catch {};
        return err;
    };
    defer result.deinit(init.gpa);
    try attempt.finish(result);
    output.resumeHandoff(owner.session, resume_command, turn.access) catch {};
    try Io.File.stdout().writeStreamingAll(io, result.output);
    try Io.File.stdout().writeStreamingAll(io, "\n");
}
