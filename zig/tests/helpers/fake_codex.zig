//! Self-contained Zig 0.17.1 fake `codex` CLI executable for Sprint 0019 tests.
//!
//! Simulates `codex exec --json`, `codex exec ... resume -- <id> -`, and
//! `codex archive <id>` with nested rollout files under
//! `$CODEX_HOME/sessions/YYYY/MM/DD/rollout-...-<thread_id>.jsonl`.
//!
//! Control precedence (env var overrides `$CODEX_HOME/<file>`):
//!   - Mode:      `FAKE_CODEX_MODE`      > `$CODEX_HOME/mode`      > `"ok"`
//!   - Answer:    `FAKE_CODEX_ANSWER`    > `$CODEX_HOME/answer`    > default
//!   - Thread ID: `FAKE_CODEX_THREAD_ID` > `$CODEX_HOME/thread_id` > deterministic UUID
//!   - Trace:     `FAKE_CODEX_TRACE_FILE` (plus `$CODEX_HOME/trace.jsonl` when `CODEX_HOME` set)
//!   - Delay ms:  `FAKE_CODEX_DELAY_MS`  > `$CODEX_HOME/delay_ms`  > `200`
//!   - Retain ms: `FAKE_CODEX_RETAIN_MS` > `$CODEX_HOME/retain_ms` > `15000`
//!
//! Supported modes:
//!   ok, uncertain (alias crash-after-thread), crash-before-thread, hang,
//!   hang-ignore-term (alias term-ignore), slow, norollout, unchanged-rollout,
//!   stream, chunked-stream, partial-line, retained-output, retained-input,
//!   invalid-answer, stderr-flood, archive-fail, env-probe,
//!   error-then-complete, turn-failed, unknown-event, duplicate-thread,
//!   wrong-thread-id, missing-answer.

const std = @import("std");
const builtin = @import("builtin");

var g_signal_received = std.atomic.Value(i32).init(0);

fn onSignal(sig: std.os.linux.SIG) callconv(.c) void {
    g_signal_received.store(@intCast(@backingInt(sig)), .release);
}

