//! Codex CLI provider route (`codex exec --json` and `codex archive`).
//!
//! Pure Zig 0.17.1, zero-libc on Linux. Implements:
//! - Exact Codex CLI argv generation for fresh, resume, and archive invocations (explicit per-turn access).
//! - Codex native-arg safety checks (`checkNativeArgs`) without importing `config.zig`.
//! - Strict allowlisted child environment isolation (dropping unrelated secrets, pinning `CODEX_HOME` and `AGENT_CALLER=codex`).
//! - Typed `WireEvent` decoding via `std.json.parseFromSliceLeaky` into per-event `EventEnvelope` arenas for Owned-PULL `EventStream` delivery (or zero-queue inline folding when `events == null`).
//! - Pure protocol `Fold` state machine + `LineFramer` over borrowed slices with per-line scratch arena reset and saturating `Usage.models` accounting.
//! - Recursive rollout discovery under `<codex_home>/sessions/` (and `archived_sessions/`) with cached `rollout_relpath` fast `Dir.statFile` check and `(size, mtime, ino)` mutation verification.
//! - Conservative post-exec `.uncertain` classification vs definite pre-exec `.failed` / `.invalid_schema` and resumable `.invalid_output`.

const std = @import("std");
const builtin = @import("builtin");
const codec = @import("codec");
const types = @import("../types.zig");
const event_stream = @import("../event_stream.zig");
const proc = @import("../transport/proc.zig");

pub const Access = types.Access;
pub const Effort = types.Effort;
pub const Usage = types.Usage;
pub const ModelUsage = types.ModelUsage;
pub const Tokens = types.Tokens;
pub const CacheTokens = types.CacheTokens;
pub const Event = event_stream.Event;
pub const EventEnvelope = event_stream.EventEnvelope;
pub const EventStream = event_stream.EventStream;
pub const TurnOutcome = types.TurnOutcome;
pub const OutcomeKind = types.OutcomeKind;

pub const LOCAL_REQUEST_ID: []const u8 = "codex-exec";
pub const MAX_EVENT_BYTES: usize = proc.MAX_EVENT_BYTES;
pub const MAX_DIAGNOSTIC_BYTES: usize = proc.MAX_DIAGNOSTIC_BYTES;
pub const MAX_REASON_BYTES: usize = 4 * 1024;
const MAX_ROLLOUT_WALK_DEPTH: usize = 16;
pub const DEFAULT_INTERRUPT_GRACE_MS: u64 = proc.DEFAULT_INTERRUPT_GRACE_MS;
pub const DEFAULT_POST_EXIT_DRAIN_MS: u64 = proc.DEFAULT_POST_EXIT_DRAIN_MS;
pub const DEFAULT_CANCELED_DRAIN_MS: u64 = proc.DEFAULT_CANCELED_DRAIN_MS;
pub const DEFAULT_ARCHIVE_TIMEOUT_MS: u64 = 60_000;
pub const SCRATCH_RETAIN_LIMIT_BYTES: usize = 64 * 1024;

/// Strict base environment allowlist forwarded to Codex child processes.
/// All `LC_*` variables from the parent environment are also forwarded.
/// `CODEX_HOME` and `AGENT_CALLER=codex` are always pinned last and cannot be overridden.
pub const DEFAULT_ALLOWED_ENV: []const []const u8 = &.{
    "HOME",
    "PATH",
    "USER",
    "LOGNAME",
    "SHELL",
    "TMPDIR",
    "TERM",
    "LANG",
    "TZ",
    "SSL_CERT_FILE",
    "SSL_CERT_DIR",
    "HTTPS_PROXY",
    "https_proxy",
    "HTTP_PROXY",
    "http_proxy",
    "NO_PROXY",
    "no_proxy",
    "ALL_PROXY",
    "all_proxy",
};

/// Validates a canonical 36-character Codex thread UUID (`8-4-4-4-12` hex).
pub fn isValidThreadId(s: []const u8) bool {
    if (s.len != 36) return false;
    for (s, 0..) |c, i| {
        switch (i) {
            8, 13, 18, 23 => if (c != '-') return false,
            else => if (!types.isHex(c)) return false,
        }
    }
    return true;
}

// ============================================================================
// Codex native-arg safety validation (owned here so codex_cli never imports config.zig)
// ============================================================================

pub const NativeArgsError = error{
    ForbiddenHarnessArg,
    OutOfMemory,
};

const codex_owned_options = [_][]const u8{
    "-s",
    "--sandbox",
    "-C",
    "--cd",
    "-m",
    "--model",
    "--json",
    "--output-schema",
    "--full-auto",
    "--dangerously-bypass-approvals-and-sandbox",
    "-a",
    "--ask-for-approval",
};

const codex_owned_config_keys = [_][]const u8{
    "sandbox_mode",
    "approval_policy",
    "model",
    "model_reasoning_effort",
};

/// Rejects Codex native `--harness-args` tokens that would redirect session routing or
/// override any session-owned flag or `-c`/`--config` key in long, short,
/// attached-short, `=value`, or separate-value form.
pub fn checkNativeArgs(
    args: []const []const u8,
    err_alloc: std.mem.Allocator,
    err_msg: ?*[]const u8,
) NativeArgsError!void {
    var expect_codex_config_val = false;

    for (args) |arg| {
        if (arg.len == 0) {
            setErrFmt(err_alloc, err_msg, "native harness arguments must not contain empty tokens", .{});
            return error.ForbiddenHarnessArg;
        }
        if (std.mem.indexOfScalar(u8, arg, 0) != null) {
            setErrFmt(err_alloc, err_msg, "native harness arguments must not contain NUL bytes", .{});
            return error.ForbiddenHarnessArg;
        }

        const config_val: ?[]const u8 = if (expect_codex_config_val)
            arg
        else if (std.mem.startsWith(u8, arg, "--config="))
            arg["--config=".len..]
        else if (arg.len > 2 and std.mem.startsWith(u8, arg, "-c") and !std.mem.startsWith(u8, arg, "--")) blk: {
            const rest = arg[2..];
            break :blk if (rest.len > 0 and rest[0] == '=') rest[1..] else rest;
        } else null;

        if (config_val) |val| {
            expect_codex_config_val = false;
            const raw_key = if (std.mem.indexOfScalar(u8, val, '=')) |eq| val[0..eq] else val;
            const trimmed = std.mem.trim(u8, raw_key, " \t\r\n");
            const unquoted = std.mem.trim(u8, trimmed, "\"'");
            if (sliceContains(&codex_owned_config_keys, unquoted)) {
                setErrFmt(err_alloc, err_msg, "Codex exec argument -c {s} overrides a setting the session owns", .{unquoted});
                return error.ForbiddenHarnessArg;
            }
            continue;
        }

        if (std.mem.eql(u8, arg, "--") or
            std.mem.eql(u8, arg, "resume") or
            std.mem.eql(u8, arg, "fork") or
            std.mem.eql(u8, arg, "review"))
        {
            setErrFmt(err_alloc, err_msg, "Codex exec argument \"{s}\" conflicts with Agent Harness session routing; use --flag=value when passing it as an option value", .{arg});
            return error.ForbiddenHarnessArg;
        }

        if (std.mem.eql(u8, arg, "-c") or std.mem.eql(u8, arg, "--config")) {
            expect_codex_config_val = true;
            continue;
        }

        const name = if (std.mem.indexOfScalar(u8, arg, '=')) |eq| arg[0..eq] else arg;
        const key: []const u8 = if (name.len > 2 and name[0] == '-' and name[1] != '-')
            name[0..2]
        else
            name;

        if (sliceContains(&codex_owned_options, key)) {
            setErrFmt(err_alloc, err_msg, "codex-exec: native argument {s} overrides a setting the session owns", .{name});
            return error.ForbiddenHarnessArg;
        }
    }

    if (expect_codex_config_val) {
        setErrFmt(err_alloc, err_msg, "Codex exec argument -c/--config requires a key=value argument", .{});
        return error.ForbiddenHarnessArg;
    }
}

fn sliceContains(haystack: []const []const u8, needle: []const u8) bool {
    for (haystack) |item| {
        if (item.len == needle.len and std.mem.eql(u8, item, needle)) return true;
    }
    return false;
}

fn setErrFmt(
    alloc: std.mem.Allocator,
    err_msg: ?*[]const u8,
    comptime fmt: []const u8,
    args: anytype,
) void {
    if (err_msg) |out| {
        out.* = std.fmt.allocPrint(alloc, fmt, args) catch "";
    }
}

// ============================================================================
// Unified bounded std.json.Value parser + schema / structured-answer validation
// ============================================================================

pub const JsonParseError = error{
    TooLarge,
    InvalidUtf8,
    DuplicateField,
    InvalidJson,
    OutOfMemory,
};

