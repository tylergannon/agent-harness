//! Cancel-protected append-only `run.jsonl` writer.
//!
//! Cancellation stays blocked through encoding and positional writes. Successful
//! POSIX writes are visible to local readers (including tail -f) immediately.
//! There is no per-line fsync. Failures increment log_errors and leave a seq gap.

const std = @import("std");
const codec = @import("codec");
const types = @import("types.zig");

pub const file_name = "run.jsonl";

pub const Row = struct { ts: []const u8, seq: u64, event: types.RunEvent };

pub const Journal = struct {
    file: std.Io.File,
    /// Reused line buffer; guarded by `mu`.
    line: std.Io.Writer.Allocating,
    mu: std.Io.Mutex = .init,
    offset: u64 = 0,
    seq: u64 = 0,
    log_errors: std.atomic.Value(u64) = .init(0),
    /// Fault injection for tests: while set, every append fails and latches.
    fail_writes: std.atomic.Value(bool) = .init(false),

    pub const OpenError = std.Io.Dir.CreateDirPathError || std.Io.File.OpenError || std.mem.Allocator.Error;

    /// Creates `evidence_dir` if needed and exclusively creates `<evidence_dir>/run.jsonl`.
    /// `gpa` MUST be thread-safe when the journal is shared across tasks.
    pub fn open(gpa: std.mem.Allocator, io: std.Io, evidence_dir: []const u8) OpenError!Journal {
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, evidence_dir);
        const path = try std.fs.path.join(gpa, &.{ evidence_dir, file_name });
        defer gpa.free(path);
        const file = try cwd.createFile(io, path, .{ .exclusive = true });
        return .{ .file = file, .line = .init(gpa) };
    }

    pub fn close(self: *Journal, io: std.Io) void {
        self.line.deinit();
        self.file.close(io);
        self.* = undefined;
    }

    /// Appends one record. Infallible: any encode or write failure latches `log_errors`.
    pub fn append(self: *Journal, io: std.Io, event: types.RunEvent) void {
        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);
        self.mu.lockUncancelable(io);
        defer self.mu.unlock(io);

        defer self.seq += 1;
        self.writeLine(io, event) catch {
            _ = self.log_errors.fetchAdd(1, .monotonic);
        };
    }

    fn writeLine(self: *Journal, io: std.Io, event: types.RunEvent) !void {
        if (self.fail_writes.load(.monotonic)) return error.InjectedFault;
        var ts_buf: [20]u8 = undefined;
        const ts = formatRfc3339(&ts_buf, std.Io.Clock.real.now(io).toSeconds());

        self.line.clearRetainingCapacity();
        try codec.Codec(Row).encode(&self.line.writer, .{ .ts = ts, .seq = self.seq, .event = event });
        try self.line.writer.writeByte('\n');
        const bytes = self.line.written();
        self.file.writePositionalAll(io, bytes, self.offset) catch |err| {
            // Drop any partial write so the file stays aligned to complete lines.
            self.file.setLength(io, self.offset) catch {};
            return err;
        };
        self.offset += bytes.len;
    }
};

/// Formats Unix seconds as RFC 3339 UTC (`YYYY-MM-DDTHH:MM:SSZ`), clamped to years 1970..9999.
pub fn formatRfc3339(buf: *[20]u8, unix_seconds: i64) []const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(std.math.clamp(unix_seconds, 0, 253_402_300_799)) };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        year_day.year,              month_day.month.numeric(),     @as(u8, month_day.day_index) + 1,
        day_secs.getHoursIntoDay(), day_secs.getMinutesIntoHour(), day_secs.getSecondsIntoMinute(),
    }) catch unreachable; // 20 bytes always fit the clamped range.
}