const leak_env_names = [_][]const u8{
    "PLANTED_SECRET",
    "ANTHROPIC_API_KEY",
    "ANTHROPIC_BASE_URL",
    "ANTHROPIC_AUTH_TOKEN",
    "CLAUDE_CODE_OAUTH_TOKEN",
    "OPENAI_API_KEY",
    "DIFFUSION_API_KEY",
    "FAKE_SECRET",
};

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        var ebuf: [256]u8 = undefined;
        var ew = std.Io.File.stderr().writerStreaming(init.io, &ebuf);
        ew.interface.print("fake-codex internal error: {s}\n", .{@errorName(err)}) catch {};
        ew.interface.flush() catch {};
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    const argv = try init.minimal.args.toSlice(arena);
    const codex_home = init.environ_map.get("CODEX_HOME");
    const env_mode = init.environ_map.get("FAKE_CODEX_MODE");

    // Zero-argument smoke invocation (Wave 0 harness test compatibility).
    if (argv.len <= 1 and (env_mode == null or env_mode.?.len == 0)) {
        try writeStdout(io, "{\"type\":\"stub\"}\n", false);
        return 0;
    }

    const mode = try resolveControlString(io, arena, codex_home, env_mode, "mode", "ok");
    const trace_file_env = init.environ_map.get("FAKE_CODEX_TRACE_FILE");

    // Record call count + argv line + check for leaked secret env vars.
    const call_num = if (codex_home) |home| blk: {
        try checkLeaks(io, arena, home, argv[1..], init.environ_map);
        break :blk try recordCall(io, arena, home, argv[1..]);
    } else @as(u64, 1);

    // Handle `codex archive <thread_id>`.
    if (argv.len >= 2 and std.mem.eql(u8, argv[1], "archive")) {
        try recordTrace(io, gpa, codex_home, trace_file_env, call_num, argv[1..], "", init.environ_map);
        return handleArchive(io, gpa, arena, codex_home, mode, argv[1..]);
    }

    // Parse argv flags (`--output-schema <path>`, `resume -- <id> -`).
    var resume_id: ?[]const u8 = null;
    var has_output_schema = false;
    var i: usize = 1;
    while (i < argv.len) : (i += 1) {
        const a: []const u8 = argv[i];
        if (std.mem.eql(u8, a, "--") and i + 1 < argv.len) {
            const next: []const u8 = argv[i + 1];
            if (!std.mem.eql(u8, next, "-")) {
                resume_id = next;
            }
            break;
        }
        if (std.mem.eql(u8, a, "--output-schema") and i + 1 < argv.len) {
            has_output_schema = true;
            i += 1;
        }
    }

    const retain_ms = parseControlU64(io, arena, codex_home, init.environ_map.get("FAKE_CODEX_RETAIN_MS"), "retain_ms", 15_000);
    const delay_ms = parseControlU64(io, arena, codex_home, init.environ_map.get("FAKE_CODEX_DELAY_MS"), "delay_ms", 200);

    // Handle stdin (in `retained-input`, a grandchild holds stdin open without reading it).
    var prompt_bytes: []const u8 = "";
    if (std.mem.eql(u8, mode, "retained-input")) {
        if (builtin.os.tag == .linux) {
            const child_pid = try spawnRetainedInputChild(retain_ms);
            redirectStdFdsToDevNull(true, false, false);
            if (codex_home) |home| {
                var pbuf: [32]u8 = undefined;
                const ptext = std.fmt.bufPrint(&pbuf, "{d}\n", .{child_pid}) catch unreachable;
                try writeHomeFile(io, arena, home, "retained", ptext);
            }
        }
    } else {
        prompt_bytes = try readStdinBounded(io, arena, 1024 * 1024);
        if (codex_home) |home| {
            const prompt_line = try std.fmt.allocPrint(arena, "{s}\n", .{prompt_bytes});
            try appendHomeFile(io, arena, home, "prompts", prompt_line);
        }
    }

    // Record structured trace JSONL (argv + cwd + stdin + env) and optional env-probe file.
    try recordTrace(io, gpa, codex_home, trace_file_env, call_num, argv[1..], prompt_bytes, init.environ_map);
    if (std.mem.eql(u8, mode, "env-probe")) {
        if (codex_home) |home| {
            try writeEnvProbe(io, gpa, arena, home, init.environ_map);
        }
    }

    // Crash before thread.started (no rollout, no native_id).
    if (std.mem.eql(u8, mode, "crash-before-thread")) {
        try writeStderr(io, "simulated pre-thread crash\n");
        return 1;
    }

    const chunked = std.mem.eql(u8, mode, "chunked-stream");

    // Determine thread UUID.
    const thread_id: []const u8 = if (std.mem.eql(u8, mode, "wrong-thread-id"))
        "ffffffff-ffff-4fff-8fff-ffffffffffff"
    else if (resume_id) |rid|
        rid
    else blk: {
        const override = try resolveControlString(io, arena, codex_home, init.environ_map.get("FAKE_CODEX_THREAD_ID"), "thread_id", "");
        if (override.len > 0) break :blk override;
        break :blk try std.fmt.allocPrint(arena, "00000000-0000-4000-8000-{d:0>12}", .{call_num});
    };

    // Create or append to nested rollout BEFORE emitting `thread.started` (matching real
    // codex-cli so instant cancellation right after `thread.started` still leaves a valid
    // rollout file on disk for subsequent `codex archive`).
    if (!std.mem.eql(u8, mode, "norollout") and !std.mem.eql(u8, mode, "unchanged-rollout")) {
        if (codex_home) |home| {
            const date_sub = try resolveControlString(io, arena, home, null, "rollout_date", "2026/12/09");
            try touchRollout(io, gpa, arena, home, date_sub, thread_id, call_num);
        }
    }

    // Emit thread.started.
    const thread_evt = try std.fmt.allocPrint(arena, "{{\"type\":\"thread.started\",\"thread_id\":\"{s}\"}}\n", .{thread_id});
    try writeStdout(io, thread_evt, chunked);
    if (std.mem.eql(u8, mode, "duplicate-thread")) {
        try writeStdout(io, thread_evt, chunked);
    }

    // Emit turn.started.
    try writeStdout(io, "{\"type\":\"turn.started\"}\n", chunked);

    // Scenario branches.
    if (std.mem.eql(u8, mode, "uncertain") or std.mem.eql(u8, mode, "crash-after-thread")) {
        try writeStderr(io, "simulated transport loss\n");
        return 1;
    }

    if (std.mem.eql(u8, mode, "turn-failed")) {
        try writeStdout(io, "{\"type\":\"turn.failed\",\"error\":{\"message\":\"simulated turn failure\"}}\n", chunked);
        return 1;
    }

    if (std.mem.eql(u8, mode, "partial-line")) {
        // Deliberately write an unterminated partial JSONL line and exit 0.
        try writeStdout(io, "{\"type\":\"item.completed\",\"item\":{\"id\":\"item_0\",\"type\":\"agent_message\",\"text\":\"trunc", false);
        return 0;
    }

    if (std.mem.eql(u8, mode, "invalid-utf8-stderr")) {
        // Write > 20 KiB of 3-byte UTF-8 plus raw invalid bytes so RingTail wraps mid-codepoint.
        var chunk: [300]u8 = undefined;
        var off: usize = 0;
        while (off < chunk.len) : (off += 3) {
            chunk[off] = 0xE2;
            chunk[off + 1] = 0x82;
            chunk[off + 2] = 0xAC; // '€'
        }
        var k: usize = 0;
        while (k < 80) : (k += 1) {
            try writeStderr(io, &chunk);
        }
        try writeStderr(io, &.{ 0xFF, 0xFE, 0xE2, 0x82, '\n' });
        return 1;
    }

    if (std.mem.eql(u8, mode, "oversized-error-event")) {
        // Emit a > 1.2 MiB `error.message` event and exit 1.
        const msg_len: usize = 1_250_000;
        const payload = try gpa.alloc(u8, msg_len);
        defer gpa.free(payload);
        @memset(payload, 'A');
        try writeStdout(io, "{\"type\":\"error\",\"message\":\"", false);
        try writeStdout(io, payload, false);
        try writeStdout(io, "\"}\n", false);
        return 1;
    }

    if (std.mem.eql(u8, mode, "hang")) {
        return handleHang(io, arena, codex_home, false, retain_ms);
    }

    if (std.mem.eql(u8, mode, "hang-ignore-term") or std.mem.eql(u8, mode, "term-ignore")) {
        return handleHang(io, arena, codex_home, true, retain_ms);
    }

    if (std.mem.eql(u8, mode, "slow")) {
        sleepMs(delay_ms);
    } else if (std.mem.eql(u8, mode, "stream")) {
        if (codex_home) |home| {
            const observed_path = try std.fs.path.join(arena, &.{ home, "observed" });
            var seen = false;
            var attempts: usize = 0;
            while (attempts < 200) : (attempts += 1) {
                if (pathExists(io, observed_path)) {
                    seen = true;
                    break;
                }
                sleepMs(25);
            }
            try writeHomeFile(io, arena, home, "streamed", if (seen) "yes\n" else "no\n");
        }
    } else if (std.mem.eql(u8, mode, "stderr-flood")) {
        // Write > 128 KiB to stderr to exercise bounded stderr tail draining.
        var line_buf: [128]u8 = undefined;
        var k: usize = 0;
        while (k < 2048) : (k += 1) {
            const msg = std.fmt.bufPrint(&line_buf, "fake-codex stderr-flood diagnostic line {d:0>6} padding-0123456789abcdef\n", .{k}) catch unreachable;
            try writeStderr(io, msg);
        }
    } else if (std.mem.eql(u8, mode, "error-then-complete")) {
        try writeStdout(io, "{\"type\":\"error\",\"message\":\"transient diagnostic warning\"}\n", chunked);
    } else if (std.mem.eql(u8, mode, "unknown-event")) {
        try writeStdout(io, "{\"type\":\"custom.progress\",\"step\":1,\"detail\":\"working\"}\n", chunked);
    }

    if (std.mem.eql(u8, mode, "missing-answer")) {
        try writeStdout(
            io,
            "{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":10,\"cached_input_tokens\":4,\"output_tokens\":7,\"reasoning_output_tokens\":2}}\n",
            chunked,
        );
        return 0;
    }

    // Build item.completed event.
    const raw_answer_json = if (codex_home) |home|
        readHomeFileTrimmed(io, arena, home, "answer_raw_json")
    else
        null;

    var item_out: std.ArrayList(u8) = .empty;
    defer item_out.deinit(gpa);
    try item_out.appendSlice(gpa, "{\"type\":\"item.completed\",\"item\":{\"id\":\"item_0\",\"type\":\"agent_message\",\"text\":");
    if (raw_answer_json) |raw| {
        try item_out.appendSlice(gpa, raw);
    } else {
        const default_answer = if (std.mem.eql(u8, mode, "invalid-answer"))
            "not valid json {"
        else if (has_output_schema)
            "{\"ok\":true}"
        else
            try std.fmt.allocPrint(arena, "answer {d}", .{call_num});
        const answer_text = try resolveControlString(
            io,
            arena,
            codex_home,
            init.environ_map.get("FAKE_CODEX_ANSWER"),
            "answer",
            default_answer,
        );
        try appendJsonString(gpa, &item_out, answer_text);
    }
    try item_out.appendSlice(gpa, "}}\n");
    try writeStdout(io, item_out.items, chunked);

    try writeStdout(
        io,
        "{\"type\":\"turn.completed\",\"usage\":{\"input_tokens\":10,\"cached_input_tokens\":4,\"output_tokens\":7,\"reasoning_output_tokens\":2}}\n",
        chunked,
    );

    if (std.mem.eql(u8, mode, "retained-output") or std.mem.eql(u8, mode, "retained-partial-line")) {
        if (std.mem.eql(u8, mode, "retained-partial-line")) {
            // Write an unterminated trailing JSONL fragment while a descendant holds stdout open.
            try writeStdout(io, "{\"type\":\"trailing-unterminated", false);
        } else {
            try writeStderr(io, "diagnostic before exit\n");
        }
        if (builtin.os.tag == .linux) {
            const child_pid = try spawnRetainedOutputChild(retain_ms);
            if (codex_home) |home| {
                var pbuf: [32]u8 = undefined;
                const ptext = std.fmt.bufPrint(&pbuf, "{d}\n", .{child_pid}) catch unreachable;
                try writeHomeFile(io, arena, home, "retained", ptext);
            }
        }
    }

    return 0;
}