/// Single shared bounded `std.json.Value` parser with `.duplicate_field_behavior = .@"error"`.
/// Used for inline `--output-schema` and untyped structured answer syntax checks.
/// All dynamic allocations live in `arena` so callers can reset or free them in bulk.
pub fn parseBoundedJsonValue(
    arena: std.mem.Allocator,
    slice: []const u8,
    max_bytes: usize,
) JsonParseError!std.json.Value {
    if (slice.len > max_bytes) return error.TooLarge;
    if (!std.unicode.utf8ValidateSlice(slice)) return error.InvalidUtf8;

    return std.json.parseFromSliceLeaky(std.json.Value, arena, slice, .{
        .duplicate_field_behavior = .@"error",
        .allocate = .alloc_if_needed,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.DuplicateField => return error.DuplicateField,
        else => return error.InvalidJson,
    };
}

pub const SchemaError = error{
    EmptySchema,
    SchemaTooLarge,
    InvalidUtf8,
    DuplicateKey,
    InvalidJson,
    SchemaNotObject,
    OutOfMemory,
};

/// Pre-dispatch validation for inline `--output-schema`: must be a single valid
/// UTF-8 JSON object with unique keys and at most `MAX_EVENT_BYTES`.
pub fn validateOutputSchema(gpa: std.mem.Allocator, raw_schema: []const u8) SchemaError!void {
    if (std.mem.trim(u8, raw_schema, " \t\r\n").len == 0) {
        return error.EmptySchema;
    }
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();

    const val = parseBoundedJsonValue(scratch.allocator(), raw_schema, MAX_EVENT_BYTES) catch |err| switch (err) {
        error.TooLarge => return error.SchemaTooLarge,
        error.InvalidUtf8 => return error.InvalidUtf8,
        error.DuplicateField => return error.DuplicateKey,
        error.InvalidJson => return error.InvalidJson,
        error.OutOfMemory => return error.OutOfMemory,
    };
    if (val != .object) return error.SchemaNotObject;
}

pub fn schemaErrorReason(err: SchemaError) []const u8 {
    return switch (err) {
        error.EmptySchema => "output schema must not be empty",
        error.SchemaTooLarge => "output schema exceeds maximum size",
        error.InvalidUtf8 => "output schema is not valid UTF-8",
        error.DuplicateKey => "output schema contains duplicate object keys",
        error.InvalidJson => "output schema is not valid JSON",
        error.SchemaNotObject => "output schema must be a JSON object",
        error.OutOfMemory => "out of memory while validating output schema",
    };
}

pub const OutputValidationError = error{
    EmptyOutput,
    OutputTooLarge,
    InvalidUtf8,
    DuplicateKey,
    InvalidJson,
    OutOfMemory,
};

/// Post-turn validation for structured answers when raw `--output-schema` was set:
/// must be a single valid UTF-8 JSON value with unique object keys.
pub fn validateStructuredOutput(gpa: std.mem.Allocator, raw_output: []const u8) OutputValidationError!void {
    if (std.mem.trim(u8, raw_output, " \t\r\n").len == 0) {
        return error.EmptyOutput;
    }
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();

    _ = parseBoundedJsonValue(scratch.allocator(), raw_output, MAX_EVENT_BYTES) catch |err| switch (err) {
        error.TooLarge => return error.OutputTooLarge,
        error.InvalidUtf8 => return error.InvalidUtf8,
        error.DuplicateField => return error.DuplicateKey,
        error.InvalidJson => return error.InvalidJson,
        error.OutOfMemory => return error.OutOfMemory,
    };
}

pub fn outputValidationReason(err: OutputValidationError) []const u8 {
    return switch (err) {
        error.EmptyOutput => "structured output is empty",
        error.OutputTooLarge => "structured output exceeds maximum size",
        error.InvalidUtf8 => "structured output is not valid UTF-8",
        error.DuplicateKey => "structured output contains duplicate object keys",
        error.InvalidJson => "structured output is not valid JSON",
        error.OutOfMemory => "out of memory while validating structured output",
    };
}

// ============================================================================
// Codex CLI argv builder and env isolation
// ============================================================================

pub fn sandboxMode(access: Access) []const u8 {
    return switch (access) {
        .full => "danger-full-access",
        .workspace => "workspace-write",
        .@"read-only" => "read-only",
    };
}

pub fn effortName(effort: Effort) []const u8 {
    return @tagName(effort);
}

pub const TurnArgvSpec = struct {
    program: []const u8 = "codex",
    workdir: []const u8,
    model: []const u8,
    /// Access policy for this invocation, resolved per turn and always passed explicitly
    /// on both fresh and resume turns (`codex exec ... resume` resets `sandbox_policy` to
    /// `read-only` if `--sandbox` is omitted).
    access: Access,
    effort: ?Effort = null,
    schema_path: ?[]const u8 = null,
    /// Validated extra args; emitted ONLY on opening turns (`native_id == null`).
    harness_args: []const []const u8 = &.{},
    /// Retained native thread UUID on resume turns; `null` on opening turns.
    native_id: ?[]const u8 = null,
};

/// Build the exact Codex CLI argument vector for a turn into `arena`.
pub fn buildTurnArgv(arena: std.mem.Allocator, spec: TurnArgvSpec) std.mem.Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(arena);

    try list.appendSlice(arena, &.{
        try arena.dupe(u8, spec.program),
        "exec",
        "--skip-git-repo-check",
        "-C",
        try arena.dupe(u8, spec.workdir),
        "--sandbox",
        sandboxMode(spec.access),
        "--json",
        "--model",
        try arena.dupe(u8, spec.model),
        "-c",
        "approval_policy=never",
    });

    if (spec.effort) |eff| {
        const eff_cfg = try std.fmt.allocPrint(arena, "model_reasoning_effort=\"{s}\"", .{effortName(eff)});
        try list.appendSlice(arena, &.{
            "-c",
            eff_cfg,
        });
    }

    if (spec.schema_path) |sp| {
        try list.appendSlice(arena, &.{
            "--output-schema",
            try arena.dupe(u8, sp),
        });
    }

    if (spec.native_id) |nid| {
        try list.appendSlice(arena, &.{
            "resume",
            "--",
            try arena.dupe(u8, nid),
            "-",
        });
    } else {
        for (spec.harness_args) |extra| {
            try list.append(arena, try arena.dupe(u8, extra));
        }
        try list.appendSlice(arena, &.{ "--", "-" });
    }

    return try list.toOwnedSlice(arena);
}

/// Build the exact `codex archive <thread_id>` argument vector into `arena`.
pub fn buildArchiveArgv(
    arena: std.mem.Allocator,
    program: []const u8,
    native_id: []const u8,
) std.mem.Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, 3);
    out[0] = try arena.dupe(u8, program);
    out[1] = "archive";
    out[2] = try arena.dupe(u8, native_id);
    return out;
}

/// Build a strictly allowlisted child environment map from `parent_env`.
/// Drops all unrelated variables (including provider API keys and secrets),
/// preserves `DEFAULT_ALLOWED_ENV`, all `LC_*` keys, and optional `pass_env`
/// (without allowing overrides of pinned keys), and pins `CODEX_HOME` and
/// `AGENT_CALLER=codex`.
pub fn buildChildEnv(
    gpa: std.mem.Allocator,
    parent_env: ?*const std.process.Environ.Map,
    codex_home: []const u8,
    pass_env: []const []const u8,
) std.mem.Allocator.Error!std.process.Environ.Map {
    var child = std.process.Environ.Map.init(gpa);
    errdefer child.deinit();

    if (parent_env) |penv| {
        for (DEFAULT_ALLOWED_ENV) |key| {
            if (penv.get(key)) |val| {
                try child.put(key, val);
            }
        }

        var it = penv.iterator();
        while (it.next()) |entry| {
            const key = entry.key_ptr.*;
            if (std.mem.startsWith(u8, key, "LC_")) {
                try child.put(key, entry.value_ptr.*);
            }
        }

        for (pass_env) |key| {
            if (key.len == 0 or isPinnedEnvKey(key)) continue;
            if (penv.get(key)) |val| {
                try child.put(key, val);
            }
        }
    }

    try child.put("CODEX_HOME", codex_home);
    try child.put("AGENT_CALLER", "codex");
    return child;
}

fn isPinnedEnvKey(key: []const u8) bool {
    return std.mem.eql(u8, key, "CODEX_HOME") or std.mem.eql(u8, key, "AGENT_CALLER");
}

// ============================================================================
// Typed WireEvent decoding, Fold state machine, and reusable LineFramer
// ============================================================================

const WireUsage = struct {
    input_tokens: ?std.json.Value = null,
    cached_input_tokens: ?std.json.Value = null,
    cache_write_input_tokens: ?std.json.Value = null,
    output_tokens: ?std.json.Value = null,
    reasoning_output_tokens: ?std.json.Value = null,
    cost_usd: ?std.json.Value = null,
};

const WireEvent = struct {
    type: []const u8,
    thread_id: ?[]const u8 = null,
    /// Kept as `std.json.Value` so unexpected upstream shapes never abort a live turn.
    item: ?std.json.Value = null,
    usage: ?WireUsage = null,
    /// Kept as `std.json.Value` so string or object `"error"` payloads never abort a live turn.
    @"error": ?std.json.Value = null,
    message: ?[]const u8 = null,
};

fn jsonObjString(obj: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .string => |s| s,
        else => null,
    };
}

fn jsonObjInt(obj: std.json.ObjectMap, key: []const u8) ?i64 {
    const v = obj.get(key) orelse return null;
    return switch (v) {
        .integer => |i| i,
        else => null,
    };
}

fn extractWireErrorMessage(val: ?std.json.Value) ?[]const u8 {
    const v = val orelse return null;
    return switch (v) {
        .string => |s| if (s.len > 0) s else null,
        .object => |obj| blk: {
            const msg = jsonObjString(obj, "message") orelse break :blk null;
            break :blk if (msg.len > 0) msg else null;
        },
        else => null,
    };
}

pub const FoldStepError = error{
    LineTooLong,
    ProtocolViolation,
    OutOfMemory,
};

pub const StepResult = struct {
    /// Borrowed event `"type"` string, valid until the next `Fold.step`, `Fold.resetScratch`, or `Fold.deinit`.
    kind: []const u8,
    /// True only on the single `thread.started` event that captured/confirmed `native_id`.
    identity_captured: bool = false,
};

