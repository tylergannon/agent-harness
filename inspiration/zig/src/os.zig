//! Comptime-bound POSIX OS platform layer for Linux (zero-libc `std.os.linux`)
//! and macOS (`std.c` / libSystem).
//!
//! Leaf package importing only `std`, `builtin`, and `types.zig`.
//! Isolates the genuine kernel guarantees that Zig 0.17.1 `std.Io` / `std.process`
//! cannot express directly:
//! - Directory `fsync` (Linux `O_PATH` non-iterate guard; macOS `F_FULLFSYNC` with `fsync` fallback)
//! - Inode/ownership stats for session confinement (`statDir`, `statFile`, `statPathNoFollow`, `currentUid`)
//! - Supervised process-group spawn & teardown (`setpgid`, Linux `PR_SET_PDEATHSIG`, child signal reset,
//!   collision-safe `dup2`, CLOEXEC `err_pipe`, macOS fork-serialized pipe+CLOEXEC creation,
//!   `waitid(WNOWAIT)`, `kill(-pgid)`, single consuming reap)
//! - Async-signal-safe POSIX `SignalTrap` self-pipe preserving inherited `SIG_IGN` on `SIGHUP`/`SIGINT`
//! - Cooperative `poll` readability wait (`waitReadable`) for inherited `O_NONBLOCK` stdin pipes

const std = @import("std");
const builtin = @import("builtin");
const types = @import("types.zig");

const is_linux = builtin.os.tag == .linux;
const is_macos = builtin.os.tag == .macos;
comptime {
    if (!is_linux and !is_macos) {
        @compileError("agent os layer only supports Linux and macOS");
    }
}

const raw = if (is_linux) std.os.linux else std.c;
const fd_t = raw.fd_t;
const pid_t = raw.pid_t;
const E = raw.E;
const SIG = raw.SIG;
const Sigaction = raw.Sigaction;
const sigset_t = raw.sigset_t;

pub const DEFAULT_PATH: []const u8 = "/usr/local/bin:/usr/bin:/bin";

// ============================================================================
// Comptime Linux vs. macOS kernel deltas
// ============================================================================

/// On macOS, `pipe()` + `fcntl(FD_CLOEXEC)` is non-atomic. Serializing pipe+CLOEXEC
/// setup and `fork()` prevents a concurrent thread's `fork()` from inheriting another
/// thread's transiently non-CLOEXEC `err_pipe` or stdio write descriptors.
/// Zero-cost no-op on Linux (which uses atomic `pipe2(.CLOEXEC = true)`).
const macos_fork_lock = if (is_macos) struct {
    var mutex: std.c.pthread_mutex_t = std.c.PTHREAD_MUTEX_INITIALIZER;

    fn lock() void {
        _ = std.c.pthread_mutex_lock(&mutex);
    }

    fn unlock() void {
        _ = std.c.pthread_mutex_unlock(&mutex);
    }
} else struct {
    inline fn lock() void {}
    inline fn unlock() void {}
};

inline fn emptySigSet() sigset_t {
    if (is_linux) return raw.sigemptyset();
    return 0;
}

inline fn addSig(set: *sigset_t, sig: SIG) void {
    if (is_linux) {
        raw.sigaddset(set, sig);
    } else {
        const bit: u5 = @intCast(@backingInt(sig) - 1);
        set.* |= @as(sigset_t, 1) << bit;
    }
}

inline fn exitNow(code: u8) noreturn {
    if (is_linux) {
        raw.exit_group(code);
    } else {
        raw._exit(code);
    }
}

fn readFd(fd: fd_t, buf: []u8) struct { err: E, n: usize } {
    const rc = raw.read(fd, buf.ptr, buf.len);
    const e = raw.errno(rc);
    return .{ .err = e, .n = if (e == .SUCCESS) @intCast(rc) else 0 };
}

fn writeFd(fd: fd_t, buf: []const u8) struct { err: E, n: usize } {
    const rc = raw.write(fd, buf.ptr, buf.len);
    const e = raw.errno(rc);
    return .{ .err = e, .n = if (e == .SUCCESS) @intCast(rc) else 0 };
}

fn setNonblock(fd: fd_t) error{Unexpected}!void {
    if (is_linux) {
        const get_rc = raw.fcntl(fd, raw.F.GETFL, 0);
        if (raw.errno(get_rc) != .SUCCESS) return error.Unexpected;
        const nonblock_bit: usize = 1 << @bitOffsetOf(raw.O, "NONBLOCK");
        if (raw.errno(raw.fcntl(fd, raw.F.SETFL, get_rc | nonblock_bit)) != .SUCCESS) {
            return error.Unexpected;
        }
    } else {
        const get_rc = raw.fcntl(fd, raw.F.GETFL);
        if (raw.errno(get_rc) != .SUCCESS) return error.Unexpected;
        const nonblock_bit: c_int = @bitCast(raw.O{ .NONBLOCK = true });
        if (raw.errno(raw.fcntl(fd, raw.F.SETFL, get_rc | nonblock_bit)) != .SUCCESS) {
            return error.Unexpected;
        }
    }
}

