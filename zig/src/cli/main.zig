//! Single-process `agent` CLI entrypoint (`std.Io`, Zig 0.17.1).
//!
//! Coordinates `SessionStore` turns, private POSIX signal self-pipe (`cli/signals.zig`),
//! and optional piped-stdin EOF watching (`File.stdin().readStreaming`) via a single
//! `std.Io.Select` coordinator per command.
//!
//! - Stdout: strictly final answer (with trailing `\n`), `--explain` JSON,
//!   `--create-config` path, `--version`, or `--help`.
//! - Stderr: session ID, state dir, selection summary, diagnostics, and
//!   POSIX-quoted continuation (`--resume`) or close (`--close`) commands.
//! - Exit-code precedence: `signal (129/130/143) > timeout (124) > outcome`
//!   (`0` completed, `1` failed, `2` usage/config/preflight/invalid-schema,
//!    `3` uncertain, `4` completed invalid output).

const std = @import("std");
const builtin = @import("builtin");
const agent = @import("agent");
const args_mod = @import("args.zig");
const signals = @import("signals.zig");
const rex = @import("rex.zig");

const SelectError = agent.SessionError || std.Io.ConcurrentError;

pub const version_string = "agent 0.1.0-dev (zig)";

pub fn main(init: std.process.Init) u8 {
    return run(init);
}

fn run(init: std.process.Init) u8 {
    const io = init.io;
    const gpa = init.gpa;
    const env = init.environ_map;

    const parse_outcome = args_mod.parseProcessArgs(gpa, init.minimal.args) catch {
        writeErr(io, "agent: out of memory\n");
        return 1;
    };

    var parsed = switch (parse_outcome) {
        .ok => |p| p,
        .usage_error => |msg| {
            defer gpa.free(msg);
            writeErrFmt(io, "agent: {s}\n", .{msg});
            return 2;
        },
    };
    defer parsed.deinit();

    return switch (parsed.command) {
        .help => blk: {
            writeStdoutAll(io, args_mod.usage_text) catch {
                writeErr(io, "agent: failed to write help to stdout\n");
                break :blk 1;
            };
            break :blk 0;
        },
        .version => blk: {
            writeStdoutAll(io, version_string ++ "\n") catch {
                writeErr(io, "agent: failed to write version to stdout\n");
                break :blk 1;
            };
            break :blk 0;
        },
        .create_config => runCreateConfig(gpa, io, env),
        .explain => |ex| runExplain(gpa, io, env, ex),
        .close => |c| runClose(gpa, io, env, c),
        .fresh => |f| runFresh(gpa, io, env, f),
        .resume_session => |r| runResume(gpa, io, env, r),
    };
}

// ============================================================================
// Command handlers
// ============================================================================

fn runCreateConfig(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) u8 {
    const home = env.get("HOME") orelse "";
    if (home.len == 0) {
        writeErr(io, "agent: $HOME is not defined\n");
        return 2;
    }

    const created_path = agent.config.createStarterConfig(gpa, io, home) catch |err| switch (err) {
        error.MissingHome => {
            writeErr(io, "agent: $HOME is not defined\n");
            return 2;
        },
        error.ExistingConfig => {
            writeErrFmt(io, "agent: config already exists at {s}/.agent/config.json\n", .{trimTrailingSlashes(home)});
            return 2;
        },
        error.IoFailed => {
            writeErr(io, "agent: failed to create starter config\n");
            return 1;
        },
        error.OutOfMemory => {
            writeErr(io, "agent: out of memory\n");
            return 1;
        },
    };
    defer gpa.free(created_path);

    writeStdoutLine(io, created_path) catch {
        writeErr(io, "agent: failed to write config path to stdout\n");
        return 1;
    };
    writeErrFmt(io, "{s}\n", .{agent.config.created_summary});
    return 0;
}

fn runExplain(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    ex: args_mod.ExplainArgs,
) u8 {
    var err_msg: []const u8 = "";
    defer freeErrMsg(gpa, &err_msg);

    var loaded = agent.config.loadHomeConfig(gpa, io, env.get("HOME"), &err_msg) catch |err| {
        reportDiagnostic(io, err_msg, err);
        return 2;
    };
    defer loaded.deinit();

    var selection = agent.config.resolveSelection(
        gpa,
        ex.select,
        loaded.config,
        detectCaller(env),
        &err_msg,
    ) catch |err| {
        reportDiagnostic(io, err_msg, err);
        return 2;
    };
    defer selection.deinit();

    var out_buf: [4096]u8 = undefined;
    var out_w = std.Io.File.stdout().writerStreaming(io, &out_buf);
    selection.writeExplanationJson(&out_w.interface) catch {
        writeErr(io, "agent: failed to encode --explain JSON\n");
        return 1;
    };
    out_w.interface.writeByte('\n') catch {
        writeErr(io, "agent: failed to write --explain JSON\n");
        return 1;
    };
    out_w.interface.flush() catch {
        writeErr(io, "agent: failed to flush --explain JSON\n");
        return 1;
    };
    return 0;
}

