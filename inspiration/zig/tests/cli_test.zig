//! Wave 3B: End-to-end single-process CLI tests invoking compiled `agent`
//! (`build_options.agent_bin`) against `fake-codex` (`build_options.fake_codex_bin`).
//!
//! Covers:
//! - `--help`/`-h`, `--version`/`-v`, `--create-config` (0600/0700 + no overwrite), `--explain`
//! - Flag conflict & pre-I/O mode validation matrix (exit 2, zero session dirs created)
//! - Fresh turns, `--` leading-dash prompt, stdout vs stderr separation, POSIX-quoted commands
//! - `AGENT_CODEX_BIN` and `CODEX_BIN` binary overrides
//! - `--resume` (stateless per-invocation `--access` / `--role` / config / `full`, matching/conflicting assertions)
//! - `--close` (non-destructive history retention, archive-fail retry, idempotent re-close)
//! - `--output-schema` (valid, `.invalid_schema` on fresh/resume, resumable `.invalid_output` exit 4)
//! - Exit-code precedence: `signal (129/130/143) > timeout (124) > outcome (0/1/2/3/4)`
//! - `SIGINT`/`SIGTERM`/`SIGHUP` teardown (including TERM-ignoring grandchild) + mixed 2nd-signal fatal
//! - Pipe-only `--cancel-on-stdin-eof` (rejects `/dev/null` & regular file; cancels on pipe EOF)
//! - Real Linux PTY vs non-PTY OSC 7501 exact bytes (`working`/`done`/`error`/`idle` + `REX_BLOCK` gating)

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const build_options = @import("build_options");

const is_linux = builtin.os.tag == .linux;

// ============================================================================
// Sandbox & subprocess helpers
// ============================================================================

const CliSandbox = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    home: []u8,
    state_dir: []u8,
    workdir: []u8,
    codex_home: []u8,
    fake_codex_bin: [:0]u8,

    fn init(gpa: std.mem.Allocator, io: std.Io) !CliSandbox {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();

        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);

        const home = try std.fs.path.join(gpa, &.{ root, "home" });
        errdefer gpa.free(home);
        try std.Io.Dir.cwd().createDirPath(io, home);

        const state_dir = try std.fs.path.join(gpa, &.{ root, "state" });
        errdefer gpa.free(state_dir);

        const workdir = try std.fs.path.join(gpa, &.{ root, "work" });
        errdefer gpa.free(workdir);
        try std.Io.Dir.cwd().createDirPath(io, workdir);

        const codex_home = try std.fs.path.join(gpa, &.{ root, "codex_home" });
        errdefer gpa.free(codex_home);
        try std.Io.Dir.cwd().createDirPath(io, codex_home);

        const fake_codex_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.fake_codex_bin, gpa);
        errdefer gpa.free(fake_codex_bin);

        return .{
            .tmp = tmp,
            .root = root,
            .home = home,
            .state_dir = state_dir,
            .workdir = workdir,
            .codex_home = codex_home,
            .fake_codex_bin = fake_codex_bin,
        };
    }

    fn deinit(self: *CliSandbox, gpa: std.mem.Allocator) void {
        gpa.free(self.fake_codex_bin);
        gpa.free(self.codex_home);
        gpa.free(self.workdir);
        gpa.free(self.state_dir);
        gpa.free(self.home);
        gpa.free(self.root);
        self.tmp.cleanup();
    }

    fn baseEnv(self: *const CliSandbox, gpa: std.mem.Allocator) !std.process.Environ.Map {
        var env = std.process.Environ.Map.init(gpa);
        errdefer env.deinit();
        try env.put("HOME", self.home);
        try env.put("PATH", "/usr/local/bin:/usr/bin:/bin");
        try env.put("LANG", "C.UTF-8");
        try env.put("TZ", "UTC");
        try env.put("CODEX_HOME", self.codex_home);
        try env.put("AGENT_CODEX_BIN", self.fake_codex_bin);
        // Plant unrelated credentials to verify env isolation end-to-end.
        try env.put("PLANTED_SECRET", "top-secret-must-not-leak");
        try env.put("OPENAI_API_KEY", "sk-planted-cli-test");
        try env.put("ANTHROPIC_API_KEY", "sk-ant-planted-cli-test");
        return env;
    }

    fn writeCodexFile(self: *const CliSandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8, data: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, rel });
        defer gpa.free(path);
        if (std.fs.path.dirname(path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
        const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, data);
    }

    fn writeHomeConfig(self: *const CliSandbox, io: std.Io, gpa: std.mem.Allocator, data: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ self.home, ".agent", "config.json" });
        defer gpa.free(path);
        if (std.fs.path.dirname(path)) |parent| {
            try std.Io.Dir.cwd().createDirPath(io, parent);
        }
        const f = try std.Io.Dir.cwd().createFile(io, path, .{ .truncate = true });
        defer f.close(io);
        try f.writeStreamingAll(io, data);
    }

    fn deleteCodexFile(self: *const CliSandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8) !void {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, rel });
        defer gpa.free(path);
        std.Io.Dir.cwd().deleteFile(io, path) catch |err| switch (err) {
            error.FileNotFound => {},
            else => return err,
        };
    }

    fn readCodexFile(self: *const CliSandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8) ![]u8 {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, rel });
        defer gpa.free(path);
        return readFileAlloc(io, gpa, path);
    }

    fn codexFileExists(self: *const CliSandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8) !bool {
        const path = try std.fs.path.join(gpa, &.{ self.codex_home, rel });
        defer gpa.free(path);
        std.Io.Dir.cwd().access(io, path, .{}) catch return false;
        return true;
    }

    fn sessionsDirExists(self: *const CliSandbox, io: std.Io, gpa: std.mem.Allocator) !bool {
        const p1 = try std.fs.path.join(gpa, &.{ self.state_dir, "sessions" });
        defer gpa.free(p1);
        if (std.Io.Dir.cwd().openDir(io, p1, .{})) |d| {
            var dir = d;
            dir.close(io);
            return true;
        } else |_| {}

        const p2 = try std.fs.path.join(gpa, &.{ self.home, ".agent", "sessions" });
        defer gpa.free(p2);
        if (std.Io.Dir.cwd().openDir(io, p2, .{})) |d| {
            var dir = d;
            dir.close(io);
            return true;
        } else |_| {}

        return false;
    }

    fn readSessionJson(self: *const CliSandbox, io: std.Io, gpa: std.mem.Allocator, sid: []const u8) ![]u8 {
        const path = try std.fs.path.join(gpa, &.{ self.state_dir, "sessions", sid, "session.json" });
        defer gpa.free(path);
        return readFileAlloc(io, gpa, path);
    }

    fn sessionDirExists(self: *const CliSandbox, io: std.Io, gpa: std.mem.Allocator, sid: []const u8) !bool {
        const path = try std.fs.path.join(gpa, &.{ self.state_dir, "sessions", sid });
        defer gpa.free(path);
        var d = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
        d.close(io);
        return true;
    }
};

fn readFileAlloc(io: std.Io, gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    const f = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer f.close(io);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [4096]u8 = undefined;
    while (true) {
        const n = f.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0..n]);
    }
    return try out.toOwnedSlice(gpa);
}

const CliResult = struct {
    exit_code: ?u8,
    signal: ?u32,
    stdout: []u8,
    stderr: []u8,

    fn deinit(self: *CliResult, gpa: std.mem.Allocator) void {
        gpa.free(self.stdout);
        gpa.free(self.stderr);
        self.* = undefined;
    }
};

fn runAgent(
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    cwd: ?[]const u8,
    cli_args: []const []const u8,
) !CliResult {
    const abs_agent_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.agent_bin, gpa);
    defer gpa.free(abs_agent_bin);

    var argv: std.ArrayList([]const u8) = .empty;
    defer argv.deinit(gpa);
    try argv.append(gpa, abs_agent_bin);
    try argv.appendSlice(gpa, cli_args);

    var res = try agent.proc.run(gpa, io, .{
        .argv = argv.items,
        .cwd = cwd,
        .environ_map = env,
        .parent_path = env.get("PATH"),
        .max_stdout_capture_bytes = 256 * 1024,
        .max_diagnostic_bytes = 256 * 1024,
        .timeout_ms = 30_000,
    }, .{});
    errdefer res.deinit(gpa);

    const out = try gpa.dupe(u8, res.stdout);
    errdefer gpa.free(out);
    const err_s = try gpa.dupe(u8, res.stderr);
    const term = res.term;
    res.deinit(gpa);

    return switch (term) {
        .exited => |code| .{ .exit_code = code, .signal = null, .stdout = out, .stderr = err_s },
        .signal => |sig| .{ .exit_code = null, .signal = sig, .stdout = out, .stderr = err_s },
        .unknown => .{ .exit_code = null, .signal = null, .stdout = out, .stderr = err_s },
    };
}

fn extractSessionId(stderr: []const u8) ?[]const u8 {
    const prefix = "Session: ";
    const idx = std.mem.indexOf(u8, stderr, prefix) orelse return null;
    const rest = stderr[idx + prefix.len ..];
    if (rest.len < 40) return null;
    const candidate = rest[0..40];
    if (!agent.types.isValidSessionId(candidate)) return null;
    return candidate;
}

fn parsePidsFile(raw: []const u8) ?struct { leader: i32, child: i32 } {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    var it = std.mem.tokenizeScalar(u8, trimmed, ' ');
    const a = it.next() orelse return null;
    const b = it.next() orelse return null;
    const leader = std.fmt.parseInt(i32, a, 10) catch return null;
    const child = std.fmt.parseInt(i32, b, 10) catch return null;
    return .{ .leader = leader, .child = child };
}

fn sleepMs(ms: u64) void {
    if (!is_linux) return;
    const linux = std.os.linux;
    const req: linux.timespec = .{
        .sec = @intCast(ms / 1000),
        .nsec = @intCast((ms % 1000) * std.time.ns_per_ms),
    };
    _ = linux.nanosleep(&req, null);
}

fn waitForCodexFile(sb: *const CliSandbox, io: std.Io, gpa: std.mem.Allocator, rel: []const u8, max_ms: u64) !?[]u8 {
    var elapsed: u64 = 0;
    while (elapsed < max_ms) : (elapsed += 20) {
        if (try sb.codexFileExists(io, gpa, rel)) {
            const content = try sb.readCodexFile(io, gpa, rel);
            if (std.mem.trim(u8, content, " \t\r\n").len > 0) return content;
            gpa.free(content);
        }
        sleepMs(20);
    }
    return null;
}

fn waitForPidDead(pid: i32, max_ms: u64) bool {
    if (!is_linux or pid <= 0) return true;
    const linux = std.os.linux;
    var elapsed: u64 = 0;
    while (elapsed < max_ms) : (elapsed += 20) {
        const rc = linux.kill(pid, @fromBackingInt(@intCast(0)));
        if (linux.errno(rc) == .SRCH) return true;
        sleepMs(20);
    }
    return false;
}