fn dupFdCloexecAbove2(fd: fd_t) struct { err: E, new_fd: fd_t } {
    const rc = if (is_linux)
        raw.fcntl(fd, raw.F.DUPFD_CLOEXEC, 3)
    else
        raw.fcntl(fd, raw.F.DUPFD_CLOEXEC, @as(c_int, 3));
    const e = raw.errno(rc);
    return .{ .err = e, .new_fd = if (e == .SUCCESS) @intCast(rc) else -1 };
}

fn closeFd(fd: *fd_t) void {
    if (fd.* >= 0) {
        _ = raw.close(fd.*);
        fd.* = -1;
    }
}

fn closePipe(fds: *[2]fd_t) void {
    closeFd(&fds[0]);
    closeFd(&fds[1]);
}

/// Creates a blocking `O_CLOEXEC` pipe. On macOS, callers MUST hold `macos_fork_lock`.
fn createCloexecPipeRaw(err_out: ?*E) error{ SystemResources, Unexpected }![2]fd_t {
    var fds: [2]fd_t = .{ -1, -1 };
    if (is_linux) {
        const rc = raw.pipe2(&fds, .{ .CLOEXEC = true });
        const e = raw.errno(rc);
        switch (e) {
            .SUCCESS => return fds,
            .MFILE, .NFILE, .NOMEM => {
                if (err_out) |out| out.* = e;
                return error.SystemResources;
            },
            else => {
                if (err_out) |out| out.* = e;
                return error.Unexpected;
            },
        }
    } else {
        const rc = raw.pipe(&fds);
        const e = raw.errno(rc);
        if (e != .SUCCESS) {
            if (err_out) |out| out.* = e;
            return switch (e) {
                .MFILE, .NFILE, .NOMEM => error.SystemResources,
                else => error.Unexpected,
            };
        }
        errdefer closePipe(&fds);

        for (fds) |fd| {
            const frc = raw.fcntl(fd, raw.F.SETFD, @as(c_int, raw.FD_CLOEXEC));
            const fe = raw.errno(frc);
            if (fe != .SUCCESS) {
                if (err_out) |out| out.* = fe;
                return error.Unexpected;
            }
        }
        return fds;
    }
}

// ============================================================================
// Filesystem durability and confinement stats (`os.fs`)
// ============================================================================

pub const DirSyncError = fs.DirSyncError;
pub const StatError = fs.StatError;
pub const FileIdentity = fs.FileIdentity;