fn runClose(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    c: args_mod.CloseArgs,
) u8 {
    var state_root = resolveStateRoot(gpa, io, c.state_dir, env) catch |err| switch (err) {
        error.MissingStateRoot => {
            writeErr(io, "agent: unable to resolve state directory (set --state-dir, AGENT_STATE_DIR, or HOME)\n");
            return 2;
        },
        error.OutOfMemory => {
            writeErr(io, "agent: out of memory\n");
            return 1;
        },
    };
    defer state_root.deinit(gpa);

    var sigs = signals.SignalWatcher.install() catch |err| {
        writeErrFmt(io, "agent: failed to install signal handler: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer sigs.deinit();

    const codex_prog = resolveCodexProgram(gpa, io, env) catch {
        writeErr(io, "agent: out of memory\n");
        return 1;
    };
    defer if (codex_prog.owned) gpa.free(codex_prog.path);

    var store = agent.SessionStore.init(gpa, state_root.abs_path, codexOptions(codex_prog.path, env)) catch |err| switch (err) {
        error.MissingStateRoot => {
            writeErr(io, "agent: missing state directory\n");
            return 2;
        },
        error.OutOfMemory => {
            writeErr(io, "agent: out of memory\n");
            return 1;
        },
    };
    defer store.deinit();

    if (sigs.exitCode()) |code| return code;

    const close_res = runCloseWithSignals(gpa, io, &store, c.session_id, .{
        .timeout_ms = c.timeout_ms,
        .parent_env = env,
        .parent_path = env.get("PATH"),
    }, &sigs);

    var report = close_res catch |err| {
        if (sigs.exitCode()) |code| return code;
        reportSessionError(io, "", err, c.session_id);
        return sessionErrorExitCode(err);
    };
    defer report.deinit();

    if (sigs.exitCode()) |code| return code;

    if (report.warning) |w| {
        writeErrFmt(io, "agent: warning: {s}\n", .{w});
    }
    if (report.stop_reason == .timed_out) {
        if (!report.release_confirmed) {
            writeErrFmt(io, "agent: native release unconfirmed for session {s}; retry --close to confirm release\n", .{c.session_id});
        }
        return 124;
    }
    if (!report.release_confirmed) {
        writeErrFmt(io, "agent: native release unconfirmed for session {s}; retry --close to confirm release\n", .{c.session_id});
        return 1;
    }
    if (report.already_closed) {
        writeErrFmt(io, "Session {s} is already closed.\n", .{c.session_id});
        return 0;
    }
    writeErrFmt(io, "Closed session {s}\n", .{c.session_id});
    return 0;
}

fn runFresh(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    f: args_mod.FreshArgs,
) u8 {
    // 1. Validate --cancel-on-stdin-eof pipe requirement BEFORE touching config or session store.
    if (!verifyStdinEofPipe(io, f.cancel_on_stdin_eof)) return 2;

    // 2. Load home config and resolve selection BEFORE creating any session dir.
    var err_msg: []const u8 = "";
    defer freeErrMsg(gpa, &err_msg);

    var loaded = agent.config.loadHomeConfig(gpa, io, env.get("HOME"), &err_msg) catch |err| {
        reportDiagnostic(io, err_msg, err);
        return 2;
    };
    defer loaded.deinit();

    var selection = agent.config.resolveSelection(
        gpa,
        f.select,
        loaded.config,
        detectCaller(env),
        &err_msg,
    ) catch |err| {
        reportDiagnostic(io, err_msg, err);
        return 2;
    };
    defer selection.deinit();

    selection.ensureDispatchSupported() catch {
        writeErrFmt(
            io,
            "agent: provider transport \"{s}\" is not supported for execution in this build (only codex-exec is supported)\n",
            .{@tagName(selection.transport)},
        );
        return 2;
    };

    // 3. Resolve state root.
    var state_root = resolveStateRoot(gpa, io, f.state_dir, env) catch |err| switch (err) {
        error.MissingStateRoot => {
            writeErr(io, "agent: unable to resolve state directory (set --state-dir, AGENT_STATE_DIR, or HOME)\n");
            return 2;
        },
        error.OutOfMemory => {
            writeErr(io, "agent: out of memory\n");
            return 1;
        },
    };
    defer state_root.deinit(gpa);

    // 4. Probe OSC 7501 reporter before turn start and install CLI-only signal watcher.
    var rex_rep = rex.Reporter.init(io, env);

    var sigs = signals.SignalWatcher.install() catch |err| {
        writeErrFmt(io, "agent: failed to install signal handler: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer sigs.deinit();

    const codex_prog = resolveCodexProgram(gpa, io, env) catch {
        writeErr(io, "agent: out of memory\n");
        return 1;
    };
    defer if (codex_prog.owned) gpa.free(codex_prog.path);

    var store = agent.SessionStore.init(gpa, state_root.abs_path, codexOptions(codex_prog.path, env)) catch |err| switch (err) {
        error.MissingStateRoot => {
            writeErr(io, "agent: missing state directory\n");
            return 2;
        },
        error.OutOfMemory => {
            writeErr(io, "agent: out of memory\n");
            return 1;
        },
    };
    defer store.deinit();

    // 5. Preflight workdir, codex_home, prompt, and inline output_schema inside SessionStore.start
    //    (creates NO session directory on preflight failure).
    freeErrMsg(gpa, &err_msg);
    var session = store.start(io, gpa, .{
        .selection = &selection,
        .workdir = f.workdir,
        .output_schema = f.output_schema,
        .prompt = f.prompt,
        .parent_env = env,
        .err_msg = &err_msg,
    }) catch |err| {
        if (sigs.exitCode()) |code| return code;
        reportSessionError(io, err_msg, err, "");
        return sessionErrorExitCode(err);
    };
    defer session.deinit(io);

    writeSessionHeader(io, &session, &selection);

    return executeTurn(
        gpa,
        io,
        env,
        &session,
        &state_root,
        &sigs,
        &rex_rep,
        f.prompt,
        selection.access,
        f.select.access,
        f.output_schema,
        f.timeout_ms,
        f.cancel_on_stdin_eof,
    );
}

fn runResume(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    r: args_mod.ResumeArgs,
) u8 {
    // 1. Validate --cancel-on-stdin-eof pipe requirement BEFORE touching config or session store.
    if (!verifyStdinEofPipe(io, r.cancel_on_stdin_eof)) return 2;

    // 2. Load home config for per-invocation access & --role resolution BEFORE opening session store.
    var err_msg: []const u8 = "";
    defer freeErrMsg(gpa, &err_msg);

    var loaded = agent.config.loadHomeConfig(gpa, io, env.get("HOME"), &err_msg) catch |err| {
        reportDiagnostic(io, err_msg, err);
        return 2;
    };
    defer loaded.deinit();

    // Fail fast on unknown --role before opening the session store.
    if (r.role) |rn| {
        const exists = if (loaded.config.roles) |roles| roles.get(rn) != null else false;
        if (!exists) {
            writeErrFmt(io, "agent: missing roles[\"{s}\"]; run agent --create-config or add the role\n", .{rn});
            return 2;
        }
    }

    // 3. Resolve state root.
    var state_root = resolveStateRoot(gpa, io, r.state_dir, env) catch |err| switch (err) {
        error.MissingStateRoot => {
            writeErr(io, "agent: unable to resolve state directory (set --state-dir, AGENT_STATE_DIR, or HOME)\n");
            return 2;
        },
        error.OutOfMemory => {
            writeErr(io, "agent: out of memory\n");
            return 1;
        },
    };
    defer state_root.deinit(gpa);

    // 4. Probe OSC 7501 reporter and install CLI-only signal watcher.
    var rex_rep = rex.Reporter.init(io, env);

    var sigs = signals.SignalWatcher.install() catch |err| {
        writeErrFmt(io, "agent: failed to install signal handler: {s}\n", .{@errorName(err)});
        return 1;
    };
    defer sigs.deinit();

    const codex_prog = resolveCodexProgram(gpa, io, env) catch {
        writeErr(io, "agent: out of memory\n");
        return 1;
    };
    defer if (codex_prog.owned) gpa.free(codex_prog.path);

    var store = agent.SessionStore.init(gpa, state_root.abs_path, codexOptions(codex_prog.path, env)) catch |err| switch (err) {
        error.MissingStateRoot => {
            writeErr(io, "agent: missing state directory\n");
            return 2;
        },
        error.OutOfMemory => {
            writeErr(io, "agent: out of memory\n");
            return 1;
        },
    };
    defer store.deinit();

    freeErrMsg(gpa, &err_msg);
    var session = store.resumeSession(io, gpa, r.session_id, .{
        .provider = r.provider,
        .model = r.model,
        .effort = r.effort,
        .workdir = r.workdir,
        .err_msg = &err_msg,
    }) catch |err| {
        if (sigs.exitCode()) |code| return code;
        reportSessionError(io, err_msg, err, r.session_id);
        if (err == error.SessionUncertain) {
            writeCloseCommand(io, r.session_id, &state_root);
        }
        return sessionErrorExitCode(err);
    };
    defer session.deinit(io);

    // 5. Resolve per-invocation access (--access -> --role -> config "access" -> full)
    //    and validate role tool filters / access compatibility against the session's route
    //    BEFORE printing headers or dispatching.
    freeErrMsg(gpa, &err_msg);
    const turn_access = agent.config.resolveTurnAccess(
        gpa,
        .{
            .access = r.access,
            .role = r.role,
        },
        loaded.config,
        session.record().transport,
        &err_msg,
    ) catch |err| {
        reportDiagnostic(io, err_msg, err);
        return 2;
    };

    writeSessionHeader(io, &session, null);

    return executeTurn(
        gpa,
        io,
        env,
        &session,
        &state_root,
        &sigs,
        &rex_rep,
        r.prompt,
        turn_access,
        r.access,
        r.output_schema,
        r.timeout_ms,
        r.cancel_on_stdin_eof,
    );
}

fn executeTurn(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    session: *agent.Session,
    state_root: *const ResolvedStateRoot,
    sigs: *const signals.SignalWatcher,
    rex_rep: *rex.Reporter,
    prompt: []const u8,
    access: agent.Access,
    explicit_access: ?agent.Access,
    output_schema: ?[]const u8,
    timeout_ms: u64,
    cancel_on_stdin_eof: bool,
) u8 {
    rex_rep.report(io, .working);

    if (sigs.exitCode()) |code| {
        rex_rep.report(io, .idle);
        if (session.isResumable()) {
            writeContinuationCommand(io, session.idSlice(), state_root, explicit_access);
        } else if (session.record().lifecycle != .closed) {
            writeCloseCommand(io, session.idSlice(), state_root);
        }
        return code;
    }

    var meta: agent.TurnMeta = .{};
    var canceled_by_stdin_eof = false;
    const turn_res = runTurnWithSelect(gpa, io, session, .{
        .prompt = prompt,
        .access = access,
        .output_schema = output_schema,
        .timeout_ms = timeout_ms,
        .parent_env = env,
        .parent_path = env.get("PATH"),
        .meta_out = &meta,
    }, sigs, cancel_on_stdin_eof, &canceled_by_stdin_eof);

    var report = turn_res catch |err| {
        if (sigs.exitCode()) |code| {
            rex_rep.report(io, .idle);
            if (session.isResumable()) {
                writeContinuationCommand(io, session.idSlice(), state_root, explicit_access);
            } else if (session.record().lifecycle != .closed) {
                writeCloseCommand(io, session.idSlice(), state_root);
            }
            return code;
        }
        rex_rep.report(io, .@"error");
        if (err == error.Canceled and canceled_by_stdin_eof) {
            writeErr(io, "agent: canceled on stdin EOF\n");
            if (session.isResumable()) {
                writeContinuationCommand(io, session.idSlice(), state_root, explicit_access);
            } else if (session.record().lifecycle != .closed) {
                writeCloseCommand(io, session.idSlice(), state_root);
            }
            return 1;
        }
        reportSessionError(io, "", err, session.idSlice());
        return sessionErrorExitCode(err);
    };
    defer report.deinit();

    // Exit-code precedence:
    //   signal (129/130/143) > timeout (124) > outcome (0/1/2/3/4)
    const signal_exit = sigs.exitCode();
    var exit_code: u8 = if (signal_exit) |code|
        code
    else if (meta.interruption == .timed_out)
        124
    else switch (report.outcome) {
        .completed => 0,
        .failed => 1,
        .invalid_schema => 2,
        .uncertain => 3,
        .invalid_output => 4,
    };

    if (meta.storage_warning) {
        writeErr(io, "agent: warning: failed to persist turn events to events.jsonl\n");
    }

    const sid = report.session_id;
    const sid_slice: []const u8 = &sid;
    const stdin_eof_cancel = canceled_by_stdin_eof and signal_exit == null and meta.interruption == .canceled;

    switch (report.outcome) {
        .completed => |c| {
            writeStdoutAnswer(io, c.output) catch {
                writeErr(io, "agent: failed to write answer to stdout\n");
                if (signal_exit == null) exit_code = 1;
            };
            if (report.resumable) {
                writeContinuationCommand(io, sid_slice, state_root, explicit_access);
            }
        },
        .invalid_output => |inv| {
            writeErrFmt(io, "agent: invalid structured output: {s}\n", .{inv.reason});
            if (report.resumable) {
                writeContinuationCommand(io, sid_slice, state_root, explicit_access);
            }
        },
        .invalid_schema => |s| {
            writeErrFmt(io, "agent: invalid output schema: {s}\n", .{s.reason});
            if (report.resumable) {
                writeContinuationCommand(io, sid_slice, state_root, explicit_access);
            }
        },
        .failed => |f| {
            writeOutcomeReason(io, "agent: ", f.reason, stdin_eof_cancel);
            if (report.resumable) {
                writeContinuationCommand(io, sid_slice, state_root, explicit_access);
            } else if (session.record().lifecycle != .closed) {
                writeCloseCommand(io, sid_slice, state_root);
            }
        },
        .uncertain => |u| {
            writeOutcomeReason(io, "agent: turn uncertain: ", u.reason, stdin_eof_cancel);
            writeCloseCommand(io, sid_slice, state_root);
        },
    }

    if (signal_exit != null) {
        rex_rep.report(io, .idle);
    } else if (exit_code == 0) {
        rex_rep.report(io, .done);
    } else {
        rex_rep.report(io, .@"error");
    }

    return exit_code;
}

// ============================================================================
// Single-coordinator std.Io.Select orchestration (turn/close + signals + stdin EOF)
// ============================================================================

fn runTurnTask(
    session: *agent.Session,
    io: std.Io,
    gpa: std.mem.Allocator,
    opts: agent.TurnOptions,
) agent.SessionError!agent.TurnReport {
    return session.runTurn(io, gpa, opts);
}

fn runCloseTask(
    store: *const agent.SessionStore,
    io: std.Io,
    gpa: std.mem.Allocator,
    session_id: []const u8,
    opts: agent.CloseOptions,
) agent.SessionError!agent.CloseReport {
    return store.closeSession(io, gpa, session_id, opts);
}

fn watchSignalTask(sigs: *const signals.SignalWatcher, io: std.Io) void {
    sigs.wait(io);
}

const StdinWatchResult = enum {
    eof,
    canceled,
    read_error,
};

fn watchStdinEofTask(io: std.Io) StdinWatchResult {
    const stdin_file = std.Io.File.stdin();
    var discard: [256]u8 = undefined;
    while (true) {
        const n = stdin_file.readStreaming(io, &.{&discard}) catch |err| switch (err) {
            error.EndOfStream => return .eof,
            error.Canceled => return .canceled,
            error.WouldBlock => {
                waitStdinReadable(io, stdin_file.handle) catch |werr| switch (werr) {
                    error.Canceled => return .canceled,
                    error.ReadFailed => return .read_error,
                };
                continue;
            },
            else => return .read_error,
        };
        if (n == 0) continue;
    }
}

/// Waits for an inherited `O_NONBLOCK` stdin pipe to become readable or hang up
/// without mutating `O_NONBLOCK` on the shared open file description and without busy-spinning.
fn waitStdinReadable(io: std.Io, fd: std.Io.File.Handle) error{ Canceled, ReadFailed }!void {
    if (builtin.os.tag == .linux) {
        const linux = std.os.linux;
        while (true) {
            try io.checkCancel();
            var pfd = [1]linux.pollfd{.{
                .fd = fd,
                .events = linux.POLL.IN,
                .revents = 0,
            }};
            // Bounded 50 ms poll tick so cooperative std.Io cancellation is observed promptly.
            const rc = linux.poll(&pfd, 1, 50);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) continue;
                    const rev = pfd[0].revents;
                    if ((rev & linux.POLL.NVAL) != 0) return error.ReadFailed;
                    if ((rev & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) != 0) return;
                },
                .INTR => continue,
                else => return error.ReadFailed,
            }
        }
    } else {
        try io.sleep(.fromMilliseconds(50), .awake);
    }
}

fn drainSelectWork(
    comptime Event: type,
    comptime T: type,
    sel: *std.Io.Select(Event),
    work_result: *?(agent.SessionError!T),
) void {
    while (sel.cancel()) |ev| {
        switch (ev) {
            .work => |res| work_result.* = res,
            .signal, .stdin_eof => {},
        }
    }
}

fn runMonitored(
    comptime T: type,
    io: std.Io,
    sigs: *const signals.SignalWatcher,
    cancel_on_stdin_eof: bool,
    canceled_by_stdin_eof: ?*bool,
    work_fn: anytype,
    work_args: std.meta.ArgsTuple(@TypeOf(work_fn)),
) SelectError!T {
    const Event = union(enum) {
        work: agent.SessionError!T,
        signal: void,
        stdin_eof: StdinWatchResult,
    };

    var sel_buf: [3]Event = undefined;
    var sel = std.Io.Select(Event).init(io, &sel_buf);
    var work_started = false;
    errdefer if (!work_started) sel.cancelDiscard();

    // Spawn watchers BEFORE the work task so any ConcurrencyUnavailable failure
    // aborts cleanly without starting an unmonitored turn/close or leaking reports.
    try sel.concurrent(.signal, watchSignalTask, .{ sigs, io });
    if (cancel_on_stdin_eof) {
        try sel.concurrent(.stdin_eof, watchStdinEofTask, .{io});
    }
    try sel.concurrent(.work, work_fn, work_args);
    work_started = true;

    var work_result: ?(agent.SessionError!T) = null;

    while (true) {
        const ev = sel.await() catch {
            drainSelectWork(Event, T, &sel, &work_result);
            break;
        };
        switch (ev) {
            .work => |res| {
                work_result = res;
                sel.cancelDiscard();
                break;
            },
            .signal => {
                drainSelectWork(Event, T, &sel, &work_result);
                break;
            },
            .stdin_eof => |status| switch (status) {
                .eof => {
                    if (canceled_by_stdin_eof) |flag| flag.* = true;
                    drainSelectWork(Event, T, &sel, &work_result);
                    break;
                },
                // Never treat watcher cancellation or unexpected stdin read errors as EOF;
                // keep monitoring the running work task and signal watcher.
                .canceled, .read_error => continue,
            },
        }
    }

    return work_result orelse error.Canceled;
}

fn runTurnWithSelect(
    gpa: std.mem.Allocator,
    io: std.Io,
    session: *agent.Session,
    opts: agent.TurnOptions,
    sigs: *const signals.SignalWatcher,
    cancel_on_stdin_eof: bool,
    canceled_by_stdin_eof: *bool,
) SelectError!agent.TurnReport {
    return runMonitored(
        agent.TurnReport,
        io,
        sigs,
        cancel_on_stdin_eof,
        canceled_by_stdin_eof,
        runTurnTask,
        .{ session, io, gpa, opts },
    );
}

fn runCloseWithSignals(
    gpa: std.mem.Allocator,
    io: std.Io,
    store: *const agent.SessionStore,
    session_id: []const u8,
    opts: agent.CloseOptions,
    sigs: *const signals.SignalWatcher,
) SelectError!agent.CloseReport {
    return runMonitored(
        agent.CloseReport,
        io,
        sigs,
        false,
        null,
        runCloseTask,
        .{ store, io, gpa, session_id, opts },
    );
}

// ============================================================================
// Environment, state root, and pipe helpers
// ============================================================================

fn detectCaller(env: *const std.process.Environ.Map) agent.Caller {
    if (env.get("AGENT_CALLER")) |raw| {
        if (agent.config.parseCaller(raw)) |c| return c;
    }
    const is_claude = isNonEmpty(env.get("CLAUDECODE")) or isNonEmpty(env.get("CLAUDE_CODE_SESSION_ID"));
    const is_codex = isNonEmpty(env.get("CODEX_THREAD_ID"));
    if (is_claude and !is_codex) return .claude;
    if (is_codex and !is_claude) return .codex;
    return .shell;
}

fn isNonEmpty(opt: ?[]const u8) bool {
    const s = opt orelse return false;
    return s.len > 0;
}

const ResolvedProgram = struct {
    path: []const u8,
    owned: bool,
};

fn resolveCodexProgram(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
) std.mem.Allocator.Error!ResolvedProgram {
    const raw: []const u8 = blk: {
        if (env.get("AGENT_CODEX_BIN")) |p| {
            if (p.len > 0) break :blk p;
        }
        if (env.get("CODEX_BIN")) |p| {
            if (p.len > 0) break :blk p;
        }
        return .{ .path = "codex", .owned = false };
    };
    if (std.mem.indexOfScalar(u8, raw, '/') != null and !std.fs.path.isAbsolute(raw)) {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.process.currentPath(io, &cwd_buf)) |n| {
            const abs = try std.fs.path.resolve(gpa, &.{ cwd_buf[0..n], raw });
            return .{ .path = abs, .owned = true };
        } else |_| {}
    }
    return .{ .path = raw, .owned = false };
}

