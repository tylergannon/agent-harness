//! Discovery and utility commands: home dashboard, sessions, status, models, roles, skill, plugin.
const std = @import("std");
const agent = @import("agent");
const store = @import("store.zig");
const Config = @import("config.zig");
const selection_cli = @import("selection.zig");
const inspect = @import("inspect.zig");
const dashboard = @import("home.zig");
const skill = @import("skill.zig");
const plugin = @import("plugin.zig");
const presence = @import("presence.zig");
const mailbox = @import("mailbox.zig");
const output_mod = @import("output.zig");
const errors = @import("errors.zig");
const options = @import("options.zig");
const turn = @import("turn.zig");
const main_mod = @import("main.zig");
const board_args = @import("board/args.zig");
const board_views = @import("board/views.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const escaped = std.ascii.hexEscape;

const Output = output_mod.Output;
const Options = options.Options;
const Verb = options.Verb;
const SkillCommand = options.SkillCommand;
const toonLine = output_mod.toonLine;
const ignoreBrokenPipe = output_mod.ignoreBrokenPipe;
const fail = errors.fail;
const explainError = errors.explainError;
const programName = errors.programName;
const resumeLine = errors.resumeLine;
const readStdin = turn.readStdin;
const stateRoot = main_mod.stateRoot;
const configFile = main_mod.configFile;
const canonicalDir = main_mod.canonicalDir;
const invokedPath = main_mod.invokedPath;
const invokedCommand = main_mod.invokedCommand;
const stateCommand = main_mod.stateCommand;
const writeBoardUsageError = board_args.writeBoardUsageError;
const collapseHome = board_views.collapseHome;
const formatShellArg = board_views.formatShellArg;
const formatStateDirFlag = board_views.formatStateDirFlag;
const formatInlinePreview = board_views.formatInlinePreview;
const skill_help = options.skill_help;
const plugin_help = options.plugin_help;

fn ago(arena: Allocator, elapsed_ms: i64) ![]const u8 {
    return agent.text.formatDuration(arena, elapsed_ms, " ago");
}

pub fn writeHome(init: std.process.Init, opts: Options, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const state = try stateRoot(init, opts.state_dir);
    const resolver = try selection_cli.Resolver.load(try configFile(init, diagnostic), init.io, init.gpa);
    const executable = try invokedPath(init);
    const custom_state = opts.state_dir != null or Config.nonempty(init.environ_map.get("AGENT_STATE_DIR")) != null;
    var buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &buffer);
    const view = try dashboard.collect(init, state, resolver, .{
        .exe = try formatShellArg(arena, executable),
        .state_flag = try formatStateDirFlag(arena, if (custom_state) state else null),
    });
    view.write(&stdout.interface, opts.json) catch |err| return ignoreBrokenPipe(&stdout, err);
}

pub fn discover(init: std.process.Init, opts: Options, verb: Verb, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const writer = &stdout.interface;
    const outcome: anyerror!void = switch (verb) {
        .sessions => blk: {
            const here = try agent.worktree.resolve(io, arena, ".");
            const filter: agent.worktree.Filter = if (opts.sessions_scope) |scope| switch (scope) {
                .repo => if (here.repo != null) .{ .repo = here } else return fail(arena, diagnostic, error.UnexpectedArgument, "'{f}' is not in a Git repository, so --repo has nothing to list. Run agent sessions for this directory, or agent sessions --all.", .{escaped(here.root, .lower)}),
                .all => .all,
            } else .{ .worktree = here };
            const sessions = try inspect.listSessions(io, init.gpa, arena, try stateRoot(init, opts.state_dir), filter);
            break :blk if (opts.json) store.line(writer, sessions.list) else writeSessions(arena, writer, try formatStateDirFlag(arena, opts.state_dir), filter, sessions.table);
        },
        .status => blk: {
            const id = opts.status_id.?;
            const state = try stateRoot(init, opts.state_dir);
            const info = inspect.inspectSession(io, init.gpa, arena, state, id) catch |err| switch (err) {
                error.InvalidSessionId => return fail(arena, diagnostic, err, "Invalid session ID '{f}'. Use the session_... ID printed by agent sessions.", .{escaped(id, .lower)}),
                error.SessionNotFound => return fail(arena, diagnostic, err, "Cannot find session {s} under '{f}'. Run agent sessions, or pass the session's original --state-dir.", .{ id, escaped(state, .lower) }),
                else => return err,
            };
            break :blk if (opts.json) store.line(writer, info) else writeStatus(init, writer, state, opts.state_dir, info, opts.full_status);
        },
        // A missing config file loads as an empty one.
        .models => blk: {
            const resolver = try selection_cli.Resolver.load(try configFile(init, diagnostic), io, init.gpa);
            const list = try inspect.listModels(init.gpa, arena, &resolver.config);
            break :blk if (opts.json) store.line(writer, list) else inspect.writeTable(writer, try inspect.modelTable(arena, list));
        },
        .roles => blk: {
            const resolver = try selection_cli.Resolver.load(try configFile(init, diagnostic), io, init.gpa);
            const list = try inspect.listRoles(arena, &resolver.config);
            break :blk if (opts.json) store.line(writer, list) else inspect.writeTable(writer, try inspect.roleTable(arena, list));
        },
    };
    outcome catch |err| return ignoreBrokenPipe(&stdout, err);
}

