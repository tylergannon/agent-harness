//! `agent collab`, for the session that starts a run, and a member's `agent`
//! and `agent say`.
//!
//! The commands are thin. They read the run's snapshot and stream, and to
//! change anything they leave a request for the host and print its reply.
//! Everything goes to stdout in TOON, errors included. A command returns its
//! exit status: 0, 1 for a failure, 2 for a mistake in the command.
const std = @import("std");
const agent = @import("agent");
const main_mod = @import("../main.zig");
const Config = @import("../config.zig");
const Catalog = @import("../catalog.zig");
const selection = @import("../selection.zig");
const output_mod = @import("../output.zig");
const plugin = @import("../plugin.zig");
const pb = @import("playbook.zig");
const run = @import("run.zig");
const host = @import("host.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
const Text = []const u8;
const Args = []const [:0]const u8;

test {
    _ = pb;
    _ = run;
    _ = host;
}

const session_forms = [_]Text{
    "agent collab                     shows the run of this directory",
    "agent collab start FILE          starts a run from a playbook and returns at once",
    "agent collab wait                returns when a step waits on you or the run ends",
    "agent collab say [--to NAME] MESSAGE tells the members of the current step",
    "agent collab done ['TEXT']       passes a step that waits on you",
    "agent collab not-yet 'REASON'    sends that step back to its workers",
    "agent collab stop                stops scheduling and asks active turns to exit",
    "agent collab COMMAND --help      explains one command",
};

const help_text =
    \\Run a playbook with a team of agents. A playbook is a JSON file with a goal,
    \\roles and ordered steps. Each step has workers, sometimes watchers, and one
    \\gate that decides when the step is done.
    \\
    \\  agent collab                     Show the run of this directory
    \\  agent collab start FILE          Start a run from a playbook. Returns at once
    \\  agent collab wait                Return when a step waits on you or the run ends
    \\  agent collab say [--to NAME] MESSAGE
    \\                                   Tell the members of the current step
    \\  agent collab done ['TEXT']       Pass a step that waits on you
    \\  agent collab not-yet 'REASON'    Send that step back to its workers
    \\  agent collab stop                Stop scheduling and ask active turns to exit
    \\
    \\From the directory where the team should work, run
    \\  agent collab start --help   Copy the JSON example and adapt its goal, roles and steps.
    \\  agent collab start FILE     Note the stream path. Follow the wait advice it prints.
    \\  agent collab wait           In a shell, wait here for your gate or the run's end.
    \\
    \\Workers do the work. Watchers flag problems. A model gate reads their
    \\reports and passes the step or sends it back. The starting session is the
    \\user. If the gate is "user", or a model gate asks for three revisions,
    \\read the work and answer with done or not-yet. Keep the reasons specific.
    \\
    \\Inside a member session, plain agent shows your role and step. Use
    \\agent say MESSAGE for the team or agent say --to NAME MESSAGE for a teammate.
    \\End the turn with your report.
    \\
    \\Everything is on stdout. Exit status: 0 success, 1 failure, 2 a mistake in
    \\the command.
    \\
;

const start_help =
    \\agent collab start FILE
    \\
    \\Start a run from the playbook in FILE, in this directory, and return at once
    \\with the picture. One run at a time per directory. The members work here.
    \\A playbook with a mistake is refused before any model is called.
    \\
++ pb.rules ++
    \\
    \\
    \\A whole playbook:
    \\
++ pb.example ++
    \\
    \\
    \\Each member provider needs a signed-in profile and an enabled Agent
    \\Harness plugin. For the example, run agent plugin status codex to check
    \\readiness. Its result tells you how to install or approve the hooks if
    \\needed. Use claude or agy in place of codex for members on those providers.
    \\
    \\Run agent collab start FILE, then follow the wait advice and stream path
    \\in its result. When the user gate is waiting, inspect the files and run
    \\agent collab done or agent collab not-yet 'REASON'.
    \\
;

/// The help for `start`, with the model names a member can run on here.
fn startHelp(init: std.process.Init) !Text {
    const arena = init.arena.allocator();
    const catalog = try Catalog.load(arena, init.gpa);
    var names: std.EnumArray(plugin.Target, Io.Writer.Allocating) = undefined;
    for (&names.values) |*list| list.* = .init(arena);
    for (catalog.families) |family| {
        const short = catalog.shorthand(family.name) orelse continue;
        const list = names.getPtr(switch (short.member.provider) {
            .claude => .claude,
            .codex => .codex,
            .agy => .agy,
            .@"codex-app-server", .pi => continue,
        });
        if (list.written().len != 0) try list.writer.writeAll(", ");
        try list.writer.writeAll(family.name);
    }
    return std.fmt.allocPrint(arena, "{s}\nModels: on Claude Code {s}; on Codex {s}; on Antigravity {s}.\n", .{
        start_help, names.getPtr(.claude).written(), names.getPtr(.codex).written(), names.getPtr(.agy).written(),
    });
}

const wait_help =
    \\agent collab wait
    \\
    \\Block until a step waits on this session or the run ends, then print the
    \\picture. Returns at once if that is already so. In an open Claude Code or
    \\Antigravity session, run it in the background: its exit wakes the session.
    \\An open Codex session is sent a message instead and needs no wait.
    \\
;

const say_help =
    \\agent collab say [--to NAME] MESSAGE
    \\
    \\Send the members of the current step a message. A working member gets it
    \\after its current command, marked "The user says:". A stopped member is
    \\woken with it. --to NAME reaches only that member. Plain text needs no
    \\quotes. Quote anything your shell would read, such as ( ) ; & ' or $, or
    \\pipe a long message in:
    \\
    \\  agent collab say the deadline moved to Friday
    \\  agent collab say --to writer 'Use the second example (the short one).'
    \\  cat notes.md | agent collab say
    \\
;

const done_help =
    \\agent collab done ['TEXT']
    \\
    \\Pass a step that waits on this session. The next step starts, or the run
    \\ends. TEXT is recorded as your reason. Read the workers' reports first, and
    \\ask your human in your own app if the step needs their word. When the step
    \\waits on you because its model gate keeps saying not yet, done overrules it.
    \\
    \\  agent collab done
    \\  agent collab done 'Read it and ran both examples.'
    \\
;

const not_yet_help =
    \\agent collab not-yet 'REASON'
    \\
    \\Send a step that waits on this session back to its workers. REASON is given
    \\to them word for word as their next instruction, so say exactly what is
    \\missing.
    \\
    \\  agent collab not-yet 'The second example prints 15, not 14. Fix it or the text.'
    \\  agent collab not-yet 'Add the missing test for an empty argument.'
    \\
;

const stop_help =
    \\agent collab stop
    \\
    \\Stop scheduling in this directory and ask active turns to exit. A failed
    \\stop lists the turn controllers whose provider cleanup could not be
    \\confirmed. The members' sessions are kept.
    \\
;

const member_say_help =
    \\agent say [--to NAME] MESSAGE
    \\
    \\Send your team a message. Who gets it follows from your role: a worker
    \\speaks to the rest of the step, a watcher to the workers while any is
    \\working and always to the gate. --to NAME reaches only that member.
    \\A working member gets it after its current command, marked with your
    \\name. A stopped one is woken with it. Plain text needs no quotes. Quote
    \\anything your shell would read, such as ( ) ; & ' or $, or pipe a long
    \\message in:
    \\
    \\  agent say the schema changed, reread types.zig
    \\  agent say --to tester 'Run it with --all (it exits 0 now).'
    \\  cat notes.md | agent say
    \\
    \\Plain `agent` shows where the run stands. Your result is never sent with a
    \\command: it is your last message when you stop.
    \\
;

const Mistake = struct { @"error": Text };
const Notice = struct { collab: Text };

const Out = struct {
    io: Io,
    arena: Allocator,

    fn raw(self: Out, text: Text) !void {
        var buffer: [4096]u8 = undefined;
        var stdout = Io.File.stdout().writerStreaming(self.io, &buffer);
        try stdout.interface.writeAll(text);
        try stdout.interface.flush();
    }

    fn doc(self: Out, value: anytype, help: []const Text) !void {
        try self.raw(try run.document(self.arena, value, help));
    }

    fn mistake(self: Out, forms: []const Text, comptime fmt: Text, args: anytype) !u8 {
        try self.doc(Mistake{ .@"error" = try std.fmt.allocPrint(self.arena, fmt, args) }, forms);
        return 2;
    }

    fn failure(self: Out, help: []const Text, comptime fmt: Text, args: anytype) !u8 {
        try self.doc(Mistake{ .@"error" = try std.fmt.allocPrint(self.arena, fmt, args) }, help);
        return 1;
    }

    fn notice(self: Out, help: []const Text, comptime fmt: Text, args: anytype) !u8 {
        try self.doc(Notice{ .collab = try std.fmt.allocPrint(self.arena, fmt, args) }, help);
        return 0;
    }
};

fn isHelp(arg: Text) bool {
    return eql(u8, arg, "--help") or eql(u8, arg, "-h");
}

/// Null when the first argument asks for something other than Collab help.
pub fn parseSessionHelp(args: Args) ?bool {
    if (args.len == 0 or !isHelp(args[0])) return null;
    return args.len == 1;
}

fn isFlag(arg: Text) bool {
    return std.mem.startsWith(u8, arg, "--") and arg.len > 2;
}

/// Handles the command when it is a collab command. Null hands it back to the
/// rest of the CLI.
pub fn route(init: std.process.Init, argv: Args) !?u8 {
    const env = init.environ_map;
    const out: Out = .{ .io = init.io, .arena = init.arena.allocator() };
    const dir = Config.nonempty(env.get(run.collab_variable));
    const name = Config.nonempty(env.get(run.member_variable));
    // The turn's own process carries the launch marker. What runs inside the
    // turn does not, and that is the member.
    const is_member = dir != null and name != null and env.get(run.launch_variable) == null;
    if (argv.len >= 1 and eql(u8, argv[0], "collab")) {
        if (argv.len == 3 and eql(u8, argv[1], "host")) {
            return try host.main(init, argv[2]);
        }
        if (is_member)
            return try out.mistake(try memberForms(init, dir.?, name.?), "agent collab is for the user of this run, the session that started it. You are its member {s}", .{name.?});
        return try session(init, out, argv[1..]);
    }
    if (!is_member) {
        // A user that leaves out `collab` would otherwise be
        // told how to quote a prompt.
        if (argv.len >= 2 and eql(u8, argv[0], "say")) if (try here(init)) |found| if (found.snapshot.status == .running)
            return try out.mistake(&.{ "agent collab say MESSAGE            tells everyone in the current step", "agent collab say --to NAME MESSAGE  reaches only that member" }, "agent say is for the members of a run. You started {s}, so write agent collab say", .{found.snapshot.name});
        return null;
    }
    if (argv.len == 0) return try memberPicture(init, out, dir.?, name.?);
    if (eql(u8, argv[0], "say")) return try memberSay(init, out, dir.?, name.?, argv[1..]);
    return null;
}

// ------------------------------------------------------------------ a member

fn memberForms(init: std.process.Init, dir: Text, name: Text) ![]const Text {
    const arena = init.arena.allocator();
    var forms: std.ArrayList(Text) = .empty;
    try forms.append(arena, "agent                        shows where the run stands");
    const snapshot = run.readSnapshot(init.io, arena, dir) catch null;
    const everyone = if (snapshot) |s| try run.others(arena, s, name, null) else &.{};
    if (everyone.len == 0) {
        try forms.append(arena, "agent say MESSAGE            tells your team; plain text needs no quotes");
    } else {
        try forms.append(arena, try std.fmt.allocPrint(arena, "agent say MESSAGE            tells your team ({s}); plain text needs no quotes, or pipe it in", .{try run.listNames(arena, everyone)}));
        try forms.append(arena, "agent say --to NAME MESSAGE  reaches only that member");
    }
    try forms.append(arena, "Your result is your last message when you stop. No command sends it");
    return forms.items;
}

fn memberPicture(init: std.process.Init, out: Out, dir: Text, name: Text) !u8 {
    const arena = init.arena.allocator();
    const snapshot = run.readSnapshot(init.io, arena, dir) catch |err|
        return out.failure(&.{}, "cannot read the run in {s} ({s})", .{ dir, @errorName(err) });
    if (snapshot.member(name) == null)
        return out.notice(&.{}, "{s} has no assignment in the current step", .{name});
    try out.raw(try run.picture(init.io, arena, dir, snapshot, .{ .member = name }, Io.Timestamp.now(init.io, .real).toMilliseconds(), init.environ_map.get("HOME")));
    return 0;
}

const Say = union(enum) {
    help,
    mistake: Text,
    message: struct { to: ?Text, text: Text },
};

/// A message needs no quotes. `--to NAME` works before or after it. An unknown
/// flag is refused, never sent as part of the message.
fn parseSay(init: std.process.Init, args: Args) !Say {
    const arena = init.arena.allocator();
    var to: ?Text = null;
    var message: Io.Writer.Allocating = .init(arena);
    var literal = false;
    var stdin = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg: Text = args[i];
        if (!literal) {
            // -h inside the message is part of it.
            if (eql(u8, arg, "--help") or (i == 0 and eql(u8, arg, "-h"))) return .help;
            if (eql(u8, arg, "--")) {
                literal = true;
                continue;
            }
            if (eql(u8, arg, "--to") or std.mem.startsWith(u8, arg, "--to=")) {
                if (to != null) return .{ .mistake = "--to is given twice. Name one member, or leave --to out to reach everyone your role speaks to" };
                if (arg.len > 4) {
                    to = arg[5..];
                } else {
                    i += 1;
                    if (i == args.len) return .{ .mistake = "--to needs a member's name after it" };
                    to = args[i];
                }
                to = std.mem.trimStart(u8, to.?, "@");
                if (to.?.len == 0) return .{ .mistake = "--to needs a member's name after it" };
                continue;
            }
            if (eql(u8, arg, "-")) {
                stdin = true;
                continue;
            }
            // A dash before the message starts is a flag someone meant. Later on it is text.
            if (isFlag(arg) or (message.written().len == 0 and arg.len > 1 and arg[0] == '-'))
                return .{ .mistake = try std.fmt.allocPrint(arena, "unknown flag {s}. The only flag is --to NAME. To send a message that starts with a dash, put -- before it", .{arg}) };
        }
        if (message.written().len != 0) try message.writer.writeByte(' ');
        try message.writer.writeAll(arg);
    }
    var text: Text = message.written();
    // A long message can be piped in.
    if (text.len == 0 and (stdin or !(Io.File.stdin().isTty(init.io) catch true))) {
        var buffer: [4096]u8 = undefined;
        var input = Io.File.stdin().readerStreaming(init.io, &buffer);
        text = input.interface.allocRemaining(arena, .limited(1024 * 1024)) catch "";
    }
    text = std.mem.trim(u8, text, &std.ascii.whitespace);
    if (text.len == 0) return .{ .mistake = "there is no message to send" };
    if (!std.unicode.utf8ValidateSlice(text)) return .{ .mistake = "the message is not valid UTF-8 text" };
    return .{ .message = .{ .to = to, .text = text } };
}