fn codexOptions(program: []const u8, env: *const std.process.Environ.Map) agent.CodexOptions {
    return .{
        .program = program,
        .parent_env = env,
        .parent_path = env.get("PATH"),
    };
}

/// Verifies `--cancel-on-stdin-eof` has a pipe/FIFO stdin before dispatch.
fn verifyStdinEofPipe(io: std.Io, enabled: bool) bool {
    if (!enabled) return true;
    const stdin_file = std.Io.File.stdin();
    const st = stdin_file.stat(io) catch {
        writeErr(io, "agent: --cancel-on-stdin-eof requires stdin to be a pipe or FIFO\n");
        return false;
    };
    if (st.kind != .named_pipe) {
        writeErrFmt(io, "agent: --cancel-on-stdin-eof requires stdin to be a pipe or FIFO (got {s})\n", .{@tagName(st.kind)});
        return false;
    }
    return true;
}

const ResolvedStateRoot = struct {
    abs_path: []u8,
    custom: bool,

    fn deinit(self: *ResolvedStateRoot, gpa: std.mem.Allocator) void {
        gpa.free(self.abs_path);
        self.* = undefined;
    }
};

fn resolveStateRoot(
    gpa: std.mem.Allocator,
    io: std.Io,
    explicit_flag: ?[]const u8,
    env: *const std.process.Environ.Map,
) error{ MissingStateRoot, OutOfMemory }!ResolvedStateRoot {
    const env_state = env.get("AGENT_STATE_DIR");
    const custom = (explicit_flag != null) or isNonEmpty(env_state);

    const raw = try agent.store.resolveStateRoot(gpa, .{
        .state_dir = explicit_flag,
        .env_state_dir = env_state,
        .home_dir = env.get("HOME"),
    });
    defer gpa.free(raw);

    const abs_path: []u8 = if (std.fs.path.isAbsolute(raw))
        try std.fs.path.resolve(gpa, &.{raw})
    else blk: {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        const n = std.process.currentPath(io, &cwd_buf) catch return error.MissingStateRoot;
        break :blk try std.fs.path.resolve(gpa, &.{ cwd_buf[0..n], raw });
    };

    return .{
        .abs_path = abs_path,
        .custom = custom,
    };
}

