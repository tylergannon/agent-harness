//! Linux zero-libc backend for `zig/src/os.zig` using `std.os.linux.*` syscalls.

const std = @import("std");
const linux = std.os.linux;
const types = @import("../types.zig");
const os = @import("../os.zig");

const fd_t = linux.fd_t;

const LOCK_EX: i32 = 2;
const LOCK_NB: i32 = 4;
const LOCK_UN: i32 = 8;

// ============================================================================
// Filesystem confinement, durability, and advisory locking
// ============================================================================

pub fn syncDir(io: std.Io, dir: std.Io.Dir) os.DirSyncError!void {
    while (true) {
        const rc = linux.fsync(dir.handle);
        switch (linux.errno(rc)) {
            .SUCCESS => return,
            .INTR => {
                try io.checkCancel();
                continue;
            },
            .IO => return error.InputOutput,
            .NOSPC => return error.NoSpaceLeft,
            .DQUOT => return error.DiskQuota,
            .ACCES, .PERM => return error.AccessDenied,
            .ROFS => return error.ReadOnlyFileSystem,
            .BADF, .INVAL => return error.BadFileDescriptor,
            else => return error.Unexpected,
        }
    }
}

pub fn statDir(dir: std.Io.Dir) os.StatError!os.FileIdentity {
    return statFd(dir.handle);
}

pub fn statFile(file: std.Io.File) os.StatError!os.FileIdentity {
    return statFd(file.handle);
}

pub fn statPathNoFollow(dir: std.Io.Dir, name: []const u8) os.StatError!os.FileIdentity {
    if (!os.isSafeComponent(name)) return error.UnsafePath;

    var buf: [std.Io.Dir.max_name_bytes + 1]u8 = undefined;
    if (name.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;

    var stx: linux.Statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(
        dir.handle,
        @ptrCast(&buf),
        linux.AT.SYMLINK_NOFOLLOW,
        .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .INO = true, .SIZE = true },
        &stx,
    );
    return switch (linux.errno(rc)) {
        .SUCCESS => statxToIdentity(stx),
        .NOENT => error.FileNotFound,
        .NOTDIR, .LOOP => error.UnsafePath,
        .ACCES, .PERM => error.AccessDenied,
        .NAMETOOLONG => error.NameTooLong,
        .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}

fn statFd(fd: fd_t) os.StatError!os.FileIdentity {
    var stx: linux.Statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(
        fd,
        "",
        linux.AT.EMPTY_PATH,
        .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .INO = true, .SIZE = true },
        &stx,
    );
    return switch (linux.errno(rc)) {
        .SUCCESS => statxToIdentity(stx),
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .NOMEM => error.SystemResources,
        else => error.Unexpected,
    };
}

fn statxToIdentity(stx: linux.Statx) os.FileIdentity {
    const dev: u64 = (@as(u64, stx.dev_major) << 32) | @as(u64, stx.dev_minor);
    const mode: u32 = stx.mode;
    return .{
        .dev = dev,
        .ino = stx.ino,
        .mode = mode,
        .uid = stx.uid,
        .nlink = stx.nlink,
        .size = stx.size,
        .is_dir = (mode & linux.S.IFMT) == linux.S.IFDIR,
        .is_regular = (mode & linux.S.IFMT) == linux.S.IFREG,
    };
}

pub fn currentUid() u32 {
    return linux.geteuid();
}

pub fn openDirNoFollow(parent: std.Io.Dir, name: []const u8) os.OpenError!std.Io.Dir {
    if (!os.isSafeComponent(name)) return error.UnsafePath;

    var buf: [std.Io.Dir.max_name_bytes + 1]u8 = undefined;
    if (name.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;

    while (true) {
        const rc = linux.openat(
            parent.handle,
            @ptrCast(&buf),
            .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .NOFOLLOW = true, .CLOEXEC = true },
            0,
        );
        switch (linux.errno(rc)) {
            .SUCCESS => return .{ .handle = @intCast(rc) },
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .NOTDIR => return error.NotDir,
            .LOOP => return error.SymLinkLoop,
            .ACCES, .PERM => return error.AccessDenied,
            .NAMETOOLONG => return error.NameTooLong,
            .MFILE, .NFILE, .NOMEM => return error.SystemResources,
            else => return error.Unexpected,
        }
    }
}