// ============================================================================
// Raw Linux subprocess spawner with controllable stdin (pipe / file / devnull)
// and optional PTY stderr (for signal, stdin-eof, and OSC 7501 tests)
// ============================================================================

const SpawnedAgent = struct {
    pid: std.os.linux.pid_t,
    stdin_write_fd: std.os.linux.fd_t = -1,
    stdout_read_fd: std.os.linux.fd_t = -1,
    stderr_read_fd: std.os.linux.fd_t = -1,
    reaped: bool = false,

    const StdinMode = union(enum) {
        devnull,
        pipe,
        pipe_nonblocking,
        file_fd: std.os.linux.fd_t,
    };

    const StderrMode = enum {
        pipe,
        pty,
    };

    const SpawnOptions = struct {
        ignore_hup: bool = false,
        ignore_int: bool = false,
        max_fsize_bytes: ?u64 = null,
    };

    fn spawn(
        gpa: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        cli_args: []const []const u8,
        stdin_mode: StdinMode,
        stderr_mode: StderrMode,
    ) !SpawnedAgent {
        return spawnWithOptions(gpa, env, cli_args, stdin_mode, stderr_mode, .{});
    }

    fn spawnWithOptions(
        gpa: std.mem.Allocator,
        env: *const std.process.Environ.Map,
        cli_args: []const []const u8,
        stdin_mode: StdinMode,
        stderr_mode: StderrMode,
        opts: SpawnOptions,
    ) !SpawnedAgent {
        const linux = std.os.linux;

        // Build null-terminated argv.
        var argv_buf: std.ArrayList(?[*:0]const u8) = .empty;
        defer {
            for (argv_buf.items) |opt| {
                if (opt) |p| gpa.free(std.mem.span(p));
            }
            argv_buf.deinit(gpa);
        }
        try argv_buf.append(gpa, try gpa.dupeSentinel(u8, build_options.agent_bin, 0));
        for (cli_args) |a| {
            try argv_buf.append(gpa, try gpa.dupeSentinel(u8, a, 0));
        }
        try argv_buf.append(gpa, null);

        // Build null-terminated envp.
        var envp_buf: std.ArrayList(?[*:0]const u8) = .empty;
        defer {
            for (envp_buf.items) |opt| {
                if (opt) |p| gpa.free(std.mem.span(p));
            }
            envp_buf.deinit(gpa);
        }
        var it = env.iterator();
        while (it.next()) |e| {
            const line = try std.fmt.allocPrintSentinel(gpa, "{s}={s}", .{ e.key_ptr.*, e.value_ptr.* }, 0);
            try envp_buf.append(gpa, line);
        }
        try envp_buf.append(gpa, null);

        // Stdin setup.
        var stdin_child_fd: linux.fd_t = -1;
        var stdin_parent_fd: linux.fd_t = -1;
        var close_stdin_child_in_parent = true;
        errdefer {
            if (stdin_parent_fd >= 0) _ = linux.close(stdin_parent_fd);
            if (close_stdin_child_in_parent and stdin_child_fd >= 0) _ = linux.close(stdin_child_fd);
        }
        switch (stdin_mode) {
            .devnull => {
                const rc = linux.open("/dev/null", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
                if (linux.errno(rc) != .SUCCESS) return error.OpenFailed;
                stdin_child_fd = @intCast(rc);
            },
            .pipe => {
                var fds: [2]linux.fd_t = .{ -1, -1 };
                if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
                stdin_child_fd = fds[0];
                stdin_parent_fd = fds[1];
            },
            .pipe_nonblocking => {
                var fds: [2]linux.fd_t = .{ -1, -1 };
                if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
                setNonBlocking(fds[0]);
                stdin_child_fd = fds[0];
                stdin_parent_fd = fds[1];
            },
            .file_fd => |fd| {
                stdin_child_fd = fd;
                close_stdin_child_in_parent = false;
            },
        }

        // Stdout pipe.
        var stdout_fds: [2]linux.fd_t = .{ -1, -1 };
        if (linux.errno(linux.pipe2(&stdout_fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
        errdefer {
            _ = linux.close(stdout_fds[0]);
            _ = linux.close(stdout_fds[1]);
        }

        // Stderr pipe or real Linux PTY.
        var stderr_parent_fd: linux.fd_t = -1;
        var stderr_child_fd: linux.fd_t = -1;
        errdefer {
            if (stderr_parent_fd >= 0) _ = linux.close(stderr_parent_fd);
            if (stderr_child_fd >= 0) _ = linux.close(stderr_child_fd);
        }
        switch (stderr_mode) {
            .pipe => {
                var fds: [2]linux.fd_t = .{ -1, -1 };
                if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.PipeFailed;
                stderr_parent_fd = fds[0];
                stderr_child_fd = fds[1];
            },
            .pty => {
                const pair = try openLinuxPty();
                stderr_parent_fd = pair.master;
                stderr_child_fd = pair.slave;
            },
        }

        const fork_rc = linux.fork();
        if (linux.errno(fork_rc) != .SUCCESS) return error.ForkFailed;
        if (fork_rc == 0) {
            // Establish explicit initial dispositions for SIGINT/SIGTERM/SIGHUP so tests
            // never depend on whether the outer shell/CI runner ignored SIGHUP or SIGINT.
            const dfl: linux.Sigaction = .{
                .handler = .{ .handler = linux.SIG.DFL },
                .mask = linux.sigemptyset(),
                .flags = 0,
            };
            const ign: linux.Sigaction = .{
                .handler = .{ .handler = linux.SIG.IGN },
                .mask = linux.sigemptyset(),
                .flags = 0,
            };
            _ = linux.sigaction(.INT, if (opts.ignore_int) &ign else &dfl, null);
            _ = linux.sigaction(.TERM, &dfl, null);
            _ = linux.sigaction(.HUP, if (opts.ignore_hup) &ign else &dfl, null);

            if (opts.max_fsize_bytes) |limit| {
                _ = linux.sigaction(.XFSZ, &ign, null);
                const rl: linux.rlimit = .{ .cur = limit, .max = limit };
                _ = linux.setrlimit(.FSIZE, &rl);
            }

            if (stdin_child_fd != 0) _ = linux.dup2(stdin_child_fd, 0);
            if (stdout_fds[1] != 1) _ = linux.dup2(stdout_fds[1], 1);
            if (stderr_child_fd != 2) _ = linux.dup2(stderr_child_fd, 2);

            const exe_z: [*:0]const u8 = argv_buf.items[0].?;
            _ = linux.execve(exe_z, @ptrCast(argv_buf.items.ptr), @ptrCast(envp_buf.items.ptr));
            linux.exit_group(127);
        }

        // Parent: close child ends.
        if (close_stdin_child_in_parent and stdin_child_fd >= 0) _ = linux.close(stdin_child_fd);
        _ = linux.close(stdout_fds[1]);
        _ = linux.close(stderr_child_fd);

        return .{
            .pid = @intCast(fork_rc),
            .stdin_write_fd = stdin_parent_fd,
            .stdout_read_fd = stdout_fds[0],
            .stderr_read_fd = stderr_parent_fd,
        };
    }

    fn closeStdin(self: *SpawnedAgent) void {
        if (self.stdin_write_fd >= 0) {
            _ = std.os.linux.close(self.stdin_write_fd);
            self.stdin_write_fd = -1;
        }
    }

    fn writeStdin(self: *const SpawnedAgent, data: []const u8) void {
        if (self.stdin_write_fd < 0 or data.len == 0) return;
        const linux = std.os.linux;
        var off: usize = 0;
        while (off < data.len) {
            const rc = linux.write(self.stdin_write_fd, data.ptr + off, data.len - off);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return;
                    off += rc;
                },
                .INTR => continue,
                else => return,
            }
        }
    }

    fn sendSignal(self: *const SpawnedAgent, sig: std.os.linux.SIG) void {
        _ = std.os.linux.kill(self.pid, sig);
    }

    fn isAlive(self: *const SpawnedAgent) bool {
        if (self.reaped) return false;
        const linux = std.os.linux;
        var status: i32 = 0;
        const rc = linux.wait4(self.pid, &status, linux.W.NOHANG, null);
        return rc == 0;
    }

    fn waitAndCollect(self: *SpawnedAgent, gpa: std.mem.Allocator) !CliResult {
        const linux = std.os.linux;

        // Set nonblocking on stdout/stderr read ends and drain until both EOF/EIO.
        setNonBlocking(self.stdout_read_fd);
        setNonBlocking(self.stderr_read_fd);

        var out_list: std.ArrayList(u8) = .empty;
        errdefer out_list.deinit(gpa);
        var err_list: std.ArrayList(u8) = .empty;
        errdefer err_list.deinit(gpa);

        var out_open = self.stdout_read_fd >= 0;
        var err_open = self.stderr_read_fd >= 0;
        var buf: [4096]u8 = undefined;

        while (out_open or err_open) {
            var pfds: [2]linux.pollfd = undefined;
            var n_pfds: usize = 0;
            var out_idx: ?usize = null;
            var err_idx: ?usize = null;

            if (out_open) {
                out_idx = n_pfds;
                pfds[n_pfds] = .{ .fd = self.stdout_read_fd, .events = linux.POLL.IN, .revents = 0 };
                n_pfds += 1;
            }
            if (err_open) {
                err_idx = n_pfds;
                pfds[n_pfds] = .{ .fd = self.stderr_read_fd, .events = linux.POLL.IN, .revents = 0 };
                n_pfds += 1;
            }

            const prc = linux.poll(&pfds, n_pfds, 5000);
            if (linux.errno(prc) == .INTR) continue;

            if (out_idx) |idx| {
                if (pfds[idx].revents != 0) {
                    const drained = try drainFdInto(gpa, self.stdout_read_fd, &out_list, &buf);
                    if (!drained) {
                        _ = linux.close(self.stdout_read_fd);
                        self.stdout_read_fd = -1;
                        out_open = false;
                    }
                }
            }
            if (err_idx) |idx| {
                if (pfds[idx].revents != 0) {
                    const drained = try drainFdInto(gpa, self.stderr_read_fd, &err_list, &buf);
                    if (!drained) {
                        _ = linux.close(self.stderr_read_fd);
                        self.stderr_read_fd = -1;
                        err_open = false;
                    }
                }
            }
        }

        var status: i32 = 0;
        while (!self.reaped) {
            const wrc = linux.wait4(self.pid, &status, 0, null);
            if (linux.errno(wrc) == .INTR) continue;
            self.reaped = true;
        }
        self.closeStdin();

        const out_slice = try out_list.toOwnedSlice(gpa);
        errdefer gpa.free(out_slice);
        const err_slice = try err_list.toOwnedSlice(gpa);

        const ustatus: u32 = @bitCast(status);
        if (linux.W.IFEXITED(ustatus)) {
            return .{ .exit_code = linux.W.EXITSTATUS(ustatus), .signal = null, .stdout = out_slice, .stderr = err_slice };
        } else if (linux.W.IFSIGNALED(ustatus)) {
            return .{ .exit_code = null, .signal = @backingInt(linux.W.TERMSIG(ustatus)), .stdout = out_slice, .stderr = err_slice };
        }
        return .{ .exit_code = null, .signal = null, .stdout = out_slice, .stderr = err_slice };
    }

    fn deinit(self: *SpawnedAgent) void {
        const linux = std.os.linux;
        self.closeStdin();
        if (self.stdout_read_fd >= 0) {
            _ = linux.close(self.stdout_read_fd);
            self.stdout_read_fd = -1;
        }
        if (self.stderr_read_fd >= 0) {
            _ = linux.close(self.stderr_read_fd);
            self.stderr_read_fd = -1;
        }
        if (!self.reaped) {
            _ = linux.kill(self.pid, .KILL);
            var status: i32 = 0;
            _ = linux.wait4(self.pid, &status, 0, null);
            self.reaped = true;
        }
    }
};

fn setNonBlocking(fd: std.os.linux.fd_t) void {
    if (fd < 0) return;
    const linux = std.os.linux;
    const fl = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(fl) != .SUCCESS) return;
    var o: linux.O = @bitCast(@as(u32, @truncate(fl)));
    o.NONBLOCK = true;
    _ = linux.fcntl(fd, linux.F.SETFL, @as(u32, @bitCast(o)));
}

fn drainFdInto(gpa: std.mem.Allocator, fd: std.os.linux.fd_t, list: *std.ArrayList(u8), buf: []u8) !bool {
    const linux = std.os.linux;
    while (true) {
        const rc = linux.read(fd, buf.ptr, buf.len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return false;
                try list.appendSlice(gpa, buf[0..rc]);
            },
            .INTR => continue,
            .AGAIN => return true,
            // Linux PTY master returns EIO when the last slave fd closes.
            .IO => return false,
            else => return false,
        }
    }
}