// ============================================================================
// Stdout / stderr formatting & POSIX shell quoting
// ============================================================================

fn writeStdoutAll(io: std.Io, bytes: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buf);
    try w.interface.writeAll(bytes);
    try w.interface.flush();
}

fn writeStdoutLine(io: std.Io, line: []const u8) !void {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buf);
    try w.interface.writeAll(line);
    try w.interface.writeByte('\n');
    try w.interface.flush();
}

fn writeStdoutAnswer(io: std.Io, output: []const u8) !void {
    var buf: [4096]u8 = undefined;
    var w = std.Io.File.stdout().writerStreaming(io, &buf);
    try w.interface.writeAll(output);
    if (output.len == 0 or output[output.len - 1] != '\n') {
        try w.interface.writeByte('\n');
    }
    try w.interface.flush();
}

fn writeErr(io: std.Io, msg: []const u8) void {
    std.Io.File.stderr().writeStreamingAll(io, msg) catch {};
}

fn writeErrFmt(io: std.Io, comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print(fmt, args) catch {};
    w.interface.flush() catch {};
}

fn writeSessionHeader(io: std.Io, session: *const agent.Session, selection: ?*const agent.Selection) void {
    var buf: [2048]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(io, &buf);
    w.interface.print("Session: {s}\nState: {s}\n", .{
        session.idSlice(),
        session.sessionDirPath(),
    }) catch {};
    if (selection) |sel| {
        w.interface.writeAll("Selection: ") catch {};
        sel.writeExplanationJson(&w.interface) catch {};
        w.interface.writeByte('\n') catch {};
    }
    w.interface.flush() catch {};
}