/// Pure Codex exec JSONL protocol state machine.
/// Decodes upstream lines via `std.json.parseFromSliceLeaky(WireEvent, ...)`.
/// When streaming to `EventStream`, decodes directly into each `EventEnvelope`'s arena
/// with `.allocate = .alloc_always` so canonical `Event` slices live safely in `ev_arena`
/// with zero dangling borrows into `proc.zig`'s line buffer.
pub const Fold = struct {
    gpa: std.mem.Allocator,
    scratch: std.heap.ArenaAllocator,
    expected_native_id_buf: [36]u8 = undefined,
    has_expected_native_id: bool = false,
    native_id_buf: [36]u8 = undefined,
    has_native_id: bool = false,
    thread_started: bool = false,
    turn_started: bool = false,
    completed: bool = false,
    /// Latest retained `agent_message` text (`null` distinguishes missing answer from `""`).
    answer: ?[]u8 = null,
    /// Diagnostic failure message from standalone `error` or `turn.failed` events.
    /// Recorded without aborting so a subsequent `turn.completed` can still succeed.
    diagnostic_failure: ?[]u8 = null,
    model_usage: ModelUsage = .{},
    has_usage: bool = false,
    protocol_error: ?[]const u8 = null,
    max_event_bytes: usize = MAX_EVENT_BYTES,

    pub fn init(gpa: std.mem.Allocator, expected_native_id: ?[]const u8) Fold {
        var f: Fold = .{
            .gpa = gpa,
            .scratch = std.heap.ArenaAllocator.init(gpa),
        };
        if (expected_native_id) |eid| {
            if (isValidThreadId(eid)) {
                @memcpy(&f.expected_native_id_buf, eid);
                f.has_expected_native_id = true;
                @memcpy(&f.native_id_buf, eid);
                f.has_native_id = true;
            }
        }
        return f;
    }

    pub fn deinit(self: *Fold) void {
        if (self.answer) |a| self.gpa.free(a);
        if (self.diagnostic_failure) |d| self.gpa.free(d);
        self.scratch.deinit();
        self.* = undefined;
    }

    pub fn nativeId(self: *const Fold) ?[]const u8 {
        return if (self.has_native_id) &self.native_id_buf else null;
    }

    /// Shrinks/resets the per-line scratch arena to at most 64 KiB.
    /// Call right after consuming the borrowed `StepResult.kind` from `step()`.
    pub fn resetScratch(self: *Fold) void {
        _ = self.scratch.reset(.{ .retain_with_limit = SCRATCH_RETAIN_LIMIT_BYTES });
    }

    /// Fold one complete JSONL line (excluding trailing `\n`) into `self.scratch`.
    /// Used when `events == null` (inline single-thread, zero `EventEnvelope` allocs)
    /// and by unit tests.
    pub fn step(self: *Fold, line: []const u8) FoldStepError!StepResult {
        self.resetScratch();
        const decoded = try self.decodeAndFold(self.scratch.allocator(), line, .alloc_if_needed);
        return .{
            .kind = decoded.wire.type,
            .identity_captured = decoded.identity_captured,
        };
    }

    /// Decode one complete JSONL line directly into `ev_alloc` (an `EventEnvelope`'s arena)
    /// using `.allocate = .alloc_always`, advance the protocol state machine, and build a
    /// canonical `event_stream.Event` whose slices live solely in `ev_alloc`.
    /// Returns `null` if `decodeAndFold` succeeded (fold state already committed) but building
    /// the canonical `Event` hit OOM — callers must record a drop and MUST NOT re-step `fold`.
    pub fn stepIntoEvent(
        self: *Fold,
        ev_alloc: std.mem.Allocator,
        line: []const u8,
    ) FoldStepError!?Event {
        const decoded = try self.decodeAndFold(ev_alloc, line, .alloc_always);
        return mapWireEvent(ev_alloc, decoded.wire, line, self.model_usage) catch |err| switch (err) {
            error.OutOfMemory => null,
        };
    }

    const DecodedStep = struct {
        wire: WireEvent,
        identity_captured: bool,
    };

    fn decodeAndFold(
        self: *Fold,
        alloc: std.mem.Allocator,
        line: []const u8,
        comptime alloc_mode: std.json.AllocWhen,
    ) FoldStepError!DecodedStep {
        if (line.len > self.max_event_bytes) {
            self.setProtocolError("oversized Codex exec JSONL event");
            return error.LineTooLong;
        }
        if (!std.unicode.utf8ValidateSlice(line)) {
            self.setProtocolError("Codex exec stdout contained a non-protocol line");
            return error.ProtocolViolation;
        }

        const wire = std.json.parseFromSliceLeaky(WireEvent, alloc, line, .{
            .allocate = alloc_mode,
            .ignore_unknown_fields = true,
            .duplicate_field_behavior = .@"error",
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                self.setProtocolError("Codex exec stdout contained a non-protocol line");
                return error.ProtocolViolation;
            },
        };

        if (wire.type.len == 0) {
            self.setProtocolError("Codex exec stdout contained a non-protocol line");
            return error.ProtocolViolation;
        }

        const kind = wire.type;
        var identity_captured = false;

        if (std.mem.eql(u8, kind, "thread.started")) {
            if (self.thread_started) {
                self.setProtocolError("Codex exec returned an unexpected thread identity");
                return error.ProtocolViolation;
            }
            const tid = wire.thread_id orelse {
                self.setProtocolError("Codex exec returned an unexpected thread identity");
                return error.ProtocolViolation;
            };
            if (!isValidThreadId(tid)) {
                self.setProtocolError("Codex exec returned an unexpected thread identity");
                return error.ProtocolViolation;
            }
            if (self.has_expected_native_id) {
                if (!std.mem.eql(u8, &self.expected_native_id_buf, tid)) {
                    self.setProtocolError("Codex exec returned an unexpected thread identity");
                    return error.ProtocolViolation;
                }
            }
            @memcpy(&self.native_id_buf, tid);
            self.has_native_id = true;
            self.thread_started = true;
            identity_captured = true;
        } else if (std.mem.eql(u8, kind, "turn.started")) {
            if (!self.thread_started or self.turn_started) {
                self.setProtocolError("Codex exec returned an unexpected turn start");
                return error.ProtocolViolation;
            }
            self.turn_started = true;
        } else if (std.mem.eql(u8, kind, "item.completed")) {
            if (!self.turn_started or self.completed) {
                self.setProtocolError("Codex exec returned an out-of-order item completion");
                return error.ProtocolViolation;
            }
            if (wire.item) |item_val| {
                if (item_val == .object) {
                    const obj = item_val.object;
                    const itype = jsonObjString(obj, "type");
                    const itext = jsonObjString(obj, "text");
                    if (itype != null and std.mem.eql(u8, itype.?, "agent_message") and itext != null) {
                        const copy = try self.gpa.dupe(u8, itext.?);
                        if (self.answer) |old| self.gpa.free(old);
                        self.answer = copy;
                    }
                }
            }
        } else if (std.mem.eql(u8, kind, "turn.completed")) {
            if (!self.turn_started or self.completed) {
                self.setProtocolError("Codex exec returned an unexpected turn completion");
                return error.ProtocolViolation;
            }
            self.completed = true;
            self.has_usage = true;
            if (wire.usage) |u| {
                const input_tokens = extractOptionalJsonU64(u.input_tokens);
                const cached_input_tokens = extractOptionalJsonU64(u.cached_input_tokens);
                const cache_write_input_tokens = extractOptionalJsonU64(u.cache_write_input_tokens);
                const output_tokens = extractOptionalJsonU64(u.output_tokens);
                const reasoning_output_tokens = extractOptionalJsonU64(u.reasoning_output_tokens);

                self.model_usage = .{
                    .tokens = .{
                        .input = input_tokens -| cached_input_tokens,
                        .output = output_tokens -| reasoning_output_tokens,
                        .reasoning = reasoning_output_tokens,
                        .cache = .{
                            .read = cached_input_tokens,
                            .write = cache_write_input_tokens,
                        },
                    },
                    .cost_usd = extractOptionalJsonF64(u.cost_usd),
                };
            } else {
                self.model_usage = .{};
            }
        } else if (std.mem.eql(u8, kind, "turn.failed")) {
            // Diagnostic only: do NOT abort; a later turn.completed can still succeed.
            if (extractWireErrorMessage(wire.@"error") orelse wire.message) |msg| {
                if (msg.len > 0) {
                    try self.setDiagnosticFailure(msg);
                }
            }
        } else if (std.mem.eql(u8, kind, "error")) {
            // Diagnostic only: do NOT abort; a later turn.completed can still succeed.
            if (wire.message) |msg| {
                if (msg.len > 0) {
                    try self.setDiagnosticFailure(msg);
                }
            }
        }

        return .{
            .wire = wire,
            .identity_captured = identity_captured,
        };
    }

    pub fn isComplete(self: *const Fold) bool {
        return self.protocol_error == null and
            self.thread_started and
            self.turn_started and
            self.completed and
            self.answer != null;
    }

    /// Build a `Usage` map keyed by `model` inside `arena`.
    pub fn buildUsage(self: *const Fold, arena: std.mem.Allocator, model: []const u8) std.mem.Allocator.Error!?Usage {
        if (!self.has_usage) return null;
        const entries = try arena.alloc(codec.Map(ModelUsage).Entry, 1);
        entries[0] = .{
            .key = try arena.dupe(u8, model),
            .value = self.model_usage,
        };
        return .{
            .models = .{ .entries = entries },
        };
    }

    fn setProtocolError(self: *Fold, msg: []const u8) void {
        if (self.protocol_error == null) {
            self.protocol_error = msg;
        }
    }

    fn setDiagnosticFailure(self: *Fold, msg: []const u8) std.mem.Allocator.Error!void {
        const copy = try sanitizeBoundUtf8(self.gpa, msg, MAX_REASON_BYTES);
        if (self.diagnostic_failure) |old| self.gpa.free(old);
        self.diagnostic_failure = copy;
    }
};

