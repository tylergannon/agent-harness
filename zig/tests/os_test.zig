const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const agent = @import("agent");
const os = agent.os;

const is_linux = builtin.os.tag == .linux;

fn countOpenFds() !usize {
    if (!is_linux) return 0;
    const io = testing.io;
    var dir = try std.Io.Dir.cwd().openDir(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var count: usize = 0;
    var it = dir.iterate();
    while (try it.next(io)) |_| {
        count += 1;
    }
    return count;
}

fn waitPidGone(io: std.Io, pid: i32, max_wait_ms: u64) bool {
    if (!is_linux or pid <= 0) return true;
    const linux = std.os.linux;
    const start = std.Io.Clock.awake.now(io);
    while (true) {
        const rc = linux.kill(pid, @fromBackingInt(0));
        if (linux.errno(rc) == .SRCH) return true;
        const elapsed_ns = std.Io.Clock.awake.now(io).nanoseconds - start.nanoseconds;
        if (elapsed_ns >= @as(i96, max_wait_ms) * std.time.ns_per_ms) return false;
        io.sleep(.fromMilliseconds(10), .awake) catch return false;
    }
}

fn readAllFromPipe(gpa: std.mem.Allocator, io: std.Io, file: std.Io.File) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var buf: [1024]u8 = undefined;
    while (true) {
        const n = file.readStreaming(io, &.{&buf}) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) break;
        try out.appendSlice(gpa, buf[0..n]);
    }
    return try out.toOwnedSlice(gpa);
}

fn tmpDirPath(tmp: *std.testing.TmpDir, gpa: std.mem.Allocator) ![]u8 {
    return std.fmt.allocPrint(gpa, ".zig-cache/tmp/{s}", .{tmp.sub_path});
}

// ============================================================================
// os.fs tests
// ============================================================================

test "os.fs: syncDir, mkdirAt, openDirNoFollow, openFileNoFollow, stat, and flock" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // Linux O_PATH non-iterate dir fails syncDir with BadFileDescriptor; .iterate = true succeeds.
    if (is_linux) {
        var non_iter = try tmp.dir.openDir(io, ".", .{ .iterate = false });
        defer non_iter.close(io);
        try testing.expectError(error.BadFileDescriptor, os.fs.syncDir(io, non_iter));
    }

    var root_dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer root_dir.close(io);
    try os.fs.syncDir(io, root_dir);

    try os.fs.mkdirAt(root_dir, "priv", 0o700);
    try testing.expectError(error.PathAlreadyExists, os.fs.mkdirAt(root_dir, "priv", 0o700));
    try testing.expectError(error.UnsafePath, os.fs.mkdirAt(root_dir, "../escape", 0o700));

    const dir_pre = try os.fs.statPathNoFollow(root_dir, "priv");
    try testing.expect(dir_pre.is_dir);
    try testing.expect(!dir_pre.is_regular);
    try testing.expectEqual(os.fs.currentUid(), dir_pre.uid);
    try testing.expectEqual(@as(u32, 0o700), dir_pre.mode & 0o777);

    var priv_dir = try os.fs.openDirNoFollow(root_dir, "priv");
    defer priv_dir.close(io);
    const dir_post = try os.fs.statDir(priv_dir);
    try testing.expect(dir_pre.sameInode(dir_post));
    try os.fs.syncDir(io, priv_dir);

    // Create confined file and verify statFile == statPathNoFollow.
    var f1 = try os.fs.openFileNoFollow(priv_dir, "owner.lock", .{
        .read = true,
        .write = true,
        .create = true,
        .exclusive = true,
        .mode = 0o600,
    });
    defer f1.close(io);

    const file_pre = try os.fs.statPathNoFollow(priv_dir, "owner.lock");
    const file_post = try os.fs.statFile(f1);
    try testing.expect(file_pre.is_regular);
    try testing.expect(!file_pre.is_dir);
    try testing.expectEqual(@as(u32, 1), file_post.nlink);
    try testing.expectEqual(os.fs.currentUid(), file_post.uid);
    try testing.expectEqual(@as(u32, 0o600), file_post.mode & 0o777);
    try testing.expect(file_pre.sameInode(file_post));

    // Exclusive flock contention across two independent open file descriptions.
    try testing.expect(try os.fs.lockExclusiveNonBlocking(f1));
    var f2 = try os.fs.openFileNoFollow(priv_dir, "owner.lock", .{ .read = true, .write = true });
    defer f2.close(io);
    try testing.expect(!try os.fs.lockExclusiveNonBlocking(f2));

    os.fs.unlockFile(f1);
    try testing.expect(try os.fs.lockExclusiveNonBlocking(f2));
    os.fs.unlockFile(f2);

    // Symlink confinement: openDirNoFollow and openFileNoFollow reject symlinks, statPathNoFollow does not follow.
    try priv_dir.symLink(io, "owner.lock", "link.lock", .{});
    try testing.expectError(error.SymLinkLoop, os.fs.openFileNoFollow(priv_dir, "link.lock", .{ .read = true }));
    const link_st = try os.fs.statPathNoFollow(priv_dir, "link.lock");
    try testing.expect(!link_st.is_regular);
    try testing.expect(!link_st.is_dir);
}