/// A request of the user. If the run has ended by it, the
/// session has been told so.
fn asked(init: std.process.Init, out: Out, found: Here, request: run.Request) !u8 {
    const arena = init.arena.allocator();
    const code = try ask(init, out, found.dir, found.snapshot, request);
    const after = run.readSnapshot(init.io, arena, found.dir) catch return code;
    try run.markSeen(init.io, arena, found.dir, after);
    return code;
}

/// Hands a request to the host and prints what it answered.
fn ask(init: std.process.Init, out: Out, dir: Text, snapshot: run.Snapshot, request: run.Request) !u8 {
    switch (try run.ask(init.io, init.arena.allocator(), dir, request)) {
        .reply => |reply| {
            try out.raw(reply.text);
            return reply.code;
        },
        .host_gone => return out.failure(&.{}, "the host of {s} is no longer running, so nothing was done", .{snapshot.name}),
    }
}

fn memberSay(init: std.process.Init, out: Out, dir: Text, name: Text, args: Args) !u8 {
    const arena = init.arena.allocator();
    const forms = try memberForms(init, dir, name);
    const said = switch (try parseSay(init, args)) {
        .help => {
            try out.raw(member_say_help);
            return 0;
        },
        .mistake => |what| return out.mistake(forms, "{s}", .{what}),
        .message => |message| message,
    };
    const snapshot = run.readSnapshot(init.io, arena, dir) catch |err|
        return out.failure(&.{}, "cannot read the run in {s} ({s})", .{ dir, @errorName(err) });
    if (snapshot.status != .running)
        return out.failure(&.{}, "{s} has ended ({t}), so nobody is there to hear it. Nothing was delivered", .{ snapshot.name, snapshot.status });
    if (snapshot.member(name) == null)
        return out.failure(&.{}, "the run has moved to step {s}, which {s} is not in. Nothing was delivered", .{ snapshot.step_name, name });
    return ask(init, out, dir, snapshot, .{ .ask = .say, .from = name, .to = said.to, .text = said.text });
}