fn openLinuxPty() !struct { master: std.os.linux.fd_t, slave: std.os.linux.fd_t } {
    const linux = std.os.linux;
    const TIOCSPTLCK: u32 = linux.IOCTL.IOW('T', 0x31, c_int);
    const TIOCGPTN: u32 = linux.IOCTL.IOR('T', 0x30, c_uint);

    const m_rc = linux.open("/dev/ptmx", .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0);
    if (linux.errno(m_rc) != .SUCCESS) return error.PtyOpenFailed;
    const master: linux.fd_t = @intCast(m_rc);
    errdefer _ = linux.close(master);

    var unlock: c_int = 0;
    if (linux.errno(linux.ioctl(master, TIOCSPTLCK, @intFromPtr(&unlock))) != .SUCCESS) {
        return error.PtyUnlockFailed;
    }

    var ptn: c_uint = 0;
    if (linux.errno(linux.ioctl(master, TIOCGPTN, @intFromPtr(&ptn))) != .SUCCESS) {
        return error.PtyNumberFailed;
    }

    var path_buf: [64]u8 = undefined;
    const slave_slice = std.fmt.bufPrint(&path_buf, "/dev/pts/{d}", .{ptn}) catch unreachable;
    path_buf[slave_slice.len] = 0;
    const slave_path: [*:0]const u8 = @ptrCast(path_buf[0..slave_slice.len :0]);
    const s_rc = linux.open(slave_path, .{ .ACCMODE = .RDWR, .NOCTTY = true, .CLOEXEC = true }, 0);
    if (linux.errno(s_rc) != .SUCCESS) return error.PtySlaveOpenFailed;
    const slave: linux.fd_t = @intCast(s_rc);

    return .{ .master = master, .slave = slave };
}

// ============================================================================
// Tests
// ============================================================================

test "cli: --help, -h, --version, -v" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    for ([_][]const u8{ "--help", "-h" }) |flag| {
        var res = try runAgent(gpa, io, &env, sb.workdir, &.{flag});
        defer res.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), res.exit_code);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "Usage:") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "--idle-timeout") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "default 10m") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "--max-duration") == null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "--cancel-on-stdin-eof") != null);
        try testing.expectEqualStrings("", res.stderr);
    }

    for ([_][]const u8{ "--version", "-v" }) |flag| {
        var res = try runAgent(gpa, io, &env, sb.workdir, &.{flag});
        defer res.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), res.exit_code);
        try testing.expect(std.mem.startsWith(u8, res.stdout, "agent "));
        try testing.expect(std.mem.endsWith(u8, res.stdout, "\n"));
        try testing.expectEqualStrings("", res.stderr);
    }

    try testing.expect(!(try sb.sessionsDirExists(io, gpa)));
}

test "cli: --create-config creates private 0600 config and refuses overwrite" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    var res1 = try runAgent(gpa, io, &env, sb.workdir, &.{"--create-config"});
    defer res1.deinit(gpa);
    try testing.expectEqual(@as(?u8, 0), res1.exit_code);

    const expected_path = try std.fs.path.join(gpa, &.{ sb.home, ".agent", "config.json" });
    defer gpa.free(expected_path);
    const expected_stdout = try std.fmt.allocPrint(gpa, "{s}\n", .{expected_path});
    defer gpa.free(expected_stdout);
    try testing.expectEqualStrings(expected_stdout, res1.stdout);
    try testing.expect(std.mem.indexOf(u8, res1.stderr, "Shell default: sol") != null);

    // Verify 0700 dir and 0600 file permissions via statx.
    const dir_path = try std.fs.path.join(gpa, &.{ sb.home, ".agent" });
    defer gpa.free(dir_path);
    var cfg_dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer cfg_dir.close(io);
    const dir_st = try agent.store.statDir(cfg_dir);
    try testing.expectEqual(@as(u16, 0o700), dir_st.mode & 0o777);
    const file_st = try agent.store.statxPathNoFollow(cfg_dir, "config.json");
    try testing.expectEqual(@as(u16, 0o600), file_st.mode & 0o777);

    // Verify created config decodes cleanly via Codec(UserConfig).
    var err_msg: []const u8 = "";
    defer if (err_msg.len > 0) gpa.free(err_msg);
    var loaded = try agent.config.loadHomeConfig(gpa, io, sb.home, &err_msg);
    defer loaded.deinit();
    try testing.expectEqualStrings("sol", loaded.config.default.?);

    // Second --create-config refuses overwrite (exit 2) and leaves file intact.
    const before = try readFileAlloc(io, gpa, expected_path);
    defer gpa.free(before);

    var res2 = try runAgent(gpa, io, &env, sb.workdir, &.{"--create-config"});
    defer res2.deinit(gpa);
    try testing.expectEqual(@as(?u8, 2), res2.exit_code);
    try testing.expectEqualStrings("", res2.stdout);
    try testing.expect(std.mem.indexOf(u8, res2.stderr, "already exists") != null);

    const after = try readFileAlloc(io, gpa, expected_path);
    defer gpa.free(after);
    try testing.expectEqualStrings(before, after);
}

test "cli: --explain emits real config JSON without dispatching or creating sessions" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    // Create starter config first.
    var init_cfg = try runAgent(gpa, io, &env, sb.workdir, &.{"--create-config"});
    defer init_cfg.deinit(gpa);
    try testing.expectEqual(@as(?u8, 0), init_cfg.exit_code);

    // 1. Codex selection with --model sol --access read-only --effort high.
    {
        var res = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--explain",
            "--provider",
            "codex",
            "--model",
            "sol",
            "--access",
            "read-only",
            "--effort",
            "high",
            "--workdir",
            sb.workdir,
        });
        defer res.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), res.exit_code);
        try testing.expectEqualStrings("", res.stderr);
        try testing.expect(std.mem.endsWith(u8, res.stdout, "\n"));

        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const ex = try agent.config.ExplanationCodec.decode(
            arena.allocator(),
            std.mem.trimEnd(u8, res.stdout, "\r\n"),
            null,
        );
        try testing.expectEqual(agent.Provider.codex, ex.provider);
        try testing.expectEqual(agent.Transport.@"codex-exec", ex.transport);
        try testing.expectEqualStrings("gpt-6.2-sol", ex.model);
        try testing.expectEqual(agent.Effort.high, ex.effort.?);
        try testing.expectEqual(agent.Access.@"read-only", ex.access);
        try testing.expectEqual(agent.Caller.shell, ex.caller);
        try testing.expect(ex.capabilities.resume_session);
        try testing.expect(!ex.capabilities.fork);
        try testing.expect(!ex.capabilities.steer);
        try testing.expect(ex.capabilities.output_schema);
    }

    // 2. Non-codex provider explains cleanly without dispatch (role df-sprint-plan/claude).
    {
        var res = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--explain",
            "--role",
            "df-sprint-plan/claude",
        });
        defer res.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), res.exit_code);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"provider\":\"claude\"") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"model\":\"claude-fable-5-2\"") != null);
    }

    // 3. Caller detection via CLAUDECODE picks callers["claude"] = sol -> gpt-6.2-sol.
    {
        var claude_env = try sb.baseEnv(gpa);
        defer claude_env.deinit();
        try claude_env.put("CLAUDECODE", "1");

        var res = try runAgent(gpa, io, &claude_env, sb.workdir, &.{"--explain"});
        defer res.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), res.exit_code);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"caller\":\"claude\"") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "\"model\":\"gpt-6.2-sol\"") != null);
    }

    // Zero sessions created and fake-codex never invoked.
    try testing.expect(!(try sb.sessionsDirExists(io, gpa)));
    try testing.expect(!(try sb.codexFileExists(io, gpa, "calls")));
}