pub fn mkdirAt(parent: std.Io.Dir, name: []const u8, mode: u32) os.OpenError!void {
    if (!os.isSafeComponent(name)) return error.UnsafePath;

    var buf: [std.Io.Dir.max_name_bytes + 1]u8 = undefined;
    if (name.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;

    const rc = linux.mkdirat(parent.handle, @ptrCast(&buf), mode);
    switch (linux.errno(rc)) {
        .SUCCESS => return,
        .EXIST => return error.PathAlreadyExists,
        .NOENT => return error.FileNotFound,
        .NOTDIR => return error.NotDir,
        .LOOP => return error.SymLinkLoop,
        .ACCES, .PERM => return error.AccessDenied,
        .NAMETOOLONG => return error.NameTooLong,
        .ROFS => return error.ReadOnlyFileSystem,
        .NOMEM => return error.SystemResources,
        else => return error.Unexpected,
    }
}

pub fn openFileNoFollow(dir: std.Io.Dir, name: []const u8, opts: os.OpenFileOptions) os.OpenError!std.Io.File {
    if (!os.isSafeComponent(name)) return error.UnsafePath;

    var buf: [std.Io.Dir.max_name_bytes + 1]u8 = undefined;
    if (name.len >= buf.len) return error.NameTooLong;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;

    var flags: linux.O = .{
        .ACCMODE = if (opts.read and opts.write) .RDWR else if (opts.write) .WRONLY else .RDONLY,
        .CREAT = opts.create,
        .EXCL = opts.exclusive,
        .TRUNC = opts.truncate,
        .NOFOLLOW = true,
        .CLOEXEC = true,
    };
    _ = &flags;

    while (true) {
        const rc = linux.openat(dir.handle, @ptrCast(&buf), flags, opts.mode);
        switch (linux.errno(rc)) {
            .SUCCESS => return .{
                .handle = @intCast(rc),
                .flags = .{ .nonblocking = false },
            },
            .INTR => continue,
            .NOENT => return error.FileNotFound,
            .EXIST => return error.PathAlreadyExists,
            .ISDIR => return error.IsDir,
            .NOTDIR => return error.NotDir,
            .LOOP => return error.SymLinkLoop,
            .ACCES, .PERM => return error.AccessDenied,
            .NAMETOOLONG => return error.NameTooLong,
            .ROFS => return error.ReadOnlyFileSystem,
            .MFILE, .NFILE, .NOMEM => return error.SystemResources,
            else => return error.Unexpected,
        }
    }
}

pub fn lockExclusiveNonBlocking(file: std.Io.File) os.LockError!bool {
    while (true) {
        const rc = linux.flock(file.handle, LOCK_EX | LOCK_NB);
        switch (linux.errno(rc)) {
            .SUCCESS => return true,
            .INTR => continue,
            .AGAIN => return false,
            .OPNOTSUPP, .NOSYS, .INVAL => return error.LockUnsupported,
            .NOLCK, .NOMEM => return error.SystemResources,
            else => return error.Unexpected,
        }
    }
}

pub fn unlockFile(file: std.Io.File) void {
    while (true) {
        const rc = linux.flock(file.handle, LOCK_UN);
        if (linux.errno(rc) != .INTR) return;
    }
}

// ============================================================================
// Process-group spawn, signaling, and reaping
// ============================================================================

pub fn isNotFoundErrno(errno_code: u32) bool {
    return errno_code == @backingInt(linux.E.NOENT);
}

pub fn isPermissionDeniedErrno(errno_code: u32) bool {
    return errno_code == @backingInt(linux.E.ACCES) or
        errno_code == @backingInt(linux.E.PERM);
}

fn closeFd(fd: *fd_t) void {
    if (fd.* >= 0) {
        _ = linux.close(fd.*);
        fd.* = -1;
    }
}

fn closePipe(fds: *[2]fd_t) void {
    closeFd(&fds[0]);
    closeFd(&fds[1]);
}

fn createCloexecPipe(spawn_failure: ?*os.ProcessGroup.SpawnFailure) os.ProcessGroup.SpawnError![2]fd_t {
    var fds: [2]fd_t = .{ -1, -1 };
    const rc = linux.pipe2(&fds, .{ .CLOEXEC = true });
    const e = linux.errno(rc);
    switch (e) {
        .SUCCESS => return fds,
        .MFILE, .NFILE, .NOMEM => {
            if (spawn_failure) |sf| sf.* = .{ .stage = .pipe, .errno_code = @backingInt(e) };
            return error.SystemResources;
        },
        else => {
            if (spawn_failure) |sf| sf.* = .{ .stage = .pipe, .errno_code = @backingInt(e) };
            return error.Unexpected;
        },
    }
}

pub fn spawnChildGroup(
    gpa: std.mem.Allocator,
    io: std.Io,
    opts: os.ProcessGroup.SpawnOptions,
) os.ProcessGroup.SpawnError!os.ProcessGroup.ChildGroup {
    _ = io;
    if (opts.dispatched) |d| d.* = false;

    if (opts.argv.len == 0 or opts.argv[0].len == 0) return error.InvalidArg;
    for (opts.argv) |arg| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return error.InvalidArg;
    }
    if (opts.cwd) |cwd| {
        if (cwd.len == 0 or std.mem.indexOfScalar(u8, cwd, 0) != null) return error.InvalidArg;
    }
    if (opts.parent_path) |pp| {
        if (std.mem.indexOfScalar(u8, pp, 0) != null) return error.InvalidArg;
    }
    if (opts.env_map) |env_map| {
        for (env_map.keys(), env_map.values()) |k, v| {
            if (k.len == 0 or
                std.mem.indexOfScalar(u8, k, 0) != null or
                std.mem.indexOfScalar(u8, k, '=') != null or
                std.mem.indexOfScalar(u8, v, 0) != null)
            {
                return error.InvalidArg;
            }
        }
    }

    var pre_fork_arena = std.heap.ArenaAllocator.init(gpa);
    defer pre_fork_arena.deinit();
    const arena = pre_fork_arena.allocator();

    const argv_ptrs = try arena.allocSentinel(?[*:0]const u8, opts.argv.len, null);
    for (opts.argv, 0..) |arg, i| {
        argv_ptrs[i] = (try arena.dupeSentinel(u8, arg, 0)).ptr;
    }

    const candidates = try os.buildExecCandidates(arena, opts.argv[0], opts.parent_path);
    if (candidates.len == 0) {
        if (opts.spawn_failure) |sf| {
            sf.* = .{ .stage = .execve, .errno_code = @backingInt(linux.E.NOENT) };
        }
        return error.SpawnFailed;
    }

    const env_block: std.process.Environ.PosixBlock = if (opts.env_map) |env_map|
        try env_map.createPosixBlock(arena, .{})
    else
        opts.environ.block;

    const cwd_z: ?[*:0]const u8 = if (opts.cwd) |cwd|
        (try arena.dupeSentinel(u8, cwd, 0)).ptr
    else
        null;

    var stdin_pipe: [2]fd_t = .{ -1, -1 };
    var stdout_pipe: [2]fd_t = .{ -1, -1 };
    var stderr_pipe: [2]fd_t = .{ -1, -1 };
    var err_pipe: [2]fd_t = .{ -1, -1 };
    errdefer {
        closePipe(&err_pipe);
        closePipe(&stderr_pipe);
        closePipe(&stdout_pipe);
        closePipe(&stdin_pipe);
    }

    if (opts.stdin_pipe) stdin_pipe = try createCloexecPipe(opts.spawn_failure);
    if (opts.stdout_pipe) stdout_pipe = try createCloexecPipe(opts.spawn_failure);
    if (opts.stderr_pipe) stderr_pipe = try createCloexecPipe(opts.spawn_failure);
    err_pipe = try createCloexecPipe(opts.spawn_failure);

    const parent_pid: linux.pid_t = linux.getpid();

    // Block SIGINT/SIGTERM/SIGHUP across fork() so signals cannot land mid-setup in the child.
    var block_mask = linux.sigemptyset();
    linux.sigaddset(&block_mask, .INT);
    linux.sigaddset(&block_mask, .TERM);
    linux.sigaddset(&block_mask, .HUP);
    var saved_mask = linux.sigemptyset();
    _ = linux.sigprocmask(linux.SIG.BLOCK, &block_mask, &saved_mask);

    const fork_rc = linux.fork();
    const fork_err = linux.errno(fork_rc);

    if (fork_err == .SUCCESS and fork_rc == 0) {
        // Strictly async-signal-safe syscalls only — zero allocations, locks, or logging.
        childExec(
            parent_pid,
            stdin_pipe,
            stdout_pipe,
            stderr_pipe,
            err_pipe,
            cwd_z,
            candidates,
            argv_ptrs.ptr,
            env_block.slice.ptr,
            opts.fail_before_exec_errno,
        );
    }

    _ = linux.sigprocmask(linux.SIG.SETMASK, &saved_mask, null);

    switch (fork_err) {
        .SUCCESS => {},
        .AGAIN, .NOMEM => {
            if (opts.spawn_failure) |sf| sf.* = .{ .stage = .fork, .errno_code = @backingInt(fork_err) };
            return error.SystemResources;
        },
        else => {
            if (opts.spawn_failure) |sf| sf.* = .{ .stage = .fork, .errno_code = @backingInt(fork_err) };
            return error.Unexpected;
        },
    }

    const child_pid: linux.pid_t = @intCast(fork_rc);
    if (opts.dispatched) |d| d.* = true;

    // Best-effort parent-side setpgid closes the race window before child calls setpgid(0, 0).
    _ = linux.setpgid(child_pid, child_pid);

    // Close child-side pipe ends in parent immediately.
    closeFd(&err_pipe[1]);
    closeFd(&stdin_pipe[0]);
    closeFd(&stdout_pipe[1]);
    closeFd(&stderr_pipe[1]);

    if (opts.fail_after_fork) {
        killProcessGroup(child_pid, .kill);
        _ = waitChild(child_pid);
        closePipe(&err_pipe);
        closePipe(&stderr_pipe);
        closePipe(&stdout_pipe);
        closePipe(&stdin_pipe);
        return error.Unexpected;
    }

    // Read err_pipe until EOF (CLOEXEC on successful execve) or 8-byte failure payload.
    var payload: [8]u8 = undefined;
    var read_len: usize = 0;
    while (read_len < payload.len) {
        const rc = linux.read(err_pipe[0], payload[read_len..].ptr, payload.len - read_len);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                read_len += rc;
            },
            .INTR => continue,
            else => {
                // Unexpected error reading err_pipe: tear down cleanly so no zombie or FD leaks.
                killProcessGroup(child_pid, .kill);
                _ = waitChild(child_pid);
                closePipe(&err_pipe);
                closePipe(&stderr_pipe);
                closePipe(&stdout_pipe);
                closePipe(&stdin_pipe);
                return error.Unexpected;
            },
        }
    }
    closeFd(&err_pipe[0]);

    if (read_len > 0) {
        // Confirmed pre-exec/exec failure: guaranteed reap + full pipe FD cleanup!
        if (opts.spawn_failure) |sf| {
            if (read_len == payload.len) {
                const raw_stage = std.mem.readInt(u32, payload[0..4], .little);
                const raw_errno = std.mem.readInt(u32, payload[4..8], .little);
                sf.* = .{
                    .stage = decodeSpawnStage(raw_stage),
                    .errno_code = raw_errno,
                };
            } else {
                sf.* = .{ .stage = .unknown, .errno_code = 0 };
            }
        }
        if (opts.dispatched) |d| d.* = false;

        _ = waitChild(child_pid);
        closePipe(&stderr_pipe);
        closePipe(&stdout_pipe);
        closePipe(&stdin_pipe);
        return error.SpawnFailed;
    }

    return .{
        .pid = child_pid,
        .stdin = if (stdin_pipe[1] >= 0) .{ .handle = stdin_pipe[1], .flags = .{ .nonblocking = false } } else null,
        .stdout = if (stdout_pipe[0] >= 0) .{ .handle = stdout_pipe[0], .flags = .{ .nonblocking = false } } else null,
        .stderr = if (stderr_pipe[0] >= 0) .{ .handle = stderr_pipe[0], .flags = .{ .nonblocking = false } } else null,
        .reaped = false,
    };
}