fn handleArchive(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    codex_home: ?[]const u8,
    mode: []const u8,
    args: []const [:0]const u8,
) !u8 {
    const archive_mode = if (codex_home) |home|
        readHomeFileTrimmed(io, arena, home, "archive_mode")
    else
        null;

    if (std.mem.eql(u8, mode, "archive-hang") or
        (archive_mode != null and std.mem.eql(u8, archive_mode.?, "hang")))
    {
        return handleHang(io, arena, codex_home, false, 15_000);
    }

    if (std.mem.eql(u8, mode, "archive-fail") or
        (archive_mode != null and std.mem.eql(u8, archive_mode.?, "fail")))
    {
        try writeStderr(io, "simulated archive failure\n");
        return 1;
    }

    const home = codex_home orelse {
        try writeStderr(io, "CODEX_HOME is not set\n");
        return 1;
    };
    if (args.len < 2 or args[1].len == 0) {
        try writeStderr(io, "missing thread id for archive\n");
        return 1;
    }
    const thread_id: []const u8 = args[1];
    const found = try findRollout(io, gpa, arena, home, thread_id) orelse {
        const msg = try std.fmt.allocPrint(arena, "no rollout for {s}\n", .{thread_id});
        try writeStderr(io, msg);
        return 1;
    };

    const archived_dir = try std.fs.path.join(arena, &.{ home, "archived_sessions" });
    try std.Io.Dir.cwd().createDirPath(io, archived_dir);

    const base = std.fs.path.basename(found);
    const dst = try std.fs.path.join(arena, &.{ archived_dir, base });
    try std.Io.Dir.cwd().rename(found, .cwd(), dst, io);
    return 0;
}