fn mapWireEvent(
    ev_alloc: std.mem.Allocator,
    wire: WireEvent,
    raw_line: []const u8,
    model_usage: ModelUsage,
) std.mem.Allocator.Error!Event {
    const kind = wire.type;
    if (std.mem.eql(u8, kind, "thread.started")) {
        const tid = wire.thread_id.?;
        return .{ .session_bound = .{
            .native_id = tid,
            .native = .{ .provider = .codex, .kind = kind, .id = tid },
        } };
    }
    if (std.mem.eql(u8, kind, "turn.started")) {
        return .{ .step_started = .{
            .native = .{ .provider = .codex, .kind = kind },
        } };
    }
    if (std.mem.eql(u8, kind, "turn.completed")) {
        return .{ .step_ended = .{
            .status = .completed,
            .tokens = model_usage.tokens,
            .cost_usd = model_usage.cost_usd,
            .native = .{ .provider = .codex, .kind = kind },
        } };
    }
    if (std.mem.eql(u8, kind, "turn.failed")) {
        // Recoverable diagnostic: do not emit a premature terminal `step_ended` because
        // `Fold` keeps the turn alive and a subsequent `turn.completed` may still succeed.
        return .{ .diagnostic = .{
            .severity = .@"error",
            .message = extractWireErrorMessage(wire.@"error") orelse wire.message orelse "Codex exec turn failed",
            .native = .{ .provider = .codex, .kind = kind },
        } };
    }
    if (std.mem.eql(u8, kind, "error")) {
        return .{ .diagnostic = .{
            .severity = .@"error",
            .message = wire.message orelse extractWireErrorMessage(wire.@"error") orelse "Codex exec reported an error",
            .native = .{ .provider = .codex, .kind = kind },
        } };
    }
    if (std.mem.eql(u8, kind, "item.completed")) {
        if (wire.item) |item_val| {
            if (item_val == .object) {
                const obj = item_val.object;
                const itype = jsonObjString(obj, "type") orelse "";
                const item_id = jsonObjString(obj, "id");
                const item_text = jsonObjString(obj, "text");
                if (std.mem.eql(u8, itype, "agent_message")) {
                    if (item_text) |txt| {
                        return .{ .text_delta = .{
                            .text = txt,
                            .final = true,
                            .native = .{ .provider = .codex, .kind = kind, .id = item_id },
                        } };
                    }
                } else if (std.mem.eql(u8, itype, "reasoning")) {
                    if (item_text) |txt| {
                        return .{ .reasoning_delta = .{
                            .text = txt,
                            .final = true,
                            .native = .{ .provider = .codex, .kind = kind, .id = item_id },
                        } };
                    }
                } else if (isToolItemType(itype)) {
                    const exit_code = jsonObjInt(obj, "exit_code");
                    const status_str = jsonObjString(obj, "status");
                    const ok = if (exit_code) |code|
                        code == 0
                    else if (status_str) |st|
                        !(std.mem.eql(u8, st, "failed") or std.mem.eql(u8, st, "error"))
                    else
                        true;
                    return .{ .tool_finished = .{
                        .call_id = item_id,
                        .name = jsonObjString(obj, "command") orelse jsonObjString(obj, "tool") orelse itype,
                        .ok = ok,
                        .output = jsonObjString(obj, "aggregated_output") orelse item_text,
                        .native = .{ .provider = .codex, .kind = kind, .id = item_id },
                    } };
                }
            }
        }
    } else if (std.mem.eql(u8, kind, "item.started")) {
        if (wire.item) |item_val| {
            if (item_val == .object) {
                const obj = item_val.object;
                const itype = jsonObjString(obj, "type") orelse "";
                if (isToolItemType(itype)) {
                    const item_id = jsonObjString(obj, "id");
                    return .{ .tool_started = .{
                        .call_id = item_id,
                        .name = jsonObjString(obj, "command") orelse jsonObjString(obj, "tool") orelse itype,
                        .native = .{ .provider = .codex, .kind = kind, .id = item_id },
                    } };
                }
            }
        }
    } else if (std.mem.eql(u8, kind, "item.updated")) {
        if (wire.item) |item_val| {
            if (item_val == .object) {
                const obj = item_val.object;
                const itype = jsonObjString(obj, "type") orelse "";
                const item_id = jsonObjString(obj, "id");
                const item_text = jsonObjString(obj, "text");
                if (std.mem.eql(u8, itype, "agent_message")) {
                    if (item_text) |txt| {
                        return .{ .text_delta = .{
                            .text = txt,
                            .final = false,
                            .native = .{ .provider = .codex, .kind = kind, .id = item_id },
                        } };
                    }
                } else if (std.mem.eql(u8, itype, "reasoning")) {
                    if (item_text) |txt| {
                        return .{ .reasoning_delta = .{
                            .text = txt,
                            .final = false,
                            .native = .{ .provider = .codex, .kind = kind, .id = item_id },
                        } };
                    }
                } else if (isToolItemType(itype)) {
                    return .{ .tool_progress = .{
                        .call_id = item_id,
                        .name = jsonObjString(obj, "command") orelse jsonObjString(obj, "tool") orelse itype,
                        .detail = jsonObjString(obj, "aggregated_output") orelse item_text orelse "",
                        .native = .{ .provider = .codex, .kind = kind, .id = item_id },
                    } };
                }
            }
        }
    }

    return .{ .raw_native = .{
        .kind = kind,
        .data_json = try ev_alloc.dupe(u8, raw_line),
        .native = .{ .provider = .codex, .kind = kind },
    } };
}

fn isToolItemType(itype: []const u8) bool {
    return std.mem.eql(u8, itype, "command_execution") or
        std.mem.eql(u8, itype, "mcp_tool_call") or
        std.mem.eql(u8, itype, "tool_call");
}

/// Accumulate two optional `Usage` reports (`codec.Map(ModelUsage)`) into `arena`,
/// saturating-adding token counts and summing optional `cost_usd` per model key.
pub fn accumulateUsage(
    arena: std.mem.Allocator,
    base: ?Usage,
    delta: ?Usage,
) std.mem.Allocator.Error!?Usage {
    if (base == null and delta == null) return null;

    var entries: std.ArrayList(codec.Map(ModelUsage).Entry) = .empty;
    errdefer entries.deinit(arena);

    if (base) |b| {
        for (b.models.entries) |e| {
            try mergeModelUsageEntry(arena, &entries, e.key, e.value);
        }
    }
    if (delta) |d| {
        for (d.models.entries) |e| {
            try mergeModelUsageEntry(arena, &entries, e.key, e.value);
        }
    }

    return .{
        .models = .{
            .entries = try entries.toOwnedSlice(arena),
        },
    };
}

fn mergeModelUsageEntry(
    arena: std.mem.Allocator,
    entries: *std.ArrayList(codec.Map(ModelUsage).Entry),
    model: []const u8,
    add: ModelUsage,
) std.mem.Allocator.Error!void {
    for (entries.items) |*existing| {
        if (existing.key.len == model.len and std.mem.eql(u8, existing.key, model)) {
            existing.value.tokens.input +|= add.tokens.input;
            existing.value.tokens.output +|= add.tokens.output;
            existing.value.tokens.reasoning +|= add.tokens.reasoning;
            existing.value.tokens.cache.read +|= add.tokens.cache.read;
            existing.value.tokens.cache.write +|= add.tokens.cache.write;
            existing.value.cost_usd = if (existing.value.cost_usd) |a|
                if (add.cost_usd) |b| a + b else a
            else
                add.cost_usd;
            return;
        }
    }
    if (entries.items.len >= codec.Map(ModelUsage).max_entries) return;
    try entries.append(arena, .{
        .key = try arena.dupe(u8, model),
        .value = add,
    });
}

fn extractOptionalJsonU64(val_opt: ?std.json.Value) u64 {
    const val = val_opt orelse return 0;
    return switch (val) {
        .integer => |i| if (i <= 0) 0 else @intCast(i),
        .float => |f| blk: {
            if (!std.math.isFinite(f) or f <= 0.0) break :blk 0;
            const two_to_64: f64 = 18446744073709551616.0;
            if (f >= two_to_64) break :blk std.math.maxInt(u64);
            break :blk @intFromFloat(f);
        },
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch 0,
        else => 0,
    };
}

fn extractOptionalJsonF64(val_opt: ?std.json.Value) ?f64 {
    const val = val_opt orelse return null;
    return switch (val) {
        .float => |f| if (std.math.isFinite(f)) f else null,
        .integer => |i| @floatFromInt(i),
        .number_string => |s| blk: {
            const f = std.fmt.parseFloat(f64, s) catch break :blk null;
            break :blk if (std.math.isFinite(f)) f else null;
        },
        else => null,
    };
}

/// Pure chunk-to-line framer for feeding arbitrary byte chunks into `Fold`
/// without stack-copying chunks or spawning a process.
pub const LineFramer = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,
    max_line_bytes: usize = MAX_EVENT_BYTES,

    pub fn init(gpa: std.mem.Allocator, max_line_bytes: usize) LineFramer {
        return .{
            .gpa = gpa,
            .max_line_bytes = max_line_bytes,
        };
    }

    pub fn deinit(self: *LineFramer) void {
        self.buf.deinit(self.gpa);
        self.* = undefined;
    }

    pub fn hasPartial(self: *const LineFramer) bool {
        return self.buf.items.len > 0;
    }

    /// Feed an arbitrary byte chunk, invoking `fold.step(line)` synchronously
    /// for every complete `\n`-terminated line.
    pub fn feedChunk(self: *LineFramer, fold: *Fold, chunk: []const u8) FoldStepError!usize {
        var lines_folded: usize = 0;
        var rest = chunk;

        while (rest.len > 0) {
            if (std.mem.indexOfScalar(u8, rest, '\n')) |nl| {
                const seg = rest[0..nl];
                rest = rest[nl + 1 ..];

                if (self.buf.items.len == 0) {
                    if (seg.len > self.max_line_bytes) {
                        fold.setProtocolError("oversized Codex exec JSONL event");
                        return error.LineTooLong;
                    }
                    _ = try fold.step(seg);
                    fold.resetScratch();
                    lines_folded += 1;
                } else {
                    if (self.buf.items.len + seg.len > self.max_line_bytes) {
                        fold.setProtocolError("oversized Codex exec JSONL event");
                        return error.LineTooLong;
                    }
                    try self.buf.appendSlice(self.gpa, seg);
                    const full_line = self.buf.items;
                    const step_res = fold.step(full_line);
                    fold.resetScratch();
                    if (self.buf.capacity > proc.LINE_BUF_SHRINK_THRESHOLD) {
                        self.buf.clearAndFree(self.gpa);
                        self.buf.ensureTotalCapacity(self.gpa, proc.LINE_BUF_TARGET_CAPACITY) catch {};
                    } else {
                        self.buf.clearRetainingCapacity();
                    }
                    _ = try step_res;
                    lines_folded += 1;
                }
            } else {
                if (self.buf.items.len + rest.len > self.max_line_bytes) {
                    fold.setProtocolError("oversized Codex exec JSONL event");
                    return error.LineTooLong;
                }
                try self.buf.appendSlice(self.gpa, rest);
                break;
            }
        }

        return lines_folded;
    }
};

// ============================================================================
// Rollout discovery, cached relpath Dir.statFile fast path, and mutation verification
// ============================================================================

pub const RolloutStat = struct {
    size: u64,
    mtime_ns: i96,
    ino: u64,

    pub fn eql(a: RolloutStat, b: RolloutStat) bool {
        return a.size == b.size and
            a.mtime_ns == b.mtime_ns and
            a.ino == b.ino;
    }

    pub fn isMutated(before: RolloutStat, after: RolloutStat) bool {
        return !before.eql(after);
    }
};

pub const RolloutInfo = struct {
    /// Relative path under `<codex_home>/sessions/` or `<codex_home>/archived_sessions/`.
    relpath: []u8,
    stat: RolloutStat,
    /// True when resolved via the O(1) cached-relpath `statFile` fast path without walking.
    used_fast_path: bool = false,

    pub fn deinit(self: *RolloutInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.relpath);
        self.* = undefined;
    }
};