fn decodeSpawnStage(raw: u32) os.ProcessGroup.SpawnStage {
    return switch (raw) {
        @backingInt(os.ProcessGroup.SpawnStage.fork) => .fork,
        @backingInt(os.ProcessGroup.SpawnStage.setpgid) => .setpgid,
        @backingInt(os.ProcessGroup.SpawnStage.dup2) => .dup2,
        @backingInt(os.ProcessGroup.SpawnStage.chdir) => .chdir,
        @backingInt(os.ProcessGroup.SpawnStage.execve) => .execve,
        @backingInt(os.ProcessGroup.SpawnStage.pipe) => .pipe,
        else => .unknown,
    };
}

fn childExec(
    parent_pid: linux.pid_t,
    stdin_pipe: [2]fd_t,
    stdout_pipe: [2]fd_t,
    stderr_pipe: [2]fd_t,
    err_pipe: [2]fd_t,
    cwd_z: ?[*:0]const u8,
    candidates: []const [*:0]const u8,
    argv_ptrs: [*:null]const ?[*:0]const u8,
    envp_ptrs: [*:null]const ?[*:0]const u8,
    fail_before_exec_errno: ?u32,
) noreturn {
    var ep_fd = err_pipe[1];
    var in_fd = stdin_pipe[0];
    var out_fd = stdout_pipe[1];
    var err_fd = stderr_pipe[1];

    // 1. Place child in its own process group.
    {
        const rc = linux.setpgid(0, 0);
        const e = linux.errno(rc);
        if (e != .SUCCESS) childFail(ep_fd, .setpgid, @backingInt(e));
    }

    // 2. Linux-only: request SIGKILL if parent thread dies + close parent-already-dead race window.
    {
        const rc = linux.prctl(
            @backingInt(linux.PR.SET_PDEATHSIG),
            @backingInt(linux.SIG.KILL),
            0,
            0,
            0,
        );
        const e = linux.errno(rc);
        if (e != .SUCCESS) childFail(ep_fd, .unknown, @backingInt(e));
        if (linux.getppid() != parent_pid) {
            linux.exit_group(127);
        }
    }

    // 3. Reset signal handlers (including SIGPIPE -> SIG_DFL) and unblock signal mask.
    {
        const dfl: linux.Sigaction = .{
            .handler = .{ .handler = linux.SIG.DFL },
            .mask = linux.sigemptyset(),
            .flags = 0,
        };
        for ([_]linux.SIG{ .INT, .TERM, .HUP, .PIPE }) |sig| {
            _ = linux.sigaction(sig, &dfl, null);
        }
        const empty_mask = linux.sigemptyset();
        _ = linux.sigprocmask(linux.SIG.SETMASK, &empty_mask, null);
    }

    // 4. Close parent pipe ends in child.
    if (stdin_pipe[1] >= 0) _ = linux.close(stdin_pipe[1]);
    if (stdout_pipe[0] >= 0) _ = linux.close(stdout_pipe[0]);
    if (stderr_pipe[0] >= 0) _ = linux.close(stderr_pipe[0]);
    _ = linux.close(err_pipe[0]);

    // 5. Collision-safe dup2: relocate any active fd < 3 to >= 3 via F_DUPFD_CLOEXEC first.
    if (ep_fd < 3) ep_fd = relocateAbove2(ep_fd, ep_fd);
    if (in_fd >= 0 and in_fd < 3) in_fd = relocateAbove2(in_fd, ep_fd);
    if (out_fd >= 0 and out_fd < 3) out_fd = relocateAbove2(out_fd, ep_fd);
    if (err_fd >= 0 and err_fd < 3) err_fd = relocateAbove2(err_fd, ep_fd);

    if (in_fd >= 0) {
        dup2OrFail(in_fd, 0, ep_fd);
        _ = linux.close(in_fd);
    }
    if (out_fd >= 0) {
        dup2OrFail(out_fd, 1, ep_fd);
        _ = linux.close(out_fd);
    }
    if (err_fd >= 0) {
        dup2OrFail(err_fd, 2, ep_fd);
        _ = linux.close(err_fd);
    }

    // 6. Optional working directory change.
    if (cwd_z) |cwd| {
        const rc = linux.chdir(cwd);
        const e = linux.errno(rc);
        if (e != .SUCCESS) childFail(ep_fd, .chdir, @backingInt(e));
    }

    // 7. Optional fault hook for deterministic exec-failure testing.
    if (fail_before_exec_errno) |fault_errno| {
        childFail(ep_fd, .execve, fault_errno);
    }

    // 8. Execute first matching candidate path.
    var saved_err: ?linux.E = null;
    var last_err: linux.E = .NOENT;
    for (candidates) |cand| {
        const rc = linux.execve(cand, argv_ptrs, envp_ptrs);
        const e = linux.errno(rc);
        last_err = e;
        switch (e) {
            .NOENT, .NOTDIR => continue,
            .ACCES, .PERM, .ISDIR, .NOEXEC, .TXTBSY, .LOOP, .NAMETOOLONG => {
                if (saved_err == null) saved_err = e;
                continue;
            },
            else => childFail(ep_fd, .execve, @backingInt(e)),
        }
    }

    childFail(ep_fd, .execve, @backingInt(saved_err orelse last_err));
}