test "cli: flag conflicts, unsupported --fork, legacy --mode, and preflight rejections exit 2 with no session dir" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    const valid_sid = "session_0123456789abcdef0123456789abcdef";

    const cases = [_]struct {
        args: []const []const u8,
        expect_err_substr: []const u8,
    }{
        .{ .args = &.{}, .expect_err_substr = "PROMPT" },
        .{ .args = &.{"   \t  "}, .expect_err_substr = "blank" },
        .{ .args = &.{ "first", "second" }, .expect_err_substr = "single PROMPT" },
        .{ .args = &.{ "--mode", "full", "hi" }, .expect_err_substr = "Invalid argument" },
        .{ .args = &.{ "--fork", valid_sid, "hi" }, .expect_err_substr = "not supported on Codex CLI" },
        .{ .args = &.{ "--fork", valid_sid, "--resume", valid_sid, "hi" }, .expect_err_substr = "cannot be combined" },
        .{ .args = &.{ "--create-config", "--explain" }, .expect_err_substr = "no other options" },
        .{ .args = &.{ "--create-config", "hi" }, .expect_err_substr = "no other options" },
        .{ .args = &.{ "--explain", "hi" }, .expect_err_substr = "--explain" },
        .{ .args = &.{ "--explain", "--output-schema", "{}" }, .expect_err_substr = "--explain" },
        .{ .args = &.{ "--explain", "--idle-timeout", "10s" }, .expect_err_substr = "--explain" },
        .{ .args = &.{ "--close", valid_sid, "hi" }, .expect_err_substr = "no prompt" },
        .{ .args = &.{ "--close", valid_sid, "--model", "sol" }, .expect_err_substr = "cannot be combined" },
        .{ .args = &.{ "--close", valid_sid, "--idle-timeout", "10s" }, .expect_err_substr = "cannot be combined" },
        .{ .args = &.{ "--close", "bad_id" }, .expect_err_substr = "invalid session ID" },
        .{ .args = &.{ "--resume", "bad_id", "hi" }, .expect_err_substr = "invalid session ID" },
        .{ .args = &.{ "--resume", valid_sid, "--role", "missing-role", "hi" }, .expect_err_substr = "missing roles[\"missing-role\"]" },
        .{ .args = &.{ "--resume", valid_sid, "--router", "diffusion", "hi" }, .expect_err_substr = "new sessions" },
        .{ .args = &.{ "--resume", valid_sid, "--api-key-env", "FOO", "hi" }, .expect_err_substr = "new sessions" },
        .{ .args = &.{ "--resume", valid_sid, "--harness-args", "--foo", "hi" }, .expect_err_substr = "new sessions" },
        .{ .args = &.{ "--provider", "bogus", "hi" }, .expect_err_substr = "invalid --provider" },
        .{ .args = &.{ "--access", "yolo", "hi" }, .expect_err_substr = "invalid --access" },
        .{ .args = &.{ "--effort", "extreme", "hi" }, .expect_err_substr = "invalid --effort" },
        .{ .args = &.{ "--idle-timeout", "0s", "hi" }, .expect_err_substr = "greater than zero" },
        .{ .args = &.{ "--idle-timeout", "5ms", "hi" }, .expect_err_substr = "invalid --idle-timeout" },
        .{ .args = &.{ "--timeout", "10s", "hi" }, .expect_err_substr = "Invalid argument" },
        .{ .args = &.{ "--max-duration", "10s", "hi" }, .expect_err_substr = "Invalid argument" },
        .{ .args = &.{ "--provider", "claude", "--model", "sonnet", "hi" }, .expect_err_substr = "not supported for execution" },
        .{ .args = &.{ "--provider", "pi", "--model", "deepseek-flash", "hi" }, .expect_err_substr = "not supported for execution" },
        .{ .args = &.{ "--provider", "codex", "--model", "sol", "--workdir", "/nonexistent/path/sprint19", "hi" }, .expect_err_substr = "invalid workdir" },
    };

    for (cases) |c| {
        var res = try runAgent(gpa, io, &env, sb.workdir, c.args);
        defer res.deinit(gpa);
        try testing.expectEqual(@as(?u8, 2), res.exit_code);
        try testing.expectEqualStrings("", res.stdout);
        try testing.expect(std.mem.indexOf(u8, res.stderr, c.expect_err_substr) != null);
    }

    try testing.expect(!(try sb.sessionsDirExists(io, gpa)));
    try testing.expect(!(try sb.codexFileExists(io, gpa, "calls")));
}

test "cli: start, -- leading-dash prompt, resume (plain & --access), assertions, and non-destructive close" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    // Use a state-dir containing a space and a single quote to test POSIX shell quoting!
    const quoted_state_dir = try std.fs.path.join(gpa, &.{ sb.root, "st'ate dir" });
    defer gpa.free(quoted_state_dir);

    try sb.writeCodexFile(io, gpa, "answer", "first exact answer");

    // 1. Fresh turn with `--` before a leading-dash prompt and CODEX_BIN override (testing fallback from AGENT_CODEX_BIN).
    var env_codex_bin = try sb.baseEnv(gpa);
    defer env_codex_bin.deinit();
    _ = env_codex_bin.swapRemove("AGENT_CODEX_BIN");
    try env_codex_bin.put("CODEX_BIN", sb.fake_codex_bin);

    var r1 = try runAgent(gpa, io, &env_codex_bin, sb.workdir, &.{
        "--state-dir",
        quoted_state_dir,
        "--provider",
        "codex",
        "--model",
        "sol",
        "--workdir",
        sb.workdir,
        "--",
        "--leading-dash-secret-prompt",
    });
    defer r1.deinit(gpa);

    try testing.expectEqual(@as(?u8, 0), r1.exit_code);
    try testing.expectEqualStrings("first exact answer\n", r1.stdout);

    const sid = extractSessionId(r1.stderr) orelse return error.MissingSessionId;
    try testing.expect(std.mem.indexOf(u8, r1.stderr, "--resume ") != null);
    try testing.expect(std.mem.indexOf(u8, r1.stderr, sid) != null);
    try testing.expect(std.mem.indexOf(u8, r1.stderr, "--access ") == null);
    try testing.expect(std.mem.indexOf(u8, r1.stderr, "--state-dir '") != null);
    try testing.expect(std.mem.indexOf(u8, r1.stderr, "st'\"'\"'ate dir") != null);
    // Stderr must never repeat user prompt or planted secrets!
    try testing.expect(std.mem.indexOf(u8, r1.stderr, "--leading-dash-secret-prompt") == null);
    try testing.expect(std.mem.indexOf(u8, r1.stderr, "top-secret-must-not-leak") == null);
    // fake-codex must never have received planted secrets.
    try testing.expect(!(try sb.codexFileExists(io, gpa, "leaks")));

    // Verify prompt arrived verbatim at fake-codex stdin.
    const prompts_raw = try sb.readCodexFile(io, gpa, "prompts");
    defer gpa.free(prompts_raw);
    try testing.expect(std.mem.indexOf(u8, prompts_raw, "--leading-dash-secret-prompt") != null);

    // 2. Conflicting resume assertion fails with exit 2 and does NOT spawn fake-codex.
    {
        var r_bad = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            quoted_state_dir,
            "--resume",
            sid,
            "--model",
            "gpt-6.1-sol",
            "should fail",
        });
        defer r_bad.deinit(gpa);
        try testing.expectEqual(@as(?u8, 2), r_bad.exit_code);
        try testing.expectEqualStrings("", r_bad.stdout);
        try testing.expect(std.mem.indexOf(u8, r_bad.stderr, "conflicts with saved model") != null);
    }

    // 3. Plain resume (no --access, no config access -> resolves to built-in `full`: `--sandbox danger-full-access` + `approval_policy=never`).
    try sb.writeCodexFile(io, gpa, "answer", "second answer\n"); // already ends with \n -> no double \n
    {
        var r2 = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            quoted_state_dir,
            "--resume",
            sid,
            "--provider",
            "codex",
            "--model",
            "gpt-6.2-sol",
            "--effort",
            "",
            "turn two",
        });
        defer r2.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), r2.exit_code);
        try testing.expectEqualStrings("second answer\n", r2.stdout);
        try testing.expect(std.mem.indexOf(u8, r2.stderr, "--resume ") != null);
        try testing.expect(std.mem.indexOf(u8, r2.stderr, "--access ") == null);
    }

    // 4. Resume with explicit `--access read-only` -> echoes `--access read-only` in continuation command.
    try sb.writeCodexFile(io, gpa, "answer", "third answer");
    {
        var r3 = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            quoted_state_dir,
            "--resume",
            sid,
            "--access",
            "read-only",
            "turn three",
        });
        defer r3.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), r3.exit_code);
        try testing.expectEqualStrings("third answer\n", r3.stdout);
        try testing.expect(std.mem.indexOf(u8, r3.stderr, "--access read-only") != null);
    }

    // 4b. Subsequent plain resume (no --access, no config access) resolves to built-in `full` and omits `--access` from hint.
    try sb.writeCodexFile(io, gpa, "answer", "fourth answer");
    {
        var r4 = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            quoted_state_dir,
            "--resume",
            sid,
            "turn four",
        });
        defer r4.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), r4.exit_code);
        try testing.expectEqualStrings("fourth answer\n", r4.stdout);
        try testing.expect(std.mem.indexOf(u8, r4.stderr, "--access ") == null);
    }

    // Check fake-codex calls:
    // - call 1 (fresh default full): `--sandbox danger-full-access` + `approval_policy=never`
    // - call 2 (plain resume default full): `--sandbox danger-full-access` + `approval_policy=never` + `resume`
    // - call 3 (--access read-only): `--sandbox read-only` + `approval_policy=never` + `resume`
    // - call 4 (plain resume default full): `--sandbox danger-full-access` + `approval_policy=never` + `resume`
    const calls = try sb.readCodexFile(io, gpa, "calls");
    defer gpa.free(calls);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, calls, "\n"), '\n');
    const c1 = lines.next().?;
    const c2 = lines.next().?;
    const c3 = lines.next().?;
    const c4 = lines.next().?;
    try testing.expect(lines.next() == null);
    try testing.expect(std.mem.indexOf(u8, c1, "--sandbox danger-full-access") != null);
    try testing.expect(std.mem.indexOf(u8, c1, "approval_policy=never") != null);
    try testing.expect(std.mem.indexOf(u8, c2, "--sandbox danger-full-access") != null);
    try testing.expect(std.mem.indexOf(u8, c2, "approval_policy=never") != null);
    try testing.expect(std.mem.indexOf(u8, c2, " resume ") != null);
    try testing.expect(std.mem.indexOf(u8, c3, "--sandbox read-only") != null);
    try testing.expect(std.mem.indexOf(u8, c3, "approval_policy=never") != null);
    try testing.expect(std.mem.indexOf(u8, c3, " resume ") != null);
    try testing.expect(std.mem.indexOf(u8, c4, "--sandbox danger-full-access") != null);
    try testing.expect(std.mem.indexOf(u8, c4, "--sandbox read-only") == null);
    try testing.expect(std.mem.indexOf(u8, c4, "approval_policy=never") != null);
    try testing.expect(std.mem.indexOf(u8, c4, " resume ") != null);

    // Saved session.json NEVER stores "access" and records turn_count == 4.
    const sjson_path = try std.fs.path.join(gpa, &.{ quoted_state_dir, "sessions", sid, "session.json" });
    defer gpa.free(sjson_path);
    const sjson_open = try readFileAlloc(io, gpa, sjson_path);
    defer gpa.free(sjson_open);
    try testing.expect(std.mem.indexOf(u8, sjson_open, "\"access\"") == null);
    try testing.expect(std.mem.indexOf(u8, sjson_open, "\"turn_count\":4") != null);

    // 5. Close with archive failure -> exit 1, lifecycle=closing, retryable; resume blocked.
    try sb.writeCodexFile(io, gpa, "archive_mode", "fail");
    {
        var rc_fail = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            quoted_state_dir,
            "--close",
            sid,
        });
        defer rc_fail.deinit(gpa);
        try testing.expectEqual(@as(?u8, 1), rc_fail.exit_code);
        try testing.expect(std.mem.indexOf(u8, rc_fail.stderr, "release unconfirmed") != null);
    }

    // 6. Retry close after archive recovers -> exit 0, session dir retained on disk, lifecycle=closed.
    try sb.deleteCodexFile(io, gpa, "archive_mode");
    {
        var rc_ok = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            quoted_state_dir,
            "--close",
            sid,
        });
        defer rc_ok.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), rc_ok.exit_code);
        try testing.expectEqualStrings("", rc_ok.stdout);
        try testing.expect(std.mem.indexOf(u8, rc_ok.stderr, "Closed session") != null);
    }

    const sjson_closed = try readFileAlloc(io, gpa, sjson_path);
    defer gpa.free(sjson_closed);
    try testing.expect(std.mem.indexOf(u8, sjson_closed, "\"lifecycle\":\"closed\"") != null);
    try testing.expect(std.mem.indexOf(u8, sjson_closed, "\"release_confirmed\":true") != null);

    // 7. Re-running --close is idempotent (exit 0, already closed).
    {
        var rc_again = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            quoted_state_dir,
            "--close",
            sid,
        });
        defer rc_again.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), rc_again.exit_code);
        try testing.expect(std.mem.indexOf(u8, rc_again.stderr, "already closed") != null);
    }

    // 8. Resuming a closed session fails (exit 1).
    {
        var r_closed = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            quoted_state_dir,
            "--resume",
            sid,
            "after close",
        });
        defer r_closed.deinit(gpa);
        try testing.expectEqual(@as(?u8, 1), r_closed.exit_code);
        try testing.expect(std.mem.indexOf(u8, r_closed.stderr, "closed") != null);
    }
}

