//! Process entry point, path/environment/signal setup, and CLI test discovery.
const std = @import("std");
const agent = @import("agent");
const axi = @import("axolotl");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const escaped = std.ascii.hexEscape;

const build_options = @import("build_options");
pub const version = "agent " ++ build_options.version ++
    (if (build_options.revision.len == 0) "" else "-dev+g" ++ build_options.revision) ++
    " (zig " ++ @tagName(@import("builtin").mode) ++ ")\n";

const store = @import("store.zig");
const skill = @import("skill.zig");
const Provider = store.Provider;

const Config = @import("config.zig");
const Catalog = @import("catalog.zig");
const selection_cli = @import("selection.zig");
const inspect = @import("inspect.zig");
const plugin = @import("plugin.zig");
const presence = @import("presence.zig");
const dashboard = @import("home.zig");
const dispatch = @import("dispatch.zig");
const collab_run = @import("collab/run.zig");
const collab = @import("collab/commands.zig");
const harness_args = @import("harness_args.zig");
const claude_sessions = @import("claude_sessions.zig");

const options = @import("options.zig");
const output_mod = @import("output.zig");
const errors = @import("errors.zig");
const discover = @import("discover.zig");
const turn = @import("turn.zig");
const board_args = @import("board/args.zig");
const board_worker = @import("board/worker.zig");
const board_operator = @import("board/operator.zig");
const board_status = @import("board/status.zig");
const board_views = @import("board/views.zig");
const board_wait = @import("board/wait.zig");
const board_mcp = @import("board/mcp.zig");
const runner = @import("board/runner.zig");

const Output = output_mod.Output;
const fail = errors.fail;
const explainError = errors.explainError;
const statusOf = errors.statusOf;
const boardName = options.boardName;
const formatShellArg = board_views.formatShellArg;
const collapseHome = board_views.collapseHome;

test {
    _ = store;
    _ = runner;
    _ = dispatch;
    _ = collab;
    _ = claude_sessions;
    _ = board_mcp;
    _ = board_wait;
    _ = board_args;
    _ = board_worker;
    _ = board_operator;
    _ = board_status;
    _ = board_views;
    _ = harness_args;
    _ = selection_cli;
    _ = Catalog;
    _ = Config;
    _ = dashboard;
    _ = plugin;
    _ = presence;
    _ = inspect;
    _ = skill;
    _ = options;
    _ = output_mod;
    _ = errors;
    _ = discover;
    _ = turn;
}

pub fn main(init: std.process.Init) u8 {
    // The detached admission worker continues an already recorded command.
    if (Config.nonempty(init.environ_map.get(dispatch.admission_variable))) |path| {
        const admission = init.arena.allocator().dupe(u8, path) catch return 1;
        _ = init.environ_map.swapRemove(dispatch.admission_variable);
        return runCommand(init, admission);
    }
    return axi.runStatus(init, runCli);
}

fn runCli(init: std.process.Init) u8 {
    return runCommand(init, null);
}

fn runCommand(init: std.process.Init, admission: ?[]const u8) u8 {
    var buffer: [4096]u8 = undefined;
    var stderr = Io.File.stderr().writerStreaming(init.io, &buffer);
    var stdout_buffer: [4096]u8 = undefined;
    var stdout = Io.File.stdout().writerStreaming(init.io, &stdout_buffer);
    var output: Output = .{ .io = init.io, .writer = &stderr.interface, .stdout = &stdout.interface, .admission = admission };
    var diagnostic: ?[]const u8 = null;
    const status = turn.run(init, &output, &diagnostic) catch |err| {
        const message = explainError(init.arena.allocator(), diagnostic, err);
        output.admit(.{ .peer = output.peer, .state = if (err == error.SessionBusy) .busy else .failed, .detail = message });
        output.fail(err, message) catch {
            // Stdout cannot take the message, so stderr is all that is left.
            stderr.interface.print("{s}\n", .{message}) catch {};
            stderr.interface.flush() catch {};
        };
        if (output.layout == .plain) return switch (err) {
            error.BoardUsage => 2,
            error.WaitTimeout => 3,
            else => 1,
        };
        return if (statusOf(err) == .usage) 2 else 1;
    };
    output.admit(.{ .peer = output.peer, .state = .idle });
    return status;
}

pub fn canonicalDir(io: Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
    const dir = try Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    return dir.realPathFileAlloc(io, ".", arena);
}