fn handleHang(
    io: std.Io,
    arena: std.mem.Allocator,
    codex_home: ?[]const u8,
    ignore_term_grandchild: bool,
    retain_ms: u64,
) !u8 {
    if (builtin.os.tag != .linux) {
        sleepMs(120_000);
        return 1;
    }
    const linux = std.os.linux;

    const child_pid = if (ignore_term_grandchild)
        try spawnTermIgnoringGrandchild(retain_ms)
    else
        try spawnSleeperChild(120_000);

    // Install signal handlers BEFORE writing `pids` so callers signaling as soon as `pids` appears
    // never race past handler installation.
    var sa: linux.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.INT, &sa, null);
    _ = linux.sigaction(.TERM, &sa, null);

    if (codex_home) |home| {
        const self_pid = linux.getpid();
        const ppid = linux.getppid();
        const pids_line = try std.fmt.allocPrint(arena, "{d} {d} {d}\n", .{ self_pid, child_pid, ppid });
        try writeHomeFile(io, arena, home, "pids", pids_line);
        if (ignore_term_grandchild) {
            const ret_line = try std.fmt.allocPrint(arena, "{d}\n", .{child_pid});
            try writeHomeFile(io, arena, home, "retained", ret_line);
        }
    }

    var elapsed_ms: u64 = 0;
    while (elapsed_ms < 120_000) : (elapsed_ms += 25) {
        const sig = g_signal_received.load(.acquire);
        if (sig != 0) {
            if (ignore_term_grandchild) {
                // Exit immediately while leaving the TERM-ignoring grandchild
                // alive and holding stdout open (tests waitid(WNOWAIT)+SIGKILL).
                return 143;
            }
            _ = linux.kill(child_pid, .TERM);
            var status: i32 = 0;
            _ = linux.wait4(child_pid, &status, 0, null);
            if (codex_home) |home| {
                try appendHomeFile(io, arena, home, "interrupts", "interrupted\n");
            }
            return 130;
        }
        sleepMs(25);
    }
    return 1;
}