test "cli: --output-schema valid, invalid_schema (fresh & resume), and resumable invalid_output (exit 4)" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    // 1. Invalid schemas on fresh start -> exit 2, zero session directories created.
    for ([_][]const u8{
        "",
        "{not json",
        "[1,2,3]",
        "{\"type\":\"object\",\"type\":\"string\"}",
    }) |bad_schema| {
        var r = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--output-schema",
            bad_schema,
            "produce json",
        });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(?u8, 2), r.exit_code);
        try testing.expectEqualStrings("", r.stdout);
    }
    try testing.expect(!(try sb.sessionsDirExists(io, gpa)));
    try testing.expect(!(try sb.codexFileExists(io, gpa, "calls")));

    // 2. Valid schema + valid structured output -> exit 0, stdout is `{"ok":true}\n`.
    const valid_schema = "{\"type\":\"object\",\"properties\":{\"ok\":{\"type\":\"boolean\"}},\"required\":[\"ok\"]}";
    var r_ok = try runAgent(gpa, io, &env, sb.workdir, &.{
        "--state-dir",
        sb.state_dir,
        "--provider",
        "codex",
        "--model",
        "sol",
        "--output-schema",
        valid_schema,
        "return ok json",
    });
    defer r_ok.deinit(gpa);
    try testing.expectEqual(@as(?u8, 0), r_ok.exit_code);
    try testing.expectEqualStrings("{\"ok\":true}\n", r_ok.stdout);
    const sid = extractSessionId(r_ok.stderr) orelse return error.MissingSessionId;

    // 3. Invalid schema on resume -> exit 2, session remains resumable (stderr has continuation).
    {
        var r_bad_resume = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--resume",
            sid,
            "--output-schema",
            "[]",
            "bad schema turn",
        });
        defer r_bad_resume.deinit(gpa);
        try testing.expectEqual(@as(?u8, 2), r_bad_resume.exit_code);
        try testing.expectEqualStrings("", r_bad_resume.stdout);
        try testing.expect(std.mem.indexOf(u8, r_bad_resume.stderr, "--resume ") != null);
    }

    // 4. Valid schema + invalid-answer -> exit 4, stdout empty, session remains resumable!
    try sb.writeCodexFile(io, gpa, "mode", "invalid-answer");
    {
        var r_inv = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--resume",
            sid,
            "--output-schema",
            valid_schema,
            "broken json turn",
        });
        defer r_inv.deinit(gpa);
        try testing.expectEqual(@as(?u8, 4), r_inv.exit_code);
        try testing.expectEqualStrings("", r_inv.stdout);
        try testing.expect(std.mem.indexOf(u8, r_inv.stderr, "invalid structured output") != null);
        try testing.expect(std.mem.indexOf(u8, r_inv.stderr, "--resume ") != null);
    }

    // 5. Subsequent resume with ok mode succeeds (proves invalid_output stayed resumable).
    try sb.writeCodexFile(io, gpa, "mode", "ok");
    {
        var r_rec = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--resume",
            sid,
            "--output-schema",
            valid_schema,
            "retry json",
        });
        defer r_rec.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), r_rec.exit_code);
        try testing.expectEqualStrings("{\"ok\":true}\n", r_rec.stdout);
    }
}

test "cli: --idle-timeout exits 124, settles uncertain, prints --close, and reaps child group" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    try sb.writeCodexFile(io, gpa, "mode", "hang");

    var res = try runAgent(gpa, io, &env, sb.workdir, &.{
        "--state-dir",
        sb.state_dir,
        "--provider",
        "codex",
        "--model",
        "sol",
        "--idle-timeout",
        "1s",
        "hang until idle timeout",
    });
    defer res.deinit(gpa);

    try testing.expectEqual(@as(?u8, 124), res.exit_code);
    try testing.expectEqualStrings("", res.stdout);
    const sid = extractSessionId(res.stderr) orelse return error.MissingSessionId;
    try testing.expect(std.mem.indexOf(u8, res.stderr, "inactivity") != null);
    try testing.expect(std.mem.indexOf(u8, res.stderr, "--close ") != null);
    try testing.expect(std.mem.indexOf(u8, res.stderr, sid) != null);

    const sjson = try sb.readSessionJson(io, gpa, sid);
    defer gpa.free(sjson);
    try testing.expect(std.mem.indexOf(u8, sjson, "\"state\":\"uncertain\"") != null);

    const pids_raw = try sb.readCodexFile(io, gpa, "pids");
    defer gpa.free(pids_raw);
    const pids = parsePidsFile(pids_raw) orelse return error.BadPids;
    try testing.expect(waitForPidDead(pids.leader, 2000));
    try testing.expect(waitForPidDead(pids.child, 2000));
}

test "cli: SIGINT (130), SIGTERM (143 with TERM-ignoring grandchild), and SIGHUP (129) settle uncertain and reap group" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    const cases = [_]struct {
        sig: std.os.linux.SIG,
        expected_code: u8,
        mode: []const u8,
    }{
        .{ .sig = .INT, .expected_code = 130, .mode = "hang" },
        .{ .sig = .TERM, .expected_code = 143, .mode = "hang-ignore-term" },
        .{ .sig = .HUP, .expected_code = 129, .mode = "hang" },
    };

    for (cases) |c| {
        var sb = try CliSandbox.init(gpa, io);
        defer sb.deinit(gpa);
        var env = try sb.baseEnv(gpa);
        defer env.deinit();

        try sb.writeCodexFile(io, gpa, "mode", c.mode);
        try sb.writeCodexFile(io, gpa, "retain_ms", "30000");

        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "hang for signal",
        }, .devnull, .pipe);
        defer child.deinit();

        const pids_raw = (try waitForCodexFile(&sb, io, gpa, "pids", 5000)) orelse return error.TimedOutWaitingForPids;
        defer gpa.free(pids_raw);
        const pids = parsePidsFile(pids_raw) orelse return error.BadPids;

        child.sendSignal(c.sig);

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, c.expected_code), res.exit_code);
        try testing.expectEqual(@as(?u32, null), res.signal);
        try testing.expectEqualStrings("", res.stdout);

        const sid = extractSessionId(res.stderr) orelse return error.MissingSessionId;
        try testing.expect(std.mem.indexOf(u8, res.stderr, "--close ") != null);

        const sjson = try sb.readSessionJson(io, gpa, sid);
        defer gpa.free(sjson);
        try testing.expect(std.mem.indexOf(u8, sjson, "\"state\":\"uncertain\"") != null);

        try testing.expect(waitForPidDead(pids.leader, 2000));
        try testing.expect(waitForPidDead(pids.child, 2000));
    }
}

test "cli: mixed second signal (SIGINT then SIGTERM) terminates immediately via SIG_DFL" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;
    const linux = std.os.linux;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    // Create a stub codex script that ignores SIGTERM/SIGINT/SIGHUP so `agent`
    // enters its 5s interrupt_grace_ms window after the first SIGINT.
    const stub_path = try std.fs.path.join(gpa, &.{ sb.root, "slow-ignore-codex.sh" });
    defer gpa.free(stub_path);
    {
        const script =
            \\#!/bin/sh
            \\trap '' INT TERM HUP
            \\printf '%s\n' "$$" > "$CODEX_HOME/stub_pid"
            \\printf '{"type":"thread.started","thread_id":"11111111-1111-4111-8111-111111111111"}\n'
            \\printf '{"type":"turn.started"}\n'
            \\sleep 30
            \\
        ;
        const f = try std.Io.Dir.cwd().createFile(io, stub_path, .{
            .truncate = true,
            .permissions = .fromMode(0o700),
        });
        defer f.close(io);
        try f.writeStreamingAll(io, script);
    }

    var env = try sb.baseEnv(gpa);
    defer env.deinit();
    try env.put("AGENT_CODEX_BIN", stub_path);

    var child = try SpawnedAgent.spawn(gpa, &env, &.{
        "--state-dir",
        sb.state_dir,
        "--provider",
        "codex",
        "--model",
        "sol",
        "--workdir",
        sb.workdir,
        "mixed second signal test",
    }, .devnull, .pipe);
    defer child.deinit();

    const stub_pid_raw = (try waitForCodexFile(&sb, io, gpa, "stub_pid", 5000)) orelse return error.TimedOutWaitingForStub;
    defer gpa.free(stub_pid_raw);
    const stub_pid = try std.fmt.parseInt(i32, std.mem.trim(u8, stub_pid_raw, " \t\r\n"), 10);
    // Ensure stub process group is cleaned up even if test fails early.
    defer _ = linux.kill(-stub_pid, .KILL);

    // Wait briefly so thread.started + turn.started are processed and agent is in poll().
    sleepMs(80);

    // 1st signal: SIGINT -> handled cooperatively; agent enters 5s grace teardown and stays alive.
    child.sendSignal(.INT);
    sleepMs(120);
    try testing.expect(child.isAlive());

    // 2nd distinct signal: SIGTERM -> SIG_DFL was restored for all 3 signals, so agent dies immediately!
    const t0 = std.Io.Clock.awake.now(io);
    child.sendSignal(.TERM);

    // Kill the stub process group right away so stdout/stderr pipes close cleanly after agent dies.
    sleepMs(50);
    _ = linux.kill(-stub_pid, .KILL);

    var res = try child.waitAndCollect(gpa);
    defer res.deinit(gpa);

    const elapsed_ms = @divTrunc(std.Io.Clock.awake.now(io).nanoseconds - t0.nanoseconds, std.time.ns_per_ms);
    try testing.expectEqual(@as(?u8, null), res.exit_code);
    try testing.expectEqual(@as(?u32, @backingInt(linux.SIG.TERM)), res.signal);
    try testing.expect(elapsed_ms < 2000);
    try testing.expect(waitForPidDead(stub_pid, 2000));
}