fn writePosixQuoted(writer: *std.Io.Writer, s: []const u8) std.Io.Writer.Error!void {
    try writer.writeByte('\'');
    for (s) |ch| {
        if (ch == '\'') {
            try writer.writeAll("'\"'\"'");
        } else {
            try writer.writeByte(ch);
        }
    }
    try writer.writeByte('\'');
}

fn writeContinuationCommand(
    io: std.Io,
    session_id: []const u8,
    state_root: *const ResolvedStateRoot,
    explicit_access: ?agent.Access,
) void {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path: []const u8 = if (std.process.executablePath(io, &exe_buf)) |n|
        exe_buf[0..n]
    else |_|
        "agent";

    var buf: [2048]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(io, &buf);
    w.interface.writeAll("To continue this session, run: ") catch return;
    writePosixQuoted(&w.interface, exe_path) catch return;
    w.interface.print(" --resume {s}", .{session_id}) catch return;
    if (explicit_access) |acc| {
        w.interface.print(" --access {s}", .{@tagName(acc)}) catch return;
    }
    if (state_root.custom) {
        w.interface.writeAll(" --state-dir ") catch return;
        writePosixQuoted(&w.interface, state_root.abs_path) catch return;
    }
    w.interface.writeAll(" 'Your next prompt'\n") catch return;
    w.interface.flush() catch {};
}