// ------------------------------------------------------ the user

const Here = struct {
    dir: Text,
    snapshot: run.Snapshot,
};

/// The run of this directory.
fn here(init: std.process.Init) !?Here {
    const arena = init.arena.allocator();
    const state = try main_mod.stateRoot(init, null);
    const workdir = try main_mod.canonicalDir(init.io, arena, ".");
    const found = try run.find(init.io, arena, state, workdir) orelse return null;
    return .{ .dir = found.dir, .snapshot = found.snapshot };
}

fn viewer(init: std.process.Init) run.Viewer {
    return .{ .user = .detect(init.environ_map) };
}

/// Prints the picture for the user, which has then seen it.
fn show(init: std.process.Init, out: Out, dir: Text, snapshot: run.Snapshot, now: i64) !void {
    const arena = init.arena.allocator();
    try out.raw(try run.picture(init.io, arena, dir, snapshot, viewer(init), now, init.environ_map.get("HOME")));
    try run.markSeen(init.io, arena, dir, snapshot);
}

const no_run_help = [_]Text{
    "agent collab start FILE starts one from a playbook",
    "agent collab start --help shows how to write a playbook, with a whole one to copy",
};

fn session(init: std.process.Init, out: Out, args: Args) !u8 {
    const arena = init.arena.allocator();
    if (args.len == 0) {
        const found = try here(init) orelse return out.notice(&no_run_help, "no run in this directory", .{});
        try show(init, out, found.dir, found.snapshot, Io.Timestamp.now(init.io, .real).toMilliseconds());
        return 0;
    }
    const command: Text = args[0];
    const rest = args[1..];
    if (parseSessionHelp(args)) |valid| {
        if (!valid) return out.mistake(&session_forms, "--help takes nothing after it. For one command, write agent collab COMMAND --help", .{});
        try showExecutable(init, out);
        try out.raw(help_text);
        return 0;
    }
    const Command = enum { start, wait, say, done, @"not-yet", stop };
    const verb = std.meta.stringToEnum(Command, command) orelse {
        if (isFlag(command) or std.mem.startsWith(u8, command, "-"))
            return out.mistake(&session_forms, "unknown flag {s}. agent collab takes a command, and only --help as a flag", .{command});
        for ([_]struct { Text, Text }{
            .{ "not_yet", "not-yet" }, .{ "notyet", "not-yet" }, .{ "reject", "not-yet" }, .{ "status", "" },  .{ "show", "" },
            .{ "run", "start" },       .{ "tell", "say" },       .{ "accept", "done" },    .{ "end", "stop" }, .{ "cancel", "stop" },
            .{ "watch", "wait" },
        }) |near| if (eql(u8, command, near[0]))
            return out.mistake(&session_forms, "unknown collab command '{s}'. You may mean: agent collab{s}{s}", .{ command, if (near[1].len == 0) "" else " ", near[1] });
        return out.mistake(&session_forms, "unknown collab command '{s}'", .{command});
    };
    for (rest) |arg| if (isHelp(arg) and verb != .say) {
        try showExecutable(init, out);
        try out.raw(switch (verb) {
            .start => try startHelp(init),
            .wait => wait_help,
            .done => done_help,
            .@"not-yet" => not_yet_help,
            .stop => stop_help,
            .say => unreachable,
        });
        return 0;
    };
    switch (verb) {
        .start => return start(init, out, rest),
        .wait => {
            if (rest.len != 0) return out.mistake(&.{"agent collab wait"}, "wait takes no arguments, and '{s}' was given", .{rest[0]});
            return wait(init, out);
        },
        .say => {
            const said = switch (try parseSay(init, rest)) {
                .help => {
                    try showExecutable(init, out);
                    try out.raw(say_help);
                    return 0;
                },
                .mistake => |what| return out.mistake(&.{ "agent collab say MESSAGE            tells everyone in the current step", "agent collab say --to NAME MESSAGE  reaches only that member", "cat FILE | agent collab say         pipes a long message in" }, "{s}", .{what}),
                .message => |message| message,
            };
            const found = try here(init) orelse return out.failure(&no_run_help, "no run in this directory, so nobody is there to hear it", .{});
            if (found.snapshot.status != .running)
                return out.failure(&.{"agent collab start FILE starts a new run"}, "{s} has ended ({t}), so nobody is there to hear it. Nothing was delivered", .{ found.snapshot.name, found.snapshot.status });
            return ask(init, out, found.dir, found.snapshot, .{ .ask = .say, .to = said.to, .text = said.text });
        },
        .done, .@"not-yet" => {
            const form: []const Text = if (verb == .done) &.{"agent collab done ['TEXT']"} else &.{"agent collab not-yet 'REASON'"};
            var text: Io.Writer.Allocating = .init(arena);
            for (rest) |arg| {
                if (isFlag(arg) or (text.written().len == 0 and arg.len > 1 and arg[0] == '-'))
                    return out.mistake(form, "unknown flag {s}. {s} takes only its text", .{ arg, command });
                if (text.written().len != 0) try text.writer.writeByte(' ');
                try text.writer.writeAll(arg);
            }
            if (verb == .@"not-yet" and std.mem.trim(u8, text.written(), &std.ascii.whitespace).len == 0)
                return out.mistake(form, "not-yet needs a reason. It is given to the workers word for word as their next instruction", .{});
            const found = try here(init) orelse return out.notice(&no_run_help, "no run in this directory, so no step is waiting on you", .{});
            if (found.snapshot.status != .running)
                return out.notice(&.{}, "{s} has already ended ({t}), so no step is waiting on you. Nothing changed", .{ found.snapshot.name, found.snapshot.status });
            return asked(init, out, found, .{ .ask = if (verb == .done) .done else .not_yet, .text = text.written() });
        },
        .stop => {
            if (rest.len != 0) return out.mistake(&.{"agent collab stop"}, "stop takes no arguments, and '{s}' was given", .{rest[0]});
            const found = try here(init) orelse return out.notice(&no_run_help, "no run in this directory, so there is nothing to stop", .{});
            if (found.snapshot.status != .running)
                return out.notice(&.{}, "{s} has already ended ({t}: {s})", .{ found.snapshot.name, found.snapshot.status, found.snapshot.detail orelse "every step passed its gate" });
            return asked(init, out, found, .{ .ask = .stop });
        },
    }
}

