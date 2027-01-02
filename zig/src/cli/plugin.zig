//! We own a small local marketplace. Only the upstream CLI installs plugins.
//! Trust is a separate user decision and cannot be inferred from installation.
const std = @import("std");
const agent = @import("agent");
const Io = std.Io;
const Text = []const u8;
pub const Target = enum { codex, claude, agy };
const plugin_name = "agent-harness";
const market = "agent-harness-local";
const selector = plugin_name ++ "@" ++ market;
const marketplace =
    \\{"name":"agent-harness-local","plugins":[{"name":"agent-harness","source":{"source":"local","path":"./plugins/agent-harness"},"policy":{"installation":"AVAILABLE","authentication":"ON_INSTALL"},"category":"Productivity"}]}
;
const claude_marketplace =
    \\{"name":"agent-harness-local","owner":{"name":"Agent Harness"},"metadata":{"description":"Agent Harness session presence and collab messages."},"plugins":[{"name":"agent-harness","source":"./plugins/agent-harness"}]}
;
const claude_manifest =
    \\{"name":"agent-harness","version":"0.1.0","author":{"name":"Agent Harness"},"description":"Agent Harness session presence and collab messages","network":{"hosts":[]}}
;
const manifest =
    \\{"name":"agent-harness","version":"0.1.0","description":"Agent Harness session presence and collab messages","interface":{"displayName":"Agent Harness"}}
;

fn directHookCommand(init: std.process.Init, state: Text, target: Target) !Text {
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
    return std.fmt.allocPrint(arena, "{s}'{s}' plugin hook {t}", .{ prefix, try quote(arena, exe), target });
}

// Providers start hooks outside the installer's environment. Pin both the
// report destination and the board commands offered back to that session.
pub fn statePrefix(arena: std.mem.Allocator, state: Text) !Text {
    return std.fmt.allocPrint(arena, "AGENT_STATE_DIR='{s}' ", .{try quote(arena, state)});
}