/// The scope comes first, so a short or empty list is never mistaken for
/// every session on the machine.
pub fn writeSessions(arena: Allocator, writer: *Io.Writer, state_flag: []const u8, filter: agent.worktree.Filter, table: inspect.SessionTable) !void {
    const scope, const where: []const u8 = switch (filter) {
        .worktree => |here| if (here.repo != null)
            .{ try std.fmt.allocPrint(arena, "worktree {s}", .{here.root}), "in this worktree" }
        else
            .{ try std.fmt.allocPrint(arena, "directory {s} (not in Git)", .{here.root}), "started in this directory" },
        .repo => |here| .{ try std.fmt.allocPrint(arena, "repository {s}", .{here.repo.?}), "in any worktree of this repository" },
        .all => .{ "all", "saved" },
    };
    // One command per row, so that each can be copied whole.
    const Hint = struct { run: []const u8, shows: []const u8 };
    var hint_list: std.ArrayList(Hint) = .empty;
    if (filter == .worktree and filter.worktree.repo != null)
        try hint_list.append(arena, .{ .run = try std.fmt.allocPrint(arena, "agent sessions{s} --repo", .{state_flag}), .shows = "every worktree of this repository" });
    if (filter != .all)
        try hint_list.append(arena, .{ .run = try std.fmt.allocPrint(arena, "agent sessions{s} --all", .{state_flag}), .shows = "every saved session" });
    if (table.sessions.len != 0)
        try hint_list.append(arena, .{ .run = try std.fmt.allocPrint(arena, "agent status{s} <id>", .{state_flag}), .shows = "a session's latest answer" });
    if (table.sessions.len == 0) return toonLine(writer, struct {
        scope: []const u8,
        sessions: []const u8,
        help: []const Hint = &.{},
    }{ .scope = scope, .sessions = try std.fmt.allocPrint(arena, "0 sessions {s}", .{where}), .help = hint_list.items });
    return toonLine(writer, struct {
        scope: []const u8,
        sessions: []const inspect.SessionRow,
        help: []const Hint = &.{},
    }{ .scope = scope, .sessions = table.sessions, .help = hint_list.items });
}

