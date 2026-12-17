//! Codex CLI provider route (`codex exec --json` and `codex archive`).
//!
//! Pure Zig 0.17.1, zero-libc on Linux. Implements:
//! - Exact Codex CLI argv generation for fresh, plain-resume, access-override-resume, and archive invocations.
//! - Strict allowlisted child environment isolation (dropping unrelated secrets, pinning `CODEX_HOME` and `AGENT_CALLER=codex`).
//! - One shared bounded `std.json.Value` parser (`.duplicate_field_behavior = .@"error"`) for JSONL events, `--output-schema`, and structured answers.
//! - Pure protocol `Fold` state machine + `LineFramer` over borrowed slices with per-line scratch arena reset and saturating `Usage.models` accounting.
//! - Recursive rollout discovery under `<codex_home>/sessions/` (and `archived_sessions/`) with cached `rollout_relpath` fast `statx` check and `(size, mtime, ino)` mutation verification.
//! - Conservative post-exec `.uncertain` classification vs definite pre-exec `.failed` / `.invalid_schema` and resumable `.invalid_output`.

const std = @import("std");
const builtin = @import("builtin");
const codec = @import("codec");
const types = @import("../types.zig");
const config = @import("../config.zig");
const proc = @import("../transport/proc.zig");

pub const Access = types.Access;
pub const Effort = types.Effort;
pub const NativeId = types.NativeId;
pub const Usage = types.Usage;
pub const ModelUsage = types.ModelUsage;
pub const Tokens = types.Tokens;
pub const CacheTokens = types.CacheTokens;
pub const Event = types.Event;
pub const EventObserver = types.EventObserver;
pub const ObserverError = types.ObserverError;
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
/// Used for wire JSONL lines, inline `--output-schema`, and structured answer validation.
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

/// Post-turn validation for structured answers when `--output-schema` was set:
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
// Codex CLI argv builder, harness-arg validation, and env isolation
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
    /// Access policy for this invocation. Always set on fresh turns;
    /// omitted (`null`) on plain `--resume` unless an explicit `--access` override is supplied.
    access: ?Access = null,
    effort: ?Effort = null,
    schema_path: ?[]const u8 = null,
    /// Validated extra args; emitted ONLY on opening turns (`native_id == null`).
    harness_args: []const []const u8 = &.{},
    /// Retained native thread UUID on resume turns; `null` on opening turns.
    native_id: ?NativeId = null,
};