fn spawnSleeperChild(duration_ms: u64) !std.os.linux.pid_t {
    const linux = std.os.linux;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) {
        redirectStdFdsToDevNull(true, true, true);
        sleepMsRaw(duration_ms);
        linux.exit_group(0);
    }
    return @intCast(rc);
}

fn spawnRetainedOutputChild(duration_ms: u64) !std.os.linux.pid_t {
    const linux = std.os.linux;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) {
        // Keep stdout (1) and stderr (2) open; detach stdin (0).
        redirectStdFdsToDevNull(true, false, false);
        sleepMsRaw(duration_ms);
        linux.exit_group(0);
    }
    return @intCast(rc);
}

fn spawnRetainedInputChild(duration_ms: u64) !std.os.linux.pid_t {
    const linux = std.os.linux;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) {
        // Keep stdin (0) open without reading; detach stdout (1) and stderr (2).
        redirectStdFdsToDevNull(false, true, true);
        sleepMsRaw(duration_ms);
        linux.exit_group(0);
    }
    return @intCast(rc);
}

fn spawnTermIgnoringGrandchild(duration_ms: u64) !std.os.linux.pid_t {
    const linux = std.os.linux;
    const rc = linux.fork();
    if (linux.errno(rc) != .SUCCESS) return error.ForkFailed;
    if (rc == 0) {
        // Ignore SIGTERM and SIGINT and hold stdout (1) open!
        var ign: linux.Sigaction = .{
            .handler = .{ .handler = linux.SIG.IGN },
            .mask = linux.sigemptyset(),
            .flags = 0,
        };
        _ = linux.sigaction(.TERM, &ign, null);
        _ = linux.sigaction(.INT, &ign, null);
        redirectStdFdsToDevNull(true, false, true);
        sleepMsRaw(duration_ms);
        linux.exit_group(0);
    }
    return @intCast(rc);
}