fn quote(arena: std.mem.Allocator, value: Text) !Text {
    return std.mem.replaceOwned(u8, arena, value, "'", "'\\''");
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
    const Handler = struct {
        matcher: ?Text = null,
        hooks: [1]struct { type: Text = "command", command: Text },
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const Events = struct {
        SessionStart: [1]Handler,
        UserPromptSubmit: [1]Handler,
        PostToolUse: [1]Handler,
        Stop: [1]Handler,
        Interrupt: ?[1]Handler = null,
        SessionEnd: [1]Handler,
        pub const json_schema = .{ .require_nullable_fields = false };
    };
    const Hooks = struct { hooks: Events };
    const command = if (target == .codex) command: {
        // Codex approves the declaration and every byte in the bundle.
        // Keep the invocation fixed and repair the binary path outside it.
        const arena = init.arena.allocator();
        const executable = try std.process.executablePathAlloc(init.io, arena);
        const launcher = try std.fs.path.join(arena, &.{ root, "hook-launcher.sh" });
        _ = try publish(init, root, "./hook-launcher.sh", try std.fmt.allocPrint(arena, "exec '{s}' \"$@\"\n", .{try quote(arena, executable)}));
        break :command try std.fmt.allocPrint(arena, "{s}sh '{s}' plugin hook codex", .{
            try statePrefix(arena, state), try quote(arena, launcher),
        });
    } else try directHookCommand(init, state, target);
    const handler = [1]Handler{.{ .hooks = .{.{ .command = command }} }};
    const hooks = Hooks{ .hooks = .{
        .SessionStart = handler,
        .UserPromptSubmit = handler,
        .PostToolUse = handler,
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
        .codex => try publish(init, root, "plugins/agent-harness/.codex-plugin/plugin.json", manifest),
        .claude => try publish(init, root, "plugins/agent-harness/.claude-plugin/plugin.json", claude_manifest),
        .agy => unreachable,
    };
    const c = try publish(init, root, "plugins/agent-harness/hooks/hooks.json", json.written());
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

const Trust = enum { unknown, untrusted, modified, trusted, managed, incomplete, disabled, feature_disabled };
const Hook = struct {
    pluginId: ?Text = null,
    eventName: Text,
    enabled: bool,
    trustStatus: Text,
};

fn summarize(hooks: []const Hook) Trust {
    const Event = enum { sessionStart, userPromptSubmit, postToolUse, stop, interrupt, sessionEnd };
    var found: std.EnumSet(Event) = .empty;
    var trust: std.EnumSet(Trust) = .empty;
    for (hooks) |hook| {
        if (!std.mem.eql(u8, hook.pluginId orelse continue, selector)) continue;
        if (std.meta.stringToEnum(Event, hook.eventName)) |event| found.insert(event);
        if (!hook.enabled) return .disabled;
        trust.insert(std.meta.stringToEnum(Trust, hook.trustStatus) orelse .unknown);
    }
    if (trust.count() == 0) return .unknown;
    if (found.count() != std.meta.fieldNames(Event).len) return .incomplete;
    for ([_]Trust{ .modified, .untrusted, .unknown, .trusted, .managed }) |status| {
        if (trust.contains(status)) return status;
    }
    return .unknown;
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

fn query(init: std.process.Init, target: Target, id: Text, diagnostic: *?Text) !?Installed {
    if (target == .agy) {
        const Entry = struct { name: Text, enabled: bool, path: Text };
        const raw = try native(init, &.{ "agy", "plugin", "list", "--json" }, diagnostic);
        const list = try std.json.parseFromSliceLeaky([]const Entry, init.arena.allocator(), raw, .{ .ignore_unknown_fields = true });
        for (list) |item| if (std.mem.eql(u8, item.name, id)) return .{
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
        for (list) |item| if (std.mem.eql(u8, item.id, id)) return .{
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
    for (list.installed) |p| if (p.installed and std.mem.eql(u8, p.pluginId, id)) return .{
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
    const root = try std.fs.path.join(arena, &.{ state, "zig", plugin_name });
    const agy_manifest =
        \\{"name":"agent-harness","author":"Agent Harness","version":"0.1.0"}
    ;
    const Handler = struct { type: Text = "command", command: Text };
    const Hooks = struct { @"agent-harness": struct { SessionStart: [1]Handler, PreInvocation: [1]Handler, Stop: [1]Handler } };
    const action = [1]Handler{.{ .command = try directHookCommand(init, state, .agy) }};
    var json: Io.Writer.Allocating = .init(arena);
    try agent.codec.Json(Hooks).encode(&json.writer, .{ .@"agent-harness" = .{ .SessionStart = action, .PreInvocation = action, .Stop = action } });
    if (current) |installed| {
        const dir = try Io.Dir.cwd().openDir(init.io, installed.source orelse return error.PluginMissing, .{});
        defer dir.close(init.io);
        const old = try dir.readFileAlloc(init.io, "plugin.json", arena, .limited(65536));
        if (!std.mem.eql(u8, old, agy_manifest)) {
            diagnostic.* = "Another plugin owns " ++ plugin_name ++ ". Check agy plugin list --json.";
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

fn installPlugin(init: std.process.Init, target: Target, state: Text, current: ?Installed, diagnostic: *?Text) !void {
    if (target == .agy) return installAgy(init, state, current, diagnostic);
    const arena = init.arena.allocator();
    const root = try std.fs.path.join(arena, &.{ state, if (target == .codex) "zig/codex-marketplace" else "zig/claude-marketplace" });
    if (current) |p| {
        const path = p.source orelse "";
        if (!std.mem.eql(u8, path, try std.fs.path.join(arena, &.{ root, "plugins", plugin_name }))) {
            diagnostic.* = "A different marketplace owns " ++ selector ++ ". Check the provider marketplace list before installing.";
            return error.MarketplaceConflict;
        }
    }
    const changed = try package(init, root, state, target);
    switch (target) {
        .codex => {
            // Publishing the source and refreshing Codex's copy are separate.
            // Keep the retry marker until Codex reports the installation.
            const pending = try std.fs.path.join(arena, &.{ root, ".install-pending" });
            if (changed or current == null) _ = try publish(init, root, "./.install-pending", "");
            Io.Dir.cwd().access(init.io, pending, .{}) catch |err| switch (err) {
                error.FileNotFound => return,
                else => return err,
            };
            _ = try native(init, &.{ "codex", "plugin", "marketplace", "add", root, "--json" }, diagnostic);
            _ = try native(init, &.{ "codex", "plugin", "add", selector, "--json" }, diagnostic);
            if (try query(init, .codex, selector, diagnostic) == null) {
                diagnostic.* = "Codex did not list Agent Harness after installation. Check codex plugin list --json.";
                return error.PluginMissing;
            }
            try Io.Dir.cwd().deleteFile(init.io, pending);
        },
        .claude => if (current == null) try installClaude(init, root, diagnostic),
        .agy => unreachable,
    }
}

const Inspection = struct {
    installed: ?Installed,
    trust: Trust,

    fn fix(self: Inspection, arena: std.mem.Allocator, target: Target, exe: Text) !?Text {
        const current = self.installed orelse return try std.fmt.allocPrint(arena, "Run `{s} plugin install {t}` to install Agent Harness.", .{ exe, target });
        if (!current.enabled or self.trust == .disabled) return switch (target) {
            .claude => "Run claude plugin enable " ++ selector ++ ".",
            .codex => if (!current.enabled) "In Codex, open /plugins, select Agent Harness, and enable it." else "In Codex, open /hooks, select each disabled Agent Harness hook, and press Space.",
            .agy => "Run agy plugin enable " ++ plugin_name ++ ".",
        };
        return switch (target) {
            .claude, .agy => null,
            .codex => switch (self.trust) {
                .trusted, .managed => null,
                .feature_disabled => "Run `codex features enable hooks`, then run /hooks in interactive Codex and approve any Agent Harness hooks that need approval.",
                .incomplete => try std.fmt.allocPrint(arena, "Run `codex plugin remove " ++ selector ++ "`, then `{s} plugin install codex` and approve the hooks in Codex /hooks.", .{exe}),
                else => "In interactive Codex here, run /hooks, select each Agent Harness hook that needs approval, and press t.",
            },
        };
    }
};

fn codexHooksDisabled(init: std.process.Init) !bool {
    const result = try std.process.run(init.arena.allocator(), init.io, .{ .argv = &.{ "codex", "features", "list" } });
    if (result.term != .exited or result.term.exited != 0) return false;
    var lines = std.mem.splitScalar(u8, result.stdout, '\n');
    while (lines.next()) |line| {
        var columns = std.mem.tokenizeAny(u8, line, " \t\r");
        if (!std.mem.eql(u8, columns.next() orelse continue, "hooks")) continue;
        return std.mem.endsWith(u8, std.mem.trimEnd(u8, line, " \t\r"), " false");
    }
    return false;
}

fn inspect(init: std.process.Init, target: Target, diagnostic: *?Text) !Inspection {
    const current = try query(init, target, if (target == .agy) plugin_name else selector, diagnostic);
    var trust: Trust = if (target == .codex and current != null and current.?.enabled) hookTrust(init) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => .unknown,
    } else .unknown;
    if (target == .codex and current != null and current.?.enabled and trust == .unknown) {
        if (codexHooksDisabled(init) catch |err| switch (err) {
            error.Canceled, error.OutOfMemory => return err,
            else => false,
        }) trust = .feature_disabled;
    }
    return .{ .installed = current, .trust = trust };
}

/// Check the active provider home before starting any collab member turns.
/// A non-null result is the fix to show the caller.
pub fn readiness(init: std.process.Init, target: Target, exe: Text) !?Text {
    var diagnostic: ?Text = null;
    const current = inspect(init, target, &diagnostic) catch |err| switch (err) {
        error.Canceled, error.OutOfMemory => return err,
        else => return diagnostic orelse try std.fmt.allocPrint(init.arena.allocator(), "Run `{s} plugin status {t}` to check the Agent Harness installation.", .{ exe, target }),
    };
    return current.fix(init.arena.allocator(), target, exe);
}

pub fn run(init: std.process.Init, target: Target, state: Text, exe: Text, install: bool, last_report_ms: ?i64, writer: *Io.Writer, diagnostic: *?Text) !bool {
    const arena = init.arena.allocator();
    var result = try inspect(init, target, diagnostic);
    if (install) {
        try installPlugin(init, target, state, result.installed, diagnostic);
        result = try inspect(init, target, diagnostic);
        if (result.installed == null) {
            diagnostic.* = "The provider did not list Agent Harness after installation. Check the native plugin list.";
            return error.PluginMissing;
        }
    }
    const current = result.installed;
    const fix = try result.fix(arena, target, exe);
    const Result = struct { plugin: Text = "Agent Harness", installed: bool, enabled: bool, source: ?Text, state: Text, trust: Trust, last_report_ms: ?i64, help: ?Text };
    try @import("output.zig").toonLine(writer, Result{
        .installed = current != null,
        .enabled = if (current) |p| p.enabled else false,
        .source = if (current) |p| p.source else null,
        .state = state,
        .trust = result.trust,
        .last_report_ms = last_report_ms,
        .help = fix,
    });
    return install or fix == null;
}

test "hook status is scoped to this plugin and requires every lifecycle event" {
    const t = std.testing;
    const names = [_]Text{ "sessionStart", "userPromptSubmit", "postToolUse", "stop", "interrupt", "sessionEnd", "stop" };
    var hooks: [names.len]Hook = undefined;
    for (&hooks, names) |*hook, name| {
        hook.* = .{ .eventName = name, .enabled = true, .trustStatus = "trusted", .pluginId = selector };
    }
    hooks[6].pluginId = "unrelated";
    hooks[6].enabled = false;
    try t.expectEqual(Trust.trusted, summarize(&hooks));
    try t.expectEqual(Trust.incomplete, summarize(hooks[0..5]));
    hooks[3].trustStatus = "modified";
    try t.expectEqual(Trust.modified, summarize(&hooks));
    hooks[3].trustStatus = "managed";
    try t.expectEqual(Trust.trusted, summarize(&hooks));
    hooks[3].enabled = false;
    try t.expectEqual(Trust.disabled, summarize(&hooks));
}