fn relocateAbove2(fd: fd_t, ep_fd: fd_t) fd_t {
    while (true) {
        const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 3);
        const e = linux.errno(rc);
        switch (e) {
            .SUCCESS => {
                const new_fd: fd_t = @intCast(rc);
                _ = linux.close(fd);
                return new_fd;
            },
            .INTR => continue,
            else => childFail(ep_fd, .dup2, @backingInt(e)),
        }
    }
}

fn dup2OrFail(old_fd: fd_t, new_fd: fd_t, ep_fd: fd_t) void {
    while (true) {
        const rc = linux.dup2(old_fd, new_fd);
        const e = linux.errno(rc);
        switch (e) {
            .SUCCESS => return,
            .INTR => continue,
            else => childFail(ep_fd, .dup2, @backingInt(e)),
        }
    }
}

fn childFail(ep_fd: fd_t, stage: os.ProcessGroup.SpawnStage, errno_code: u32) noreturn {
    var payload: [8]u8 = undefined;
    std.mem.writeInt(u32, payload[0..4], @backingInt(stage), .little);
    std.mem.writeInt(u32, payload[4..8], errno_code, .little);

    var off: usize = 0;
    while (off < payload.len) {
        const rc = linux.write(ep_fd, payload[off..].ptr, payload.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                off += rc;
            },
            .INTR => continue,
            else => break,
        }
    }
    linux.exit_group(127);
}