/// Build the exact Codex CLI argument vector for a turn into `arena`.
/// Verified against `SPRINT-0019.md` §3.6 and `codex_exec.rs:170-212`:
///   Fresh:  `codex exec --skip-git-repo-check -C <workdir> [--sandbox <mode>] --json --model <model> [-c approval_policy=never] [-c model_reasoning_effort="<effort>"] [--output-schema <path>] <harness_args...> -- -`
///   Resume: `codex exec --skip-git-repo-check -C <workdir> [--sandbox <mode>] --json --model <model> [-c approval_policy=never] [-c model_reasoning_effort="<effort>"] [--output-schema <path>] resume -- <thread_id> -`
pub fn buildTurnArgv(arena: std.mem.Allocator, spec: TurnArgvSpec) std.mem.Allocator.Error![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    errdefer list.deinit(arena);

    try list.appendSlice(arena, &.{
        try arena.dupe(u8, spec.program),
        "exec",
        "--skip-git-repo-check",
        "-C",
        try arena.dupe(u8, spec.workdir),
    });

    if (spec.access) |acc| {
        try list.appendSlice(arena, &.{
            "--sandbox",
            sandboxMode(acc),
        });
    }

    try list.appendSlice(arena, &.{
        "--json",
        "--model",
        try arena.dupe(u8, spec.model),
    });

    if (spec.access != null) {
        try list.appendSlice(arena, &.{
            "-c",
            "approval_policy=never",
        });
    }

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
            try arena.dupe(u8, &nid),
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
    native_id: NativeId,
) std.mem.Allocator.Error![]const []const u8 {
    const out = try arena.alloc([]const u8, 3);
    out[0] = try arena.dupe(u8, program);
    out[1] = "archive";
    out[2] = try arena.dupe(u8, &native_id);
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
// Pure protocol Fold state machine & reusable LineFramer
// ============================================================================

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
/// Parses each line using one bounded `std.json.Value` parser into a reusable
/// per-line scratch arena (reset after each line with a 64 KiB retain cap).
pub const Fold = struct {
    gpa: std.mem.Allocator,
    scratch: std.heap.ArenaAllocator,
    expected_native_id: ?NativeId = null,
    native_id: ?NativeId = null,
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

    pub fn init(gpa: std.mem.Allocator, expected_native_id: ?NativeId) Fold {
        return .{
            .gpa = gpa,
            .scratch = std.heap.ArenaAllocator.init(gpa),
            .expected_native_id = expected_native_id,
            .native_id = expected_native_id,
        };
    }

    pub fn deinit(self: *Fold) void {
        if (self.answer) |a| self.gpa.free(a);
        if (self.diagnostic_failure) |d| self.gpa.free(d);
        self.scratch.deinit();
        self.* = undefined;
    }

    /// Shrinks/resets the per-line scratch arena to at most 64 KiB.
    /// Call right after consuming the borrowed `StepResult.kind` from `step()`.
    pub fn resetScratch(self: *Fold) void {
        _ = self.scratch.reset(.{ .retain_with_limit = SCRATCH_RETAIN_LIMIT_BYTES });
    }

    /// Fold one complete JSONL line (excluding trailing `\n`).
    /// The returned `StepResult.kind` is borrowed from `line` or `self.scratch`
    /// and remains valid until the next `step()`, `resetScratch()`, or `deinit()`.
    pub fn step(self: *Fold, line: []const u8) FoldStepError!StepResult {
        self.resetScratch();

        if (line.len > self.max_event_bytes) {
            self.setProtocolError("oversized Codex exec JSONL event");
            return error.LineTooLong;
        }

        const val = parseBoundedJsonValue(self.scratch.allocator(), line, self.max_event_bytes) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => {
                self.setProtocolError("oversized Codex exec JSONL event");
                return error.LineTooLong;
            },
            error.InvalidUtf8, error.DuplicateField, error.InvalidJson => {
                self.setProtocolError("Codex exec stdout contained a non-protocol line");
                return error.ProtocolViolation;
            },
        };

        if (val != .object) {
            self.setProtocolError("Codex exec stdout contained a non-protocol line");
            return error.ProtocolViolation;
        }
        const obj = val.object;

        const kind_val = obj.get("type") orelse {
            self.setProtocolError("Codex exec stdout contained a non-protocol line");
            return error.ProtocolViolation;
        };
        if (kind_val != .string or kind_val.string.len == 0) {
            self.setProtocolError("Codex exec stdout contained a non-protocol line");
            return error.ProtocolViolation;
        }
        const kind = kind_val.string;

        var identity_captured = false;

        if (std.mem.eql(u8, kind, "thread.started")) {
            if (self.thread_started) {
                self.setProtocolError("Codex exec returned an unexpected thread identity");
                return error.ProtocolViolation;
            }
            const tid_val = obj.get("thread_id") orelse {
                self.setProtocolError("Codex exec returned an unexpected thread identity");
                return error.ProtocolViolation;
            };
            if (tid_val != .string) {
                self.setProtocolError("Codex exec returned an unexpected thread identity");
                return error.ProtocolViolation;
            }
            const parsed_id = types.parseNativeId(tid_val.string) orelse {
                self.setProtocolError("Codex exec returned an unexpected thread identity");
                return error.ProtocolViolation;
            };
            if (self.expected_native_id) |expected| {
                if (!std.mem.eql(u8, &expected, &parsed_id)) {
                    self.setProtocolError("Codex exec returned an unexpected thread identity");
                    return error.ProtocolViolation;
                }
            }
            self.native_id = parsed_id;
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
            if (obj.get("item")) |item_val| {
                if (item_val == .object) {
                    const item_obj = item_val.object;
                    const item_type = item_obj.get("type");
                    const item_text = item_obj.get("text");
                    if (item_type != null and item_type.? == .string and
                        std.mem.eql(u8, item_type.?.string, "agent_message") and
                        item_text != null and item_text.? == .string)
                    {
                        const copy = try self.gpa.dupe(u8, item_text.?.string);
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
            if (obj.get("usage")) |usage_val| {
                if (usage_val == .object) {
                    const u_obj = usage_val.object;
                    const input_tokens = extractJsonU64(u_obj, "input_tokens");
                    const cached_input_tokens = extractJsonU64(u_obj, "cached_input_tokens");
                    const cache_write_input_tokens = extractJsonU64(u_obj, "cache_write_input_tokens");
                    const output_tokens = extractJsonU64(u_obj, "output_tokens");
                    const reasoning_output_tokens = extractJsonU64(u_obj, "reasoning_output_tokens");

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
                        .cost_usd = extractJsonOptionalF64(u_obj, "cost_usd"),
                    };
                } else {
                    self.model_usage = .{};
                }
            } else {
                self.model_usage = .{};
            }
        } else if (std.mem.eql(u8, kind, "turn.failed")) {
            // Diagnostic only: do NOT abort; a later turn.completed can still succeed.
            if (obj.get("error")) |err_val| {
                if (err_val == .object) {
                    if (err_val.object.get("message")) |msg_val| {
                        if (msg_val == .string and msg_val.string.len > 0) {
                            try self.setDiagnosticFailure(msg_val.string);
                        }
                    }
                }
            }
        } else if (std.mem.eql(u8, kind, "error")) {
            // Diagnostic only: do NOT abort; a later turn.completed can still succeed.
            if (obj.get("message")) |msg_val| {
                if (msg_val == .string and msg_val.string.len > 0) {
                    try self.setDiagnosticFailure(msg_val.string);
                }
            }
        }
        // Unknown valid JSON event types with non-empty string "type" are accepted verbatim.

        return .{
            .kind = kind,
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

fn extractJsonU64(obj: std.json.ObjectMap, key: []const u8) u64 {
    const val = obj.get(key) orelse return 0;
    return switch (val) {
        .integer => |i| if (i <= 0) 0 else @intCast(i),
        .float => |f| blk: {
            if (!std.math.isFinite(f) or f <= 0.0) break :blk 0;
            // 2^64 as f64 is exact; anything >= 2^64 saturates to maxInt(u64).
            const two_to_64: f64 = 18446744073709551616.0;
            if (f >= two_to_64) break :blk std.math.maxInt(u64);
            break :blk @intFromFloat(f);
        },
        .number_string => |s| std.fmt.parseInt(u64, s, 10) catch 0,
        else => 0,
    };
}

fn extractJsonOptionalF64(obj: std.json.ObjectMap, key: []const u8) ?f64 {
    const val = obj.get(key) orelse return null;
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
                    // Fast path: full line already contiguous inside `chunk` — zero copy!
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
// Rollout discovery, cached relpath statx fast path, and mutation verification
// ============================================================================

pub const RolloutStat = struct {
    size: u64,
    mtime_sec: i64,
    mtime_nsec: u32,
    ino: u64,

    pub fn eql(a: RolloutStat, b: RolloutStat) bool {
        return a.size == b.size and
            a.mtime_sec == b.mtime_sec and
            a.mtime_nsec == b.mtime_nsec and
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
    /// True when resolved via the O(1) cached-relpath `statx` fast path without walking.
    used_fast_path: bool = false,

    pub fn deinit(self: *RolloutInfo, gpa: std.mem.Allocator) void {
        gpa.free(self.relpath);
        self.* = undefined;
    }
};

/// Discover the rollout file for `native_id` under `<codex_home>/sessions/`
/// (or `<codex_home>/archived_sessions/` when `archived == true`).
///
/// When `!archived` and `cached_relpath != null`, performs a single `linux.statx`
/// probe against `cached_relpath` first, falling back to a recursive directory walk
/// if the file moved or was absent at the cached path.
pub fn findRollout(
    gpa: std.mem.Allocator,
    io: std.Io,
    codex_home: []const u8,
    native_id: NativeId,
    cached_relpath: ?[]const u8,
    archived: bool,
) std.mem.Allocator.Error!?RolloutInfo {
    const subdir = if (archived) "archived_sessions" else "sessions";
    const base_path = try std.fs.path.join(gpa, &.{ codex_home, subdir });
    defer gpa.free(base_path);

    var base_dir = std.Io.Dir.cwd().openDir(io, base_path, .{ .iterate = true }) catch return null;
    defer base_dir.close(io);

    var suffix_buf: [1 + @sizeOf(NativeId) + 6]u8 = undefined;
    const suffix = std.fmt.bufPrint(&suffix_buf, "-{s}.jsonl", .{&native_id}) catch unreachable;

    // Fast path: single statx check on cached `rollout_relpath` (non-archived only).
    if (!archived) {
        if (cached_relpath) |rel| {
            if (isSafeRolloutRelpath(rel, suffix)) {
                if (statxRolloutFile(base_dir.handle, rel)) |st| {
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
    // Zig 0.17.1 `Dir.Walker.deinit()` frees stack storage without closing open nested
    // directory descriptors on early return, so we manage the open dir stack explicitly.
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
            error.Canceled => return null,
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
            var sub_dir = top.dir.openDir(io, entry.name, .{ .iterate = true }) catch continue;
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

        if (statxRolloutFile(base_dir.handle, relpath)) |st| {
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

fn statxRolloutFile(dir_fd: proc.fd_t, relpath: []const u8) ?RolloutStat {
    if (builtin.os.tag != .linux) return null;
    if (relpath.len == 0 or relpath.len >= std.fs.max_path_bytes) return null;
    if (std.mem.indexOfScalar(u8, relpath, 0) != null) return null;

    const linux = std.os.linux;
    var path_buf: [std.fs.max_path_bytes]u8 = undefined;
    @memcpy(path_buf[0..relpath.len], relpath);
    path_buf[relpath.len] = 0;
    const path_z: [*:0]const u8 = @ptrCast(path_buf[0..relpath.len :0]);

    var stx: linux.Statx = std.mem.zeroes(linux.Statx);
    const rc = linux.statx(
        dir_fd,
        path_z,
        linux.AT.SYMLINK_NOFOLLOW,
        .{ .TYPE = true, .SIZE = true, .MTIME = true, .INO = true },
        &stx,
    );
    if (linux.errno(rc) != .SUCCESS) return null;
    if ((stx.mode & linux.S.IFMT) != linux.S.IFREG) return null;

    return .{
        .size = stx.size,
        .mtime_sec = stx.mtime.sec,
        .mtime_nsec = stx.mtime.nsec,
        .ino = stx.ino,
    };
}

// ============================================================================
// Turn & Archive execution over transport/proc.zig
// ============================================================================

pub const IdentityError = error{
    CheckpointFailed,
    OutOfMemory,
};

/// Synchronous identity capture callback invoked immediately upon `thread.started`,
/// BEFORE the `thread.started` event is forwarded to `EventObserver`.
pub const IdentityCallback = struct {
    context: *anyopaque,
    onIdentity: *const fn (ctx: *anyopaque, native_id: NativeId) IdentityError!void,
};

pub const TurnRequest = struct {
    program: []const u8 = "codex",
    workdir: []const u8,
    codex_home: []const u8,
    model: []const u8,
    /// Access policy for this invocation. Always set on fresh turns;
    /// omit (`null`) on plain `--resume` unless an explicit `--access` override is supplied.
    access: ?Access = null,
    effort: ?Effort = null,
    /// Validated extra harness args (applied on opening turn only).
    harness_args: []const []const u8 = &.{},
    /// Retained native thread UUID for resume turns; `null` on opening turns.
    native_id: ?NativeId = null,
    /// Cached relative rollout path under `<codex_home>/sessions/` for fast `statx` resume check.
    rollout_relpath: ?[]const u8 = null,
    /// Prompt sent via child stdin.
    prompt: []const u8,
    /// Optional inline JSON Schema string for structured output.
    output_schema: ?[]const u8 = null,
    /// Directory where the private `0600` temporary schema file is created (defaults to `codex_home`).
    schema_dir: ?[]const u8 = null,
    /// Parent environment map filtered through the strict allowlist.
    parent_env: ?*const std.process.Environ.Map = null,
    /// Parent `PATH` used only to resolve `program` when it contains no `'/'`.
    parent_path: ?[]const u8 = null,
    /// Additional parent env keys forwarded (never overriding `CODEX_HOME` or `AGENT_CALLER`).
    pass_env: []const []const u8 = &.{},
    turn_number: u64 = 1,
    initial_seq: u64 = 1,
    on_identity: ?IdentityCallback = null,
    observer: ?EventObserver = null,
    deadline: ?std.Io.Timestamp = null,
    timeout_ms: ?u64 = null,
    wake_fd: ?proc.fd_t = null,
    stdin_eof_fd: ?proc.fd_t = null,
    graceful_signal: proc.Signal = .term,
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
    native_id: ?NativeId = null,
    rollout_relpath: ?[]const u8 = null,
    dispatched: bool = false,
    exec_confirmed: bool = false,
    stop_reason: ?proc.StopReason = null,
    term: ?proc.Term = null,
    next_seq: u64 = 1,

    pub fn deinit(self: *ProviderTurnResult) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

/// Execute one Codex CLI turn (fresh or resume) over `transport/proc.zig`.
///
/// Guarantees:
/// - Rejects blank prompts, invalid `--output-schema`, bad `--harness-args`, missing resume rollouts,
///   and pre-launch cancellation BEFORE `fork`/`exec` (`exec_confirmed = false`).
/// - Unlinks any temporary `0600` `--output-schema` file on every exit path.
/// - Fires `on_identity` on `thread.started` BEFORE delivering the event to `observer`.
/// - Delivers borrowed `Event` slices synchronously (zero 4 KiB stack chunk copies, zero background queues).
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
        .native_id = req.native_id,
        .rollout_relpath = null,
        .exec_confirmed = false,
        .stop_reason = null,
        .term = null,
        .next_seq = req.initial_seq,
    };
    errdefer result.deinit();
    const arena = result.arena.allocator();

    // 1. Pre-dispatch validation (definite pre-exec failures — never spawns Codex).
    if (std.mem.trim(u8, req.prompt, " \t\r\n").len == 0) {
        result.outcome = .{ .failed = .{ .reason = "prompt must not be blank" } };
        return result;
    }
    if (req.workdir.len == 0 or req.codex_home.len == 0 or req.model.len == 0) {
        result.outcome = .{ .failed = .{ .reason = "workdir, codex_home, and model must be non-empty" } };
        return result;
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
        var harness_err: []const u8 = "";
        config.checkHarnessArgs(.@"codex-exec", req.harness_args, false, arena, &harness_err) catch |err| switch (err) {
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

    // Snapshot existing rollout before resume; missing rollout fails pre-dispatch without submitting prompt.
    var before_rollout: ?RolloutInfo = null;
    defer if (before_rollout) |*br| br.deinit(gpa);

    if (req.native_id) |nid| {
        before_rollout = try findRollout(gpa, io, req.codex_home, nid, req.rollout_relpath, false);
        if (before_rollout == null) {
            result.outcome = .{
                .failed = .{ .reason = "retained Codex exec rollout is missing; no prompt was submitted" },
            };
            return result;
        }
        result.rollout_relpath = try arena.dupe(u8, before_rollout.?.relpath);
    }

    // Pre-dispatch cancellation probe (non-blocking 0ms poll on wake_fd).
    if (req.wake_fd) |wfd| {
        if (isWakeFdReadable(wfd)) {
            proc.WakePipe.drainFd(wfd);
            result.stop_reason = .canceled;
            result.outcome = .{
                .failed = .{ .reason = "canceled before Codex exec dispatch" },
            };
            return result;
        }
    }

    // 2. Write temporary private 0600 schema file when `--output-schema` is requested.
    var temp_schema: ?TempSchemaFile = null;
    defer if (temp_schema) |*ts| ts.cleanup(io, gpa);

    if (req.output_schema) |raw_schema| {
        const schema_dir = req.schema_dir orelse req.codex_home;
        temp_schema = createTempSchemaFile(gpa, io, schema_dir, raw_schema) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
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

    // 4. Supervise child process with synchronous borrowed-event Fold callback.
    var fold = Fold.init(gpa, req.native_id);
    defer fold.deinit();
    fold.max_event_bytes = req.max_event_bytes;

    var stream_ctx: StreamCallbackCtx = .{
        .io = io,
        .fold = &fold,
        .turn_number = req.turn_number,
        .next_seq = req.initial_seq,
        .on_identity = req.on_identity,
        .observer = req.observer,
    };

    var spawn_failure: proc.SpawnFailure = .{ .stage = .unknown, .errno_code = 0 };
    var dispatched: bool = false;

    var proc_res = proc.run(gpa, io, .{
        .argv = argv,
        .cwd = req.workdir,
        .environ_map = &child_env,
        .parent_path = parent_path,
        .stdin_data = req.prompt,
        .on_stdout_line = .{
            .context = &stream_ctx,
            .onLine = StreamCallbackCtx.onLine,
        },
        .max_event_bytes = req.max_event_bytes,
        .max_diagnostic_bytes = MAX_DIAGNOSTIC_BYTES,
        .deadline = req.deadline,
        .timeout_ms = req.timeout_ms,
        .wake_fd = req.wake_fd,
        .stdin_eof_fd = req.stdin_eof_fd,
        .graceful_signal = req.graceful_signal,
        .interrupt_grace_ms = req.interrupt_grace_ms,
        .post_exit_drain_ms = req.post_exit_drain_ms,
        .canceled_drain_ms = req.canceled_drain_ms,
        .spawn_failure = &spawn_failure,
        .dispatched = &dispatched,
        .faults = req.proc_faults,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SpawnFailed => {
            // Confirmed pre-exec spawn failure: Codex never ran.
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
                result.native_id = fold.native_id;
                result.next_seq = stream_ctx.next_seq;
                const req_id = if (fold.native_id) |nid|
                    try arena.dupe(u8, &nid)
                else
                    LOCAL_REQUEST_ID;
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
                result.native_id = fold.native_id;
                result.next_seq = stream_ctx.next_seq;
                const req_id = if (fold.native_id) |nid|
                    try arena.dupe(u8, &nid)
                else
                    LOCAL_REQUEST_ID;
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
    result.native_id = fold.native_id;
    result.next_seq = stream_ctx.next_seq;

    // 5. Emit optional stderr diagnostic event synchronously to observer (matching codex_exec.rs:645-658).
    if (proc_res.stderr.len > 0 and req.observer != null and !stream_ctx.observer_failed) {
        const obs = req.observer.?;
        const encoded = try encodeJsonStringLossy(gpa, proc_res.stderr);
        defer gpa.free(encoded);

        var ts_buf: [20]u8 = undefined;
        const ts = formatRfc3339Utc(io, &ts_buf);
        const ev: Event = .{
            .turn = req.turn_number,
            .seq = stream_ctx.next_seq,
            .ts_rfc3339 = ts,
            .kind = "codex.exec.diagnostic",
            .data_json = encoded,
        };
        stream_ctx.next_seq += 1;
        result.next_seq = stream_ctx.next_seq;
        obs.onEvent(obs.context, ev) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ObserverFailed => stream_ctx.observer_failed = true,
        };
    }

    // 6. Conservative post-exec outcome classification.
    const clean_protocol = proc_res.exec_confirmed and
        proc_res.stop_reason == .exited and
        proc_res.term.isZeroExit() and
        !proc_res.has_partial_stdout_line and
        !stream_ctx.identity_failed and
        !stream_ctx.observer_failed and
        fold.isComplete();

    if (!clean_protocol) {
        const req_id = if (fold.native_id) |nid|
            try arena.dupe(u8, &nid)
        else
            LOCAL_REQUEST_ID;
        const reason = try buildUncertainReason(arena, &fold, &stream_ctx, &proc_res);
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
    const final_nid = fold.native_id.?;
    const cached_rel = if (before_rollout) |*br| br.relpath else req.rollout_relpath;
    var after_rollout = try findRollout(gpa, io, req.codex_home, final_nid, cached_rel, false);
    defer if (after_rollout) |*ar| ar.deinit(gpa);

    const rollout_missing_or_empty = after_rollout == null or after_rollout.?.stat.size == 0;
    const rollout_unchanged = if (before_rollout) |br|
        if (after_rollout) |ar| !br.stat.isMutated(ar.stat) else true
    else
        false;

    if (rollout_missing_or_empty or rollout_unchanged) {
        const req_id = try arena.dupe(u8, &final_nid);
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

    // 8. Finalize answer + usage and validate structured output when `--output-schema` was set.
    const answer_copy = try arena.dupe(u8, fold.answer.?);
    const usage = try fold.buildUsage(arena, req.model);

    if (req.output_schema != null) {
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

const StreamCallbackCtx = struct {
    io: std.Io,
    fold: *Fold,
    turn_number: u64,
    next_seq: u64,
    on_identity: ?IdentityCallback,
    observer: ?EventObserver,
    identity_failed: bool = false,
    observer_failed: bool = false,

    fn onLine(ctx_ptr: *anyopaque, line: []const u8) proc.CallbackError!void {
        const self: *StreamCallbackCtx = @ptrCast(@alignCast(ctx_ptr));

        const step_res = self.fold.step(line) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.LineTooLong, error.ProtocolViolation => return error.ProtocolError,
        };
        defer self.fold.resetScratch();

        // Durable identity checkpoint fires BEFORE forwarding `thread.started` to observer.
        if (step_res.identity_captured) {
            if (self.on_identity) |cb| {
                cb.onIdentity(cb.context, self.fold.native_id.?) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.CheckpointFailed => {
                        self.identity_failed = true;
                        return error.ProtocolError;
                    },
                };
            }
        }

        if (self.observer) |obs| {
            var ts_buf: [20]u8 = undefined;
            const ts = formatRfc3339Utc(self.io, &ts_buf);
            const ev: Event = .{
                .turn = self.turn_number,
                .seq = self.next_seq,
                .ts_rfc3339 = ts,
                .kind = step_res.kind,
                .data_json = line,
            };
            self.next_seq += 1;
            obs.onEvent(obs.context, ev) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ObserverFailed => {
                    self.observer_failed = true;
                    return error.ObserverFailed;
                },
            };
        }
    }
};

// ============================================================================
// Close / Archive (`codex archive <thread_id>`)
// ============================================================================

pub const ArchiveRequest = struct {
    program: []const u8 = "codex",
    workdir: ?[]const u8 = null,
    codex_home: []const u8,
    native_id: ?NativeId = null,
    parent_env: ?*const std.process.Environ.Map = null,
    parent_path: ?[]const u8 = null,
    pass_env: []const []const u8 = &.{},
    deadline: ?std.Io.Timestamp = null,
    timeout_ms: ?u64 = DEFAULT_ARCHIVE_TIMEOUT_MS,
    wake_fd: ?proc.fd_t = null,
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
        .on_stdout_line = null,
        .max_stdout_capture_bytes = MAX_DIAGNOSTIC_BYTES,
        .max_diagnostic_bytes = MAX_DIAGNOSTIC_BYTES,
        .deadline = req.deadline,
        .timeout_ms = req.timeout_ms,
        .wake_fd = req.wake_fd,
        .spawn_failure = &spawn_failure,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.SpawnFailed => {
            const detail = try formatSpawnFailure(arena, req.program, spawn_failure);
            result.warning = try std.fmt.allocPrint(arena, "archive Codex session {s}: {s}", .{ &nid, detail });
            return result;
        },
        else => {
            result.warning = try std.fmt.allocPrint(arena, "archive Codex session {s}: {s}", .{ &nid, @errorName(err) });
            return result;
        },
    };
    defer proc_res.deinit(gpa);

    if (proc_res.stop_reason == .exited and proc_res.term.isZeroExit()) {
        result.release_confirmed = true;
        return result;
    }

    // Even if archive exited non-zero, confirm release if rollout already moved into archived_sessions/.
    if (try findRollout(gpa, io, req.codex_home, nid, null, true)) |*after| {
        var mut_after = after.*;
        mut_after.deinit(gpa);
        result.release_confirmed = true;
        return result;
    }

    result.stop_reason = switch (proc_res.stop_reason) {
        .timeout => .timed_out,
        .canceled, .stdin_eof => .canceled,
        else => null,
    };

    const detail = try formatArchiveFailure(arena, &nid, &proc_res);
    result.warning = detail;
    return result;
}

// ============================================================================
// Internal helpers
// ============================================================================

const TempSchemaFile = struct {
    dir_path: []u8,
    file_name: []u8,
    full_path: []u8,

    fn cleanup(self: *TempSchemaFile, io: std.Io, gpa: std.mem.Allocator) void {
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

fn isWakeFdReadable(fd: proc.fd_t) bool {
    if (builtin.os.tag != .linux or fd < 0) return false;
    const linux = std.os.linux;
    var pfd = [_]linux.pollfd{
        .{ .fd = fd, .events = linux.POLL.IN, .revents = 0 },
    };
    const rc = linux.poll(&pfd, 1, 0);
    if (linux.errno(rc) != .SUCCESS or rc == 0) return false;
    return (pfd[0].revents & linux.POLL.IN) != 0;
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
    ctx: *const StreamCallbackCtx,
    proc_res: *const proc.RunResult,
) std.mem.Allocator.Error![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    defer parts.deinit(arena);

    if (fold.protocol_error) |pe| {
        try parts.append(arena, pe);
    }
    if (ctx.identity_failed) {
        try parts.append(arena, "save Codex exec identity checkpoint failed");
    }
    if (ctx.observer_failed) {
        try parts.append(arena, "event observer failed");
    }
    if (proc_res.has_partial_stdout_line) {
        try parts.append(arena, "Codex exec stdout ended with a partial JSONL event");
    }

    switch (proc_res.stop_reason) {
        .exited => {},
        .canceled => try parts.append(arena, "context canceled"),
        .stdin_eof => try parts.append(arena, "canceled on stdin EOF"),
        .timeout => try parts.append(arena, "turn timed out"),
        .stdout_line_too_long => try parts.append(arena, "oversized Codex exec JSONL event"),
        .protocol_error, .observer_error => {},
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
    nid: *const NativeId,
    proc_res: *const proc.RunResult,
) std.mem.Allocator.Error![]const u8 {
    const status_str: []const u8 = switch (proc_res.stop_reason) {
        .timeout => "timed out",
        .canceled => "canceled",
        .stdin_eof => "canceled on stdin EOF",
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
            // Drop one complete UTF-8 codepoint from the end.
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

fn encodeJsonStringLossy(gpa: std.mem.Allocator, bytes: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);

    try out.append(gpa, '"');
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b < 0x80) {
            switch (b) {
                '"' => try out.appendSlice(gpa, "\\\""),
                '\\' => try out.appendSlice(gpa, "\\\\"),
                '\n' => try out.appendSlice(gpa, "\\n"),
                '\r' => try out.appendSlice(gpa, "\\r"),
                '\t' => try out.appendSlice(gpa, "\\t"),
                0x08 => try out.appendSlice(gpa, "\\b"),
                0x0c => try out.appendSlice(gpa, "\\f"),
                else => {
                    if (b < 0x20) {
                        var esc: [6]u8 = undefined;
                        const hex = std.fmt.bufPrint(&esc, "\\u{x:0>4}", .{b}) catch unreachable;
                        try out.appendSlice(gpa, hex);
                    } else {
                        try out.append(gpa, b);
                    }
                },
            }
            i += 1;
        } else {
            const seq_len = std.unicode.utf8ByteSequenceLength(b) catch {
                try out.appendSlice(gpa, "\u{FFFD}");
                i += 1;
                continue;
            };
            if (i + seq_len <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i .. i + seq_len])) {
                try out.appendSlice(gpa, bytes[i .. i + seq_len]);
                i += seq_len;
            } else {
                try out.appendSlice(gpa, "\u{FFFD}");
                i += 1;
            }
        }
    }
    try out.append(gpa, '"');
    return try out.toOwnedSlice(gpa);
}