fn showExecutable(init: std.process.Init, out: Out) !void {
    const exe = try main_mod.invokedCommand(init);
    if (!eql(u8, exe, "agent"))
        try out.raw(try std.fmt.allocPrint(out.arena, "Use {s} as agent in these commands.\n\n", .{exe}));
}

fn wait(init: std.process.Init, out: Out) !u8 {
    var scratch_state: std.heap.ArenaAllocator = .init(init.gpa);
    defer scratch_state.deinit();
    const first = try here(init) orelse return out.failure(&no_run_help, "no run in this directory, so there is nothing to wait for", .{});
    while (true) {
        _ = scratch_state.reset(.retain_capacity);
        const now = Io.Timestamp.now(init.io, .real).toMilliseconds();
        const snapshot = run.alive(run.readSnapshot(init.io, scratch_state.allocator(), first.dir) catch {
            try init.io.sleep(.fromMilliseconds(100), .awake);
            continue;
        }, now);
        if (snapshot.status != .running or snapshot.waitsOnUser()) {
            try show(init, out, first.dir, snapshot, now);
            return 0;
        }
        try init.io.sleep(.fromMilliseconds(300), .awake);
    }
}

fn start(init: std.process.Init, out: Out, args: Args) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const form = [_]Text{ "agent collab start FILE", "agent collab start --help shows how to write a playbook, with a whole one to copy" };
    var file: ?Text = null;
    for (args) |arg| {
        if (isFlag(arg)) return out.mistake(&form, "unknown flag {s}. start takes only the playbook's path", .{arg});
        if (file != null) return out.mistake(&form, "start takes one playbook, and '{s}' is a second argument", .{arg});
        file = arg;
    }
    const path = file orelse return out.mistake(&form, "start needs the path of a playbook", .{});

    var mistakes: pb.Mistakes = .empty;
    const loaded = pb.load(io, arena, init.gpa, path, &mistakes) catch |err| switch (err) {
        error.Refused => return refused(out, mistakes.items),
        error.Unreadable => return out.mistake(&form, "{s}", .{mistakes.items[0]}),
        else => return err,
    };
    const playbook = loaded.playbook;
    // Every model is resolved before anything starts.
    var diagnostic: ?Text = null;
    const resolver = try selection.Resolver.load(try main_mod.configFile(init, &diagnostic), io, init.gpa);
    const caller: selection.Caller = .detect(init.environ_map);
    var apps: std.EnumSet(plugin.Target) = .empty;
    for (playbook.roleList(), 0..) |role, i| switch (try seat(arena, resolver, caller, role.model)) {
        .app => |app| apps.insert(app),
        .unusable => |why| try mistakes.append(arena, try std.fmt.allocPrint(arena, "roles[{d}].model '{s}' {s}", .{ i, role.model, why })),
    };
    for (playbook.steps, 0..) |step, i| {
        if (eql(u8, step.gate.judge, pb.user)) continue;
        switch (try seat(arena, resolver, caller, step.gate.judge)) {
            .app => {},
            .unusable => |why| try mistakes.append(arena, try std.fmt.allocPrint(arena, "steps[{d}].gate.judge '{s}' {s}, and is not \"{s}\"", .{ i, step.gate.judge, why, pb.user })),
        }
    }
    if (mistakes.items.len != 0) return refused(out, mistakes.items);
    // A member is given its team's messages by the Agent Harness plugin of its
    // app. A gate is not a member and needs none.
    var needed = apps.iterator();
    const command = try main_mod.invokedCommand(init);
    while (needed.next()) |app| if (try plugin.readiness(init, app, command)) |fix| {
        return out.failure(&.{ fix, "Then run agent collab start FILE again. No model was called" }, "this playbook has members on {s}, and the Agent Harness plugin is not ready there, so their team's messages could not reach them while they work", .{switch (app) {
            .claude => "Claude Code",
            .codex => "Codex",
            .agy => "Antigravity",
        }});
    };

    const state = try main_mod.stateRoot(init, null);
    const workdir = try main_mod.canonicalDir(io, arena, ".");
    const root = try run.collabsRoot(arena, state);
    const runs = try Io.Dir.cwd().createDirPathOpen(io, root, .{ .permissions = .fromMode(0o700) });
    defer runs.close(io);
    const hash = std.hash.Wyhash.hash(0, workdir);
    const lock_name = try std.fmt.allocPrint(arena, ".workdir-{x}.lock", .{hash});
    const lock = runs.createFile(io, lock_name, .{
        .lock = .exclusive,
        .lock_nonblocking = true,
        .truncate = false,
        .permissions = .fromMode(0o600),
    }) catch |err| switch (err) {
        error.WouldBlock => return out.failure(&.{ "agent collab shows the run", "agent collab stop ends it" }, "a run is starting or active in this directory. One run at a time", .{}),
        else => return err,
    };
    defer lock.close(io);
    if (try here(init)) |found| if (found.snapshot.status == .running)
        return out.failure(&.{ "agent collab shows it", "agent collab stop ends it" }, "{s} is already running in this directory. One run at a time", .{found.snapshot.name});

    const stem = try runName(arena, path);
    var name = stem;
    var attempt: usize = 1;
    while (true) {
        runs.createDir(io, name, .fromMode(0o700)) catch |err| switch (err) {
            error.PathAlreadyExists => {
                attempt += 1;
                name = try std.fmt.allocPrint(arena, "{s}-{d}", .{ stem, attempt });
                continue;
            },
            else => return err,
        };
        break;
    }
    const dir_path = try std.fs.path.join(arena, &.{ root, name });
    const dir = try runs.openDir(io, name, .{});
    defer dir.close(io);
    try run.writeWhole(io, dir, "playbook.json", loaded.bytes);
    (try dir.createFile(io, "stream.log", .{})).close(io);

    const now = Io.Timestamp.now(io, .real).toMilliseconds();
    const first = playbook.steps[0];
    var team: std.ArrayList(run.MemberRow) = .empty;
    for (first.workerList()) |worker| {
        const role = playbook.role(worker.role).?;
        try team.append(arena, .{ .name = role.name, .kind = .worker, .model = role.model, .charter = role.charter, .task = worker.task, .working = true, .since_ms = now, .doing = "starting" });
    }
    for (first.watcherList()) |watcher| {
        const role = playbook.role(watcher).?;
        try team.append(arena, .{ .name = role.name, .kind = .watcher, .model = role.model, .charter = role.charter, .working = true, .since_ms = now, .doing = "starting" });
    }
    const snapshot: run.Snapshot = .{
        .name = name,
        .workdir = workdir,
        .goal = playbook.goal,
        .status = .running,
        .started_ms = now,
        .beat_ms = now,
        .step = 0,
        .steps = playbook.steps.len,
        .step_name = first.name,
        .round = 1,
        .done_means = first.gate.done,
        .judge = first.gate.judge,
        .phase = .working,
        .phase_since_ms = now,
        .team = team.items,
        .events = 0,
    };
    try run.writeSnapshot(io, arena, dir, snapshot);

    // The host goes on alone, in its own process group, with nothing of this
    // session's terminal. Its exit is not waited for.
    const log = try dir.createFile(io, "host.err", .{});
    defer log.close(io);
    var env = try init.environ_map.clone(init.gpa);
    defer env.deinit();
    try env.put("AGENT_STATE_DIR", state);
    _ = try std.process.spawn(io, .{
        .argv = &.{ try std.process.executablePathAlloc(io, arena), "collab", "host", dir_path },
        .environ_map = &env,
        // The host never reads stdin. This duplicate keeps the workdir lock
        // alive until the host exits. Member and gate turns get their own stdin.
        .stdin = .{ .file = lock },
        .stdout = .ignore,
        .stderr = .{ .file = log },
        .pgid = 0,
    });
    try out.raw(try std.fmt.allocPrint(arena, "started: {s}\n", .{name}));
    try out.raw(try run.picture(io, arena, dir_path, snapshot, viewer(init), now, init.environ_map.get("HOME")));
    return 0;
}