/// A session in the shape of a turn's document, with the whole answer last.
pub fn writeStatus(init: std.process.Init, writer: *Io.Writer, state: []const u8, explicit_state: ?[]const u8, info: inspect.SessionInspection, full: bool) !void {
    const arena = init.arena.allocator();
    const session = info.session;
    const Opening = struct {
        pub const json_schema = .{ .require_nullable_fields = false };

        session: []const u8,
        status: inspect.Status,
        asked: ?[]const u8,
        started: ?[]const u8 = null,
        last_activity: ?[]const u8 = null,
        doing: ?[]const u8 = null,
        help: ?[]const u8 = null,
        steer: ?[]const u8 = null,
        interrupt: ?[]const u8 = null,
        @"resume": ?[]const u8 = null,
        @"error": ?[]const u8 = null,
    };
    // Whoever checks on a running turn is the one who asked.
    var opening: Opening = .{
        .session = session.id,
        .status = info.status,
        .asked = if (full) info.asked else if (info.status == .running) null else if (info.asked) |asked| try formatInlinePreview(arena, asked, 200) else null,
    };
    if (info.status == .running) {
        const now_ms = store.now(init.io);
        if (info.latest_turn) |latest| opening.started = try ago(arena, now_ms - latest.started_ms);
        if (info.progress) |progress| {
            opening.last_activity = try ago(arena, now_ms - progress.last_event_ms);
            if (progress.doing) |doing| opening.doing = try formatInlinePreview(arena, doing, 160);
        }
        const program = try programName(init, (try init.minimal.args.toSlice(arena))[0]);
        const target = try std.fmt.allocPrint(arena, "{s}{s} --resume {s}", .{ program, try formatStateDirFlag(arena, explicit_state), session.id });
        switch (session.transport) {
            .claude, .codex_app_server, .pi => opening.steer = try std.fmt.allocPrint(arena, "{s} --steer 'TEXT'", .{target}),
            .codex_exec, .agy => {},
        }
        opening.interrupt = try std.fmt.allocPrint(arena, "{s} --interrupt", .{target});
    }
    if (!full and info.asked != null and info.asked.?.len > 200) {
        opening.help = try std.fmt.allocPrint(arena, "{s} status {s} --full", .{ try stateCommand(init, state, try invokedCommand(init)), session.id });
    }
    if (info.latest_turn) |latest| {
        // Whether a running turn leaves its session resumable is not known yet.
        const continues = session.state == .open and session.native_bound and session.pending == null and info.status != .running;
        if (continues) {
            const target = try std.fmt.allocPrint(arena, "--resume {s}", .{session.id});
            opening.@"resume" = try resumeLine(init, state, target, latest.access);
        }
        if (info.status != .running) if (latest.diagnostic) |name| {
            opening.@"error" = latest.detail orelse name;
        };
    }
    try toonLine(writer, opening);
    if (info.answer) |answer| {
        try output_mod.writeRawBlock(writer, "answer", answer, false);
        try writer.flush();
    }
}

/// How long ago, to the precision a reader acts on: `42s ago`, `4m12s ago`, `2h05m ago`.
pub const SkillRow = struct { skill: []const u8, app: skill.Target, state: []const u8, path: []const u8 };

pub const SkillReport = struct {
    pub const json_schema = .{ .require_nullable_fields = false };

    /// What an installed skill runs: `agent`, or this executable's path.
    command: []const u8,
    skills: []const SkillRow,
    help: ?[]const u8 = null,
};

pub fn runSkill(init: std.process.Init, output: *Output, opts: Options, cmd: SkillCommand) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const json = cmd.json or opts.json;
    var buf: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(io, &buf);
    const writer = &stdout.interface;
    if (cmd.usage_error) |usage| {
        writeBoardUsageError(writer, json, usage.@"error", usage.help) catch {};
        output.reported = true;
        return error.BoardUsage;
    }
    switch (cmd.verb) {
        .help => return Io.File.stdout().writeStreamingAll(io, skill_help),
        // Portable text: the committed copies under zig/skills are exactly this.
        .show => return Io.File.stdout().writeStreamingAll(io, try skill.render(arena, skill.find(cmd.name.?).?, "agent")),
        .status, .install => {},
    }
    const invoke = try skill.commandName(io, arena, init.environ_map);
    const home = Config.nonempty(init.environ_map.get("HOME"));
    var rows: std.ArrayList(SkillRow) = .empty;
    var behind = false;
    for (skill.all) |one| for (cmd.targets) |target| {
        const copy = try skill.Copy.find(io, arena, one, target, invoke, init.environ_map);
        const state: []const u8 = if (cmd.verb == .status) @tagName(copy.state) else switch (copy.state) {
            .current => "unchanged",
            .missing => "installed",
            .stale => "repaired",
        };
        if (cmd.verb == .install and copy.state != .current) try copy.write(io);
        if (copy.state != .current) behind = true;
        try rows.append(arena, .{ .skill = copy.skill, .app = target, .state = state, .path = try collapseHome(arena, copy.path, home) });
    };
    const report: SkillReport = .{
        .command = invoke,
        .skills = rows.items,
        .help = if (cmd.verb == .install)
            "start a new session in each app to load the skills; print one with `agent skill show NAME`"
        else if (behind)
            "run `agent skill install` to write the missing and stale copies"
        else
            null,
    };
    if (json) return store.line(writer, report);
    // Installing again with nothing to change is a silent success.
    if (cmd.verb == .install and !behind) return;
    return toonLine(writer, report);
}

pub const BoardList = struct { boards: []const []const u8 };