pub const fs = struct {
    pub const DirSyncError = error{
        InputOutput,
        NoSpaceLeft,
        DiskQuota,
        AccessDenied,
        ReadOnlyFileSystem,
        BadFileDescriptor,
        Unexpected,
        Canceled,
    };

    pub const StatError = error{
        UnsafePath,
        FileNotFound,
        AccessDenied,
        NameTooLong,
        SystemResources,
        Unexpected,
    };

    pub const FileIdentity = struct {
        dev: u64,
        ino: u64,
        mode: u32,
        uid: u32,
        nlink: u32,
        size: u64,
        is_dir: bool,
        is_regular: bool,

        pub fn sameInode(a: @This(), b: @This()) bool {
            return a.dev == b.dev and a.ino == b.ino;
        }
    };

    /// Synchronizes directory metadata to durable storage.
    /// Callers MUST open `dir` with `.iterate = true` so Linux does not open an `O_PATH`
    /// descriptor (which returns `error.BadFileDescriptor`).
    pub fn syncDir(io: std.Io, dir: std.Io.Dir) fs.DirSyncError!void {
        if (is_macos) {
            while (true) {
                const rc = raw.fcntl(dir.handle, raw.F.FULLFSYNC);
                switch (raw.errno(rc)) {
                    .SUCCESS => return,
                    .INTR => {
                        try io.checkCancel();
                        continue;
                    },
                    // Volumes without F_FULLFSYNC (e.g. ramdisks/network mounts) fall back to fsync.
                    .OPNOTSUPP, .INVAL, .NOTTY => break,
                    .IO => return error.InputOutput,
                    .NOSPC => return error.NoSpaceLeft,
                    .DQUOT => return error.DiskQuota,
                    .ACCES, .PERM => return error.AccessDenied,
                    .ROFS => return error.ReadOnlyFileSystem,
                    .BADF => return error.BadFileDescriptor,
                    else => return error.Unexpected,
                }
            }
        }

        while (true) {
            const rc = raw.fsync(dir.handle);
            switch (raw.errno(rc)) {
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

    /// Queries metadata for an already-open directory.
    pub fn statDir(dir: std.Io.Dir) fs.StatError!fs.FileIdentity {
        return statFd(dir.handle);
    }

    /// Queries metadata for an already-open file.
    pub fn statFile(file: std.Io.File) fs.StatError!fs.FileIdentity {
        return statFd(file.handle);
    }

    /// Queries metadata for a single direct child component under `dir` without following symlinks.
    pub fn statPathNoFollow(dir: std.Io.Dir, name: []const u8) fs.StatError!fs.FileIdentity {
        if (!isSafeComponent(name)) return error.UnsafePath;

        var buf: [std.Io.Dir.max_name_bytes + 1]u8 = undefined;
        if (name.len >= buf.len) return error.NameTooLong;
        @memcpy(buf[0..name.len], name);
        buf[name.len] = 0;

        if (is_linux) {
            var stx: raw.Statx = std.mem.zeroes(raw.Statx);
            const rc = raw.statx(
                dir.handle,
                @ptrCast(&buf),
                raw.AT.SYMLINK_NOFOLLOW,
                .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .INO = true, .SIZE = true },
                &stx,
            );
            return switch (raw.errno(rc)) {
                .SUCCESS => statxToIdentity(stx),
                .NOENT => error.FileNotFound,
                .NOTDIR, .LOOP => error.UnsafePath,
                .ACCES, .PERM => error.AccessDenied,
                .NAMETOOLONG => error.NameTooLong,
                .NOMEM => error.SystemResources,
                else => error.Unexpected,
            };
        } else {
            var st: raw.Stat = std.mem.zeroes(raw.Stat);
            const rc = raw.fstatat(dir.handle, @ptrCast(&buf), &st, raw.AT.SYMLINK_NOFOLLOW);
            return switch (raw.errno(rc)) {
                .SUCCESS => statToIdentity(st),
                .NOENT => error.FileNotFound,
                .NOTDIR, .LOOP => error.UnsafePath,
                .ACCES, .PERM => error.AccessDenied,
                .NAMETOOLONG => error.NameTooLong,
                .NOMEM => error.SystemResources,
                else => error.Unexpected,
            };
        }
    }

    /// Returns the process effective user ID.
    pub fn currentUid() u32 {
        return raw.geteuid();
    }

    fn statFd(fd: fd_t) fs.StatError!fs.FileIdentity {
        if (is_linux) {
            var stx: raw.Statx = std.mem.zeroes(raw.Statx);
            const rc = raw.statx(
                fd,
                "",
                raw.AT.EMPTY_PATH,
                .{ .TYPE = true, .MODE = true, .NLINK = true, .UID = true, .INO = true, .SIZE = true },
                &stx,
            );
            return switch (raw.errno(rc)) {
                .SUCCESS => statxToIdentity(stx),
                .NOENT => error.FileNotFound,
                .ACCES, .PERM => error.AccessDenied,
                .NOMEM => error.SystemResources,
                else => error.Unexpected,
            };
        } else {
            var st: raw.Stat = std.mem.zeroes(raw.Stat);
            const rc = raw.fstat(fd, &st);
            return switch (raw.errno(rc)) {
                .SUCCESS => statToIdentity(st),
                .NOENT => error.FileNotFound,
                .ACCES, .PERM => error.AccessDenied,
                .NOMEM => error.SystemResources,
                else => error.Unexpected,
            };
        }
    }

    fn statxToIdentity(stx: std.os.linux.Statx) fs.FileIdentity {
        const dev: u64 = (@as(u64, stx.dev_major) << 32) | @as(u64, stx.dev_minor);
        const mode: u32 = stx.mode;
        return .{
            .dev = dev,
            .ino = stx.ino,
            .mode = mode,
            .uid = stx.uid,
            .nlink = stx.nlink,
            .size = stx.size,
            .is_dir = (mode & std.os.linux.S.IFMT) == std.os.linux.S.IFDIR,
            .is_regular = (mode & std.os.linux.S.IFMT) == std.os.linux.S.IFREG,
        };
    }

    fn statToIdentity(st: std.c.Stat) fs.FileIdentity {
        const dev_u32: u32 = @bitCast(st.dev);
        const mode: u32 = st.mode;
        const size_u64: u64 = if (st.size < 0) 0 else @intCast(st.size);
        return .{
            .dev = dev_u32,
            .ino = st.ino,
            .mode = mode,
            .uid = st.uid,
            .nlink = st.nlink,
            .size = size_u64,
            .is_dir = (mode & std.c.S.IFMT) == std.c.S.IFDIR,
            .is_regular = (mode & std.c.S.IFMT) == std.c.S.IFREG,
        };
    }
};

// ============================================================================
// Process-group spawn, signaling, and reaping (`os.ProcessGroup`)
// ============================================================================

pub const ProcessGroup = struct {
    pub const Pid = i32;

    pub const Signal = enum {
        hup,
        int,
        term,
        kill,
    };

    pub const SpawnStage = enum(u8) {
        fork = 0,
        setpgid = 1,
        dup2 = 2,
        chdir = 3,
        execve = 4,
        pipe = 5,
        unknown = 6,
    };

    pub const SpawnFailure = struct {
        stage: SpawnStage,
        errno_code: u32,

        pub fn isNotFound(self: SpawnFailure) bool {
            return self.errno_code == @backingInt(E.NOENT);
        }

        pub fn isPermissionDenied(self: SpawnFailure) bool {
            return self.errno_code == @backingInt(E.ACCES) or
                self.errno_code == @backingInt(E.PERM);
        }

        pub fn isAccessDenied(self: SpawnFailure) bool {
            return self.isPermissionDenied();
        }
    };

    pub const SpawnOptions = struct {
        argv: []const []const u8,
        cwd: ?[]const u8 = null,
        /// Explicit child environment map. When null, `environ` is used (default empty).
        env_map: ?*const std.process.Environ.Map = null,
        /// Fallback environment block used only when `env_map == null`.
        environ: std.process.Environ = .empty,
        /// Parent `PATH` used ONLY to resolve `argv[0]` when `argv[0]` contains no `'/'`.
        /// Never falls back to the child's allowlisted `PATH`.
        /// When null, `DEFAULT_PATH` is used.
        parent_path: ?[]const u8 = null,
        stdin_pipe: bool = true,
        stdout_pipe: bool = true,
        stderr_pipe: bool = true,
        /// Optional output slot populated when `spawn()` returns `error.SpawnFailed`.
        spawn_failure: ?*SpawnFailure = null,
        /// Optional output slot set to `true` once `fork()` succeeds in the parent and
        /// cleared back to `false` ONLY on a confirmed pre-exec `error.SpawnFailed`.
        dispatched: ?*bool = null,
    };

    pub const SpawnError = error{
        InvalidArg,
        SpawnFailed,
        OutOfMemory,
        SystemResources,
        Unexpected,
    };

    pub const ChildGroup = struct {
        pid: Pid,
        stdin: ?std.Io.File = null,
        stdout: ?std.Io.File = null,
        stderr: ?std.Io.File = null,
        reaped: bool = false,
        last_term: types.Term = .{ .unknown = 0 },

        /// Spawns a child process as the leader of a fresh POSIX process group (`pgid == pid`).
        ///
        /// Guarantees:
        /// - All returned `std.Io.File` pipes are `O_CLOEXEC` and blocking (no `O_NONBLOCK`),
        ///   so `std.Io.File.readStreaming` / `writeStreamingAll` work natively.
        /// - On any pre-exec or exec failure, the child is reaped via `waitpid`/`wait4` and every
        ///   pipe descriptor is closed before returning `error.SpawnFailed` (zero FD leaks,
        ///   zero zombie processes).
        pub fn spawn(gpa: std.mem.Allocator, io: std.Io, opts: SpawnOptions) SpawnError!ChildGroup {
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

            const candidates = try buildExecCandidates(arena, opts.argv[0], opts.parent_path);
            if (candidates.len == 0) {
                if (opts.spawn_failure) |sf| {
                    sf.* = .{ .stage = .execve, .errno_code = @backingInt(E.NOENT) };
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

            const child_pid: pid_t = blk: {
                macos_fork_lock.lock();
                defer macos_fork_lock.unlock();

                if (opts.stdin_pipe) stdin_pipe = try createSpawnPipe(opts.spawn_failure);
                if (opts.stdout_pipe) stdout_pipe = try createSpawnPipe(opts.spawn_failure);
                if (opts.stderr_pipe) stderr_pipe = try createSpawnPipe(opts.spawn_failure);
                err_pipe = try createSpawnPipe(opts.spawn_failure);

                const parent_pid: pid_t = if (is_linux) raw.getpid() else 0;

                // Block SIGINT/SIGTERM/SIGHUP across fork() so signals cannot land mid-setup in the child.
                var block_mask = emptySigSet();
                addSig(&block_mask, .INT);
                addSig(&block_mask, .TERM);
                addSig(&block_mask, .HUP);
                var saved_mask = emptySigSet();
                _ = raw.sigprocmask(SIG.BLOCK, &block_mask, &saved_mask);

                const fork_rc = raw.fork();
                const fork_err = raw.errno(fork_rc);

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
                    );
                }

                _ = raw.sigprocmask(SIG.SETMASK, &saved_mask, null);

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

                const pid: pid_t = @intCast(fork_rc);
                if (opts.dispatched) |d| d.* = true;

                // Best-effort parent-side setpgid closes the race window before child calls setpgid(0, 0).
                _ = raw.setpgid(pid, pid);

                // Close child-side pipe ends in parent immediately (while holding macos_fork_lock).
                closeFd(&err_pipe[1]);
                closeFd(&stdin_pipe[0]);
                closeFd(&stdout_pipe[1]);
                closeFd(&stderr_pipe[1]);

                break :blk pid;
            };

            // Read err_pipe until EOF (CLOEXEC on successful execve) or 8-byte failure payload.
            var payload: [8]u8 = undefined;
            var read_len: usize = 0;
            while (read_len < payload.len) {
                const res = readFd(err_pipe[0], payload[read_len..]);
                switch (res.err) {
                    .SUCCESS => {
                        if (res.n == 0) break;
                        read_len += res.n;
                    },
                    .INTR => continue,
                    else => {
                        killProcessGroup(child_pid, .kill);
                        _ = waitChild(child_pid);
                        return error.Unexpected;
                    },
                }
            }
            closeFd(&err_pipe[0]);

            if (read_len > 0) {
                // Confirmed pre-exec/exec failure: guaranteed reap + full pipe FD cleanup (via errdefer).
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

        /// Sends `sig` to the child's process group (`-pid`), falling back to `pid` on `ESRCH`.
        /// No-op once the child has been reaped or if `pid <= 0`.
        pub fn killGroup(self: *const ChildGroup, sig: Signal) void {
            if (@atomicLoad(bool, &self.reaped, .acquire) or self.pid <= 0) return;
            killProcessGroup(self.pid, sig);
        }

        /// Blocks until the child leader exits WITHOUT reaping it (`waitid(P_PID, pid, ..., WEXITED | WNOWAIT)`).
        /// Keeps `pid` and `pgid` reserved in the kernel so callers can safely escalate `killGroup(.kill)`
        /// against surviving grandchildren before performing the single consuming `wait()` reap.
        pub fn waitExit(self: *const ChildGroup) void {
            if (@atomicLoad(bool, &self.reaped, .acquire) or self.pid <= 0) return;
            waitChildNoReap(self.pid);
        }

        /// Blocking reap of the child leader (retrying `EINTR`). Idempotent after first reap.
        pub fn wait(self: *ChildGroup) types.Term {
            if (@atomicLoad(bool, &self.reaped, .acquire)) return self.last_term;
            const term = waitChild(self.pid);
            self.last_term = term;
            @atomicStore(bool, &self.reaped, true, .release);
            return term;
        }

        /// Closes any still-open parent pipe handles (`stdin`, `stdout`, `stderr`).
        pub fn closePipes(self: *ChildGroup, io: std.Io) void {
            if (self.stdin) |f| {
                f.close(io);
                self.stdin = null;
            }
            if (self.stdout) |f| {
                f.close(io);
                self.stdout = null;
            }
            if (self.stderr) |f| {
                f.close(io);
                self.stderr = null;
            }
        }

        /// Safety cleanup: closes all open pipes and, if the child has not yet been reaped,
        /// sends `SIGKILL` to the process group and reaps the leader.
        pub fn deinit(self: *ChildGroup, io: std.Io) void {
            self.closePipes(io);
            if (!self.reaped) {
                self.killGroup(.kill);
                _ = self.wait();
            }
        }
    };

    fn createSpawnPipe(spawn_failure: ?*SpawnFailure) SpawnError![2]fd_t {
        var raw_err: E = .SUCCESS;
        return createCloexecPipeRaw(&raw_err) catch |err| {
            if (spawn_failure) |sf| sf.* = .{ .stage = .pipe, .errno_code = @backingInt(raw_err) };
            return err;
        };
    }

    fn decodeSpawnStage(raw_stage: u32) SpawnStage {
        return switch (raw_stage) {
            @backingInt(SpawnStage.fork) => .fork,
            @backingInt(SpawnStage.setpgid) => .setpgid,
            @backingInt(SpawnStage.dup2) => .dup2,
            @backingInt(SpawnStage.chdir) => .chdir,
            @backingInt(SpawnStage.execve) => .execve,
            @backingInt(SpawnStage.pipe) => .pipe,
            else => .unknown,
        };
    }

    fn childExec(
        parent_pid: pid_t,
        stdin_pipe: [2]fd_t,
        stdout_pipe: [2]fd_t,
        stderr_pipe: [2]fd_t,
        err_pipe: [2]fd_t,
        cwd_z: ?[*:0]const u8,
        candidates: []const [*:0]const u8,
        argv_ptrs: [*:null]const ?[*:0]const u8,
        envp_ptrs: [*:null]const ?[*:0]const u8,
    ) noreturn {
        var ep_fd = err_pipe[1];
        var in_fd = stdin_pipe[0];
        var out_fd = stdout_pipe[1];
        var err_fd = stderr_pipe[1];

        // 1. Place child in its own process group.
        {
            const rc = raw.setpgid(0, 0);
            const e = raw.errno(rc);
            if (e != .SUCCESS) childFail(ep_fd, .setpgid, @backingInt(e));
        }

        // 2. Linux-only: request SIGKILL if parent thread dies + close parent-already-dead race window.
        if (is_linux) {
            const rc = raw.prctl(
                @backingInt(raw.PR.SET_PDEATHSIG),
                @backingInt(SIG.KILL),
                0,
                0,
                0,
            );
            const e = raw.errno(rc);
            if (e != .SUCCESS) childFail(ep_fd, .unknown, @backingInt(e));
            if (raw.getppid() != parent_pid) {
                exitNow(127);
            }
        }

        // 3. Reset signal handlers (including SIGPIPE -> SIG_DFL) and unblock signal mask.
        {
            const dfl: Sigaction = .{
                .handler = .{ .handler = SIG.DFL },
                .mask = emptySigSet(),
                .flags = 0,
            };
            for ([_]SIG{ .INT, .TERM, .HUP, .PIPE }) |sig| {
                _ = raw.sigaction(sig, &dfl, null);
            }
            const empty_mask = emptySigSet();
            _ = raw.sigprocmask(SIG.SETMASK, &empty_mask, null);
        }

        // 4. Close parent pipe ends in child.
        if (stdin_pipe[1] >= 0) _ = raw.close(stdin_pipe[1]);
        if (stdout_pipe[0] >= 0) _ = raw.close(stdout_pipe[0]);
        if (stderr_pipe[0] >= 0) _ = raw.close(stderr_pipe[0]);
        _ = raw.close(err_pipe[0]);

        // 5. Collision-safe dup2: relocate any active fd < 3 to >= 3 via F_DUPFD_CLOEXEC first.
        if (ep_fd < 3) ep_fd = relocateAbove2(ep_fd, ep_fd);
        if (in_fd >= 0 and in_fd < 3) in_fd = relocateAbove2(in_fd, ep_fd);
        if (out_fd >= 0 and out_fd < 3) out_fd = relocateAbove2(out_fd, ep_fd);
        if (err_fd >= 0 and err_fd < 3) err_fd = relocateAbove2(err_fd, ep_fd);

        if (in_fd >= 0) {
            dup2OrFail(in_fd, 0, ep_fd);
            _ = raw.close(in_fd);
        }
        if (out_fd >= 0) {
            dup2OrFail(out_fd, 1, ep_fd);
            _ = raw.close(out_fd);
        }
        if (err_fd >= 0) {
            dup2OrFail(err_fd, 2, ep_fd);
            _ = raw.close(err_fd);
        }

        // 6. Optional working directory change.
        if (cwd_z) |cwd| {
            const rc = raw.chdir(cwd);
            const e = raw.errno(rc);
            if (e != .SUCCESS) childFail(ep_fd, .chdir, @backingInt(e));
        }

        // 7. Execute first matching candidate path.
        var saved_err: ?E = null;
        var last_err: E = .NOENT;
        for (candidates) |cand| {
            const rc = raw.execve(cand, argv_ptrs, envp_ptrs);
            const e = raw.errno(rc);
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
            const res = dupFdCloexecAbove2(fd);
            switch (res.err) {
                .SUCCESS => {
                    _ = raw.close(fd);
                    return res.new_fd;
                },
                .INTR => continue,
                else => childFail(ep_fd, .dup2, @backingInt(res.err)),
            }
        }
    }

    fn dup2OrFail(old_fd: fd_t, new_fd: fd_t, ep_fd: fd_t) void {
        while (true) {
            const rc = raw.dup2(old_fd, new_fd);
            const e = raw.errno(rc);
            switch (e) {
                .SUCCESS => return,
                .INTR => continue,
                else => childFail(ep_fd, .dup2, @backingInt(e)),
            }
        }
    }

    fn childFail(ep_fd: fd_t, stage: SpawnStage, errno_code: u32) noreturn {
        var payload: [8]u8 = undefined;
        std.mem.writeInt(u32, payload[0..4], @backingInt(stage), .little);
        std.mem.writeInt(u32, payload[4..8], errno_code, .little);

        var off: usize = 0;
        while (off < payload.len) {
            const res = writeFd(ep_fd, payload[off..]);
            switch (res.err) {
                .SUCCESS => {
                    if (res.n == 0) break;
                    off += res.n;
                },
                .INTR => continue,
                else => break,
            }
        }
        exitNow(127);
    }

    fn toOsSignal(sig: Signal) SIG {
        return switch (sig) {
            .hup => .HUP,
            .int => .INT,
            .term => .TERM,
            .kill => .KILL,
        };
    }

    fn killProcessGroup(pid: Pid, sig: Signal) void {
        if (pid <= 0) return;
        const os_sig = toOsSignal(sig);
        const rc = raw.kill(-pid, os_sig);
        if (raw.errno(rc) == .SRCH) {
            _ = raw.kill(pid, os_sig);
        }
    }

    fn waitChildNoReap(pid: Pid) void {
        var info: raw.siginfo_t = std.mem.zeroes(raw.siginfo_t);
        if (is_linux) {
            while (true) {
                const rc = raw.waitid(.PID, pid, &info, raw.W.EXITED | raw.W.NOWAIT, null);
                switch (raw.errno(rc)) {
                    .INTR => continue,
                    else => return,
                }
            }
        } else {
            const macos_waitid = struct {
                const P_PID: c_int = 1;
                const WEXITED: c_int = 0x00000004;
                const WNOWAIT: c_int = 0x00000020;
                extern "c" fn waitid(idtype: c_int, id: u32, infop: *std.c.siginfo_t, options: c_int) c_int;
            };
            while (true) {
                const rc = macos_waitid.waitid(
                    macos_waitid.P_PID,
                    @intCast(pid),
                    &info,
                    macos_waitid.WEXITED | macos_waitid.WNOWAIT,
                );
                switch (raw.errno(rc)) {
                    .INTR => continue,
                    else => return,
                }
            }
        }
    }

    fn waitChild(pid: Pid) types.Term {
        if (is_linux) {
            var status: i32 = 0;
            while (true) {
                const rc = raw.wait4(pid, &status, 0, null);
                switch (raw.errno(rc)) {
                    .SUCCESS => return statusToTerm(@bitCast(status)),
                    .INTR => continue,
                    else => return .{ .unknown = 0 },
                }
            }
        } else {
            var status: c_int = 0;
            while (true) {
                const rc = raw.waitpid(pid, &status, 0);
                switch (raw.errno(rc)) {
                    .SUCCESS => return statusToTerm(@bitCast(status)),
                    .INTR => continue,
                    else => return .{ .unknown = 0 },
                }
            }
        }
    }

    fn statusToTerm(status: u32) types.Term {
        const W = raw.W;
        if (W.IFEXITED(status)) {
            return .{ .exited = W.EXITSTATUS(status) };
        }
        if (W.IFSIGNALED(status)) {
            return .{ .signal = @backingInt(W.TERMSIG(status)) };
        }
        return .{ .unknown = status };
    }
};

// ============================================================================
// POSIX signal trapping (`os.SignalTrap`)
// ============================================================================

pub const SignalTrapError = error{
    SystemResources,
    SigactionFailed,
    Unexpected,
};

const MASK_INT: u8 = 1 << 0;
const MASK_TERM: u8 = 1 << 1;
const MASK_HUP: u8 = 1 << 2;

var g_wake_write_fd = std.atomic.Value(i32).init(-1);
var g_received_signal = std.atomic.Value(u32).init(0);
var g_installed_mask = std.atomic.Value(u8).init(0);

pub const SignalTrap = struct {
    read_fd: fd_t = -1,
    write_fd: fd_t = -1,
    old_int: Sigaction = undefined,
    old_term: Sigaction = undefined,
    old_hup: Sigaction = undefined,
    installed_int: bool = false,
    installed_term: bool = false,
    installed_hup: bool = false,

    pub const InstallError = SignalTrapError;

    /// Installs handlers for `SIGINT`, `SIGTERM`, and `SIGHUP` backed by a private self-pipe.
    /// Preserves inherited `SIG_IGN` on `SIGINT` and `SIGHUP`, and resets installed signals
    /// to `SIG_DFL` on the first signal so a second signal terminates immediately.
    pub fn install() InstallError!SignalTrap {
        var fds: [2]fd_t = blk: {
            macos_fork_lock.lock();
            defer macos_fork_lock.unlock();
            break :blk try createCloexecPipeRaw(null);
        };
        errdefer closePipe(&fds);

        // Set O_NONBLOCK ONLY on the write end; keep the read end blocking for File.readStreaming!
        try setNonblock(fds[1]);

        // Probe existing dispositions for SIGINT and SIGHUP BEFORE modifying anything so
        // inherited SIG_IGN (e.g. `nohup` or background `&` shells) is never transiently overridden.
        var old_int: Sigaction = undefined;
        var old_term: Sigaction = undefined;
        var old_hup: Sigaction = undefined;

        if (raw.errno(raw.sigaction(.INT, null, &old_int)) != .SUCCESS) {
            return error.SigactionFailed;
        }
        if (raw.errno(raw.sigaction(.HUP, null, &old_hup)) != .SUCCESS) {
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

        var mask = emptySigSet();
        addSig(&mask, .INT);
        addSig(&mask, .TERM);
        addSig(&mask, .HUP);

        const sa: Sigaction = .{
            .handler = .{ .handler = handleSignal },
            .mask = mask,
            .flags = 0,
        };

        var installed_int = false;
        if (want_int) {
            if (raw.errno(raw.sigaction(.INT, &sa, &old_int)) != .SUCCESS) {
                return error.SigactionFailed;
            }
            if (isIgnored(old_int)) {
                _ = raw.sigaction(.INT, &old_int, null);
                _ = g_installed_mask.fetchAnd(~MASK_INT, .acq_rel);
            } else {
                installed_int = true;
            }
        }
        errdefer if (installed_int) {
            _ = raw.sigaction(.INT, &old_int, null);
        };

        if (raw.errno(raw.sigaction(.TERM, &sa, &old_term)) != .SUCCESS) {
            return error.SigactionFailed;
        }
        const installed_term = true;
        errdefer if (installed_term) {
            _ = raw.sigaction(.TERM, &old_term, null);
        };

        var installed_hup = false;
        if (want_hup) {
            if (raw.errno(raw.sigaction(.HUP, &sa, &old_hup)) != .SUCCESS) {
                return error.SigactionFailed;
            }
            if (isIgnored(old_hup)) {
                _ = raw.sigaction(.HUP, &old_hup, null);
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

    /// Restores exact previous signal dispositions and closes the self-pipe.
    pub fn deinit(self: *SignalTrap) void {
        if (self.installed_int) {
            _ = raw.sigaction(.INT, &self.old_int, null);
            self.installed_int = false;
        }
        if (self.installed_term) {
            _ = raw.sigaction(.TERM, &self.old_term, null);
            self.installed_term = false;
        }
        if (self.installed_hup) {
            _ = raw.sigaction(.HUP, &self.old_hup, null);
            self.installed_hup = false;
        }
        g_installed_mask.store(0, .release);
        g_wake_write_fd.store(-1, .release);
        closeFd(&self.read_fd);
        closeFd(&self.write_fd);
    }

    /// Returns the blocking `std.Io.File` read end of the private self-pipe.
    pub fn wakeFile(self: *const SignalTrap) std.Io.File {
        return .{
            .handle = self.read_fd,
            .flags = .{ .nonblocking = false },
        };
    }

    /// Blocks cooperatively on the private self-pipe until a handled signal arrives or
    /// the current `std.Io` task is canceled. Intended for use inside `std.Io.Select`.
    pub fn wait(self: *const SignalTrap, io: std.Io) void {
        if (self.receivedSignal() != null) return;
        const f = self.wakeFile();
        if (f.handle < 0) return;
        var buf: [16]u8 = undefined;
        _ = f.readStreaming(io, &.{&buf}) catch return;
    }

    /// Returns the first triggering signal number (`1`=SIGHUP, `2`=SIGINT, `15`=SIGTERM), or `null`.
    pub fn receivedSignal(self: *const SignalTrap) ?u8 {
        _ = self;
        const raw_sig = g_received_signal.load(.acquire);
        if (raw_sig == 0 or raw_sig > 127) return null;
        return @intCast(raw_sig);
    }

    /// Returns POSIX signal exit code (`128 + sig`), or `null` if unsignaled.
    pub fn exitCode(self: *const SignalTrap) ?u8 {
        const sig = self.receivedSignal() orelse return null;
        return 128 + sig;
    }
};

fn isIgnored(act: Sigaction) bool {
    return (act.flags & raw.SA.SIGINFO) == 0 and act.handler.handler == SIG.IGN;
}

fn handleSignal(sig: SIG) callconv(.c) void {
    const raw_sig: u32 = @intCast(@backingInt(sig));
    _ = g_received_signal.cmpxchgStrong(0, raw_sig, .acq_rel, .acquire);

    const installed = g_installed_mask.load(.acquire);
    const dfl: Sigaction = .{
        .handler = .{ .handler = SIG.DFL },
        .mask = emptySigSet(),
        .flags = 0,
    };
    if ((installed & MASK_INT) != 0) _ = raw.sigaction(.INT, &dfl, null);
    if ((installed & MASK_TERM) != 0) _ = raw.sigaction(.TERM, &dfl, null);
    if ((installed & MASK_HUP) != 0) _ = raw.sigaction(.HUP, &dfl, null);

    const wfd = g_wake_write_fd.load(.acquire);
    if (wfd >= 0) {
        const byte: [1]u8 = .{1};
        while (true) {
            const rc = raw.write(wfd, &byte, 1);
            switch (raw.errno(rc)) {
                .INTR => continue,
                else => return,
            }
        }
    }
}

// ============================================================================
// Cooperative readability polling for inherited `O_NONBLOCK` pipes
// ============================================================================

/// Waits for an inherited `O_NONBLOCK` file (such as a non-blocking stdin pipe)
/// to become readable or hang up without mutating `O_NONBLOCK` on the shared
/// open file description. Checks `io.checkCancel()` on 50 ms poll slices.
///
/// Returns `true` when readable / EOF / error (caller should retry `readStreaming`),
/// `false` if the descriptor is invalid (`POLLNVAL`) or polling failed unexpectedly,
/// or `error.Canceled` if cooperatively canceled.
pub fn waitReadable(io: std.Io, file: std.Io.File) error{Canceled}!bool {
    while (true) {
        try io.checkCancel();
        var pfd = [1]raw.pollfd{.{
            .fd = file.handle,
            .events = raw.POLL.IN,
            .revents = 0,
        }};
        // Bounded 50 ms poll slice so cooperative std.Io cancellation is observed promptly.
        const rc = raw.poll(&pfd, 1, 50);
        switch (raw.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) continue;
                const rev = pfd[0].revents;
                if ((rev & raw.POLL.NVAL) != 0) return false;
                if ((rev & (raw.POLL.IN | raw.POLL.HUP | raw.POLL.ERR)) != 0) return true;
            },
            .INTR => continue,
            else => return false,
        }
    }
}

// ============================================================================
// Internal validation & PATH resolution helpers
// ============================================================================

fn isSafeComponent(name: []const u8) bool {
    if (name.len == 0 or name.len >= std.Io.Dir.max_name_bytes) return false;
    if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) return false;
    for (name) |c| {
        if (c == '/' or c == 0) return false;
    }
    return true;
}

fn buildExecCandidates(
    arena: std.mem.Allocator,
    exe: []const u8,
    parent_path: ?[]const u8,
) std.mem.Allocator.Error![]const [*:0]const u8 {
    if (std.mem.indexOfScalar(u8, exe, '/') != null) {
        const single = try arena.alloc([*:0]const u8, 1);
        single[0] = (try arena.dupeSentinel(u8, exe, 0)).ptr;
        return single;
    }

    const path_env = parent_path orelse DEFAULT_PATH;
    if (path_env.len == 0) return &.{};

    var list: std.ArrayList([*:0]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |dir| {
        const cand = if (dir.len == 0)
            try std.fmt.allocPrintSentinel(arena, "./{s}", .{exe}, 0)
        else if (dir[dir.len - 1] == '/')
            try std.fmt.allocPrintSentinel(arena, "{s}{s}", .{ dir, exe }, 0)
        else
            try std.fmt.allocPrintSentinel(arena, "{s}/{s}", .{ dir, exe }, 0);
        try list.append(arena, cand.ptr);
    }
    return list.items;
}