fn writeCloseCommand(io: std.Io, session_id: []const u8, state_root: *const ResolvedStateRoot) void {
    var exe_buf: [std.fs.max_path_bytes]u8 = undefined;
    const exe_path: []const u8 = if (std.process.executablePath(io, &exe_buf)) |n|
        exe_buf[0..n]
    else |_|
        "agent";

    var buf: [2048]u8 = undefined;
    var w = std.Io.File.stderr().writerStreaming(io, &buf);
    w.interface.writeAll("To close this session, run: ") catch return;
    writePosixQuoted(&w.interface, exe_path) catch return;
    w.interface.print(" --close {s}", .{session_id}) catch return;
    if (state_root.custom) {
        w.interface.writeAll(" --state-dir ") catch return;
        writePosixQuoted(&w.interface, state_root.abs_path) catch return;
    }
    w.interface.writeByte('\n') catch return;
    w.interface.flush() catch {};
}

// ============================================================================
// Error reporting & exit-code classification
// ============================================================================

fn freeErrMsg(gpa: std.mem.Allocator, slot: *[]const u8) void {
    if (slot.*.len > 0) {
        gpa.free(slot.*);
        slot.* = "";
    }
}

fn reportDiagnostic(io: std.Io, err_msg: []const u8, err: anyerror) void {
    if (err_msg.len > 0) {
        writeErrFmt(io, "agent: {s}\n", .{err_msg});
    } else {
        writeErrFmt(io, "agent: {s}\n", .{@errorName(err)});
    }
}