test "cli: --cancel-on-stdin-eof rejects non-pipe stdin (exit 2) and cancels promptly on pipe EOF" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    // 1. /dev/null stdin -> exit 2, zero session dirs created.
    {
        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--cancel-on-stdin-eof",
            "should reject devnull",
        }, .devnull, .pipe);
        defer child.deinit();

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(@as(?u8, 2), res.exit_code);
        try testing.expectEqualStrings("", res.stdout);
        try testing.expect(std.mem.indexOf(u8, res.stderr, "pipe or FIFO") != null);
    }

    // 2. Regular file stdin -> exit 2, zero session dirs created.
    {
        const reg_path = try std.fs.path.join(gpa, &.{ sb.root, "stdin.txt" });
        defer gpa.free(reg_path);
        const f = try std.Io.Dir.cwd().createFile(io, reg_path, .{ .read = true, .truncate = true });
        defer f.close(io);

        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--cancel-on-stdin-eof",
            "should reject regular file",
        }, .{ .file_fd = f.handle }, .pipe);
        defer child.deinit();

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);
        try testing.expectEqual(@as(?u8, 2), res.exit_code);
        try testing.expect(std.mem.indexOf(u8, res.stderr, "pipe or FIFO") != null);
    }
    try testing.expect(!(try sb.sessionsDirExists(io, gpa)));

    // 3. Real pipe stdin + fake-codex hang -> closing write end cancels promptly (exit 3, uncertain).
    try sb.writeCodexFile(io, gpa, "mode", "hang");
    {
        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "--cancel-on-stdin-eof",
            "cancel on pipe eof",
        }, .pipe, .pipe);
        defer child.deinit();

        const pids_raw = (try waitForCodexFile(&sb, io, gpa, "pids", 5000)) orelse return error.TimedOutWaitingForPids;
        defer gpa.free(pids_raw);
        const pids = parsePidsFile(pids_raw) orelse return error.BadPids;

        // Close stdin write end -> EOF on agent's stdin pipe triggers cooperative cancellation.
        child.closeStdin();

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, 3), res.exit_code);
        try testing.expectEqualStrings("", res.stdout);
        const sid = extractSessionId(res.stderr) orelse return error.MissingSessionId;
        try testing.expect(std.mem.indexOf(u8, res.stderr, "canceled on stdin EOF") != null);
        try testing.expect(std.mem.indexOf(u8, res.stderr, "--close ") != null);

        const sjson = try sb.readSessionJson(io, gpa, sid);
        defer gpa.free(sjson);
        try testing.expect(std.mem.indexOf(u8, sjson, "\"state\":\"uncertain\"") != null);

        try testing.expect(waitForPidDead(pids.leader, 2000));
        try testing.expect(waitForPidDead(pids.child, 2000));
    }
}

test "cli: OSC 7501 emitter PTY vs non-PTY gating and exact sequences (working/done/error/idle)" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    const osc_prefix = "\x1b]7501;";
    const osc_working = "\x1b]7501;state=working:app=agent\x1b\\";
    const osc_done = "\x1b]7501;state=done:app=agent\x1b\\";
    const osc_error = "\x1b]7501;state=error:app=agent\x1b\\";
    const osc_idle = "\x1b]7501;state=idle:app=agent\x1b\\";

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    // 1. PTY + REX_BLOCK=1 + completed turn -> working (once) then done.
    {
        var env = try sb.baseEnv(gpa);
        defer env.deinit();
        try env.put("REX_BLOCK", "blk-1");
        try sb.writeCodexFile(io, gpa, "mode", "ok");
        try sb.writeCodexFile(io, gpa, "answer", "pty ok");

        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "pty completed",
        }, .devnull, .pty);
        defer child.deinit();

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, 0), res.exit_code);
        try testing.expectEqualStrings("pty ok\n", res.stdout);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, res.stderr, osc_working));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, res.stderr, osc_done));
        try testing.expectEqual(@as(usize, 0), std.mem.count(u8, res.stderr, osc_error));
        try testing.expectEqual(@as(usize, 0), std.mem.count(u8, res.stderr, osc_idle));
        // working must appear before done.
        const w_pos = std.mem.indexOf(u8, res.stderr, osc_working).?;
        const d_pos = std.mem.indexOf(u8, res.stderr, osc_done).?;
        try testing.expect(w_pos < d_pos);
    }

    // 2. PTY + REX_BLOCK=1 + uncertain turn -> working then error (exit 3).
    {
        var env = try sb.baseEnv(gpa);
        defer env.deinit();
        try env.put("REX_BLOCK", "blk-2");
        try sb.writeCodexFile(io, gpa, "mode", "uncertain");

        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "pty error",
        }, .devnull, .pty);
        defer child.deinit();

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, 3), res.exit_code);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, res.stderr, osc_working));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, res.stderr, osc_error));
        try testing.expectEqual(@as(usize, 0), std.mem.count(u8, res.stderr, osc_done));
        try testing.expectEqual(@as(usize, 0), std.mem.count(u8, res.stderr, osc_idle));
    }

    // 3. PTY + REX_BLOCK=1 + SIGINT -> working then idle (exit 130).
    {
        var env = try sb.baseEnv(gpa);
        defer env.deinit();
        try env.put("REX_BLOCK", "blk-3");
        try sb.deleteCodexFile(io, gpa, "pids");
        try sb.writeCodexFile(io, gpa, "mode", "hang");

        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "pty idle",
        }, .devnull, .pty);
        defer child.deinit();

        const pids_raw = (try waitForCodexFile(&sb, io, gpa, "pids", 5000)) orelse return error.TimedOutWaitingForPids;
        defer gpa.free(pids_raw);
        const pids = parsePidsFile(pids_raw) orelse return error.BadPids;

        child.sendSignal(.INT);

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, 130), res.exit_code);
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, res.stderr, osc_working));
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, res.stderr, osc_idle));
        try testing.expectEqual(@as(usize, 0), std.mem.count(u8, res.stderr, osc_done));
        try testing.expectEqual(@as(usize, 0), std.mem.count(u8, res.stderr, osc_error));
        try testing.expect(waitForPidDead(pids.leader, 2000));
        try testing.expect(waitForPidDead(pids.child, 2000));
    }

    // 4. Non-PTY pipe + REX_BLOCK=1 -> NO OSC 7501 bytes.
    {
        var env = try sb.baseEnv(gpa);
        defer env.deinit();
        try env.put("REX_BLOCK", "blk-4");
        try sb.writeCodexFile(io, gpa, "mode", "ok");

        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "pipe no osc",
        }, .devnull, .pipe);
        defer child.deinit();

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, 0), res.exit_code);
        try testing.expect(std.mem.indexOf(u8, res.stderr, osc_prefix) == null);
    }

    // 5. PTY + empty/unset REX_BLOCK -> NO OSC 7501 bytes.
    for ([_]?[]const u8{ null, "" }) |rex_val| {
        var env = try sb.baseEnv(gpa);
        defer env.deinit();
        if (rex_val) |v| {
            try env.put("REX_BLOCK", v);
        } else {
            _ = env.swapRemove("REX_BLOCK");
        }
        try sb.writeCodexFile(io, gpa, "mode", "ok");

        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "pty gated off",
        }, .devnull, .pty);
        defer child.deinit();

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, 0), res.exit_code);
        try testing.expect(std.mem.indexOf(u8, res.stderr, osc_prefix) == null);
    }
}

test "cli: default ~/.agent state dir omits --state-dir, AGENT_STATE_DIR includes it, and missing codex binary exits 1" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    // 1. Default state dir ($HOME/.agent): continuation command omits --state-dir.
    {
        var env = try sb.baseEnv(gpa);
        defer env.deinit();
        try sb.writeCodexFile(io, gpa, "answer", "default root ok");

        var r = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--provider",
            "codex",
            "--model",
            "sol",
            "default state dir turn",
        });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), r.exit_code);
        try testing.expectEqualStrings("default root ok\n", r.stdout);
        try testing.expect(std.mem.indexOf(u8, r.stderr, "--resume ") != null);
        try testing.expect(std.mem.indexOf(u8, r.stderr, "--state-dir") == null);
    }

    // 2. AGENT_STATE_DIR env var: continuation command includes --state-dir '<abs>'.
    {
        var env = try sb.baseEnv(gpa);
        defer env.deinit();
        try env.put("AGENT_STATE_DIR", sb.state_dir);
        try sb.writeCodexFile(io, gpa, "answer", "env state root ok");

        var r = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--provider",
            "codex",
            "--model",
            "sol",
            "env state dir turn",
        });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), r.exit_code);
        try testing.expectEqualStrings("env state root ok\n", r.stdout);
        try testing.expect(std.mem.indexOf(u8, r.stderr, "--state-dir '") != null);
        try testing.expect(std.mem.indexOf(u8, r.stderr, sb.state_dir) != null);
    }

    // 3. Missing codex binary -> definite pre-exec failure (exit 1), settles `.closed` with
    //    `release_confirmed == true` (no `--close` needed; `--close` stays idempotent exit 0).
    {
        var env = try sb.baseEnv(gpa);
        defer env.deinit();
        try env.put("AGENT_CODEX_BIN", "/nonexistent/sprint19-missing-codex");

        var r = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "missing binary turn",
        });
        defer r.deinit(gpa);
        try testing.expectEqual(@as(?u8, 1), r.exit_code);
        try testing.expectEqualStrings("", r.stdout);
        const sid = extractSessionId(r.stderr) orelse return error.MissingSessionId;
        try testing.expect(std.mem.indexOf(u8, r.stderr, "--close ") == null);

        const sjson = try sb.readSessionJson(io, gpa, sid);
        defer gpa.free(sjson);
        try testing.expect(std.mem.indexOf(u8, sjson, "\"lifecycle\":\"closed\"") != null);
        try testing.expect(std.mem.indexOf(u8, sjson, "\"release_confirmed\":true") != null);

        // Idempotent `--close` succeeds with exit 0 and reports already closed.
        var rc = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--close",
            sid,
        });
        defer rc.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), rc.exit_code);
        try testing.expect(std.mem.indexOf(u8, rc.stderr, "already closed") != null);
    }
}