/// Discover the rollout file for `native_id` under `<codex_home>/sessions/`
/// (or `<codex_home>/archived_sessions/` when `archived == true`).
///
/// When `!archived` and `cached_relpath != null`, performs a single `base_dir.statFile`
/// probe against `cached_relpath` first, falling back to a recursive directory walk
/// if the file moved or was absent at the cached path.
pub fn findRollout(
    gpa: std.mem.Allocator,
    io: std.Io,
    codex_home: []const u8,
    native_id: []const u8,
    cached_relpath: ?[]const u8,
    archived: bool,
) std.mem.Allocator.Error!?RolloutInfo {
    if (!isValidThreadId(native_id)) return null;

    const subdir = if (archived) "archived_sessions" else "sessions";
    const base_path = try std.fs.path.join(gpa, &.{ codex_home, subdir });
    defer gpa.free(base_path);

    var base_dir = std.Io.Dir.cwd().openDir(io, base_path, .{ .iterate = true }) catch |err| {
        if (err == error.Canceled) io.recancel();
        return null;
    };
    defer base_dir.close(io);

    var suffix_buf: [1 + 36 + 6]u8 = undefined;
    const suffix = std.fmt.bufPrint(&suffix_buf, "-{s}.jsonl", .{native_id}) catch unreachable;

    // Fast path: single Dir.statFile check on cached `rollout_relpath` (non-archived only).
    if (!archived) {
        if (cached_relpath) |rel| {
            if (isSafeRolloutRelpath(rel, suffix)) {
                if (statRolloutFile(io, base_dir, rel)) |st| {
                    return .{
                        .relpath = try gpa.dupe(u8, rel),
                        .stat = st,
                        .used_fast_path = true,
                    };
                }
            }
        }
    }

    // Fallback: manual bounded recursive walk under `<codex_home>/<subdir>/`.
    const WalkFrame = struct {
        dir: std.Io.Dir,
        owns_dir: bool,
        iter: std.Io.Dir.Iterator,
        prefix: []u8,
    };

    var stack: std.ArrayList(WalkFrame) = .empty;
    defer {
        while (stack.pop()) |frame_val| {
            var frame = frame_val;
            if (frame.owns_dir) frame.dir.close(io);
            if (frame.prefix.len > 0) gpa.free(frame.prefix);
        }
        stack.deinit(gpa);
    }

    try stack.append(gpa, .{
        .dir = base_dir,
        .owns_dir = false,
        .iter = base_dir.iterate(),
        .prefix = &.{},
    });

    while (stack.items.len > 0) {
        const top = &stack.items[stack.items.len - 1];
        const maybe_entry = top.iter.next(io) catch |err| switch (err) {
            error.Canceled => {
                io.recancel();
                return null;
            },
            else => null,
        };
        const entry = maybe_entry orelse {
            var done = stack.pop().?;
            if (done.owns_dir) done.dir.close(io);
            if (done.prefix.len > 0) gpa.free(done.prefix);
            continue;
        };

        if (entry.kind == .directory) {
            if (stack.items.len >= MAX_ROLLOUT_WALK_DEPTH) continue;
            var sub_dir = top.dir.openDir(io, entry.name, .{ .iterate = true }) catch |err| {
                if (err == error.Canceled) {
                    io.recancel();
                    return null;
                }
                continue;
            };
            var sub_dir_owned = true;
            errdefer if (sub_dir_owned) sub_dir.close(io);

            const sub_prefix = if (top.prefix.len == 0)
                try gpa.dupe(u8, entry.name)
            else
                try std.fmt.allocPrint(gpa, "{s}/{s}", .{ top.prefix, entry.name });
            errdefer gpa.free(sub_prefix);

            try stack.append(gpa, .{
                .dir = sub_dir,
                .owns_dir = true,
                .iter = sub_dir.iterate(),
                .prefix = sub_prefix,
            });
            sub_dir_owned = false;
            continue;
        }

        if (entry.kind != .file) continue;
        if (!std.mem.startsWith(u8, entry.name, "rollout-")) continue;
        if (!std.mem.endsWith(u8, entry.name, suffix)) continue;

        const relpath = if (top.prefix.len == 0)
            try gpa.dupe(u8, entry.name)
        else
            try std.fmt.allocPrint(gpa, "{s}/{s}", .{ top.prefix, entry.name });

        if (statRolloutFile(io, base_dir, relpath)) |st| {
            return .{
                .relpath = relpath,
                .stat = st,
                .used_fast_path = false,
            };
        }
        gpa.free(relpath);
    }

    return null;
}

fn isSafeRolloutRelpath(rel: []const u8, expected_suffix: []const u8) bool {
    if (rel.len == 0 or rel[0] == '/') return false;
    if (std.mem.indexOfScalar(u8, rel, 0) != null) return false;
    var it = std.mem.splitScalar(u8, rel, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".") or std.mem.eql(u8, comp, "..")) {
            return false;
        }
    }
    const base = std.fs.path.basename(rel);
    return std.mem.startsWith(u8, base, "rollout-") and std.mem.endsWith(u8, base, expected_suffix);
}

fn statRolloutFile(io: std.Io, base_dir: std.Io.Dir, relpath: []const u8) ?RolloutStat {
    const st = base_dir.statFile(io, relpath, .{ .follow_symlinks = false }) catch |err| {
        if (err == error.Canceled) io.recancel();
        return null;
    };
    if (st.kind != .file) return null;
    return .{
        .size = st.size,
        .mtime_ns = st.mtime.nanoseconds,
        .ino = st.inode,
    };
}

// ============================================================================
// Turn & Archive execution over transport/proc.zig
// ============================================================================

pub const TurnRequest = struct {
    program: []const u8 = "codex",
    workdir: []const u8,
    codex_home: []const u8,
    model: []const u8,
    /// Access policy for this invocation, resolved per turn and always passed explicitly
    /// on both fresh and resume turns (no default).
    access: Access,
    effort: ?Effort = null,
    /// Validated extra harness args (applied on opening turn only).
    harness_args: []const []const u8 = &.{},
    /// Retained native thread UUID for resume turns; `null` on opening turns.
    native_id: ?[]const u8 = null,
    /// Cached relative rollout path under `<codex_home>/sessions/` for fast `statFile` resume check.
    rollout_relpath: ?[]const u8 = null,
    /// Prompt sent via child stdin.
    prompt: []const u8,
    /// Optional inline JSON Schema string for structured output.
    output_schema: ?[]const u8 = null,
    /// When true, `runTurn` skips raw JSON syntax validation on the completed answer
    /// so `AgentHarness.runTurnTyped(T)` can decode directly with `Codec(T)` diagnostics.
    skip_raw_output_validation: bool = false,
    /// Directory where the private `0600` temporary schema file is created (defaults to `codex_home`).
    schema_dir: ?[]const u8 = null,
    /// Parent environment map filtered through the strict allowlist.
    parent_env: ?*const std.process.Environ.Map = null,
    /// Parent `PATH` used only to resolve `program` when it contains no `'/'`.
    parent_path: ?[]const u8 = null,
    /// Additional parent env keys forwarded (never overriding `CODEX_HOME` or `AGENT_CALLER`).
    pass_env: []const []const u8 = &.{},
    /// Optional Owned-PULL `EventStream`. When `null`, runs inline with zero queues/event allocs.
    events: ?*EventStream = null,
    deadline: ?std.Io.Timestamp = null,
    timeout_ms: ?u64 = null,
    graceful_signal: proc.Signal = .int,
    interrupt_grace_ms: u64 = DEFAULT_INTERRUPT_GRACE_MS,
    post_exit_drain_ms: u64 = DEFAULT_POST_EXIT_DRAIN_MS,
    canceled_drain_ms: u64 = DEFAULT_CANCELED_DRAIN_MS,
    max_event_bytes: usize = MAX_EVENT_BYTES,
    /// Optional fault-injection hooks forwarded to `transport/proc.zig` for testing.
    proc_faults: ?*const proc.FaultHooks = null,
};