// ============================================================================
// os.ProcessGroup tests
// ============================================================================

test "os.ProcessGroup: spawn, blocking std.Io pipes, env/cwd isolation, and exit status" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cwd_path = try tmpDirPath(&tmp, gpa);
    defer gpa.free(cwd_path);

    var env_map = std.process.Environ.Map.init(gpa);
    defer env_map.deinit();
    try env_map.put("TEST_TOKEN", "hello-os-layer");

    var dispatched = false;
    var child = try os.ProcessGroup.ChildGroup.spawn(gpa, io, .{
        .argv = &.{ "sh", "-c", "read line; printf 'in=%s env=%s pwd=%s\\n' \"$line\" \"$TEST_TOKEN\" \"$(basename \"$PWD\")\"; printf 'err-msg\\n' >&2; exit 0" },
        .cwd = cwd_path,
        .env_map = &env_map,
        .parent_path = "/usr/local/bin:/usr/bin:/bin",
        .dispatched = &dispatched,
    });
    defer child.deinit(io);
    try testing.expect(dispatched);
    try testing.expect(child.pid > 0);

    // Write stdin via native blocking std.Io.File (no O_NONBLOCK).
    try child.stdin.?.writeStreamingAll(io, "ping\n");
    child.stdin.?.close(io);
    child.stdin = null;

    const stdout = try readAllFromPipe(gpa, io, child.stdout.?);
    defer gpa.free(stdout);
    const stderr = try readAllFromPipe(gpa, io, child.stderr.?);
    defer gpa.free(stderr);

    const term = child.wait();
    try testing.expectEqual(agent.Term{ .exited = 0 }, term);
    try testing.expect(child.reaped);
    // Idempotent second wait returns the same Term.
    try testing.expectEqual(agent.Term{ .exited = 0 }, child.wait());

    const expected_out = try std.fmt.allocPrint(gpa, "in=ping env=hello-os-layer pwd={s}\n", .{std.fs.path.basename(cwd_path)});
    defer gpa.free(expected_out);
    try testing.expectEqualStrings(expected_out, stdout);
    try testing.expectEqualStrings("err-msg\n", stderr);
}

test "os.ProcessGroup: tryWait reports null while running and exact exit code when finished" {
    const gpa = testing.allocator;
    const io = testing.io;

    var child = try os.ProcessGroup.ChildGroup.spawn(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 0.1; exit 42" },
    });
    defer child.deinit(io);

    try testing.expectEqual(@as(?agent.Term, null), child.tryWait());
    const term = child.wait();
    try testing.expectEqual(agent.Term{ .exited = 42 }, term);
    try testing.expectEqual(@as(?agent.Term, .{ .exited = 42 }), child.tryWait());
}