test "cli: regular-file stdout/stderr redirection (1>out.txt 2>err.txt) preserves Session, State, Selection, and continuation without clobbering" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var env = try sb.baseEnv(gpa);
    defer env.deinit();
    try sb.writeCodexFile(io, gpa, "answer", "regular file redirect ok");

    const abs_agent_bin = try std.Io.Dir.cwd().realPathFileAlloc(io, build_options.agent_bin, gpa);
    defer gpa.free(abs_agent_bin);

    const out_file = try std.fs.path.join(gpa, &.{ sb.root, "out.txt" });
    defer gpa.free(out_file);
    const err_file = try std.fs.path.join(gpa, &.{ sb.root, "err.txt" });
    defer gpa.free(err_file);

    var res = try agent.proc.run(gpa, io, .{
        .argv = &.{
            "/bin/sh",
            "-c",
            "\"$1\" --state-dir \"$2\" --provider codex --model sol 'redirect test' 1>\"$3\" 2>\"$4\"",
            "sh",
            abs_agent_bin,
            sb.state_dir,
            out_file,
            err_file,
        },
        .cwd = sb.workdir,
        .environ_map = &env,
        .parent_path = env.get("PATH"),
        .timeout_ms = 30_000,
    }, .{});
    defer res.deinit(gpa);

    try testing.expectEqual(agent.proc.StopReason.exited, res.stop_reason);
    try testing.expect(res.term.isZeroExit());

    const out_bytes = try readFileAlloc(io, gpa, out_file);
    defer gpa.free(out_bytes);
    const err_bytes = try readFileAlloc(io, gpa, err_file);
    defer gpa.free(err_bytes);

    try testing.expectEqualStrings("regular file redirect ok\n", out_bytes);
    try testing.expect(std.mem.startsWith(u8, err_bytes, "Session: session_"));
    try testing.expect(std.mem.indexOf(u8, err_bytes, "\nState: ") != null);
    try testing.expect(std.mem.indexOf(u8, err_bytes, "\nSelection: {") != null);
    try testing.expect(std.mem.indexOf(u8, err_bytes, "\nTo continue this session, run: ") != null);
    const sid = extractSessionId(err_bytes) orelse return error.MissingSessionId;
    try testing.expect(std.mem.indexOf(u8, err_bytes, sid) != null);
}

test "cli: --close rejects --idle-timeout and uses default archive timeout automatically" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var env = try sb.baseEnv(gpa);
    defer env.deinit();
    try sb.writeCodexFile(io, gpa, "answer", "close default archive ok");

    var r1 = try runAgent(gpa, io, &env, sb.workdir, &.{
        "--state-dir",
        sb.state_dir,
        "--provider",
        "codex",
        "--model",
        "sol",
        "start before close",
    });
    defer r1.deinit(gpa);
    try testing.expectEqual(@as(?u8, 0), r1.exit_code);
    const sid = extractSessionId(r1.stderr) orelse return error.MissingSessionId;

    // --idle-timeout is rejected on --close with exit 2.
    var bad = try runAgent(gpa, io, &env, sb.workdir, &.{
        "--state-dir",
        sb.state_dir,
        "--close",
        sid,
        "--idle-timeout",
        "1s",
    });
    defer bad.deinit(gpa);
    try testing.expectEqual(@as(?u8, 2), bad.exit_code);
    try testing.expect(std.mem.indexOf(u8, bad.stderr, "--close cannot be combined with --idle-timeout") != null);

    // Plain --close succeeds using DEFAULT_ARCHIVE_TIMEOUT_MS automatically.
    var rc = try runAgent(gpa, io, &env, sb.workdir, &.{
        "--state-dir",
        sb.state_dir,
        "--close",
        sid,
    });
    defer rc.deinit(gpa);
    try testing.expectEqual(@as(?u8, 0), rc.exit_code);
    try testing.expect(std.mem.indexOf(u8, rc.stderr, "Closed session ") != null);
}

test "cli: per-invocation access resolution (--access > --role > config > full), stateless session.json, and stderr --access hint" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);

    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    // Start with a config defining roles but NO top-level "access".
    try sb.writeHomeConfig(io, gpa,
        \\{
        \\  "default": "sol",
        \\  "roles": {
        \\    "ws-role": { "model": "sol", "access": "workspace" },
        \\    "ro-role": { "access": "read-only" },
        \\    "bad-tools-role": { "access": "read-only", "tools": { "allow": ["Read"] } }
        \\  }
        \\}
    );

    // 1. Fresh turn with explicit `--access workspace`:
    //    - Codex receives `--sandbox workspace-write` + `approval_policy=never`.
    //    - Stderr continuation command echoes `--access workspace`.
    try sb.writeCodexFile(io, gpa, "answer", "turn 1");
    var r1 = try runAgent(gpa, io, &env, sb.workdir, &.{
        "--state-dir",
        sb.state_dir,
        "--provider",
        "codex",
        "--model",
        "sol",
        "--access",
        "workspace",
        "turn one",
    });
    defer r1.deinit(gpa);
    try testing.expectEqual(@as(?u8, 0), r1.exit_code);
    const sid = extractSessionId(r1.stderr) orelse return error.MissingSessionId;
    const expected_ws_hint = try std.fmt.allocPrint(gpa, "--resume {s} --access workspace ", .{sid});
    defer gpa.free(expected_ws_hint);
    try testing.expect(std.mem.indexOf(u8, r1.stderr, expected_ws_hint) != null);

    // 2. Plain `--resume` with NO config "access":
    //    - Resolves identically to fresh -> built-in `full` (`--sandbox danger-full-access`).
    //    - Stderr continuation command omits `--access`.
    try sb.writeCodexFile(io, gpa, "answer", "turn 2");
    {
        var r2 = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--resume",
            sid,
            "turn two",
        });
        defer r2.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), r2.exit_code);
        try testing.expectEqualStrings("turn 2\n", r2.stdout);
        try testing.expect(std.mem.indexOf(u8, r2.stderr, "--resume ") != null);
        try testing.expect(std.mem.indexOf(u8, r2.stderr, "--access ") == null);
    }

    // Now set top-level `"access": "read-only"` in ~/.agent/config.json.
    try sb.writeHomeConfig(io, gpa,
        \\{
        \\  "default": "sol",
        \\  "access": "read-only",
        \\  "roles": {
        \\    "ws-role": { "model": "sol", "access": "workspace" },
        \\    "ro-role": { "access": "read-only" },
        \\    "bad-tools-role": { "access": "read-only", "tools": { "allow": ["Read"] } }
        \\  }
        \\}
    );

    // 3. Plain `--resume` with config `"access": "read-only"`:
    //    - Resolves to `read-only` (`--sandbox read-only`).
    //    - Stderr continuation command omits `--access` (not explicitly passed on CLI).
    try sb.writeCodexFile(io, gpa, "answer", "turn 3");
    {
        var r3 = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--resume",
            sid,
            "turn three",
        });
        defer r3.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), r3.exit_code);
        try testing.expectEqualStrings("turn 3\n", r3.stdout);
        try testing.expect(std.mem.indexOf(u8, r3.stderr, "--access ") == null);
    }

    // 4. `--resume --role ws-role`:
    //    - Role overrides config `"read-only"` -> resolves to `workspace` (`--sandbox workspace-write`).
    //    - Stderr continuation command omits `--access` (resolved from `--role`, not explicit `--access`).
    try sb.writeCodexFile(io, gpa, "answer", "turn 4");
    {
        var r4 = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--resume",
            sid,
            "--role",
            "ws-role",
            "turn four",
        });
        defer r4.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), r4.exit_code);
        try testing.expectEqualStrings("turn 4\n", r4.stdout);
        try testing.expect(std.mem.indexOf(u8, r4.stderr, "--access ") == null);
    }

    // 5. `--resume --role ws-role --access read-only`:
    //    - Explicit `--access` overrides `--role` -> resolves to `read-only` (`--sandbox read-only`).
    //    - Stderr continuation command echoes `--access read-only`.
    try sb.writeCodexFile(io, gpa, "answer", "turn 5");
    {
        var r5 = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--resume",
            sid,
            "--role",
            "ws-role",
            "--access",
            "read-only",
            "turn five",
        });
        defer r5.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), r5.exit_code);
        try testing.expectEqualStrings("turn 5\n", r5.stdout);
        const expected_ro_hint = try std.fmt.allocPrint(gpa, "--resume {s} --access read-only ", .{sid});
        defer gpa.free(expected_ro_hint);
        try testing.expect(std.mem.indexOf(u8, r5.stderr, expected_ro_hint) != null);
    }

    // 6. `--resume --role bad-tools-role`:
    //    - Preflight rejects role tool filter on codex-exec with exit 2 BEFORE dispatch (no call recorded).
    {
        var r_bad = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--resume",
            sid,
            "--role",
            "bad-tools-role",
            "should fail preflight",
        });
        defer r_bad.deinit(gpa);
        try testing.expectEqual(@as(?u8, 2), r_bad.exit_code);
        try testing.expectEqualStrings("", r_bad.stdout);
        try testing.expect(std.mem.indexOf(u8, r_bad.stderr, "cannot honor roles[\"bad-tools-role\"].tools.allow") != null);
    }

    // 7. Fresh turn resolved via `--role ws-role` (NO explicit `--access`):
    //    - Codex receives `--sandbox workspace-write`.
    //    - Stderr continuation command omits `--access`.
    try sb.writeCodexFile(io, gpa, "answer", "fresh role turn");
    {
        var r_role = try runAgent(gpa, io, &env, sb.workdir, &.{
            "--state-dir",
            sb.state_dir,
            "--role",
            "ws-role",
            "fresh via role",
        });
        defer r_role.deinit(gpa);
        try testing.expectEqual(@as(?u8, 0), r_role.exit_code);
        try testing.expectEqualStrings("fresh role turn\n", r_role.stdout);
        try testing.expect(std.mem.indexOf(u8, r_role.stderr, "--resume ") != null);
        try testing.expect(std.mem.indexOf(u8, r_role.stderr, "--access ") == null);
    }

    // Verify all 6 executed fake-codex invocations (preflight-rejected call 6 never spawned!).
    const calls = try sb.readCodexFile(io, gpa, "calls");
    defer gpa.free(calls);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, calls, "\n"), '\n');
    const c1 = lines.next().?;
    const c2 = lines.next().?;
    const c3 = lines.next().?;
    const c4 = lines.next().?;
    const c5 = lines.next().?;
    const c6 = lines.next().?;
    try testing.expect(lines.next() == null);

    // Call 1: fresh --access workspace
    try testing.expect(std.mem.indexOf(u8, c1, "--sandbox workspace-write") != null);
    try testing.expect(std.mem.indexOf(u8, c1, "approval_policy=never") != null);
    try testing.expect(std.mem.indexOf(u8, c1, " resume ") == null);

    // Call 2: plain --resume with no config access -> built-in full
    try testing.expect(std.mem.indexOf(u8, c2, "--sandbox danger-full-access") != null);
    try testing.expect(std.mem.indexOf(u8, c2, "--sandbox workspace-write") == null);
    try testing.expect(std.mem.indexOf(u8, c2, "approval_policy=never") != null);
    try testing.expect(std.mem.indexOf(u8, c2, " resume ") != null);

    // Call 3: plain --resume with config "access": "read-only"
    try testing.expect(std.mem.indexOf(u8, c3, "--sandbox read-only") != null);
    try testing.expect(std.mem.indexOf(u8, c3, "approval_policy=never") != null);
    try testing.expect(std.mem.indexOf(u8, c3, " resume ") != null);

    // Call 4: --resume --role ws-role -> workspace
    try testing.expect(std.mem.indexOf(u8, c4, "--sandbox workspace-write") != null);
    try testing.expect(std.mem.indexOf(u8, c4, "--sandbox read-only") == null);
    try testing.expect(std.mem.indexOf(u8, c4, "approval_policy=never") != null);
    try testing.expect(std.mem.indexOf(u8, c4, " resume ") != null);

    // Call 5: --resume --role ws-role --access read-only -> read-only
    try testing.expect(std.mem.indexOf(u8, c5, "--sandbox read-only") != null);
    try testing.expect(std.mem.indexOf(u8, c5, "--sandbox workspace-write") == null);
    try testing.expect(std.mem.indexOf(u8, c5, "approval_policy=never") != null);
    try testing.expect(std.mem.indexOf(u8, c5, " resume ") != null);

    // Call 6: fresh --role ws-role -> workspace
    try testing.expect(std.mem.indexOf(u8, c6, "--sandbox workspace-write") != null);
    try testing.expect(std.mem.indexOf(u8, c6, "approval_policy=never") != null);
    try testing.expect(std.mem.indexOf(u8, c6, " resume ") == null);

    // session.json must contain NO "access" field and turn_count == 5.
    const sjson_path = try std.fs.path.join(gpa, &.{ sb.state_dir, "sessions", sid, "session.json" });
    defer gpa.free(sjson_path);
    const sjson = try readFileAlloc(io, gpa, sjson_path);
    defer gpa.free(sjson);
    try testing.expect(std.mem.indexOf(u8, sjson, "\"access\"") == null);
    try testing.expect(std.mem.indexOf(u8, sjson, "\"turn_count\":5") != null);
}

