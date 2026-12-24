//! We own a small local marketplace. Only the upstream CLI installs plugins.
//! Trust is a separate user decision and cannot be inferred from installation.
const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Text = []const u8;
pub const Target = enum { codex, claude, agy };
const agy_name = "agent-harness-presence";
const market = "agent-harness-local";
const selector = "presence@" ++ market;
const marketplace =
    \\{"name":"agent-harness-local","plugins":[{"name":"presence","source":{"source":"local","path":"./plugins/presence"},"policy":{"installation":"AVAILABLE","authentication":"ON_INSTALL"},"category":"Productivity"}]}
;
const claude_marketplace =
    \\{"name":"agent-harness-local","owner":{"name":"Agent Harness"},"metadata":{"description":"Local session presence and worktree board mail."},"plugins":[{"name":"presence","source":"./plugins/presence"}]}
;
const claude_manifest =
    \\{"name":"presence","version":"0.1.0","author":{"name":"Agent Harness"},"description":"Worktree sessions and board mail from Agent Harness","network":{"hosts":[]}}
;
const manifest =
    \\{"name":"presence","version":"0.1.0","description":"Worktree sessions and board mail from Agent Harness"}
;

fn hookCommand(init: std.process.Init, state: Text, target: Target) !Text {
    const arena = init.arena.allocator();
    const exe = try std.process.executablePathAlloc(init.io, arena);
    const prefix = try statePrefix(arena, state);
    var paths = std.mem.splitScalar(u8, init.environ_map.get("PATH") orelse "", ':');
    while (paths.next()) |path| {
        const candidate = try std.fs.path.join(arena, &.{ path, "agent" });
        Io.Dir.cwd().access(init.io, candidate, .{ .execute = true }) catch continue;
        const real = Io.Dir.cwd().realPathFileAlloc(init.io, candidate, arena) catch break;
        if (std.mem.eql(u8, real, exe)) return std.fmt.allocPrint(arena, "{s}agent plugin hook {t}", .{ prefix, target });
        break;
    }
    return std.fmt.allocPrint(arena, "{s}'{s}' plugin hook {t}", .{ prefix, try std.mem.replaceOwned(u8, arena, exe, "'", "'\\''"), target });
}

// Providers start hooks outside the installer's environment. Pin both the
// report destination and the board commands offered back to that session.
pub fn statePrefix(arena: std.mem.Allocator, state: Text) !Text {
    return std.fmt.allocPrint(arena, "AGENT_STATE_DIR='{s}' ", .{try std.mem.replaceOwned(u8, arena, state, "'", "'\\''")});
}

fn publish(init: std.process.Init, root: Text, relative: Text, bytes: Text) !bool {
    const arena = init.arena.allocator();
    const parent = try std.fs.path.join(arena, &.{ root, std.fs.path.dirname(relative).? });
    const dir = try Io.Dir.cwd().createDirPathOpen(init.io, parent, .{ .permissions = .fromMode(0o700) });
    defer dir.close(init.io);
    const name = std.fs.path.basename(relative);
    if (dir.readFileAlloc(init.io, name, arena, .unlimited)) |old| {
        if (std.mem.eql(u8, bytes, old)) return false;
    } else |err| if (err != error.FileNotFound) return err;
    var file = try dir.createFileAtomic(init.io, name, .{ .replace = true, .permissions = .fromMode(0o600) });
    defer file.deinit(init.io);
    try file.file.writeStreamingAll(init.io, bytes);
    try file.replace(init.io);
    return true;
}