test "os.ProcessGroup: exec failure guarantees zero FD leaks and zero zombie processes" {
    const gpa = testing.allocator;
    const io = testing.io;

    const fds_before = try countOpenFds();

    // 1. Nonexistent executable -> ENOENT at execve stage, dispatched cleared to false.
    for (0..8) |_| {
        var sf: os.ProcessGroup.SpawnFailure = .{ .stage = .unknown, .errno_code = 0 };
        var dispatched = true;
        try testing.expectError(error.SpawnFailed, os.ProcessGroup.ChildGroup.spawn(gpa, io, .{
            .argv = &.{"/definitely/missing/binary-for-os-test"},
            .spawn_failure = &sf,
            .dispatched = &dispatched,
        }));
        try testing.expect(!dispatched);
        try testing.expectEqual(os.ProcessGroup.SpawnStage.execve, sf.stage);
        try testing.expect(sf.isNotFound());
    }

    // 2. Nonexistent cwd -> ENOENT at chdir stage.
    {
        var sf: os.ProcessGroup.SpawnFailure = .{ .stage = .unknown, .errno_code = 0 };
        var dispatched = true;
        try testing.expectError(error.SpawnFailed, os.ProcessGroup.ChildGroup.spawn(gpa, io, .{
            .argv = &.{"/bin/true"},
            .cwd = "/definitely/missing/cwd-for-os-test",
            .spawn_failure = &sf,
            .dispatched = &dispatched,
        }));
        try testing.expect(!dispatched);
        try testing.expectEqual(os.ProcessGroup.SpawnStage.chdir, sf.stage);
        try testing.expect(sf.isNotFound());
    }

    // 3. Deterministic fail_before_exec_errno fault hook (EACCES = 13 on Linux & macOS).
    for (0..8) |_| {
        var sf: os.ProcessGroup.SpawnFailure = .{ .stage = .unknown, .errno_code = 0 };
        var dispatched = true;
        try testing.expectError(error.SpawnFailed, os.ProcessGroup.ChildGroup.spawn(gpa, io, .{
            .argv = &.{"/bin/true"},
            .spawn_failure = &sf,
            .dispatched = &dispatched,
            .fail_before_exec_errno = 13,
        }));
        try testing.expect(!dispatched);
        try testing.expectEqual(os.ProcessGroup.SpawnStage.execve, sf.stage);
        try testing.expect(sf.isPermissionDenied());
        try testing.expect(sf.isAccessDenied());
    }

    // 4. Post-fork parent fault hook: preserves dispatched=true, reaps child, closes all pipes.
    {
        var dispatched = false;
        try testing.expectError(error.Unexpected, os.ProcessGroup.ChildGroup.spawn(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "sleep 30" },
            .dispatched = &dispatched,
            .fail_after_fork = true,
        }));
        try testing.expect(dispatched);
    }

    const fds_after = try countOpenFds();
    try testing.expectEqual(fds_before, fds_after);

    // Verify no unreaped zombie children exist.
    if (is_linux) {
        var status: i32 = 0;
        const rc = std.os.linux.wait4(-1, &status, std.os.linux.W.NOHANG, null);
        const e = std.os.linux.errno(rc);
        try testing.expect(e == .CHILD or (e == .SUCCESS and rc == 0));
    }
}

test "os.ProcessGroup: setpgid group kill terminates grandchild processes too" {
    const gpa = testing.allocator;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const dir_path = try tmpDirPath(&tmp, gpa);
    defer gpa.free(dir_path);
    const pid_path = try std.fs.path.join(gpa, &.{ dir_path, "grandchild.pid" });
    defer gpa.free(pid_path);

    const fds_before = try countOpenFds();

    var child = try os.ProcessGroup.ChildGroup.spawn(gpa, io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $! > \"$1\"; echo ready; wait", "_", pid_path },
    });
    defer child.deinit(io);

    // Wait for child to print "ready\n" after writing grandchild.pid.
    var ready_buf: [64]u8 = undefined;
    const n = try child.stdout.?.readStreaming(io, &.{&ready_buf});
    try testing.expect(n > 0);

    // Read grandchild PID.
    const gpid = blk: {
        var pid_file = try std.Io.Dir.cwd().openFile(io, pid_path, .{});
        defer pid_file.close(io);
        var pid_buf: [64]u8 = undefined;
        const pn = try pid_file.readPositionalAll(io, &pid_buf, 0);
        break :blk try std.fmt.parseInt(i32, std.mem.trim(u8, pid_buf[0..pn], " \t\r\n"), 10);
    };
    try testing.expect(gpid > 0);
    try testing.expect(gpid != child.pid);

    if (is_linux) {
        // Grandchild must be alive before killGroup.
        try testing.expectEqual(std.os.linux.E.SUCCESS, std.os.linux.errno(std.os.linux.kill(gpid, @fromBackingInt(0))));
    }

    // Kill the entire process group with SIGKILL and reap leader.
    child.killGroup(.kill);
    const term = child.wait();
    try testing.expectEqual(agent.Term{ .signal = 9 }, term);
    child.closePipes(io);

    // Grandchild MUST be terminated by kill(-pgid, SIGKILL)!
    try testing.expect(waitPidGone(io, gpid, 2_000));
    try testing.expectEqual(fds_before, try countOpenFds());
}

test "os.ProcessGroup: deinit kills and reaps an active child cleanly" {
    const gpa = testing.allocator;
    const io = testing.io;
    const fds_before = try countOpenFds();

    {
        var child = try os.ProcessGroup.ChildGroup.spawn(gpa, io, .{
            .argv = &.{ "/bin/sh", "-c", "sleep 30" },
        });
        defer child.deinit(io);
        try testing.expect(!child.reaped);
    }

    try testing.expectEqual(fds_before, try countOpenFds());
}