test "cli: --cancel-on-stdin-eof completes cleanly on open blocking and O_NONBLOCK pipes, and cancels on O_NONBLOCK EOF" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    // 1. Normal blocking pipe with writer kept open through a slow turn -> completes cleanly (exit 0).
    try sb.writeCodexFile(io, gpa, "mode", "slow");
    try sb.writeCodexFile(io, gpa, "delay_ms", "200");
    try sb.writeCodexFile(io, gpa, "answer", "blocking pipe completed");
    {
        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "--cancel-on-stdin-eof",
            "open blocking pipe turn",
        }, .pipe, .pipe);
        defer child.deinit();

        // Keep stdin write end open for the entire turn; child must NOT hang or spuriously cancel.
        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, 0), res.exit_code);
        try testing.expectEqualStrings("blocking pipe completed\n", res.stdout);
        try testing.expect(std.mem.indexOf(u8, res.stderr, "canceled on stdin EOF") == null);
        try testing.expect(std.mem.indexOf(u8, res.stderr, "--resume ") != null);
    }

    // 2. O_NONBLOCK pipe with writer kept open (and sending harmless bytes) -> completes cleanly (exit 0, no false-positive EAGAIN cancel!).
    try sb.writeCodexFile(io, gpa, "mode", "slow");
    try sb.writeCodexFile(io, gpa, "delay_ms", "200");
    try sb.writeCodexFile(io, gpa, "answer", "nonblocking pipe completed");
    {
        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "--cancel-on-stdin-eof",
            "open nonblocking pipe turn",
        }, .pipe_nonblocking, .pipe);
        defer child.deinit();

        sleepMs(40);
        child.writeStdin("keepalive bytes\n");

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, 0), res.exit_code);
        try testing.expectEqualStrings("nonblocking pipe completed\n", res.stdout);
        try testing.expect(std.mem.indexOf(u8, res.stderr, "canceled on stdin EOF") == null);
        try testing.expect(std.mem.indexOf(u8, res.stderr, "--resume ") != null);
    }

    // 3. O_NONBLOCK pipe on hanging turn: stays alive while writer is open, then cancels promptly with "canceled on stdin EOF" when writer closes.
    try sb.deleteCodexFile(io, gpa, "pids");
    try sb.writeCodexFile(io, gpa, "mode", "hang");
    {
        var child = try SpawnedAgent.spawn(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "--cancel-on-stdin-eof",
            "cancel on nonblocking pipe eof",
        }, .pipe_nonblocking, .pipe);
        defer child.deinit();

        const pids_raw = (try waitForCodexFile(&sb, io, gpa, "pids", 5000)) orelse return error.TimedOutWaitingForPids;
        defer gpa.free(pids_raw);
        const pids = parsePidsFile(pids_raw) orelse return error.BadPids;

        // Verify the agent does NOT spuriously exit while the O_NONBLOCK pipe remains open.
        sleepMs(150);
        try testing.expect(child.isAlive());

        // Now close the write end -> must cancel promptly with stdin-EOF diagnostic.
        child.closeStdin();

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, 3), res.exit_code);
        try testing.expectEqualStrings("", res.stdout);
        const sid = extractSessionId(res.stderr) orelse return error.MissingSessionId;
        try testing.expect(std.mem.indexOf(u8, res.stderr, "canceled on stdin EOF") != null);
        try testing.expect(std.mem.indexOf(u8, res.stderr, "--close ") != null);

        const sjson = try sb.readSessionJson(io, gpa, sid);
        defer gpa.free(sjson);
        try testing.expect(std.mem.indexOf(u8, sjson, "\"state\":\"uncertain\"") != null);

        try testing.expect(waitForPidDead(pids.leader, 2000));
        try testing.expect(waitForPidDead(pids.child, 2000));
    }
}

test "cli: preserves inherited SIG_IGN on SIGHUP and SIGINT while still handling SIGTERM" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    // 1. With SIGHUP and SIGINT ignored (like `nohup` / background `&`), sending SIGHUP and SIGINT
    //    during a slow turn must be ignored and the turn must complete cleanly (exit 0).
    try sb.writeCodexFile(io, gpa, "mode", "slow");
    try sb.writeCodexFile(io, gpa, "delay_ms", "300");
    try sb.writeCodexFile(io, gpa, "answer", "survived ignored signals");
    {
        var child = try SpawnedAgent.spawnWithOptions(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "nohup turn",
        }, .devnull, .pipe, .{ .ignore_hup = true, .ignore_int = true });
        defer child.deinit();

        const calls_raw = (try waitForCodexFile(&sb, io, gpa, "calls", 5000)) orelse return error.TimedOutWaitingForCalls;
        gpa.free(calls_raw);

        child.sendSignal(.HUP);
        child.sendSignal(.INT);

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, 0), res.exit_code);
        try testing.expectEqual(@as(?u32, null), res.signal);
        try testing.expectEqualStrings("survived ignored signals\n", res.stdout);
    }

    // 2. With SIGHUP and SIGINT ignored on a hanging turn, SIGHUP/SIGINT leave the agent alive,
    //    while SIGTERM still cancels cleanly with exit code 143 and reaps the child group.
    try sb.deleteCodexFile(io, gpa, "pids");
    try sb.writeCodexFile(io, gpa, "mode", "hang");
    {
        var child = try SpawnedAgent.spawnWithOptions(gpa, &env, &.{
            "--state-dir",
            sb.state_dir,
            "--provider",
            "codex",
            "--model",
            "sol",
            "--workdir",
            sb.workdir,
            "nohup hang turn",
        }, .devnull, .pipe, .{ .ignore_hup = true, .ignore_int = true });
        defer child.deinit();

        const pids_raw = (try waitForCodexFile(&sb, io, gpa, "pids", 5000)) orelse return error.TimedOutWaitingForPids;
        defer gpa.free(pids_raw);
        const pids = parsePidsFile(pids_raw) orelse return error.BadPids;

        child.sendSignal(.HUP);
        child.sendSignal(.INT);
        sleepMs(150);
        try testing.expect(child.isAlive());

        child.sendSignal(.TERM);

        var res = try child.waitAndCollect(gpa);
        defer res.deinit(gpa);

        try testing.expectEqual(@as(?u8, 143), res.exit_code);
        try testing.expectEqual(@as(?u32, null), res.signal);
        try testing.expectEqualStrings("", res.stdout);
        try testing.expect(waitForPidDead(pids.leader, 2000));
        try testing.expect(waitForPidDead(pids.child, 2000));
    }
}

test "cli: surfaces meta.storage_warning on stderr when events.jsonl write fails" {
    if (!is_linux) return;
    const gpa = testing.allocator;
    const io = testing.io;

    var sb = try CliSandbox.init(gpa, io);
    defer sb.deinit(gpa);
    var env = try sb.baseEnv(gpa);
    defer env.deinit();

    // Create a 6 KiB answer so `session.json` (< 1 KiB) fits under RLIMIT_FSIZE=4096 while
    // appending the completion event to `events.jsonl` fails with EFBIG -> `meta.storage_warning`.
    const large_answer = try gpa.alloc(u8, 6000);
    defer gpa.free(large_answer);
    @memset(large_answer, 'A');
    try sb.writeCodexFile(io, gpa, "answer", large_answer);

    var child = try SpawnedAgent.spawnWithOptions(gpa, &env, &.{
        "--state-dir",
        sb.state_dir,
        "--provider",
        "codex",
        "--model",
        "sol",
        "--workdir",
        sb.workdir,
        "trigger events storage warning",
    }, .devnull, .pipe, .{ .max_fsize_bytes = 4096 });
    defer child.deinit();

    var res = try child.waitAndCollect(gpa);
    defer res.deinit(gpa);

    try testing.expectEqual(@as(?u8, 0), res.exit_code);
    const expected_stdout = try std.fmt.allocPrint(gpa, "{s}\n", .{large_answer});
    defer gpa.free(expected_stdout);
    try testing.expectEqualStrings(expected_stdout, res.stdout);
    try testing.expect(std.mem.indexOf(u8, res.stderr, "agent: warning: failed to persist turn events to events.jsonl") != null);
    try testing.expect(std.mem.indexOf(u8, res.stderr, "--resume ") != null);
}