fn redirectStdFdsToDevNull(stdin_flag: bool, stdout_flag: bool, stderr_flag: bool) void {
    const linux = std.os.linux;
    const fd_rc = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return;
    const devnull: linux.fd_t = @intCast(fd_rc);
    if (stdin_flag and devnull != 0) _ = linux.dup2(devnull, 0);
    if (stdout_flag and devnull != 1) _ = linux.dup2(devnull, 1);
    if (stderr_flag and devnull != 2) _ = linux.dup2(devnull, 2);
    if (devnull > 2) _ = linux.close(devnull);
}

fn sleepMs(ms: u64) void {
    if (builtin.os.tag == .linux) {
        sleepMsRaw(ms);
    }
}

fn sleepMsRaw(ms: u64) void {
    const linux = std.os.linux;
    const req: linux.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = linux.nanosleep(&req, null);
}

fn writeStdout(io: std.Io, bytes: []const u8, chunked: bool) !void {
    const stdout = std.Io.File.stdout();
    if (!chunked) {
        try stdout.writeStreamingAll(io, bytes);
        return;
    }
    var offset: usize = 0;
    while (offset < bytes.len) {
        const step = @min(@as(usize, 7), bytes.len - offset);
        try stdout.writeStreamingAll(io, bytes[offset .. offset + step]);
        offset += step;
        if (offset < bytes.len) sleepMs(2);
    }
}

fn writeStderr(io: std.Io, bytes: []const u8) !void {
    try std.Io.File.stderr().writeStreamingAll(io, bytes);
}

fn readStdinBounded(io: std.Io, arena: std.mem.Allocator, max_bytes: usize) ![]const u8 {
    const stdin = std.Io.File.stdin();
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < max_bytes) {
        const remaining = max_bytes - out.items.len;
        const slice = buf[0..@min(buf.len, remaining)];
        const n = stdin.readStreaming(io, &.{slice}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try out.appendSlice(arena, slice[0..n]);
    }
    return out.items;
}

fn pathExists(io: std.Io, path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

fn readHomeFileTrimmed(io: std.Io, arena: std.mem.Allocator, home: []const u8, rel: []const u8) ?[]const u8 {
    const path = std.fs.path.join(arena, &.{ home, rel }) catch return null;
    const f = std.Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < 64 * 1024) {
        const n = f.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        out.appendSlice(arena, buf[0..n]) catch return null;
    }
    return std.mem.trimEnd(u8, out.items, " \t\r\n");
}

fn resolveControlString(
    io: std.Io,
    arena: std.mem.Allocator,
    codex_home: ?[]const u8,
    env_val: ?[]const u8,
    file_name: []const u8,
    default_val: []const u8,
) ![]const u8 {
    if (env_val) |v| {
        if (v.len > 0) return v;
    }
    if (codex_home) |home| {
        if (readHomeFileTrimmed(io, arena, home, file_name)) |v| {
            if (v.len > 0) return v;
        }
    }
    return default_val;
}

fn parseControlU64(
    io: std.Io,
    arena: std.mem.Allocator,
    codex_home: ?[]const u8,
    env_val: ?[]const u8,
    file_name: []const u8,
    default_val: u64,
) u64 {
    const raw = resolveControlString(io, arena, codex_home, env_val, file_name, "") catch return default_val;
    if (raw.len == 0) return default_val;
    return std.fmt.parseInt(u64, raw, 10) catch default_val;
}

fn writeHomeFile(io: std.Io, arena: std.mem.Allocator, home: []const u8, rel: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, home);
    const path = try std.fs.path.join(arena, &.{ home, rel });
    const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
    defer f.close(io);
    try f.writeStreamingAll(io, data);
}