// ============================================================================
// os.SignalTrap tests (exact Sigaction restoration, SIG_IGN preservation, self-pipe)
// ============================================================================

fn dummyTestHandler(_: std.os.linux.SIG) callconv(.c) void {}

fn queryLinuxAction(sig: std.os.linux.SIG) !std.os.linux.Sigaction {
    const linux = std.os.linux;
    var act: linux.Sigaction = undefined;
    if (linux.errno(linux.sigaction(sig, null, &act)) != .SUCCESS) {
        return error.SigactionFailed;
    }
    return act;
}

fn isLinuxIgnored(act: std.os.linux.Sigaction) bool {
    const linux = std.os.linux;
    return (act.flags & linux.SA.SIGINFO) == 0 and act.handler.handler == linux.SIG.IGN;
}

test "os.SignalTrap: install and deinit restore exact previous Sigaction structs" {
    if (!is_linux) return;
    const linux = std.os.linux;

    const orig_int = try queryLinuxAction(.INT);
    const orig_term = try queryLinuxAction(.TERM);
    const orig_hup = try queryLinuxAction(.HUP);
    defer {
        _ = linux.sigaction(.INT, &orig_int, null);
        _ = linux.sigaction(.TERM, &orig_term, null);
        _ = linux.sigaction(.HUP, &orig_hup, null);
    }

    var custom_mask = linux.sigemptyset();
    linux.sigaddset(&custom_mask, .USR1);
    const custom_sa: linux.Sigaction = .{
        .handler = .{ .handler = dummyTestHandler },
        .mask = custom_mask,
        .flags = linux.SA.RESTART,
    };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.INT, &custom_sa, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.TERM, &custom_sa, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.HUP, &custom_sa, null)));

    const before_int = try queryLinuxAction(.INT);
    const before_term = try queryLinuxAction(.TERM);
    const before_hup = try queryLinuxAction(.HUP);

    var trap = try os.SignalTrap.install();
    try testing.expect(trap.installedInt());
    try testing.expect(trap.installedTerm());
    try testing.expect(trap.installedHup());

    // Handlers changed while installed.
    try testing.expect(before_int.handler.handler != (try queryLinuxAction(.INT)).handler.handler);
    try testing.expect(before_term.handler.handler != (try queryLinuxAction(.TERM)).handler.handler);
    try testing.expect(before_hup.handler.handler != (try queryLinuxAction(.HUP)).handler.handler);

    trap.deinit();
    try testing.expect(!trap.installedInt());
    try testing.expect(!trap.installedTerm());
    try testing.expect(!trap.installedHup());

    const after_int = try queryLinuxAction(.INT);
    const after_term = try queryLinuxAction(.TERM);
    const after_hup = try queryLinuxAction(.HUP);

    try testing.expectEqual(before_int.handler.handler, after_int.handler.handler);
    try testing.expectEqual(before_int.flags, after_int.flags);
    try testing.expectEqual(before_int.mask, after_int.mask);

    try testing.expectEqual(before_term.handler.handler, after_term.handler.handler);
    try testing.expectEqual(before_term.flags, after_term.flags);
    try testing.expectEqual(before_term.mask, after_term.mask);

    try testing.expectEqual(before_hup.handler.handler, after_hup.handler.handler);
    try testing.expectEqual(before_hup.flags, after_hup.flags);
    try testing.expectEqual(before_hup.mask, after_hup.mask);
}

test "os.SignalTrap: preserves SIG_IGN on SIGHUP and SIGINT across install, delivery, and deinit" {
    if (!is_linux) return;
    const linux = std.os.linux;

    const orig_int = try queryLinuxAction(.INT);
    const orig_term = try queryLinuxAction(.TERM);
    const orig_hup = try queryLinuxAction(.HUP);
    defer {
        _ = linux.sigaction(.INT, &orig_int, null);
        _ = linux.sigaction(.TERM, &orig_term, null);
        _ = linux.sigaction(.HUP, &orig_hup, null);
    }

    const ign: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.IGN },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    const dfl: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.DFL },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.INT, &ign, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.HUP, &ign, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.TERM, &dfl, null)));

    var trap = try os.SignalTrap.install();
    defer trap.deinit();

    try testing.expect(!trap.installedInt());
    try testing.expect(!trap.installedHup());
    try testing.expect(trap.installedTerm());
    try testing.expect(isLinuxIgnored(try queryLinuxAction(.INT)));
    try testing.expect(isLinuxIgnored(try queryLinuxAction(.HUP)));

    const pid = linux.getpid();
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(pid, .HUP)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(pid, .INT)));
    try testing.expectEqual(@as(?u8, null), trap.receivedSignal());
    try testing.expectEqual(@as(?u8, null), trap.exitCode());

    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(pid, .TERM)));
    try testing.expectEqual(@as(?u8, @intCast(@backingInt(linux.SIG.TERM))), trap.receivedSignal());
    try testing.expectEqual(@as(?u8, 143), trap.exitCode());

    try testing.expect(isLinuxIgnored(try queryLinuxAction(.INT)));
    try testing.expect(isLinuxIgnored(try queryLinuxAction(.HUP)));
    try testing.expectEqual(@as(?linux.Sigaction.handler_fn, linux.SIG.DFL), (try queryLinuxAction(.TERM)).handler.handler);
}