/// Refuses a playbook with everything that is wrong with it.
fn refused(out: Out, mistakes: []const Text) !u8 {
    const help = [_]Text{ "Fix the playbook and run agent collab start FILE again. No model was called", "agent collab start --help shows the rules, the models and a whole playbook" };
    if (mistakes.len == 1) return out.mistake(&help, "playbook refused: {s}", .{mistakes[0]});
    var lines: Io.Writer.Allocating = .init(out.arena);
    try lines.writer.print("error: playbook refused\nmistakes[{d}]:\n", .{mistakes.len});
    for (mistakes) |mistake| try lines.writer.print("  {s}\n", .{mistake});
    try lines.writer.print("help[{d}]:\n", .{help.len});
    for (help) |line| try lines.writer.print("  {s}\n", .{line});
    try out.raw(lines.written());
    return 2;
}

/// The playbook's file name without its ending, as a folder name.
fn runName(arena: Allocator, path: Text) !Text {
    const name = try arena.dupe(u8, std.fs.path.stem(std.fs.path.basename(path)));
    for (name) |*c| {
        c.* = if (std.ascii.isAlphanumeric(c.*) or c.* == '-' or c.* == '_') std.ascii.toLower(c.*) else '-';
    }
    return if (name.len == 0) "collab" else name;
}