fn toLinuxSignal(sig: os.ProcessGroup.Signal) linux.SIG {
    return switch (sig) {
        .hup => .HUP,
        .int => .INT,
        .term => .TERM,
        .kill => .KILL,
    };
}

pub fn killProcessGroup(pid: os.ProcessGroup.Pid, sig: os.ProcessGroup.Signal) void {
    if (pid <= 0) return;
    const lsig = toLinuxSignal(sig);
    const rc = linux.kill(-pid, lsig);
    if (linux.errno(rc) == .SRCH) {
        _ = linux.kill(pid, lsig);
    }
}

pub fn waitChildNoReap(pid: os.ProcessGroup.Pid) void {
    var info: linux.siginfo_t = std.mem.zeroes(linux.siginfo_t);
    while (true) {
        const rc = linux.waitid(.PID, pid, &info, linux.W.EXITED | linux.W.NOWAIT, null);
        switch (linux.errno(rc)) {
            .INTR => continue,
            else => return,
        }
    }
}

pub fn waitChild(pid: os.ProcessGroup.Pid) types.Term {
    var status: i32 = 0;
    while (true) {
        const rc = linux.wait4(pid, &status, 0, null);
        switch (linux.errno(rc)) {
            .SUCCESS => return statusToTerm(@bitCast(status)),
            .INTR => continue,
            else => return .{ .unknown = 0 },
        }
    }
}