/// Resolve a directory that may not exist yet. The filesystem resolves the
/// deepest existing ancestor, including any `..` that follows a symlink. Only
/// the missing remainder is resolved lexically.
pub fn resolvePath(io: Io, arena: std.mem.Allocator, path: []const u8) ![]const u8 {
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
pub fn providerHomeVariable(provider: Provider) ?[]const u8 {
    return switch (provider) {
        .codex => "CODEX_HOME",
        .claude => "CLAUDE_CONFIG_DIR",
        .agy => "ANTIGRAVITY_HOME",
        .pi => null,
    };
}

/// `state` stands in as Pi's home, because its transcripts are kept there.
pub fn providerHome(init: std.process.Init, provider: Provider, state: []const u8) ![]const u8 {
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

pub fn checkProviderHome(init: std.process.Init, saved: store.Selection, diagnostic: *?[]const u8) !void {
    // A Pi session carries its transcript's path, so any home will do.
    const variable = providerHomeVariable(saved.provider) orelse return;
    if (eql(u8, try providerHome(init, saved.provider, saved.provider_home), saved.provider_home)) return;
    diagnostic.* = try std.fmt.allocPrint(init.arena.allocator(), "This session belongs to provider home {s}. Set {s} to that directory and retry.", .{ saved.provider_home, variable });
    return error.ProviderHomeConflict;
}

/// Retires a session on request, archiving its Codex thread if it has one.
pub fn closeSession(init: std.process.Init, owner: *store.Owner, diagnostic: *?[]const u8) !void {
    const arena = init.arena.allocator();
    const s = &owner.session;
    if (s.state != .closed and s.selection.provider == .codex and s.nativeId() != null) {
        try checkProviderHome(init, s.selection, diagnostic);
    }
    var env = try childEnv(init.gpa, init.environ_map, null, s.selection.transport, s.id);
    defer env.deinit();
    owner.retire(init.gpa, &env) catch |err| {
        if (err == error.DaemonNotRunning)
            return fail(arena, diagnostic, err, "The Codex app-server daemon is not running. Start it with 'codex app-server daemon start' and retry --close.", .{});
        return fail(arena, diagnostic, err, "Native release unconfirmed ({s}). Run --close again to retry.", .{@errorName(err)});
    };
    owner.dir.deleteTree(init.io, scratch_name) catch |err|
        return fail(arena, diagnostic, err, "The session is closed, but its scratch directory could not be removed ({s}). Run --close again to retry.", .{@errorName(err)});
}

/// A seat's scratch directory inside its session directory. A full-access seat
/// finds it in AGENT_SCRATCH, and closing the session removes it.
pub const scratch_name = "scratch";

/// The variables that tell a provider's shell which seat it holds. The fields
/// are the variable names.
pub const SeatEnv = struct {
    AGENT_BOARD: []const u8,
    AGENT_BOARD_DIR: []const u8,
    AGENT_PEER: []const u8,
    AGENT_SESSION_ID: []const u8,
    AGENT_STATE_DIR: []const u8,
    AGENT_BIN: []const u8,
};

/// The process environment as providers should see it: an empty home override
/// counts as unset, and inherited board and Axolotl context belong to the parent.
/// The caller owns the returned map.
pub fn childEnv(
    gpa: Allocator,
    source: *const std.process.Environ.Map,
    seat: ?SeatEnv,
    transport: store.Transport,
    session_id: []const u8,
) !std.process.Environ.Map {
    var env = try source.clone(gpa);
    errdefer env.deinit();
    for (std.enums.values(Provider)) |provider| {
        const name = providerHomeVariable(provider) orelse continue;
        const value = env.get(name) orelse continue;
        if (value.len == 0) _ = env.swapRemove(name);
    }
    for ([_][]const u8{ "AGENT_BOARD", "AGENT_BOARD_DIR", "AGENT_PEER", "AGENT_SESSION_ID", "AGENT_SCRATCH", dispatch.admission_variable }) |name| _ = env.swapRemove(name);
    // Only a turn the collab host started is a member. An agent that a member
    // starts on its own is not, so it does not inherit who the member is.
    if (!env.swapRemove(collab_run.launch_variable)) {
        _ = env.swapRemove(collab_run.collab_variable);
        _ = env.swapRemove(collab_run.member_variable);
    }
    if (seat) |values| {
        inline for (comptime std.meta.fieldNames(SeatEnv)) |name| try env.put(name, @field(values, name));
    }
    const caller: ?[]const u8 = switch (transport) {
        .claude => "claude",
        .codex_exec => "codex",
        .agy => "antigravity",
        .codex_app_server, .pi => null,
    };
    if (caller) |name| {
        try env.put("AXOLOTL_CALLER", name);
        try env.put("AXOLOTL_SESSION", session_id);
    } else {
        for ([_][]const u8{
            "AXOLOTL_CALLER",         "AXOLOTL_SESSION", "CLAUDECODE",
            "CLAUDE_CODE_SESSION_ID", "CODEX_THREAD_ID", "ANTIGRAVITY_AGENT",
        }) |name| _ = env.swapRemove(name);
    }
    return env;
}

test "collab member identity is consumed before a nested turn" {
    const testing = std.testing;
    var launch: std.process.Environ.Map = .init(testing.allocator);
    defer launch.deinit();
    try launch.put(collab_run.launch_variable, "1");
    try launch.put(collab_run.collab_variable, "/state/zig/collabs/notes");
    try launch.put(collab_run.member_variable, "writer");

    var member = try childEnv(testing.allocator, &launch, null, .codex_exec, "session_member");
    defer member.deinit();
    try testing.expectEqual(null, member.get(collab_run.launch_variable));
    try testing.expectEqualStrings("/state/zig/collabs/notes", member.get(collab_run.collab_variable).?);
    try testing.expectEqualStrings("writer", member.get(collab_run.member_variable).?);
    try testing.expectEqualStrings("session_member", member.get("AXOLOTL_SESSION").?);

    var nested = try childEnv(testing.allocator, &member, null, .codex_exec, "session_nested");
    defer nested.deinit();
    try testing.expectEqual(null, nested.get(collab_run.collab_variable));
    try testing.expectEqual(null, nested.get(collab_run.member_variable));
    try testing.expectEqualStrings("codex", nested.get("AXOLOTL_CALLER").?);
    try testing.expectEqualStrings("session_nested", nested.get("AXOLOTL_SESSION").?);
}

/// Published for `handleSignal` while `Signals` is installed.
var active_cancel: std.atomic.Value(?*const agent.Cancel) = .init(null);

/// Async-signal-safe: only an atomic load and `Cancel.trigger`.
fn handleSignal(_: std.posix.SIG) callconv(.c) void {
    if (active_cancel.load(.acquire)) |cancel| cancel.trigger();
}

/// Wires SIGINT, SIGTERM and non-ignored SIGHUP to a `Cancel`. Keep it in place while installed.
pub const Signals = struct {
    cancel: agent.Cancel = undefined,
    old_int: std.posix.Sigaction = undefined,
    old_term: std.posix.Sigaction = undefined,
    old_hup: std.posix.Sigaction = undefined,
    hup_installed: bool = false,

    pub fn install(self: *Signals) !void {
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
    pub fn restore(self: *Signals) void {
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

pub fn stateRoot(init: std.process.Init, state_dir: ?[]const u8) ![]const u8 {
    const arena = init.arena.allocator();
    const requested = state_dir orelse Config.nonempty(init.environ_map.get("AGENT_STATE_DIR")) orelse
        try std.fs.path.join(arena, &.{ Config.nonempty(init.environ_map.get("HOME")) orelse return error.MissingHome, ".agent" });
    if (requested.len == 0) return error.InvalidStateDir;
    return resolvePath(init.io, arena, requested);
}

pub fn configFile(init: std.process.Init, diagnostic: *?[]const u8) !Config.File {
    const home = Config.nonempty(init.environ_map.get("HOME")) orelse return error.MissingHome;
    return .init(home, init.arena.allocator(), diagnostic);
}

pub fn openBoard(init: std.process.Init, state: []const u8, requested: ?[]const u8, diagnostic: *?[]const u8) !agent.Board.Board {
    const arena = init.arena.allocator();
    const name = requested orelse name: {
        const inherited = Config.nonempty(init.environ_map.get("AGENT_BOARD")) orelse
            return fail(arena, diagnostic, error.MissingBoard, "Name a board with --board NAME, or set AGENT_BOARD.", .{});
        break :name try boardName(arena, "AGENT_BOARD", inherited, diagnostic);
    };
    return .init(try std.fs.path.join(arena, &.{ state, "zig/boards" }), name);
}

pub fn discardSessionDir(io: Io, root: []const u8, session_id: []const u8) void {
    const protection = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(protection);
    const sessions = Io.Dir.cwd().openDir(io, root, .{ .follow_symlinks = false }) catch return;
    defer sessions.close(io);
    sessions.deleteTree(io, session_id) catch {};
}

pub fn stateCommand(init: std.process.Init, state: []const u8, exe: []const u8) ![]const u8 {
    const arena = init.arena.allocator();
    if (init.environ_map.get("HOME")) |home| {
        if (eql(u8, state, try std.fs.path.join(arena, &.{ home, ".agent" }))) return exe;
    }
    return std.mem.concat(arena, u8, &.{ try plugin.statePrefix(arena, state), exe });
}

pub fn invokedPath(init: std.process.Init) ![]const u8 {
    const arena = init.arena.allocator();
    const absolute = try std.process.executablePathAlloc(init.io, arena);
    const argv = try init.minimal.args.toSlice(arena);
    // Keep an explicitly invoked symlink in examples when it resolves to us.
    if (argv.len == 0 or std.mem.indexOfScalar(u8, argv[0], '/') == null) return absolute;
    const candidate = try std.fs.path.resolveAlloc(arena, &.{ try canonicalDir(init.io, arena, "."), argv[0] });
    const real = Io.Dir.cwd().realPathFileAlloc(init.io, candidate, arena) catch return absolute;
    return if (eql(u8, real, absolute)) candidate else absolute;
}

pub fn invokedCommand(init: std.process.Init) ![]const u8 {
    const arena = init.arena.allocator();
    const argv = try init.minimal.args.toSlice(arena);
    if (argv.len > 0 and std.mem.findScalar(u8, argv[0], '/') == null) return formatShellArg(arena, argv[0]);
    const path = try invokedPath(init);
    const bin = try collapseHome(arena, path, init.environ_map.get("HOME"));
    const display = try formatShellArg(arena, bin);
    return if (eql(u8, display, bin)) display else try formatShellArg(arena, path);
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