const Seat = union(enum) {
    /// The app `model` runs on.
    app: plugin.Target,
    /// Why it cannot be a member or a gate.
    unusable: Text,
};

fn seat(arena: Allocator, resolver: selection.Resolver, caller: selection.Caller, model: Text) !Seat {
    const decision = resolver.fresh(.{ .model = model }, caller) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .unusable = "is not a model this machine knows (agent models lists them)" },
    };
    // A model `agent` would pass through unchecked fails only when its turn
    // starts, which for a gate is after the work is done.
    var listed = false;
    for (resolver.catalog.families) |family| {
        for (family.members) |member| listed = listed or eql(u8, member.id, decision.model);
    }
    // A model the user's own config pins a family to is one they vouch for.
    for (Config.map(resolver.config.aliases).entries) |pin| listed = listed or eql(u8, pin.value, decision.model);
    if (!listed) return .{ .unusable = "is not a model this machine knows (agent models lists them)" };
    return switch (decision.transport) {
        .claude => .{ .app = .claude },
        .codex_exec => .{ .app = .codex },
        .agy => .{ .app = .agy },
        .pi, .codex_app_server => .{ .unusable = try std.fmt.allocPrint(arena, "runs on {t}, and members run on Claude Code, Codex and Antigravity only", .{decision.transport}) },
    };
}