fn writeOutcomeReason(
    io: std.Io,
    prefix: []const u8,
    reason: []const u8,
    stdin_eof_cancel: bool,
) void {
    if (stdin_eof_cancel and std.mem.indexOf(u8, reason, "canceled on stdin EOF") == null) {
        const generic_cancel = "context canceled";
        if (std.mem.indexOf(u8, reason, generic_cancel)) |idx| {
            writeErrFmt(io, "{s}{s}canceled on stdin EOF{s}\n", .{
                prefix,
                reason[0..idx],
                reason[idx + generic_cancel.len ..],
            });
            return;
        }
        writeErrFmt(io, "{s}canceled on stdin EOF: {s}\n", .{ prefix, reason });
        return;
    }
    writeErrFmt(io, "{s}{s}\n", .{ prefix, reason });
}

fn reportSessionError(io: std.Io, err_msg: []const u8, err: SelectError, session_id: []const u8) void {
    if (err_msg.len > 0) {
        writeErrFmt(io, "agent: {s}\n", .{err_msg});
        return;
    }
    switch (err) {
        error.SessionNotFound => writeErrFmt(io, "agent: session {s} was not found\n", .{session_id}),
        error.SessionBusy => writeErrFmt(io, "agent: session {s} is currently locked by another active owner\n", .{session_id}),
        error.SessionClosed => writeErrFmt(io, "agent: session {s} is closed or closing\n", .{session_id}),
        error.SessionUncertain => writeErrFmt(io, "agent: session {s} is uncertain and cannot be resumed\n", .{session_id}),
        error.InvalidSessionId => writeErrFmt(io, "agent: invalid session ID \"{s}\"\n", .{session_id}),
        error.MissingNativeSession => writeErrFmt(io, "agent: session {s} has no retained native session\n", .{session_id}),
        error.CheckpointFailed => writeErr(io, "agent: failed to persist session checkpoint durably\n"),
        error.UnsafePath => writeErr(io, "agent: unsafe session path or permissions\n"),
        error.CorruptSession => writeErrFmt(io, "agent: session {s} metadata is corrupt\n", .{session_id}),
        error.UnsupportedVersion => writeErrFmt(io, "agent: session {s} uses an unsupported record schema version (schema v2 required)\n", .{session_id}),
        error.ConcurrencyUnavailable => writeErr(io, "agent: unable to start concurrent signal/stdin watcher (concurrency unavailable)\n"),
        else => writeErrFmt(io, "agent: {s}\n", .{@errorName(err)}),
    }
}

fn sessionErrorExitCode(err: SelectError) u8 {
    return switch (err) {
        error.UnsupportedProvider,
        error.UnsupportedToolFilter,
        error.HarnessArgsRequiresFullAccess,
        error.ForbiddenHarnessArg,
        error.InvalidSchema,
        error.BlankPrompt,
        error.InvalidWorkdir,
        error.MissingCodexHome,
        error.SelectionConflict,
        error.InvalidEffort,
        error.InvalidSessionId,
        error.MissingStateRoot,
        => 2,
        else => 1,
    };
}

fn trimTrailingSlashes(path: []const u8) []const u8 {
    var end = path.len;
    while (end > 1 and path[end - 1] == '/') {
        end -= 1;
    }
    return path[0..end];
}