fn appendFile(io: std.Io, path: []const u8, data: []const u8) !void {
    const f = std.Io.Dir.cwd().openFile(io, path, .{ .mode = .read_write }) catch |err| switch (err) {
        error.FileNotFound => try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = false, .read = true }),
        else => return err,
    };
    defer f.close(io);
    const end_offset = try f.length(io);
    try f.writePositionalAll(io, data, end_offset);
}

fn appendHomeFile(io: std.Io, arena: std.mem.Allocator, home: []const u8, rel: []const u8, data: []const u8) !void {
    try std.Io.Dir.cwd().createDirPath(io, home);
    const path = try std.fs.path.join(arena, &.{ home, rel });
    try appendFile(io, path, data);
}

fn formatArgsLine(arena: std.mem.Allocator, args: []const [:0]const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (args, 0..) |a, idx| {
        if (idx > 0) try out.append(arena, ' ');
        try out.appendSlice(arena, a);
    }
    try out.append(arena, '\n');
    return out.items;
}

fn recordCall(io: std.Io, arena: std.mem.Allocator, home: []const u8, args: []const [:0]const u8) !u64 {
    const line = try formatArgsLine(arena, args);
    try appendHomeFile(io, arena, home, "calls", line);

    const calls_path = try std.fs.path.join(arena, &.{ home, "calls" });
    const f = try std.Io.Dir.cwd().openFile(io, calls_path, .{});
    defer f.close(io);
    var count: u64 = 0;
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = f.readStreaming(io, &.{&buf}) catch break;
        if (n == 0) break;
        for (buf[0..n]) |b| {
            if (b == '\n') count += 1;
        }
    }
    return if (count == 0) 1 else count;
}

fn checkLeaks(
    io: std.Io,
    arena: std.mem.Allocator,
    home: []const u8,
    args: []const [:0]const u8,
    env: *const std.process.Environ.Map,
) !void {
    for (leak_env_names) |key| {
        if (env.get(key) != null) {
            const line = try formatArgsLine(arena, args);
            try appendHomeFile(io, arena, home, "leaks", line);
            return;
        }
    }
}

fn writeEnvProbe(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    home: []const u8,
    env: *const std.process.Environ.Map,
) !void {
    const Pair = struct { k: []const u8, v: []const u8 };
    var pairs: std.ArrayList(Pair) = .empty;
    defer pairs.deinit(gpa);

    var it = env.iterator();
    while (it.next()) |entry| {
        try pairs.append(gpa, .{ .k = entry.key_ptr.*, .v = entry.value_ptr.* });
    }
    std.mem.sort(Pair, pairs.items, {}, struct {
        fn lessThan(_: void, a: Pair, b: Pair) bool {
            return std.mem.order(u8, a.k, b.k) == .lt;
        }
    }.lessThan);

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    for (pairs.items) |p| {
        try out.appendSlice(gpa, p.k);
        try out.append(gpa, '=');
        try out.appendSlice(gpa, p.v);
        try out.append(gpa, '\n');
    }
    try writeHomeFile(io, arena, home, "env", out.items);
}