pub fn tryWaitChild(pid: os.ProcessGroup.Pid) ?types.Term {
    var status: i32 = 0;
    while (true) {
        const rc = linux.wait4(pid, &status, linux.W.NOHANG, null);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return null;
                return statusToTerm(@bitCast(status));
            },
            .INTR => continue,
            else => return .{ .unknown = 0 },
        }
    }
}

fn statusToTerm(status: u32) types.Term {
    const W = linux.W;
    if (W.IFEXITED(status)) {
        return .{ .exited = W.EXITSTATUS(status) };
    }
    if (W.IFSIGNALED(status)) {
        return .{ .signal = @backingInt(W.TERMSIG(status)) };
    }
    return .{ .unknown = status };
}

// ============================================================================
// POSIX signal trapping (`SignalTrapState`)
// ============================================================================

const MASK_INT: u8 = 1 << 0;
const MASK_TERM: u8 = 1 << 1;
const MASK_HUP: u8 = 1 << 2;

var g_wake_write_fd = std.atomic.Value(i32).init(-1);
var g_received_signal = std.atomic.Value(u32).init(0);
var g_installed_mask = std.atomic.Value(u8).init(0);

pub const SignalTrapState = struct {
    read_fd: fd_t = -1,
    write_fd: fd_t = -1,
    old_int: linux.Sigaction = undefined,
    old_term: linux.Sigaction = undefined,
    old_hup: linux.Sigaction = undefined,
    installed_int: bool = false,
    installed_term: bool = false,
    installed_hup: bool = false,

    pub fn install() os.SignalTrapError!SignalTrapState {
        var fds: [2]fd_t = .{ -1, -1 };
        const pipe_rc = linux.pipe2(&fds, .{ .CLOEXEC = true });
        switch (linux.errno(pipe_rc)) {
            .SUCCESS => {},
            .MFILE, .NFILE, .NOMEM => return error.SystemResources,
            else => return error.Unexpected,
        }
        errdefer {
            _ = linux.close(fds[0]);
            _ = linux.close(fds[1]);
        }

        // Set O_NONBLOCK ONLY on the write end; keep the read end blocking for File.readStreaming!
        const get_rc = linux.fcntl(fds[1], linux.F.GETFL, 0);
        if (linux.errno(get_rc) != .SUCCESS) return error.Unexpected;
        const nonblock_bit: usize = 1 << @bitOffsetOf(linux.O, "NONBLOCK");
        if (linux.errno(linux.fcntl(fds[1], linux.F.SETFL, get_rc | nonblock_bit)) != .SUCCESS) {
            return error.Unexpected;
        }

        // Probe existing dispositions for SIGINT and SIGHUP BEFORE modifying anything so
        // inherited SIG_IGN (e.g. `nohup` or background `&` shells) is never transiently overridden.
        var old_int: linux.Sigaction = undefined;
        var old_term: linux.Sigaction = undefined;
        var old_hup: linux.Sigaction = undefined;

        if (linux.errno(linux.sigaction(.INT, null, &old_int)) != .SUCCESS) {
            return error.SigactionFailed;
        }
        if (linux.errno(linux.sigaction(.HUP, null, &old_hup)) != .SUCCESS) {
            return error.SigactionFailed;
        }

        const want_int = !isIgnored(old_int);
        const want_hup = !isIgnored(old_hup);

        var mask_bits: u8 = MASK_TERM;
        if (want_int) mask_bits |= MASK_INT;
        if (want_hup) mask_bits |= MASK_HUP;

        g_received_signal.store(0, .release);
        g_installed_mask.store(mask_bits, .release);
        errdefer g_installed_mask.store(0, .release);
        g_wake_write_fd.store(fds[1], .release);
        errdefer g_wake_write_fd.store(-1, .release);

        var mask = linux.sigemptyset();
        linux.sigaddset(&mask, .INT);
        linux.sigaddset(&mask, .TERM);
        linux.sigaddset(&mask, .HUP);

        const sa: linux.Sigaction = .{
            .handler = .{ .handler = handleSignal },
            .mask = mask,
            .flags = 0,
        };

        var installed_int = false;
        if (want_int) {
            if (linux.errno(linux.sigaction(.INT, &sa, &old_int)) != .SUCCESS) {
                return error.SigactionFailed;
            }
            if (isIgnored(old_int)) {
                _ = linux.sigaction(.INT, &old_int, null);
                _ = g_installed_mask.fetchAnd(~MASK_INT, .acq_rel);
            } else {
                installed_int = true;
            }
        }
        errdefer if (installed_int) {
            _ = linux.sigaction(.INT, &old_int, null);
        };

        if (linux.errno(linux.sigaction(.TERM, &sa, &old_term)) != .SUCCESS) {
            return error.SigactionFailed;
        }
        const installed_term = true;
        errdefer if (installed_term) {
            _ = linux.sigaction(.TERM, &old_term, null);
        };

        var installed_hup = false;
        if (want_hup) {
            if (linux.errno(linux.sigaction(.HUP, &sa, &old_hup)) != .SUCCESS) {
                return error.SigactionFailed;
            }
            if (isIgnored(old_hup)) {
                _ = linux.sigaction(.HUP, &old_hup, null);
                _ = g_installed_mask.fetchAnd(~MASK_HUP, .acq_rel);
            } else {
                installed_hup = true;
            }
        }

        return .{
            .read_fd = fds[0],
            .write_fd = fds[1],
            .old_int = old_int,
            .old_term = old_term,
            .old_hup = old_hup,
            .installed_int = installed_int,
            .installed_term = installed_term,
            .installed_hup = installed_hup,
        };
    }

    pub fn deinit(self: *SignalTrapState) void {
        if (self.installed_int) {
            _ = linux.sigaction(.INT, &self.old_int, null);
            self.installed_int = false;
        }
        if (self.installed_term) {
            _ = linux.sigaction(.TERM, &self.old_term, null);
            self.installed_term = false;
        }
        if (self.installed_hup) {
            _ = linux.sigaction(.HUP, &self.old_hup, null);
            self.installed_hup = false;
        }
        g_installed_mask.store(0, .release);
        g_wake_write_fd.store(-1, .release);
        closeFd(&self.read_fd);
        closeFd(&self.write_fd);
    }

    pub fn wakeFile(self: *const SignalTrapState) std.Io.File {
        return .{
            .handle = self.read_fd,
            .flags = .{ .nonblocking = false },
        };
    }

    pub fn receivedSignal(self: *const SignalTrapState) ?u8 {
        _ = self;
        const raw = g_received_signal.load(.acquire);
        if (raw == 0 or raw > 127) return null;
        return @intCast(raw);
    }
};