pub const ProviderTurnResult = struct {
    arena: std.heap.ArenaAllocator,
    outcome: TurnOutcome,
    native_id: ?[]const u8 = null,
    rollout_relpath: ?[]const u8 = null,
    usage: ?Usage = null,
    accepted: bool = false,
    dispatched: bool = false,
    exec_confirmed: bool = false,
    stop_reason: ?proc.StopReason = null,
    term: ?proc.Term = null,

    pub fn deinit(self: *ProviderTurnResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Execute one Codex CLI turn (fresh or resume) over `transport/proc.zig`.
///
/// Guarantees:
/// - Rejects blank prompts, invalid `--output-schema`, bad `--harness-args`, missing resume rollouts,
///   and pre-launch cancellation BEFORE `fork`/`exec` (`exec_confirmed = false`, `dispatched = false`).
/// - Unlinks any temporary `0600` `--output-schema` file on every exit path.
/// - When `req.events == null`, folds inline on 1 thread with zero queues and zero event allocs.
/// - When `req.events != null`, decodes each JSONL line directly into an `EventEnvelope` arena
///   and pushes politely via `EventStream.push`.
/// - Classifies definite pre-exec `SpawnFailed` as `.failed`, completed invalid structured output as
///   `.invalid_output` (resumable), and all ambiguous post-exec failures as `.uncertain`.
pub fn runTurn(
    gpa: std.mem.Allocator,
    io: std.Io,
    req: TurnRequest,
) std.mem.Allocator.Error!ProviderTurnResult {
    var result: ProviderTurnResult = .{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .outcome = .{ .failed = .{ .reason = "" } },
    };
    errdefer result.deinit();
    const arena = result.arena.allocator();

    if (req.native_id) |nid| {
        result.native_id = try arena.dupe(u8, nid);
    }

    // 1. Pre-dispatch validation (definite pre-exec failures — never spawns Codex).
    if (std.mem.trim(u8, req.prompt, " \t\r\n").len == 0) {
        result.outcome = .{ .failed = .{ .reason = "prompt must not be blank" } };
        return result;
    }
    if (req.workdir.len == 0 or req.codex_home.len == 0 or req.model.len == 0) {
        result.outcome = .{ .failed = .{ .reason = "workdir, codex_home, and model must be non-empty" } };
        return result;
    }

    if (req.native_id) |nid| {
        if (!isValidThreadId(nid)) {
            result.outcome = .{ .failed = .{ .reason = "invalid Codex thread ID" } };
            return result;
        }
    }

    if (req.output_schema) |raw_schema| {
        validateOutputSchema(gpa, raw_schema) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                result.outcome = .{
                    .invalid_schema = .{ .reason = schemaErrorReason(err) },
                };
                return result;
            },
        };
    }

    if (req.native_id == null and req.harness_args.len > 0) {
        if (req.access != .full) {
            result.outcome = .{
                .failed = .{ .reason = "harness_args requires full access" },
            };
            return result;
        }
        var harness_err: []const u8 = "";
        checkNativeArgs(req.harness_args, arena, &harness_err) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ForbiddenHarnessArg => {
                result.outcome = .{
                    .failed = .{
                        .reason = if (harness_err.len > 0)
                            harness_err
                        else
                            "harness arg overrides a session-owned Codex setting",
                    },
                };
                return result;
            },
        };
    }

    // Pre-dispatch cooperative std.Io cancellation check.
    io.checkCancel() catch {
        io.recancel();
        result.stop_reason = .canceled;
        result.outcome = .{
            .failed = .{ .reason = "canceled before Codex exec dispatch" },
        };
        return result;
    };

    // Snapshot existing rollout before resume; missing rollout fails pre-dispatch without submitting prompt.
    var before_rollout: ?RolloutInfo = null;
    defer if (before_rollout) |*br| br.deinit(gpa);

    if (req.native_id) |nid| {
        before_rollout = try findRollout(gpa, io, req.codex_home, nid, req.rollout_relpath, false);
        io.checkCancel() catch {
            io.recancel();
            result.stop_reason = .canceled;
            result.outcome = .{
                .failed = .{ .reason = "canceled before Codex exec dispatch" },
            };
            return result;
        };
        if (before_rollout == null) {
            result.outcome = .{
                .failed = .{ .reason = "retained Codex exec rollout is missing; no prompt was submitted" },
            };
            return result;
        }
        result.rollout_relpath = try arena.dupe(u8, before_rollout.?.relpath);
    }

    // 2. Write temporary private 0600 schema file when `--output-schema` is requested.
    var temp_schema: ?TempSchemaFile = null;
    defer if (temp_schema) |*ts| ts.cleanup(io, gpa);

    if (req.output_schema) |raw_schema| {
        const schema_dir = req.schema_dir orelse req.codex_home;
        temp_schema = createTempSchemaFile(gpa, io, schema_dir, raw_schema) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => {
                io.recancel();
                result.stop_reason = .canceled;
                result.outcome = .{
                    .failed = .{ .reason = "canceled before Codex exec dispatch" },
                };
                return result;
            },
            else => {
                result.outcome = .{
                    .failed = .{ .reason = "failed to write private Codex output schema file" },
                };
                return result;
            },
        };
    }

    // 3. Build argv and strict allowlisted child env.
    var launch_arena = std.heap.ArenaAllocator.init(gpa);
    defer launch_arena.deinit();

    const resolved_program = try resolveProgramPath(launch_arena.allocator(), io, req.program);

    const argv = try buildTurnArgv(launch_arena.allocator(), .{
        .program = resolved_program,
        .workdir = req.workdir,
        .model = req.model,
        .access = req.access,
        .effort = req.effort,
        .schema_path = if (temp_schema) |*ts| ts.full_path else null,
        .harness_args = req.harness_args,
        .native_id = req.native_id,
    });

    var child_env = try buildChildEnv(gpa, req.parent_env, req.codex_home, req.pass_env);
    defer child_env.deinit();

    const parent_path: ?[]const u8 = req.parent_path orelse
        (if (req.parent_env) |pe| pe.get("PATH") else null);

    // 4. Supervise child process with comptime duck-typed line sink.
    var fold = Fold.init(gpa, req.native_id);
    defer fold.deinit();
    fold.max_event_bytes = req.max_event_bytes;

    var line_sink: CodexLineSink = .{
        .io = io,
        .fold = &fold,
        .events = req.events,
    };

    var spawn_failure: proc.SpawnFailure = .{ .stage = .unknown, .errno_code = 0 };
    var dispatched: bool = false;

    var proc_res = proc.run(gpa, io, .{
        .argv = argv,
        .cwd = req.workdir,
        .environ_map = &child_env,
        .parent_path = parent_path,
        .stdin_data = req.prompt,
        .max_event_bytes = req.max_event_bytes,
        .max_diagnostic_bytes = MAX_DIAGNOSTIC_BYTES,
        .deadline = req.deadline,
        .timeout_ms = req.timeout_ms,
        .graceful_signal = req.graceful_signal,
        .interrupt_grace_ms = req.interrupt_grace_ms,
        .post_exit_drain_ms = req.post_exit_drain_ms,
        .canceled_drain_ms = req.canceled_drain_ms,
        .spawn_failure = &spawn_failure,
        .dispatched = &dispatched,
        .faults = req.proc_faults,
    }, &line_sink) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SpawnFailed => {
            const reason = try formatSpawnFailure(arena, req.program, spawn_failure);
            result.outcome = .{ .failed = .{ .reason = reason } };
            return result;
        },
        error.InvalidArg => {
            result.outcome = .{ .failed = .{ .reason = "invalid process argument for Codex exec" } };
            return result;
        },
        error.UnsupportedPlatform => {
            result.outcome = .{ .failed = .{ .reason = "Codex exec process supervision requires Linux" } };
            return result;
        },
        error.SystemResources => {
            if (dispatched) {
                result.dispatched = true;
                result.accepted = fold.turn_started;
                if (fold.nativeId()) |nid| {
                    result.native_id = try arena.dupe(u8, nid);
                }
                const req_id = result.native_id orelse LOCAL_REQUEST_ID;
                result.outcome = .{
                    .uncertain = .{
                        .request_id = req_id,
                        .accepted = fold.turn_started,
                        .reason = "post-dispatch transport resource error supervising Codex exec",
                    },
                };
                return result;
            }
            result.outcome = .{ .failed = .{ .reason = "insufficient system resources to start Codex exec" } };
            return result;
        },
        error.Unexpected => {
            if (dispatched) {
                result.dispatched = true;
                result.accepted = fold.turn_started;
                if (fold.nativeId()) |nid| {
                    result.native_id = try arena.dupe(u8, nid);
                }
                const req_id = result.native_id orelse LOCAL_REQUEST_ID;
                result.outcome = .{
                    .uncertain = .{
                        .request_id = req_id,
                        .accepted = fold.turn_started,
                        .reason = "post-dispatch transport error supervising Codex exec",
                    },
                };
                return result;
            }
            result.outcome = .{ .failed = .{ .reason = "unexpected error starting Codex exec" } };
            return result;
        },
    };
    defer proc_res.deinit(gpa);

    result.dispatched = dispatched;
    result.exec_confirmed = proc_res.exec_confirmed;
    result.stop_reason = proc_res.stop_reason;
    result.term = proc_res.term;
    result.accepted = fold.turn_started;
    if (fold.nativeId()) |nid| {
        result.native_id = try arena.dupe(u8, nid);
    }

    // If proc.run stopped pre-fork due to cancellation, classify as definite pre-exec failure.
    if (!dispatched and !proc_res.exec_confirmed and proc_res.stop_reason == .canceled) {
        result.outcome = .{ .failed = .{ .reason = "canceled before Codex exec dispatch" } };
        return result;
    }

    // 5. Emit optional stderr diagnostic event onto EventStream when streaming.
    if (proc_res.stderr.len > 0) {
        if (req.events) |stream| {
            emitDiagnosticEvent(stream, io, proc_res.stderr);
        }
    }

    // 6. Conservative post-exec outcome classification.
    const clean_protocol = proc_res.exec_confirmed and
        proc_res.stop_reason == .exited and
        proc_res.term.isZeroExit() and
        !proc_res.has_partial_stdout_line and
        fold.isComplete();

    if (!clean_protocol) {
        const req_id = result.native_id orelse LOCAL_REQUEST_ID;
        const reason = try buildUncertainReason(arena, &fold, &proc_res);
        result.outcome = .{
            .uncertain = .{
                .request_id = req_id,
                .accepted = fold.turn_started,
                .reason = reason,
            },
        };
        return result;
    }

    // 7. Verify local rollout exists, is non-empty, and (on resume) mutated.
    // Cancel-protected so late cancellation after clean child exit never misclassifies a finished turn.
    const final_nid = fold.nativeId().?;
    const cached_rel = if (before_rollout) |*br| br.relpath else req.rollout_relpath;
    var after_rollout = blk: {
        const prev_cancel = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev_cancel);
        break :blk try findRollout(gpa, io, req.codex_home, final_nid, cached_rel, false);
    };
    defer if (after_rollout) |*ar| ar.deinit(gpa);

    const rollout_missing_or_empty = after_rollout == null or after_rollout.?.stat.size == 0;
    const rollout_unchanged = if (before_rollout) |br|
        if (after_rollout) |ar| !br.stat.isMutated(ar.stat) else true
    else
        false;

    if (rollout_missing_or_empty or rollout_unchanged) {
        const req_id = result.native_id orelse LOCAL_REQUEST_ID;
        result.outcome = .{
            .uncertain = .{
                .request_id = req_id,
                .accepted = true,
                .reason = if (rollout_unchanged and !rollout_missing_or_empty)
                    "Codex exec reported a completed turn without mutating the retained local rollout"
                else
                    "Codex exec reported a completed turn without a local retained rollout; check native arguments and configuration",
            },
        };
        return result;
    }

    result.rollout_relpath = try arena.dupe(u8, after_rollout.?.relpath);

    // 8. Finalize answer + usage and validate structured output when raw `--output-schema` was set.
    const answer_copy = try arena.dupe(u8, fold.answer.?);
    const usage = try fold.buildUsage(arena, req.model);
    result.usage = usage;

    if (req.output_schema != null and !req.skip_raw_output_validation) {
        validateStructuredOutput(gpa, answer_copy) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                result.outcome = .{
                    .invalid_output = .{
                        .output = answer_copy,
                        .reason = outputValidationReason(err),
                        .usage = usage,
                    },
                };
                return result;
            },
        };
    }

    result.outcome = .{
        .completed = .{
            .output = answer_copy,
            .usage = usage,
        },
    };
    return result;
}

const CodexLineSink = struct {
    io: std.Io,
    fold: *Fold,
    events: ?*EventStream,

    pub fn onLine(self: *CodexLineSink, line: []const u8) proc.LineError!void {
        if (self.events) |stream| {
            var ev_arena = std.heap.ArenaAllocator.init(stream.allocator());
            var arena_owned = true;
            defer if (arena_owned) ev_arena.deinit();

            const maybe_ev = self.fold.stepIntoEvent(ev_arena.allocator(), line) catch |err| switch (err) {
                error.OutOfMemory => {
                    // `decodeAndFold` failed before mutating `fold`; preserve authoritative state.
                    stream.recordDrop();
                    _ = self.fold.step(line) catch |ferr| switch (ferr) {
                        error.OutOfMemory => return error.OutOfMemory,
                        error.LineTooLong, error.ProtocolViolation => return error.ProtocolError,
                    };
                    self.fold.resetScratch();
                    return;
                },
                error.LineTooLong, error.ProtocolViolation => return error.ProtocolError,
            };

            const ev = maybe_ev orelse {
                // `decodeAndFold` already committed state; only `mapWireEvent` OOMed.
                stream.recordDrop();
                return;
            };

            const env: EventEnvelope = .{
                .arena = ev_arena.state,
                .event = ev,
            };
            arena_owned = false;
            stream.push(self.io, env);
            return;
        }

        _ = self.fold.step(line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LineTooLong, error.ProtocolViolation => return error.ProtocolError,
        };
        self.fold.resetScratch();
    }
};