fn recordTrace(
    io: std.Io,
    gpa: std.mem.Allocator,
    codex_home: ?[]const u8,
    trace_file_env: ?[]const u8,
    call_num: u64,
    args: []const [:0]const u8,
    stdin_bytes: []const u8,
    env: *const std.process.Environ.Map,
) !void {
    if (codex_home == null and (trace_file_env == null or trace_file_env.?.len == 0)) return;

    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const cwd_len = std.process.currentPath(io, &cwd_buf) catch 0;
    const cwd = cwd_buf[0..cwd_len];

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);

    try out.appendSlice(gpa, "{\"call\":");
    var num_buf: [32]u8 = undefined;
    try out.appendSlice(gpa, std.fmt.bufPrint(&num_buf, "{d}", .{call_num}) catch unreachable);
    try out.appendSlice(gpa, ",\"cwd\":");
    try appendJsonString(gpa, &out, cwd);
    try out.appendSlice(gpa, ",\"argv\":[");
    for (args, 0..) |a, idx| {
        if (idx > 0) try out.append(gpa, ',');
        try appendJsonString(gpa, &out, a);
    }
    try out.appendSlice(gpa, "],\"stdin\":");
    try appendJsonString(gpa, &out, stdin_bytes);
    try out.appendSlice(gpa, ",\"env\":{");

    const Pair = struct { k: []const u8, v: []const u8 };
    var pairs: std.ArrayList(Pair) = .empty;
    defer pairs.deinit(gpa);
    var it = env.iterator();
    while (it.next()) |entry| {
        try pairs.append(gpa, .{ .k = entry.key_ptr.*, .v = entry.value_ptr.* });
    }
    std.mem.sort(Pair, pairs.items, {}, struct {
        fn lessThan(_: void, a: Pair, b: Pair) bool {
            return std.mem.order(u8, a.k, b.k) == .lt;
        }
    }.lessThan);
    for (pairs.items, 0..) |p, idx| {
        if (idx > 0) try out.append(gpa, ',');
        try appendJsonString(gpa, &out, p.k);
        try out.append(gpa, ':');
        try appendJsonString(gpa, &out, p.v);
    }
    try out.appendSlice(gpa, "}}\n");

    if (codex_home) |home| {
        try std.Io.Dir.cwd().createDirPath(io, home);
        const path = try std.fs.path.join(gpa, &.{ home, "trace.jsonl" });
        defer gpa.free(path);
        try appendFile(io, path, out.items);
    }
    if (trace_file_env) |tf| {
        if (tf.len > 0) {
            if (std.fs.path.dirname(tf)) |parent| {
                if (parent.len > 0) std.Io.Dir.cwd().createDirPath(io, parent) catch {};
            }
            try appendFile(io, tf, out.items);
        }
    }
}

fn findRollout(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    home: []const u8,
    thread_id: []const u8,
) !?[]const u8 {
    const sessions_path = try std.fs.path.join(arena, &.{ home, "sessions" });
    var sessions_dir = std.Io.Dir.cwd().openDir(io, sessions_path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir => return null,
        else => return err,
    };
    defer sessions_dir.close(io);

    const suffix = try std.fmt.allocPrint(arena, "-{s}.jsonl", .{thread_id});
    var walker = try sessions_dir.walk(gpa);
    defer walker.deinit();

    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (std.mem.startsWith(u8, entry.basename, "rollout-") and std.mem.endsWith(u8, entry.basename, suffix)) {
            return try std.fs.path.join(arena, &.{ sessions_path, entry.path });
        }
    }
    return null;
}

fn touchRollout(
    io: std.Io,
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    home: []const u8,
    date_sub: []const u8,
    thread_id: []const u8,
    call_num: u64,
) !void {
    const line = try std.fmt.allocPrint(arena, "{{\"turn\":{d}}}\n", .{call_num});
    if (try findRollout(io, gpa, arena, home, thread_id)) |existing| {
        try appendFile(io, existing, line);
        return;
    }

    const nested_dir = try std.fs.path.join(arena, &.{ home, "sessions", date_sub });
    try std.Io.Dir.cwd().createDirPath(io, nested_dir);
    const filename = try std.fmt.allocPrint(arena, "rollout-2026-12-09T00-00-00-{s}.jsonl", .{thread_id});
    const full_path = try std.fs.path.join(arena, &.{ nested_dir, filename });
    try appendFile(io, full_path, line);
}

fn appendJsonString(gpa: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    try out.append(gpa, '"');
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(gpa, "\\\""),
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0x08 => try out.appendSlice(gpa, "\\b"),
            0x0c => try out.appendSlice(gpa, "\\f"),
            else => {
                if (c < 0x20) {
                    var esc: [6]u8 = undefined;
                    const hex = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{c}) catch unreachable;
                    try out.appendSlice(gpa, hex);
                } else {
                    try out.append(gpa, c);
                }
            },
        }
    }
    try out.append(gpa, '"');
}