/// The stored form of a message, with its exact timestamp.
pub fn runPlugin(init: std.process.Init, output: *Output, args: []const [:0]const u8, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    for (args) |arg| if (eql(u8, arg, "--help") or eql(u8, arg, "-h")) return Io.File.stdout().writeStreamingAll(init.io, plugin_help);
    const action = if (args.len == 2) std.meta.stringToEnum(enum { install, status, hook, mail }, args[0]) else null;
    const command_kind = action orelse return fail(arena, diagnostic, error.UnexpectedArgument, "Expected agent plugin install|status|hook|mail codex|claude|agy. No flags except --help.", .{});
    const target = std.meta.stringToEnum(plugin.Target, args[1]) orelse return fail(arena, diagnostic, error.UnexpectedArgument, "Expected codex, claude or agy. Run agent plugin --help.", .{});
    const provider: store.Provider = switch (target) {
        .codex => .codex,
        .claude => .claude,
        .agy => .agy,
    };
    // Codex reserves exit 2 for blocking a prompt or continuing a stopped
    // turn. Hook failures are diagnostics on stderr and must never do either.
    if (command_kind == .hook or command_kind == .mail) output.layout = .plain;
    const writer = output.stdout;
    if (command_kind == .mail) {
        const event = mailbox.eventName(arena, try readStdin(init.io, arena)) catch
            return fail(arena, diagnostic, error.InvalidPrompt, "Expected the harness's hook JSON, with its event name, on stdin.", .{});
        const own = Config.nonempty(init.environ_map.get(mailbox.variable));
        return mailbox.reply(writer, target, event, if (own) |dir| try mailbox.drain(init.io, arena, dir) else null);
    }
    const state = try stateRoot(init, null);
    const reports = try presence.Store.init(init.io, arena, state);
    if (command_kind != .hook) {
        const here = try agent.worktree.resolve(init.io, arena, ".");
        const last = for (try reports.list()) |report| {
            if (report.provider == provider and try presence.isLocal(init.io, arena, here, report.workdir)) break report.updated_ms;
        } else null;
        return plugin.run(init, target, state, try stateCommand(init, state, try invokedCommand(init)), command_kind == .install, last, diagnostic);
    }
    if (init.environ_map.get("AGENT_HARNESS_SESSION_ID") != null) return store.line(writer, struct {}{});
    const input = try readStdin(init.io, arena);
    const allow_stop = struct { decision: []const u8 }{ .decision = "stop" };
    const event = switch (target) {
        .codex, .claude => presence.Lifecycle.parse(arena, input) catch
            return fail(arena, diagnostic, error.InvalidPrompt, "Expected native lifecycle JSON with session_id, cwd and hook_event_name on stdin.", .{}),
        .agy => switch (presence.parseAgy(arena, input) catch
            return fail(arena, diagnostic, error.InvalidPrompt, "Expected Antigravity JSON with conversationId, cwd and hookEventName on stdin.", .{})) {
            .event => |event| event,
            .skip_call => return store.line(writer, struct {}{}),
            .background_stop => return store.line(writer, allow_stop),
        },
    };
    var report = event.apply(provider, try reports.get(provider, event.session_id), store.now(init.io));
    if (event.hook_event_name == .SessionStart or event.hook_event_name == .UserPromptSubmit) {
        var context: Io.Writer.Allocating = .init(arena);
        try dashboard.inject(init, try stateCommand(init, state, try invokedCommand(init)), state, &report, event.hook_event_name == .SessionStart, &context.writer);
        if (context.written().len == 0) {
            try store.line(writer, struct {}{});
        } else if (target == .agy) {
            const Response = struct { injectSteps: [1]struct { systemMessage: struct { systemMessage: []const u8 } } };
            try store.line(writer, Response{ .injectSteps = .{.{ .systemMessage = .{ .systemMessage = context.written() } }} });
        } else {
            const Response = struct { hookSpecificOutput: struct { hookEventName: []const u8, additionalContext: []const u8 } };
            try store.line(writer, Response{ .hookSpecificOutput = .{ .hookEventName = @tagName(event.hook_event_name), .additionalContext = context.written() } });
        }
    } else if (event.hook_event_name == .Stop) {
        if (target == .agy) try store.line(writer, allow_stop) else try store.line(writer, struct {}{});
    }
    try reports.save(report);
}