fn emitDiagnosticEvent(stream: *EventStream, io: std.Io, stderr_bytes: []const u8) void {
    var ev_arena = std.heap.ArenaAllocator.init(stream.allocator());
    var arena_owned = true;
    defer if (arena_owned) ev_arena.deinit();

    const msg = sanitizeBoundUtf8(ev_arena.allocator(), stderr_bytes, MAX_DIAGNOSTIC_BYTES) catch {
        stream.recordDrop();
        return;
    };

    const env: EventEnvelope = .{
        .arena = ev_arena.state,
        .event = .{ .diagnostic = .{
            .severity = .warning,
            .message = msg,
            .native = .{ .provider = .codex, .kind = "codex.exec.diagnostic" },
        } },
    };
    arena_owned = false;
    stream.push(io, env);
}

// ============================================================================
// Close / Archive (`codex archive <thread_id>`)
// ============================================================================

pub const ArchiveRequest = struct {
    program: []const u8 = "codex",
    workdir: ?[]const u8 = null,
    codex_home: []const u8,
    native_id: ?[]const u8 = null,
    parent_env: ?*const std.process.Environ.Map = null,
    parent_path: ?[]const u8 = null,
    pass_env: []const []const u8 = &.{},
    deadline: ?std.Io.Timestamp = null,
    timeout_ms: ?u64 = DEFAULT_ARCHIVE_TIMEOUT_MS,
};

