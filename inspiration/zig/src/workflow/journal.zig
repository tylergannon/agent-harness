//! Append-only, watchable `<evidence_dir>/run.jsonl`.
//!
//! Every row is one JSON object: `{"ts":"2026-12-20T18:29:35.123Z","seq":N,"event":"...",...}`.
//! The `Run` serializes every call under its single mutex, so the journal has no lock of its
//! own. Writes run with cancellation blocked so a row is never torn by cancellation.
//!
//! - `appendRequired` is for pre-effect rows (`run_started`, `scope_began`, `value_set`,
//!   `session_created`, `turn_started`). Its error blocks the effect it announces.
//! - `appendBestEffort` is for post-effect and teardown rows; it never masks an outcome
//!   that already happened.
//!
//! A failed write is rolled back with `setLength`. If that rollback also fails, the journal
//! latches `faulted` and refuses every later row rather than risk corrupted JSONL.

const std = @import("std");
const codec = @import("codec");
const types = @import("types.zig");

pub const file_name = "run.jsonl";

/// Longest value, output, or text excerpt stored in one row.
pub const max_excerpt_bytes: usize = 16 * 1024;

pub const ContextRef = struct {
    key: []const u8,
    /// Path of the scope whose value was rendered (nearest wins on shadowing).
    scope: []const u8,
};

pub const RoleRow = struct {
    role: []const u8,
    provider: types.Provider,
    model: []const u8,
    effort: ?types.Effort = null,
    access: types.Access,
    idle_timeout_ms: ?u64 = null,
    host: ?[]const u8 = null,

    pub const json_schema = .{ .require_nullable_fields = false };
};

pub const TurnEndOutcome = enum {
    completed,
    invalid_output,
    invalid_schema,
    failed,
    uncertain,
    canceled,
    /// A local operational error (for example `OutOfMemory` while decoding).
    @"error",
};