fn isIgnored(act: linux.Sigaction) bool {
    return (act.flags & linux.SA.SIGINFO) == 0 and act.handler.handler == linux.SIG.IGN;
}

fn handleSignal(sig: linux.SIG) callconv(.c) void {
    const raw: u32 = @intCast(@backingInt(sig));
    _ = g_received_signal.cmpxchgStrong(0, raw, .acq_rel, .acquire);

    const installed = g_installed_mask.load(.acquire);
    const dfl: linux.Sigaction = .{
        .handler = .{ .handler = linux.SIG.DFL },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    if ((installed & MASK_INT) != 0) _ = linux.sigaction(.INT, &dfl, null);
    if ((installed & MASK_TERM) != 0) _ = linux.sigaction(.TERM, &dfl, null);
    if ((installed & MASK_HUP) != 0) _ = linux.sigaction(.HUP, &dfl, null);

    const wfd = g_wake_write_fd.load(.acquire);
    if (wfd >= 0) {
        const byte: [1]u8 = .{1};
        while (true) {
            const rc = linux.write(wfd, &byte, 1);
            switch (linux.errno(rc)) {
                .INTR => continue,
                else => return,
            }
        }
    }
}

// ============================================================================
// Cooperative readability polling for inherited `O_NONBLOCK` pipes
// ============================================================================

pub fn waitReadable(io: std.Io, file: std.Io.File) error{Canceled}!bool {
    while (true) {
        try io.checkCancel();
        var pfd = [1]linux.pollfd{.{
            .fd = file.handle,
            .events = linux.POLL.IN,
            .revents = 0,
        }};
        // Bounded 50 ms poll slice so cooperative std.Io cancellation is observed promptly.
        const rc = linux.poll(&pfd, 1, 50);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) continue;
                const rev = pfd[0].revents;
                if ((rev & linux.POLL.NVAL) != 0) return false;
                if ((rev & (linux.POLL.IN | linux.POLL.HUP | linux.POLL.ERR)) != 0) return true;
            },
            .INTR => continue,
            else => return false,
        }
    }
}