fn waitTrapTask(trap: *const os.SignalTrap, io: std.Io) void {
    trap.wait(io);
}

test "os.SignalTrap: self-pipe wakes concurrent wait(io) on signal and cancels cleanly when unsignaled" {
    if (!is_linux) return;
    const linux = std.os.linux;
    const io = testing.io;

    const orig_int = try queryLinuxAction(.INT);
    const orig_term = try queryLinuxAction(.TERM);
    const orig_hup = try queryLinuxAction(.HUP);
    defer {
        _ = linux.sigaction(.INT, &orig_int, null);
        _ = linux.sigaction(.TERM, &orig_term, null);
        _ = linux.sigaction(.HUP, &orig_hup, null);
    }

    const dfl: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.DFL },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.INT, &dfl, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.TERM, &dfl, null)));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.sigaction(.HUP, &dfl, null)));

    // 1. Cooperative cancellation when no signal arrives.
    {
        var trap = try os.SignalTrap.install();
        defer trap.deinit();

        var fut = try io.concurrent(waitTrapTask, .{ &trap, io });
        try io.sleep(.fromMilliseconds(20), .awake);
        fut.cancel(io);
        try testing.expectEqual(@as(?u8, null), trap.receivedSignal());
        try testing.expectEqual(@as(?u8, null), trap.exitCode());
    }

    // 2. Real signal delivery wakes concurrent wait(io) via self-pipe.
    {
        var trap = try os.SignalTrap.install();
        defer trap.deinit();

        var fut = try io.concurrent(waitTrapTask, .{ &trap, io });
        try io.sleep(.fromMilliseconds(20), .awake);

        try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.kill(linux.getpid(), .TERM)));
        fut.await(io);

        try testing.expectEqual(@as(?u8, @intCast(@backingInt(linux.SIG.TERM))), trap.receivedSignal());
        try testing.expectEqual(@as(?u8, 143), trap.exitCode());
    }
}

// ============================================================================
// os.waitReadable tests
// ============================================================================

fn waitReadableTask(io: std.Io, file: std.Io.File) error{Canceled}!bool {
    return os.waitReadable(io, file);
}

test "os.waitReadable: handles O_NONBLOCK pipe readability, EOF, and cooperative cancellation" {
    if (!is_linux) return;
    const linux = std.os.linux;
    const io = testing.io;

    var fds: [2]linux.fd_t = .{ -1, -1 };
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })));
    var read_file: std.Io.File = .{ .handle = fds[0], .flags = .{ .nonblocking = true } };
    defer read_file.close(io);
    var write_file: ?std.Io.File = .{ .handle = fds[1], .flags = .{ .nonblocking = true } };
    defer if (write_file) |wf| wf.close(io);

    // 1. Empty pipe cancels cleanly on 50 ms poll slice.
    {
        var fut = try io.concurrent(waitReadableTask, .{ io, read_file });
        try io.sleep(.fromMilliseconds(20), .awake);
        try testing.expectError(error.Canceled, fut.cancel(io));
    }

    // 2. Writing data wakes waitReadable -> returns true.
    {
        var fut = try io.concurrent(waitReadableTask, .{ io, read_file });
        try io.sleep(.fromMilliseconds(20), .awake);
        try write_file.?.writeStreamingAll(io, "x");
        try testing.expect(try fut.await(io));

        var buf: [4]u8 = undefined;
        const n = try read_file.readStreaming(io, &.{&buf});
        try testing.expectEqual(@as(usize, 1), n);
        try testing.expectEqual(@as(u8, 'x'), buf[0]);
    }

    // 3. Closing write end wakes waitReadable -> returns true, followed by EndOfStream.
    write_file.?.close(io);
    write_file = null;
    try testing.expect(try os.waitReadable(io, read_file));
    var buf: [4]u8 = undefined;
    try testing.expectError(error.EndOfStream, read_file.readStreaming(io, &.{&buf}));
}