/// One `run.jsonl` row payload. The discriminator is written as `"event"`.
pub const Event = union(enum) {
    run_started: struct {
        run_id: []const u8,
        evidence_dir: []const u8,
        workdir: []const u8,
        roles: []const RoleRow,
    },
    scope_began: struct {
        scope: []const u8,
        parent: ?[]const u8 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    value_set: struct {
        scope: []const u8,
        key: []const u8,
        bytes: u64,
        value: []const u8,
        truncated: bool,
    },
    session_created: struct {
        session: []const u8,
        scope: []const u8,
        role: []const u8,
        provider: types.Provider,
        model: []const u8,
        effort: ?types.Effort = null,
        access: types.Access,
        workdir: []const u8,
        idle_timeout_ms: ?u64 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    turn_started: struct {
        session: []const u8,
        scope: []const u8,
        generation: u32,
        output_type: ?[]const u8 = null,
        prompt: []const u8,
        context: []const ContextRef,
        prompt_bytes: u64,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    turn_attempt_rejected: struct {
        session: []const u8,
        scope: []const u8,
        generation: u32,
        attempt: u32,
        diagnostic: []const u8,
        usage: ?types.Usage = null,
        output: []const u8,
        output_truncated: bool,
        repair: bool,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    turn_ended: struct {
        session: []const u8,
        scope: []const u8,
        generation: u32,
        attempts: u32,
        outcome: TurnEndOutcome,
        reason: ?[]const u8 = null,
        interruption: types.Interruption = .none,
        duration_ms: u64,
        native_id: ?[]const u8 = null,
        usage: types.Usage,
        /// Accepted prose output (`prompt`); typed results are attached as raw `result` JSON.
        text: ?[]const u8 = null,
        text_truncated: ?bool = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    session_closed: struct {
        session: []const u8,
        started: bool,
        release_confirmed: bool,
        warning: ?[]const u8 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    scope_ended: struct {
        scope: []const u8,
        outcome: types.ScopeOutcome,
        failure: ?[]const u8 = null,

        pub const json_schema = .{ .require_nullable_fields = false };
    },
    run_ended: struct {
        run_id: []const u8,
        outcome: types.RunOutcome,
        usage: types.Usage,
        turns: u64,
        close_error_count: u64,
    },
    contract_violation: struct {
        message: []const u8,
    },

    pub const json_schema = .{ .discriminator = "event" };
};

/// Already-encoded JSON value appended to a row as its last field.
pub const RawField = struct {
    name: []const u8,
    json: []const u8,
};

pub const CreateError = std.Io.Dir.CreateDirPathError || std.Io.File.OpenError || std.mem.Allocator.Error;

pub const Journal = struct {
    gpa: std.mem.Allocator,
    file: std.Io.File,
    /// Absolute or cwd-relative path of `run.jsonl` (owned by `gpa`).
    path: []u8,
    body: std.Io.Writer.Allocating,
    line: std.Io.Writer.Allocating,
    offset: u64 = 0,
    /// Sequence number of the next successfully written row.
    seq: u64 = 0,
    faulted: bool = false,
    /// Best-effort rows that could not be written.
    dropped: u64 = 0,

    /// Creates `evidence_dir` if needed and exclusively creates `<evidence_dir>/run.jsonl`
    /// (an existing file fails with `error.PathAlreadyExists`).
    pub fn create(gpa: std.mem.Allocator, io: std.Io, evidence_dir: []const u8) CreateError!Journal {
        const cwd = std.Io.Dir.cwd();
        try cwd.createDirPath(io, evidence_dir);
        const path = try std.fs.path.join(gpa, &.{ evidence_dir, file_name });
        errdefer gpa.free(path);
        const file = try cwd.createFile(io, path, .{ .exclusive = true });
        return .{
            .gpa = gpa,
            .file = file,
            .path = path,
            .body = .init(gpa),
            .line = .init(gpa),
        };
    }

    pub fn close(self: *Journal, io: std.Io) void {
        self.file.close(io);
        self.body.deinit();
        self.line.deinit();
        self.gpa.free(self.path);
        self.* = undefined;
    }

    /// Closes and deletes `run.jsonl` (used when `Run.init` fails after creating it).
    pub fn discard(self: *Journal, io: std.Io) void {
        self.file.close(io);
        std.Io.Dir.cwd().deleteFile(io, self.path) catch {};
        self.body.deinit();
        self.line.deinit();
        self.gpa.free(self.path);
        self.* = undefined;
    }

    /// Writes a pre-effect row. The caller must not perform the announced effect on error.
    pub fn appendRequired(self: *Journal, io: std.Io, event: Event, raw: ?RawField) types.JournalError!void {
        return self.append(io, event, raw);
    }

    /// Writes a post-effect or teardown row; failures are counted in `dropped`.
    pub fn appendBestEffort(self: *Journal, io: std.Io, event: Event, raw: ?RawField) void {
        self.append(io, event, raw) catch {
            self.dropped += 1;
        };
    }

    fn append(self: *Journal, io: std.Io, event: Event, raw: ?RawField) types.JournalError!void {
        if (self.faulted) return error.JournalFaulted;

        const prev = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev);

        const bytes = try self.encodeLine(io, event, raw);
        self.file.writePositionalAll(io, bytes, self.offset) catch |err| {
            // Drop any partial row so the file stays aligned to complete lines.
            self.file.setLength(io, self.offset) catch {
                self.faulted = true;
            };
            return err;
        };
        self.offset += bytes.len;
        self.seq += 1;
    }

    fn encodeLine(self: *Journal, io: std.Io, event: Event, raw: ?RawField) types.JournalError![]const u8 {
        self.body.clearRetainingCapacity();
        codec.Codec(Event).encode(&self.body.writer, event) catch |err| switch (err) {
            error.WriteFailed => return error.OutOfMemory,
            else => return error.JournalEncode,
        };
        // The codec always emits one object: `{"event":"...",...}`.
        const body = self.body.written();
        std.debug.assert(body.len >= 2 and body[0] == '{' and body[body.len - 1] == '}');

        var ts_buf: [timestamp_len]u8 = undefined;
        const ts = formatTimestamp(&ts_buf, std.Io.Clock.real.now(io).toMilliseconds());

        self.line.clearRetainingCapacity();
        const w = &self.line.writer;
        writeLine(w, ts, self.seq, body, raw) catch return error.OutOfMemory;
        return self.line.written();
    }

    fn writeLine(w: *std.Io.Writer, ts: []const u8, seq: u64, body: []const u8, raw: ?RawField) std.Io.Writer.Error!void {
        try w.print("{{\"ts\":\"{s}\",\"seq\":{d},", .{ ts, seq });
        if (raw) |field| {
            try w.writeAll(body[1 .. body.len - 1]);
            try w.print(",\"{s}\":", .{field.name});
            try w.writeAll(field.json);
            try w.writeAll("}\n");
        } else {
            try w.writeAll(body[1..]);
            try w.writeByte('\n');
        }
    }
};

pub const timestamp_len = "YYYY-MM-DDTHH:MM:SS.mmmZ".len;

/// Formats Unix milliseconds as RFC 3339 UTC (`YYYY-MM-DDTHH:MM:SS.mmmZ`), clamped to 1970..9999.
pub fn formatTimestamp(buf: *[timestamp_len]u8, unix_ms: i64) []const u8 {
    const clamped: u64 = @intCast(std.math.clamp(unix_ms, 0, 253_402_300_799_999));
    const es: std.time.epoch.EpochSeconds = .{ .secs = clamped / std.time.ms_per_s };
    const year_day = es.getEpochDay().calculateYearDay();
    const month_day = year_day.calculateMonthDay();
    const day_secs = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        year_day.year,
        month_day.month.numeric(),
        @as(u8, month_day.day_index) + 1,
        day_secs.getHoursIntoDay(),
        day_secs.getMinutesIntoHour(),
        day_secs.getSecondsIntoMinute(),
        clamped % std.time.ms_per_s,
    }) catch unreachable; // The clamped range always fits exactly.
}
