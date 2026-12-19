//! Shared filesystem durability helpers (`fsyncDir` + atomic file creation/replace).
//!
//! Used by both `store.zig` (`.replace = true`) and `config.zig` (`.replace = false`)
//! so `config.zig` never depends on `store.zig`.

const std = @import("std");
const builtin = @import("builtin");

pub const is_linux = builtin.os.tag == .linux;

pub const DirSyncError = error{
    UnsupportedPlatform,
    InputOutput,
    NoSpaceLeft,
    DiskQuota,
    AccessDenied,
    ReadOnlyFileSystem,
    BadFileDescriptor,
    Unexpected,
    Canceled,
};

pub const AtomicWriteOptions = struct {
    permissions: std.Io.File.Permissions = .fromMode(0o600),
    /// `true` uses `af.replace(io)` (overwrites target atomically).
    /// `false` uses `af.link(io)` (fails with `error.PathAlreadyExists` if target exists).
    replace: bool = true,
};

pub const AtomicWriteError = error{
    UnsupportedPlatform,
    PathAlreadyExists,
    AccessDenied,
    PermissionDenied,
    InputOutput,
    NoSpaceLeft,
    DiskQuota,
    ReadOnlyFileSystem,
    FileNotFound,
    NotDir,
    IsDir,
    SymLinkLoop,
    BadPathName,
    NameTooLong,
    SystemResources,
    BadFileDescriptor,
    OperationUnsupported,
    Unexpected,
    Canceled,
};

/// Real Linux directory `fsync`.
/// Callers MUST open `dir` with `.iterate = true` so Linux does not open an `O_PATH`
/// descriptor (which would fail `fsync` with `EBADF`).
pub fn fsyncDir(io: std.Io, dir: std.Io.Dir) DirSyncError!void {
    if (!is_linux) return error.UnsupportedPlatform;
    const linux = std.os.linux;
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

/// Atomically writes `data` to `name` in `dir`:
/// `createFileAtomic` -> write + flush -> `file.sync` -> `replace`/`link` -> `fsyncDir`.
/// `dir` MUST be opened with `.iterate = true`.
pub fn writeFileAtomic(
    io: std.Io,
    dir: std.Io.Dir,
    name: []const u8,
    data: []const u8,
    options: AtomicWriteOptions,
) AtomicWriteError!void {
    if (!is_linux) return error.UnsupportedPlatform;

    var af = dir.createFileAtomic(io, name, .{
        .permissions = options.permissions,
        .replace = options.replace,
    }) catch |err| return mapAtomicError(err);
    defer af.deinit(io);

    var wbuf: [4096]u8 = undefined;
    var w = af.file.writer(io, &wbuf);
    w.interface.writeAll(data) catch |err| switch (err) {
        error.WriteFailed => return mapAtomicError(w.err orelse error.InputOutput),
    };
    w.interface.flush() catch |err| switch (err) {
        error.WriteFailed => return mapAtomicError(w.err orelse error.InputOutput),
    };

    af.file.sync(io) catch |err| return mapAtomicError(err);

    if (options.replace) {
        af.replace(io) catch |err| return mapAtomicError(err);
    } else {
        af.link(io) catch |err| return mapAtomicError(err);
    }

    fsyncDir(io, dir) catch |err| return mapDirSyncToAtomic(err);
}

pub fn mapDirSyncToAtomic(err: DirSyncError) AtomicWriteError {
    return switch (err) {
        error.UnsupportedPlatform => error.UnsupportedPlatform,
        error.InputOutput => error.InputOutput,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.DiskQuota => error.DiskQuota,
        error.AccessDenied => error.AccessDenied,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.BadFileDescriptor => error.BadFileDescriptor,
        error.Unexpected => error.Unexpected,
        error.Canceled => error.Canceled,
    };
}

pub fn mapAtomicError(err: anyerror) AtomicWriteError {
    return switch (err) {
        error.PathAlreadyExists => error.PathAlreadyExists,
        error.AccessDenied => error.AccessDenied,
        error.PermissionDenied => error.PermissionDenied,
        error.InputOutput, error.HardwareFailure => error.InputOutput,
        error.NoSpaceLeft => error.NoSpaceLeft,
        error.DiskQuota => error.DiskQuota,
        error.ReadOnlyFileSystem => error.ReadOnlyFileSystem,
        error.FileNotFound => error.FileNotFound,
        error.NotDir => error.NotDir,
        error.IsDir => error.IsDir,
        error.SymLinkLoop => error.SymLinkLoop,
        error.BadPathName => error.BadPathName,
        error.NameTooLong => error.NameTooLong,
        error.SystemResources,
        error.ProcessFdQuotaExceeded,
        error.SystemFdQuotaExceeded,
        => error.SystemResources,
        error.OperationUnsupported => error.OperationUnsupported,
        error.Canceled => error.Canceled,
        else => error.Unexpected,
    };
}