fn package(init: std.process.Init, root: Text, state: Text, target: Target) !bool {
    const Handler = struct { hooks: [1]struct { type: Text = "command", command: Text } };
    const Events = struct {
        SessionStart: [1]Handler,
        UserPromptSubmit: [1]Handler,
        Stop: [1]Handler,
        Interrupt: ?[1]Handler = null,
        SessionEnd: [1]Handler,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const Hooks = struct { hooks: Events };
    const handler = [1]Handler{.{ .hooks = .{.{ .command = try hookCommand(init, state, target) }} }};
    const hooks = Hooks{ .hooks = .{
        .SessionStart = handler,
        .UserPromptSubmit = handler,
        .Stop = handler,
        .Interrupt = if (target == .codex) handler else null,
        .SessionEnd = handler,
    } };
    var json: Io.Writer.Allocating = .init(init.arena.allocator());
    try agent.codec.Json(Hooks).encode(&json.writer, hooks);
    const a = switch (target) {
        .codex => try publish(init, root, ".agents/plugins/marketplace.json", marketplace),
        .claude => try publish(init, root, ".claude-plugin/marketplace.json", claude_marketplace),
        .agy => unreachable,
    };
    const b = switch (target) {
        .codex => try publish(init, root, "plugins/presence/.codex-plugin/plugin.json", manifest),
        .claude => try publish(init, root, "plugins/presence/.claude-plugin/plugin.json", claude_manifest),
        .agy => unreachable,
    };
    const c = try publish(init, root, "plugins/presence/hooks/hooks.json", json.written());
    return a or b or c;
}

fn native(init: std.process.Init, argv: []const Text, diagnostic: *?Text) !Text {
    const r = std.process.run(init.arena.allocator(), init.io, .{ .argv = argv }) catch |err| {
        diagnostic.* = try std.fmt.allocPrint(init.arena.allocator(), "Cannot run {s}. Check {s} plugin --help and PATH.", .{ argv[0], argv[0] });
        return err;
    };
    if (r.term != .exited or r.term.exited != 0) {
        diagnostic.* = if (std.mem.eql(u8, argv[0], "agy"))
            "Antigravity plugin command failed. Check agy plugin list --json and agy plugin validate."
        else if (std.mem.eql(u8, argv[0], "claude"))
            "Claude Code plugin command failed. Check claude plugin --help, marketplace ownership and any required approvals."
        else switch (argv[2][0]) {
            'l' => "Cannot query installed plugins. Check codex plugin list --json and upgrade Codex if unsupported.",
            'm' => "Codex refused the local marketplace. Check codex plugin marketplace list and your Codex installation policy.",
            else => "Codex refused installation. Check codex plugin add " ++ selector ++ " and your Codex installation policy.",
        };
        return error.PluginCommandFailed;
    }
    return r.stdout;
}

const Installed = struct { enabled: bool, source: ?Text };

const CodexEntry = struct {
    pluginId: Text,
    installed: bool,
    enabled: bool,
    source: ?struct { path: ?Text = null } = null,
};

const Trust = enum { unknown, untrusted, modified, trusted, managed, mixed, incomplete, disabled };
const Hook = struct {
    pluginId: ?Text = null,
    eventName: Text,
    enabled: bool,
    trustStatus: Text,
};

fn summarize(hooks: []const Hook) Trust {
    const Event = enum { sessionStart, userPromptSubmit, stop, interrupt, sessionEnd };
    var found: std.EnumSet(Event) = .empty;
    var trust: ?Trust = null;
    for (hooks) |hook| {
        if (!std.mem.eql(u8, hook.pluginId orelse continue, selector)) continue;
        const event = std.meta.stringToEnum(Event, hook.eventName) orelse continue;
        found.insert(event);
        if (!hook.enabled) return .disabled;
        const current = std.meta.stringToEnum(Trust, hook.trustStatus) orelse .unknown;
        trust = if (trust == null or trust == current) current else .mixed;
    }
    if (trust == null) return .unknown;
    return if (found.count() == std.meta.fieldNames(Event).len) trust.? else .incomplete;
}

// "plugin list" only reports the package. Ask the same Codex profile about
// hook trust in this cwd. This private stdio child never opens a thread.
fn hookTrust(init: std.process.Init) !Trust {
    const arena = init.arena.allocator();
    var child = try std.process.spawn(init.io, .{
        .argv = &.{ "codex", "app-server", "--listen", "stdio://" },
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer child.kill(init.io);
    try child.stdin.?.writeStreamingAll(init.io,
        \\{"method":"initialize","id":1,"params":{"clientInfo":{"name":"agent-harness","version":"dev"}}}
        \\{"method":"initialized"}
        \\{"method":"hooks/list","id":2,"params":{"cwds":[]}}
        \\
    );
    const Reply = struct {
        id: ?u64 = null,
        result: ?struct { data: []const struct { hooks: []const Hook } = &.{} } = null,
    };
    var buf: [4096]u8 = undefined;
    var reader = child.stdout.?.readerStreaming(init.io, &buf);
    while (true) {
        var line: Io.Writer.Allocating = .init(arena);
        _ = try reader.interface.streamDelimiter(&line.writer, '\n');
        reader.interface.toss(1);
        const reply = try std.json.parseFromSliceLeaky(Reply, arena, line.written(), .{ .ignore_unknown_fields = true });
        if (reply.id != 2) continue;
        const result = reply.result orelse return .unknown;
        return if (result.data.len == 1) summarize(result.data[0].hooks) else .unknown;
    }
}

fn query(init: std.process.Init, target: Target, diagnostic: *?Text) !?Installed {
    if (target == .agy) {
        const Entry = struct { name: Text, enabled: bool, path: Text };
        const raw = try native(init, &.{ "agy", "plugin", "list", "--json" }, diagnostic);
        const list = try std.json.parseFromSliceLeaky([]const Entry, init.arena.allocator(), raw, .{ .ignore_unknown_fields = true });
        for (list) |item| if (std.mem.eql(u8, item.name, agy_name)) return .{
            .enabled = item.enabled,
            .source = item.path,
        };
        return null;
    }
    if (target == .claude) {
        const Entry = struct { id: Text, enabled: bool, readFromFolder: ?Text = null };
        const raw = try native(init, &.{ "claude", "plugin", "list", "--json" }, diagnostic);
        const list = std.json.parseFromSliceLeaky([]const Entry, init.arena.allocator(), raw, .{ .ignore_unknown_fields = true }) catch |err| {
            diagnostic.* = "Unrecognized Claude Code plugin list. Check claude plugin list --json.";
            return err;
        };
        for (list) |item| if (std.mem.eql(u8, item.id, selector)) return .{
            .enabled = item.enabled,
            .source = item.readFromFolder,
        };
        return null;
    }
    const bytes = try native(init, &.{ "codex", "plugin", "list", "--marketplace", market, "--json" }, diagnostic);
    const list = std.json.parseFromSliceLeaky(struct { installed: []const CodexEntry }, init.arena.allocator(), bytes, .{ .ignore_unknown_fields = true }) catch |err| {
        diagnostic.* = "Unrecognized Codex plugin list. Check codex plugin list --json.";
        return err;
    };
    for (list.installed) |p| if (p.installed and std.mem.eql(u8, p.pluginId, selector)) return .{
        .enabled = p.enabled,
        .source = if (p.source) |source| source.path else null,
    };
    return null;
}

// Claude reads a directory marketplace in place. It can already be
// registered if the previous invocation stopped before plugin install.
fn installClaude(init: std.process.Init, root: Text, diagnostic: *?Text) !void {
    const Entry = struct { name: Text, path: ?Text = null };
    const raw = try native(init, &.{ "claude", "plugin", "marketplace", "list", "--json" }, diagnostic);
    const entries = try std.json.parseFromSliceLeaky([]const Entry, init.arena.allocator(), raw, .{ .ignore_unknown_fields = true });
    for (entries) |entry| {
        if (!std.mem.eql(u8, entry.name, market)) continue;
        if (!std.mem.eql(u8, entry.path orelse "", root)) {
            diagnostic.* = "Another marketplace uses " ++ market ++ ". Check claude plugin marketplace list --json.";
            return error.MarketplaceConflict;
        }
        break;
    } else {
        _ = try native(init, &.{ "claude", "plugin", "marketplace", "add", root, "--json" }, diagnostic);
    }
    _ = try native(init, &.{ "claude", "plugin", "install", selector, "--json" }, diagnostic);
}

// Antigravity copies a native plugin directory. Compare its installed
// files so an interrupted install can be repaired without a second marker.
fn installAgy(init: std.process.Init, state: Text, current: ?Installed, diagnostic: *?Text) !void {
    const arena = init.arena.allocator();
    const root = try std.fs.path.join(arena, &.{ state, "zig", agy_name });
    const agy_manifest =
        \\{"name":"agent-harness-presence","author":"Agent Harness","version":"0.1.0"}
    ;
    const Handler = struct { type: Text = "command", command: Text };
    const Hooks = struct { presence: struct { SessionStart: [1]Handler, PreInvocation: [1]Handler, Stop: [1]Handler } };
    const action = [1]Handler{.{ .command = try hookCommand(init, state, .agy) }};
    var json: Io.Writer.Allocating = .init(arena);
    try agent.codec.Json(Hooks).encode(&json.writer, .{ .presence = .{ .SessionStart = action, .PreInvocation = action, .Stop = action } });
    if (current) |installed| {
        const dir = try Io.Dir.cwd().openDir(init.io, installed.source orelse return error.PluginMissing, .{});
        defer dir.close(init.io);
        const old = try dir.readFileAlloc(init.io, "plugin.json", arena, .limited(65536));
        if (!std.mem.eql(u8, old, agy_manifest)) {
            diagnostic.* = "Another plugin owns " ++ agy_name ++ ". Check agy plugin list --json.";
            return error.MarketplaceConflict;
        }
        const existing = dir.readFileAlloc(init.io, "hooks.json", arena, .limited(65536)) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        if (std.mem.eql(u8, existing, json.written())) return;
    }
    _ = try publish(init, root, "./plugin.json", agy_manifest);
    _ = try publish(init, root, "./hooks.json", json.written());
    _ = try native(init, &.{ "agy", "plugin", "install", root }, diagnostic);
}

pub fn run(init: std.process.Init, target: Target, state: Text, exe: Text, install: bool, last_report_ms: ?i64, diagnostic: *?Text) !void {
    const arena = init.arena.allocator();
    var current = try query(init, target, diagnostic);
    if (install and target == .agy) {
        try installAgy(init, state, current, diagnostic);
        current = try query(init, target, diagnostic);
        if (current == null) {
            diagnostic.* = "Antigravity did not list " ++ agy_name ++ ". Check agy plugin list --json.";
            return error.PluginMissing;
        }
    } else if (install) {
        const root = try std.fs.path.join(arena, &.{ state, if (target == .codex) "zig/codex-marketplace" else "zig/claude-marketplace" });
        if (current) |p| {
            const path = p.source orelse "";
            if (!std.mem.eql(u8, path, try std.fs.path.join(arena, &.{ root, "plugins/presence" }))) {
                diagnostic.* = "A different marketplace owns " ++ selector ++ ". Check the provider marketplace list before installing.";
                return error.MarketplaceConflict;
            }
        }
        const changed = try package(init, root, state, target);
        // Local publication can succeed even if Codex fails to refresh its
        // copy. Leave the marker until the native install has been confirmed.
        const pending = try std.fs.path.join(arena, &.{ root, ".install-pending" });
        if (changed or current == null) _ = try publish(init, root, "./.install-pending", "");
        const retry = if (Io.Dir.cwd().access(init.io, pending, .{})) true else |err| switch (err) {
            error.FileNotFound => false,
            else => return err,
        };
        if (retry) {
            switch (target) {
                .codex => {
                    _ = try native(init, &.{ "codex", "plugin", "marketplace", "add", root, "--json" }, diagnostic);
                    _ = try native(init, &.{ "codex", "plugin", "add", selector, "--json" }, diagnostic);
                },
                .claude => if (current == null) try installClaude(init, root, diagnostic),
                .agy => unreachable,
            }
            current = try query(init, target, diagnostic);
            if (current == null) {
                diagnostic.* = "The provider did not list " ++ selector ++ " after installation. Check the native plugin list.";
                return error.PluginMissing;
            }
            try Io.Dir.cwd().deleteFile(init.io, pending);
        }
    }
    const Result = struct { plugin: Text = selector, installed: bool, enabled: bool, source: ?Text, state: Text, trust: Trust, last_report_ms: ?i64, help: Text };
    var buf: [2048]u8 = undefined;
    var out = Io.File.stdout().writerStreaming(init.io, &buf);
    const enabled = if (current) |p| p.enabled else false;
    const trust: Trust = if (target == .codex and enabled) hookTrust(init) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => .unknown,
    } else .unknown;
    const help: Text = if (current == null)
        try std.fmt.allocPrint(arena, "{s} plugin install {t}", .{ exe, target })
    else if (!enabled)
        "Enable the presence plugin in the provider."
    else switch (target) {
        .claude => "Review the presence plugin in Claude Code and start a new session. Last report tracks hooks only.",
        .agy => "Review the presence plugin in Antigravity and start a new session. Last report is historical.",
        .codex => switch (trust) {
            .trusted, .managed => if (last_report_ms == null)
                try std.fmt.allocPrint(arena, "Start a new Codex desktop chat here, then run {s} plugin status codex and check last_report_ms.", .{exe})
            else
                try std.fmt.allocPrint(arena, "Last report is historical. Run {s} here for current activity.", .{exe}),
            else => "Review hooks in Codex Settings > Hooks or /hooks, then start a new session. Last report is historical.",
        },
    };
    try agent.codec.Toon(Result).encodeWithOptions(&out.interface, .{
        .plugin = if (target == .agy) agy_name else selector,
        .installed = current != null,
        .enabled = enabled,
        .trust = trust,
        .state = state,
        .source = if (current) |p| p.source else null,
        .last_report_ms = last_report_ms,
        .help = help,
    }, .{ .absent_as_null = true });
    try out.interface.writeByte('\n');
    try out.interface.flush();
}

test "hook status is scoped to this plugin and requires every lifecycle event" {
    const t = std.testing;
    const names = [_]Text{ "sessionStart", "userPromptSubmit", "stop", "interrupt", "sessionEnd", "stop" };
    var hooks: [names.len]Hook = undefined;
    for (&hooks, names) |*hook, name| {
        hook.* = .{ .eventName = name, .enabled = true, .trustStatus = "trusted", .pluginId = selector };
    }
    hooks[5].pluginId = "unrelated";
    hooks[5].enabled = false;
    try t.expectEqual(Trust.trusted, summarize(&hooks));
    try t.expectEqual(Trust.incomplete, summarize(hooks[0..4]));
    hooks[3].trustStatus = "modified";
    try t.expectEqual(Trust.mixed, summarize(&hooks));
    hooks[3].enabled = false;
    try t.expectEqual(Trust.disabled, summarize(&hooks));
}