pub const ArchiveResult = struct {
    arena: std.heap.ArenaAllocator,
    release_confirmed: bool,
    skipped_no_native_id: bool = false,
    already_archived: bool = false,
    warning: ?[]const u8 = null,
    stop_reason: ?types.CloseStopReason = null,

    pub fn deinit(self: *ArchiveResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Release a Codex thread via `codex archive <thread_id>`.
/// - When `native_id == null`: skips archive and reports `release_confirmed = true`.
/// - When rollout already exists under `<codex_home>/archived_sessions/`: skips spawn and reports `release_confirmed = true`.
/// - Falls back to `codex_home` cwd if `workdir` was deleted.
pub fn archiveSession(
    gpa: std.mem.Allocator,
    io: std.Io,
    req: ArchiveRequest,
) std.mem.Allocator.Error!ArchiveResult {
    var result: ArchiveResult = .{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .release_confirmed = false,
    };
    errdefer result.deinit();
    const arena = result.arena.allocator();

    const nid = req.native_id orelse {
        result.release_confirmed = true;
        result.skipped_no_native_id = true;
        return result;
    };

    if (!isValidThreadId(nid)) {
        result.warning = try std.fmt.allocPrint(arena, "archive Codex session: invalid thread ID \"{s}\"", .{nid});
        return result;
    }

    // Already archived? Confirm release without re-invoking Codex.
    if (try findRollout(gpa, io, req.codex_home, nid, null, true)) |*existing| {
        var mut_existing = existing.*;
        mut_existing.deinit(gpa);
        result.release_confirmed = true;
        result.already_archived = true;
        return result;
    }

    var launch_arena = std.heap.ArenaAllocator.init(gpa);
    defer launch_arena.deinit();

    const resolved_program = try resolveProgramPath(launch_arena.allocator(), io, req.program);
    const argv = try buildArchiveArgv(launch_arena.allocator(), resolved_program, nid);

    var child_env = try buildChildEnv(gpa, req.parent_env, req.codex_home, req.pass_env);
    defer child_env.deinit();

    const parent_path: ?[]const u8 = req.parent_path orelse
        (if (req.parent_env) |pe| pe.get("PATH") else null);

    // Choose safe cwd: prefer workdir if it still exists, else fall back to codex_home, else inherit.
    const safe_cwd: ?[]const u8 = blk: {
        if (req.workdir) |wd| {
            if (wd.len > 0 and isExistingDir(io, wd)) break :blk wd;
        }
        if (req.codex_home.len > 0 and isExistingDir(io, req.codex_home)) break :blk req.codex_home;
        break :blk null;
    };

    var spawn_failure: proc.SpawnFailure = .{ .stage = .unknown, .errno_code = 0 };
    var proc_res = proc.run(gpa, io, .{
        .argv = argv,
        .cwd = safe_cwd,
        .environ_map = &child_env,
        .parent_path = parent_path,
        .max_stdout_capture_bytes = MAX_DIAGNOSTIC_BYTES,
        .max_diagnostic_bytes = MAX_DIAGNOSTIC_BYTES,
        .deadline = req.deadline,
        .timeout_ms = req.timeout_ms,
        .spawn_failure = &spawn_failure,
    }, {}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SpawnFailed => {
            const detail = try formatSpawnFailure(arena, req.program, spawn_failure);
            result.warning = try std.fmt.allocPrint(arena, "archive Codex session {s}: {s}", .{ nid, detail });
            return result;
        },
        else => {
            result.warning = try std.fmt.allocPrint(arena, "archive Codex session {s}: {s}", .{ nid, @errorName(err) });
            return result;
        },
    };
    defer proc_res.deinit(gpa);

    if (proc_res.stop_reason == .exited and proc_res.term.isZeroExit()) {
        result.release_confirmed = true;
        return result;
    }

    // Even if archive exited non-zero, confirm release if rollout already moved into archived_sessions/.
    if (proc_res.stop_reason != .canceled) {
        if (try findRollout(gpa, io, req.codex_home, nid, null, true)) |*after| {
            var mut_after = after.*;
            mut_after.deinit(gpa);
            result.release_confirmed = true;
            return result;
        }
    }

    result.stop_reason = switch (proc_res.stop_reason) {
        .timeout => .timed_out,
        .canceled => .canceled,
        else => null,
    };

    const detail = try formatArchiveFailure(arena, nid, &proc_res);
    result.warning = detail;
    return result;
}

// ============================================================================
// Stateful CodexCli harness backing `AgentHarness.codex_exec`
// ============================================================================

pub const CodexCliOptions = struct {
    program: []const u8 = "codex",
    workdir: []const u8,
    codex_home: []const u8,
    model: []const u8,
    effort: ?Effort = null,
    harness_args: []const []const u8 = &.{},
    thread_id: ?[]const u8 = null,
    rollout_relpath: ?[]const u8 = null,
    schema_dir: ?[]const u8 = null,
    parent_env: ?*const std.process.Environ.Map = null,
    parent_path: ?[]const u8 = null,
    pass_env: []const []const u8 = &.{},
    graceful_signal: proc.Signal = .int,
    interrupt_grace_ms: u64 = DEFAULT_INTERRUPT_GRACE_MS,
    post_exit_drain_ms: u64 = DEFAULT_POST_EXIT_DRAIN_MS,
    canceled_drain_ms: u64 = DEFAULT_CANCELED_DRAIN_MS,
    max_event_bytes: usize = MAX_EVENT_BYTES,
    proc_faults: ?*const proc.FaultHooks = null,
};

pub const CodexCli = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    program: []const u8,
    workdir: []const u8,
    codex_home: []const u8,
    model: []const u8,
    effort: ?Effort = null,
    harness_args: []const []const u8 = &.{},
    schema_dir: ?[]const u8 = null,
    parent_env: ?*const std.process.Environ.Map = null,
    parent_path: ?[]const u8 = null,
    pass_env: []const []const u8 = &.{},
    graceful_signal: proc.Signal = .int,
    interrupt_grace_ms: u64 = DEFAULT_INTERRUPT_GRACE_MS,
    post_exit_drain_ms: u64 = DEFAULT_POST_EXIT_DRAIN_MS,
    canceled_drain_ms: u64 = DEFAULT_CANCELED_DRAIN_MS,
    max_event_bytes: usize = MAX_EVENT_BYTES,
    proc_faults: ?*const proc.FaultHooks = null,
    thread_id: ?[]u8 = null,
    rollout_relpath: ?[]u8 = null,
    /// Sticky once any turn dispatches a subprocess (needed for Bug #1 on `close()` when `thread_id == null`).
    dispatch_attempted: bool = false,

    pub fn init(gpa: std.mem.Allocator, opts: CodexCliOptions) std.mem.Allocator.Error!CodexCli {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const alloc = arena.allocator();

        const owned_tid: ?[]u8 = if (opts.thread_id) |tid| try gpa.dupe(u8, tid) else null;
        errdefer if (owned_tid) |t| gpa.free(t);

        const owned_rel: ?[]u8 = if (opts.rollout_relpath) |rp| try gpa.dupe(u8, rp) else null;
        errdefer if (owned_rel) |r| gpa.free(r);

        const owned_program = try alloc.dupe(u8, opts.program);
        const owned_workdir = try alloc.dupe(u8, opts.workdir);
        const owned_codex_home = try alloc.dupe(u8, opts.codex_home);
        const owned_model = try alloc.dupe(u8, opts.model);
        const owned_harness_args = try dupeStringSlice(alloc, opts.harness_args);
        const owned_schema_dir = if (opts.schema_dir) |sd| try alloc.dupe(u8, sd) else null;
        const owned_parent_path = if (opts.parent_path) |pp| try alloc.dupe(u8, pp) else null;
        const owned_pass_env = try dupeStringSlice(alloc, opts.pass_env);

        return .{
            .gpa = gpa,
            .arena = arena,
            .program = owned_program,
            .workdir = owned_workdir,
            .codex_home = owned_codex_home,
            .model = owned_model,
            .effort = opts.effort,
            .harness_args = owned_harness_args,
            .schema_dir = owned_schema_dir,
            .parent_env = opts.parent_env,
            .parent_path = owned_parent_path,
            .pass_env = owned_pass_env,
            .graceful_signal = opts.graceful_signal,
            .interrupt_grace_ms = opts.interrupt_grace_ms,
            .post_exit_drain_ms = opts.post_exit_drain_ms,
            .canceled_drain_ms = opts.canceled_drain_ms,
            .max_event_bytes = opts.max_event_bytes,
            .proc_faults = opts.proc_faults,
            .thread_id = owned_tid,
            .rollout_relpath = owned_rel,
        };
    }

    pub fn deinit(self: *CodexCli) void {
        if (self.thread_id) |t| self.gpa.free(t);
        if (self.rollout_relpath) |r| self.gpa.free(r);
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn capabilities(_: *const CodexCli) types.Capabilities {
        return .{
            .resume_session = true,
            .fork = false,
            .steer = false,
            .output_schema = true,
        };
    }

    pub fn continuation(self: *const CodexCli) types.Continuation {
        return .{
            .codex_exec = .{
                .codex_home = self.codex_home,
                .thread_id = self.thread_id,
                .rollout_relpath = self.rollout_relpath,
            },
        };
    }

    pub fn updateContinuation(
        self: *CodexCli,
        new_thread_id: ?[]const u8,
        new_rollout_relpath: ?[]const u8,
        dispatched: bool,
    ) std.mem.Allocator.Error!void {
        if (dispatched) {
            self.dispatch_attempted = true;
            self.harness_args = &.{};
        }
        if (new_thread_id) |tid| {
            const need_update = if (self.thread_id) |cur| !std.mem.eql(u8, cur, tid) else true;
            if (need_update) {
                const copy = try self.gpa.dupe(u8, tid);
                if (self.thread_id) |old| self.gpa.free(old);
                self.thread_id = copy;
            }
            self.harness_args = &.{};
        }
        if (new_rollout_relpath) |rp| {
            const need_update = if (self.rollout_relpath) |cur| !std.mem.eql(u8, cur, rp) else true;
            if (need_update) {
                const copy = try self.gpa.dupe(u8, rp);
                if (self.rollout_relpath) |old| self.gpa.free(old);
                self.rollout_relpath = copy;
            }
        }
    }
};

fn dupeStringSlice(alloc: std.mem.Allocator, src: []const []const u8) std.mem.Allocator.Error![]const []const u8 {
    if (src.len == 0) return &.{};
    const out = try alloc.alloc([]const u8, src.len);
    for (src, 0..) |s, i| {
        out[i] = try alloc.dupe(u8, s);
    }
    return out;
}

// ============================================================================
// Internal helpers
// ============================================================================

const TempSchemaFile = struct {
    dir_path: []u8,
    file_name: []u8,
    full_path: []u8,

    fn cleanup(self: *TempSchemaFile, io: std.Io, gpa: std.mem.Allocator) void {
        const prev_cancel = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(prev_cancel);
        if (std.Io.Dir.cwd().openDir(io, self.dir_path, .{})) |d| {
            var dir = d;
            defer dir.close(io);
            dir.deleteFile(io, self.file_name) catch {};
        } else |_| {}
        gpa.free(self.dir_path);
        gpa.free(self.file_name);
        gpa.free(self.full_path);
        self.* = undefined;
    }
};

fn createTempSchemaFile(
    gpa: std.mem.Allocator,
    io: std.Io,
    dir_path: []const u8,
    raw_schema: []const u8,
) !TempSchemaFile {
    try std.Io.Dir.cwd().createDirPath(io, dir_path);
    var dir = try std.Io.Dir.cwd().openDir(io, dir_path, .{});
    defer dir.close(io);

    var rand_bytes: [8]u8 = undefined;
    io.random(&rand_bytes);
    const hex = std.fmt.bytesToHex(rand_bytes, .lower);
    const file_name = try std.fmt.allocPrint(gpa, "schema-{s}.json", .{hex});
    errdefer gpa.free(file_name);

    const dir_copy = try gpa.dupe(u8, dir_path);
    errdefer gpa.free(dir_copy);

    const full_path = try std.fs.path.join(gpa, &.{ dir_path, file_name });
    errdefer gpa.free(full_path);

    const f = try dir.createFile(io, file_name, .{
        .exclusive = true,
        .permissions = .fromMode(0o600),
    });
    errdefer dir.deleteFile(io, file_name) catch {};
    {
        defer f.close(io);
        try f.writeStreamingAll(io, raw_schema);
    }

    return .{
        .dir_path = dir_copy,
        .file_name = file_name,
        .full_path = full_path,
    };
}

fn resolveProgramPath(
    arena: std.mem.Allocator,
    io: std.Io,
    program: []const u8,
) std.mem.Allocator.Error![]const u8 {
    if (std.mem.indexOfScalar(u8, program, '/') != null and !std.fs.path.isAbsolute(program)) {
        var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
        if (std.process.currentPath(io, &cwd_buf)) |n| {
            return std.fs.path.join(arena, &.{ cwd_buf[0..n], program });
        } else |_| {}
    }
    return arena.dupe(u8, program);
}

fn isExistingDir(io: std.Io, path: []const u8) bool {
    var d = std.Io.Dir.cwd().openDir(io, path, .{}) catch return false;
    d.close(io);
    return true;
}

pub fn formatRfc3339Utc(io: std.Io, buf: *[20]u8) []const u8 {
    const now = std.Io.Clock.real.now(io);
    const secs_i: i64 = @intCast(@divFloor(now.nanoseconds, std.time.ns_per_s));
    const secs: u64 = if (secs_i < 0) 0 else @intCast(secs_i);
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const ed = es.getEpochDay();
    const yd = ed.calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.bufPrint(buf, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year,
        md.month.numeric(),
        md.day_index + 1,
        ds.getHoursIntoDay(),
        ds.getMinutesIntoHour(),
        ds.getSecondsIntoMinute(),
    }) catch unreachable;
}

fn formatSpawnFailure(
    arena: std.mem.Allocator,
    program: []const u8,
    sf: proc.SpawnFailure,
) std.mem.Allocator.Error![]const u8 {
    if (sf.isNotFound()) {
        return std.fmt.allocPrint(arena, "start Codex exec ({s}): executable not found (ENOENT)", .{program});
    }
    if (sf.isAccessDenied()) {
        return std.fmt.allocPrint(arena, "start Codex exec ({s}): permission denied (errno {d})", .{ program, sf.errno_code });
    }
    return std.fmt.allocPrint(
        arena,
        "start Codex exec ({s}): {s} failed (errno {d})",
        .{ program, @tagName(sf.stage), sf.errno_code },
    );
}

fn formatTerm(arena: std.mem.Allocator, term: proc.Term) std.mem.Allocator.Error![]const u8 {
    return switch (term) {
        .exited => |code| std.fmt.allocPrint(arena, "exit status {d}", .{code}),
        .signal => |sig| switch (sig) {
            1 => "signal: hangup",
            2 => "signal: interrupt",
            9 => "signal: killed",
            13 => "signal: broken pipe",
            15 => "signal: terminated",
            else => std.fmt.allocPrint(arena, "signal: {d}", .{sig}),
        },
        .unknown => |raw| std.fmt.allocPrint(arena, "unknown status {d}", .{raw}),
    };
}

fn buildUncertainReason(
    arena: std.mem.Allocator,
    fold: *const Fold,
    proc_res: *const proc.RunResult,
) std.mem.Allocator.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(arena);

    if (fold.protocol_error) |pe| {
        try parts.append(arena, pe);
    }
    if (proc_res.has_partial_stdout_line) {
        try parts.append(arena, "Codex exec stdout ended with a partial JSONL event");
    }

    switch (proc_res.stop_reason) {
        .exited => {},
        .canceled => try parts.append(arena, "context canceled"),
        .timeout => try parts.append(arena, "turn timed out"),
        .stdout_line_too_long => try parts.append(arena, "oversized Codex exec JSONL event"),
        .protocol_error => {},
    }

    if (!proc_res.term.isZeroExit()) {
        const term_str = try formatTerm(arena, proc_res.term);
        try parts.append(arena, term_str);
    }

    if (!fold.completed) {
        if (fold.diagnostic_failure) |df| {
            try parts.append(arena, try arena.dupe(u8, df));
        }
    }

    const stderr_trimmed = std.mem.trim(u8, proc_res.stderr, " \t\r\n");
    if (stderr_trimmed.len > 0) {
        try parts.append(arena, try sanitizeBoundUtf8(arena, stderr_trimmed, MAX_REASON_BYTES));
    }

    if (parts.items.len == 0) {
        return "Codex exec protocol: did not return a complete JSONL answer and retained session";
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(arena);
    try out.appendSlice(arena, "Codex exec protocol: ");
    for (parts.items, 0..) |part, idx| {
        if (idx > 0) try out.appendSlice(arena, "; ");
        try out.appendSlice(arena, part);
    }
    return try sanitizeBoundUtf8(arena, out.items, MAX_REASON_BYTES);
}

fn formatArchiveFailure(
    arena: std.mem.Allocator,
    nid: []const u8,
    proc_res: *const proc.RunResult,
) std.mem.Allocator.Error![]const u8 {
    const status_str: []const u8 = switch (proc_res.stop_reason) {
        .timeout => "timed out",
        .canceled => "canceled",
        else => try formatTerm(arena, proc_res.term),
    };
    const out_trim = std.mem.trim(u8, proc_res.stdout, " \t\r\n");
    const err_trim = std.mem.trim(u8, proc_res.stderr, " \t\r\n");

    const raw = if (out_trim.len > 0 and err_trim.len > 0)
        try std.fmt.allocPrint(arena, "archive Codex session {s}: {s}: {s}; {s}", .{ nid, status_str, out_trim, err_trim })
    else if (err_trim.len > 0)
        try std.fmt.allocPrint(arena, "archive Codex session {s}: {s}: {s}", .{ nid, status_str, err_trim })
    else if (out_trim.len > 0)
        try std.fmt.allocPrint(arena, "archive Codex session {s}: {s}: {s}", .{ nid, status_str, out_trim })
    else
        try std.fmt.allocPrint(arena, "archive Codex session {s}: {s}", .{ nid, status_str });
    return try sanitizeBoundUtf8(arena, raw, MAX_REASON_BYTES);
}

/// Lossy-UTF-8-sanitizes `bytes` (replacing invalid/truncated sequences with U+FFFD)
/// and bounds the result to at most `max_bytes` on a UTF-8 codepoint boundary.
pub fn sanitizeBoundUtf8(
    alloc: std.mem.Allocator,
    bytes: []const u8,
    max_bytes: usize,
) std.mem.Allocator.Error![]u8 {
    if (max_bytes == 0) return try alloc.alloc(u8, 0);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);

    const ellipsis = "...";
    var truncated = false;
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        var piece: []const u8 = undefined;
        if (b < 0x80) {
            piece = bytes[i .. i + 1];
            i += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch 0;
            if (seq_len > 0 and i + seq_len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + seq_len])) {
                piece = bytes[i .. i + seq_len];
                i += seq_len;
            } else {
                piece = "\u{FFFD}";
                i += 1;
            }
        }
        if (out.items.len + piece.len > max_bytes) {
            truncated = true;
            break;
        }
        try out.appendSlice(alloc, piece);
    }

    if (truncated and max_bytes >= ellipsis.len) {
        while (out.items.len + ellipsis.len > max_bytes) {
            var cut = out.items.len - 1;
            while (cut > 0 and (out.items[cut] & 0xC0) == 0x80) {
                cut -= 1;
            }
            out.items.len = cut;
        }
        try out.appendSlice(alloc, ellipsis);
    }

    return try out.toOwnedSlice(alloc);
}
