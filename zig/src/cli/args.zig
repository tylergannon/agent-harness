//! Single-process CLI argument declarations, parsing, and pre-I/O mode validation.
//!
//! Uses `zig-clap 0.13.0` (no `pflag` quirks, no `_turn` self-re-exec, no legacy `--mode`).
//! All flag conflicts, empty values, enum checks, timeout syntax, and mode rules
//! are validated before any filesystem or process I/O occurs (exit code `2`).

const std = @import("std");
const clap = @import("clap");
const agent = @import("agent");

pub const params = clap.parseParamsComptime(
    \\-h, --help                 Display this help and exit.
    \\-v, --version              Display version and exit.
    \\--create-config            Create ~/.agent/config.json with editable defaults.
    \\--explain                  Print the fresh model selection as JSON without dispatch.
    \\--provider <str>           Provider (codex, codex-app-server, claude, agy, or pi).
    \\--model <str>              Model alias or native ID.
    \\--role <str>               Role in ~/.agent/config.json.
    \\--effort <str>             Reasoning effort (none, minimal, low, medium, high, xhigh, max, or "").
    \\--access <str>             Filesystem access (full, workspace, or read-only).
    \\-C, --workdir <str>        Working directory (default ".").
    \\--state-dir <str>          State root (default AGENT_STATE_DIR, then ~/.agent).
    \\--output-schema <str>      Inline JSON Schema object for structured output.
    \\--idle-timeout <str>       Inactivity limit with no agent output (e.g. 60s, 10m, 1h; default 10m).
    \\--resume <str>             Continue an existing session by ID.
    \\--fork <str>               Fork an existing session (unsupported on Codex CLI).
    \\--close <str>              Close an existing session by ID without deleting history.
    \\--harness-args <str>       Quoted native arguments for a new full-access session.
    \\--router <str>             Pi router profile or one-off base URL.
    \\--api-key-env <str>        Environment variable name for a Pi router credential.
    \\--cancel-on-stdin-eof      Cancel the turn when a pipe/FIFO stdin reaches EOF.
    \\<str>...
    \\
);

pub const usage_text: []const u8 =
    \\Run a coding-agent turn in a working directory and retain the session for
    \\follow-up turns. Pass one prompt when starting or resuming.
    \\
    \\Usage:
    \\  agent --create-config
    \\  agent --explain [--provider PROVIDER | --model MODEL | --role ROLE] [flags]
    \\  agent [flags] [--] PROMPT
    \\  agent --resume SESSION [--access LEVEL] [--role ROLE] [flags] [--] PROMPT
    \\  agent --close SESSION [--state-dir DIR]
    \\
    \\Options:
    \\  -h, --help                   Display this help and exit
    \\  -v, --version                Display version and exit
    \\      --create-config          Create ~/.agent/config.json with editable defaults
    \\      --explain                Print the fresh model selection as JSON without dispatch
    \\      --provider <provider>    Provider (codex, codex-app-server, claude, agy, or pi)
    \\      --model <model>          Model alias or native ID
    \\      --role <role>            Named role in ~/.agent/config.json
    \\      --effort <effort>        Reasoning effort (none, minimal, low, medium, high, xhigh, max, or "")
    \\      --access <access>        Filesystem access (full, workspace, or read-only)
    \\  -C, --workdir <dir>          Working directory (default ".")
    \\      --state-dir <dir>        Session state root (default AGENT_STATE_DIR, then ~/.agent)
    \\      --output-schema <json>   Inline JSON Schema object for structured output
    \\      --idle-timeout <duration> Inactivity limit with no agent output: s/m/h (default 10m)
    \\      --resume <session_id>    Continue an existing session by ID
    \\      --fork <session_id>      Fork an existing session (unsupported on Codex CLI)
    \\      --close <session_id>     Close a session by ID and retain its on-disk history
    \\      --harness-args <args>    Quoted native arguments for a new full-access session
    \\      --router <router>        Pi router profile or one-off base URL
    \\      --api-key-env <env>      Environment variable name for a Pi router credential
    \\      --cancel-on-stdin-eof    Cancel the turn when a pipe/FIFO stdin reaches EOF
    \\
    \\Notes:
    \\  Put flags before the prompt; use -- before a prompt starting with '-'.
    \\  Access is resolved per invocation (--access, --role, config "access", then full) and never stored on sessions.
    \\  Answers go to stdout. Session IDs, continuation commands, and diagnostics go to stderr.
    \\  Exit codes: 0 completed, 1 failed, 2 usage/config/schema, 3 uncertain, 4 invalid output,
    \\              124 timeout, 129/130/143 signal (SIGHUP/SIGINT/SIGTERM).
    \\
;

pub const RawResult = clap.Result(clap.Help, &params, clap.parsers.default);
pub const SliceResult = clap.ResultEx(clap.Help, &params, clap.parsers.default);

pub const ExplainArgs = struct {
    select: agent.SelectRequest,
};

pub const CloseArgs = struct {
    session_id: []const u8,
    state_dir: ?[]const u8,
};

pub const FreshArgs = struct {
    select: agent.SelectRequest,
    workdir: []const u8,
    state_dir: ?[]const u8,
    output_schema: ?[]const u8,
    idle_timeout_ms: u64,
    cancel_on_stdin_eof: bool,
    prompt: []const u8,
};

pub const ResumeArgs = struct {
    session_id: []const u8,
    provider: ?agent.Provider,
    model: ?[]const u8,
    role: ?[]const u8,
    effort: agent.EffortAssertion,
    workdir: ?[]const u8,
    access: ?agent.Access,
    state_dir: ?[]const u8,
    output_schema: ?[]const u8,
    idle_timeout_ms: u64,
    cancel_on_stdin_eof: bool,
    prompt: []const u8,
};

pub const Command = union(enum) {
    help,
    version,
    create_config,
    explain: ExplainArgs,
    close: CloseArgs,
    fresh: FreshArgs,
    resume_session: ResumeArgs,
};

pub const Parsed = struct {
    gpa: std.mem.Allocator,
    raw: RawResult,
    command: Command,

    pub fn deinit(self: *Parsed) void {
        self.raw.deinit();
        self.* = undefined;
    }
};

pub const ParseOutcome = union(enum) {
    ok: Parsed,
    /// Usage or flag-validation diagnostic (allocated from caller `gpa`; caller must free).
    usage_error: []u8,
};

/// Parses process arguments via `zig-clap 0.13.0` and validates all flag combinations
/// and mode rules before any I/O.
pub fn parseProcessArgs(
    gpa: std.mem.Allocator,
    args: std.process.Args,
) std.mem.Allocator.Error!ParseOutcome {
    var diag: clap.Diagnostic = .{};
    var raw = clap.parse(clap.Help, &params, clap.parsers.default, args, .{
        .diagnostic = &diag,
        .allocator = gpa,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const msg = try formatClapDiagnostic(gpa, &diag, err);
            return .{ .usage_error = msg };
        },
    };
    errdefer raw.deinit();

    switch (try validateRaw(gpa, raw.args, raw.positionals[0])) {
        .ok => |cmd| return .{ .ok = .{
            .gpa = gpa,
            .raw = raw,
            .command = cmd,
        } },
        .usage_error => |msg| {
            raw.deinit();
            return .{ .usage_error = msg };
        },
    }
}

/// Parses an explicit argument slice (excluding `argv[0]`) for unit testing.
pub fn parseSlice(
    gpa: std.mem.Allocator,
    argv: []const []const u8,
) std.mem.Allocator.Error!union(enum) {
    ok: struct {
        raw: SliceResult,
        command: Command,
        pub fn deinit(self: *@This()) void {
            self.raw.deinit();
            self.* = undefined;
        }
    },
    usage_error: []u8,
} {
    var iter = clap.args.SliceIterator{ .args = argv };
    var diag: clap.Diagnostic = .{};
    var raw = clap.parseEx(clap.Help, &params, clap.parsers.default, &iter, .{
        .diagnostic = &diag,
        .allocator = gpa,
    }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            const msg = try formatClapDiagnostic(gpa, &diag, err);
            return .{ .usage_error = msg };
        },
    };
    errdefer raw.deinit();

    switch (try validateRaw(gpa, raw.args, raw.positionals[0])) {
        .ok => |cmd| return .{ .ok = .{
            .raw = raw,
            .command = cmd,
        } },
        .usage_error => |msg| {
            raw.deinit();
            return .{ .usage_error = msg };
        },
    }
}

const ValidationOutcome = union(enum) {
    ok: Command,
    usage_error: []u8,
};

fn validateRaw(
    gpa: std.mem.Allocator,
    a: anytype,
    positionals: []const []const u8,
) std.mem.Allocator.Error!ValidationOutcome {
    if (a.help != 0) return .{ .ok = .help };
    if (a.version != 0) return .{ .ok = .version };

    const is_create_config = a.@"create-config" != 0;
    const is_explain = a.explain != 0;
    const is_cancel_eof = a.@"cancel-on-stdin-eof" != 0;

    // 1. Validate non-empty values for options that require nonblank text.
    //    (`--effort ""` is explicitly permitted to clear role effort; `--output-schema` and
    //    `--harness-args` have their own dedicated validators.)
    const nonblank_checks = .{
        .{ "provider", a.provider },
        .{ "model", a.model },
        .{ "role", a.role },
        .{ "access", a.access },
        .{ "workdir", a.workdir },
        .{ "state-dir", a.@"state-dir" },
        .{ "idle-timeout", a.@"idle-timeout" },
        .{ "resume", a.@"resume" },
        .{ "fork", a.fork },
        .{ "close", a.close },
        .{ "router", a.router },
        .{ "api-key-env", a.@"api-key-env" },
    };
    inline for (nonblank_checks) |entry| {
        if (entry[1]) |val| {
            if (std.mem.trim(u8, val, " \t\r\n").len == 0) {
                return .{ .usage_error = try std.fmt.allocPrint(gpa, "--{s} requires a non-empty value", .{entry[0]}) };
            }
        }
    }

    // 2. `--create-config` must be used alone.
    if (is_create_config) {
        const has_other_flag = is_explain or is_cancel_eof or
            a.provider != null or a.model != null or a.role != null or
            a.effort != null or a.access != null or a.workdir != null or
            a.@"state-dir" != null or a.@"output-schema" != null or
            a.@"idle-timeout" != null or a.@"resume" != null or a.fork != null or
            a.close != null or a.@"harness-args" != null or
            a.router != null or a.@"api-key-env" != null;
        if (has_other_flag or positionals.len > 0) {
            return .{ .usage_error = try gpa.dupe(u8, "--create-config takes no other options or prompt") };
        }
        return .{ .ok = .create_config };
    }

    // 3. Parse typed enum/duration flags early so diagnostics are always clean & consistent.
    const provider: ?agent.Provider = if (a.provider) |raw_p| blk: {
        break :blk agent.config.parseProvider(raw_p) orelse {
            return .{ .usage_error = try std.fmt.allocPrint(
                gpa,
                "invalid --provider \"{s}\" (expected codex, codex-app-server, claude, agy, or pi)",
                .{raw_p},
            ) };
        };
    } else null;

    const access: ?agent.Access = if (a.access) |raw_acc| blk: {
        break :blk agent.config.parseAccess(raw_acc) orelse {
            return .{ .usage_error = try std.fmt.allocPrint(
                gpa,
                "invalid --access \"{s}\" (expected full, workspace, or read-only)",
                .{raw_acc},
            ) };
        };
    } else null;

    if (a.effort) |raw_eff| {
        if (raw_eff.len > 0 and agent.config.parseEffort(raw_eff) == null) {
            return .{ .usage_error = try std.fmt.allocPrint(
                gpa,
                "invalid --effort \"{s}\" (expected none, minimal, low, medium, high, xhigh, max, or \"\")",
                .{raw_eff},
            ) };
        }
    }

    const idle_timeout_ms: u64 = if (a.@"idle-timeout") |raw_to| blk: {
        const dur = agent.config.parseTimeout(raw_to) catch |err| {
            return .{ .usage_error = try gpa.dupe(u8, agent.config.timeoutErrorMessage(err)) };
        };
        break :blk durationToMs(dur);
    } else agent.config.default_idle_timeout_seconds * std.time.ms_per_s;

    // 4. Reject mutually exclusive mode combinations and unsupported `--fork`.
    if (a.fork != null) {
        if (a.@"resume" != null) {
            return .{ .usage_error = try gpa.dupe(u8, "--fork cannot be combined with --resume") };
        }
        if (a.close != null) {
            return .{ .usage_error = try gpa.dupe(u8, "--fork cannot be combined with --close") };
        }
        if (is_explain) {
            return .{ .usage_error = try gpa.dupe(u8, "--fork cannot be combined with --explain") };
        }
        return .{ .usage_error = try gpa.dupe(
            u8,
            "--fork is not supported on Codex CLI (codex-exec); use --resume to continue a session or start a new session",
        ) };
    }

    if (is_explain) {
        if (a.@"resume" != null or a.close != null or a.@"output-schema" != null or
            a.@"state-dir" != null or a.@"idle-timeout" != null or is_cancel_eof or positionals.len > 0)
        {
            return .{ .usage_error = try gpa.dupe(
                u8,
                "--explain applies to fresh selection flags only and takes no prompt, --resume, --close, --output-schema, --state-dir, --idle-timeout, or --cancel-on-stdin-eof",
            ) };
        }
        return .{ .ok = .{ .explain = .{
            .select = .{
                .provider = provider,
                .model = a.model,
                .role = a.role,
                .router = a.router,
                .api_key_env = a.@"api-key-env",
                .effort = a.effort,
                .access = access,
                .harness_args = a.@"harness-args",
                .workdir = a.workdir,
            },
        } } };
    }

    if (a.close) |close_id| {
        if (a.@"resume" != null) {
            return .{ .usage_error = try gpa.dupe(u8, "--close cannot be combined with --resume") };
        }
        const forbidden_with_close = .{
            .{ "provider", a.provider != null },
            .{ "model", a.model != null },
            .{ "role", a.role != null },
            .{ "effort", a.effort != null },
            .{ "access", a.access != null },
            .{ "workdir", a.workdir != null },
            .{ "output-schema", a.@"output-schema" != null },
            .{ "idle-timeout", a.@"idle-timeout" != null },
            .{ "harness-args", a.@"harness-args" != null },
            .{ "router", a.router != null },
            .{ "api-key-env", a.@"api-key-env" != null },
            .{ "cancel-on-stdin-eof", is_cancel_eof },
        };
        inline for (forbidden_with_close) |item| {
            if (item[1]) {
                return .{ .usage_error = try std.fmt.allocPrint(gpa, "--close cannot be combined with --{s}", .{item[0]}) };
            }
        }
        if (positionals.len > 0) {
            return .{ .usage_error = try gpa.dupe(u8, "--close takes no prompt") };
        }
        if (!agent.types.isValidSessionId(close_id)) {
            return .{ .usage_error = try std.fmt.allocPrint(gpa, "invalid session ID \"{s}\"", .{close_id}) };
        }
        return .{ .ok = .{ .close = .{
            .session_id = close_id,
            .state_dir = a.@"state-dir",
        } } };
    }

    if (a.@"resume") |resume_id| {
        const fresh_only = .{
            .{ "router", a.router != null },
            .{ "api-key-env", a.@"api-key-env" != null },
            .{ "harness-args", a.@"harness-args" != null },
        };
        inline for (fresh_only) |item| {
            if (item[1]) {
                return .{ .usage_error = try std.fmt.allocPrint(
                    gpa,
                    "--{s} applies only to new sessions; --resume retains the saved selection",
                    .{item[0]},
                ) };
            }
        }
        if (!agent.types.isValidSessionId(resume_id)) {
            return .{ .usage_error = try std.fmt.allocPrint(gpa, "invalid session ID \"{s}\"", .{resume_id}) };
        }
        const prompt = switch (try validateSinglePrompt(gpa, positionals)) {
            .ok => |p| p,
            .err => |msg| return .{ .usage_error = msg },
        };
        const eff_assert = agent.EffortAssertion.fromRaw(a.effort) catch unreachable;
        return .{ .ok = .{ .resume_session = .{
            .session_id = resume_id,
            .provider = provider,
            .model = a.model,
            .role = a.role,
            .effort = eff_assert,
            .workdir = a.workdir,
            .access = access,
            .state_dir = a.@"state-dir",
            .output_schema = a.@"output-schema",
            .idle_timeout_ms = idle_timeout_ms,
            .cancel_on_stdin_eof = is_cancel_eof,
            .prompt = prompt,
        } } };
    }

    // 5. Fresh turn mode: requires exactly one nonblank PROMPT positional.
    const prompt = switch (try validateSinglePrompt(gpa, positionals)) {
        .ok => |p| p,
        .err => |msg| return .{ .usage_error = msg },
    };

    return .{ .ok = .{ .fresh = .{
        .select = .{
            .provider = provider,
            .model = a.model,
            .role = a.role,
            .router = a.router,
            .api_key_env = a.@"api-key-env",
            .effort = a.effort,
            .access = access,
            .harness_args = a.@"harness-args",
            .workdir = a.workdir,
        },
        .workdir = a.workdir orelse ".",
        .state_dir = a.@"state-dir",
        .output_schema = a.@"output-schema",
        .idle_timeout_ms = idle_timeout_ms,
        .cancel_on_stdin_eof = is_cancel_eof,
        .prompt = prompt,
    } } };
}

fn validateSinglePrompt(
    gpa: std.mem.Allocator,
    positionals: []const []const u8,
) std.mem.Allocator.Error!union(enum) { ok: []const u8, err: []u8 } {
    if (positionals.len == 0) {
        return .{ .err = try gpa.dupe(u8, "expected one nonblank PROMPT argument (run 'agent --help' for usage)") };
    }
    if (positionals.len > 1) {
        return .{ .err = try std.fmt.allocPrint(
            gpa,
            "expected a single PROMPT argument, got {d} (quote multi-word prompts)",
            .{positionals.len},
        ) };
    }
    if (std.mem.trim(u8, positionals[0], " \t\r\n").len == 0) {
        return .{ .err = try gpa.dupe(u8, "PROMPT must not be blank") };
    }
    return .{ .ok = positionals[0] };
}

fn durationToMs(dur: std.Io.Duration) u64 {
    const secs = dur.toSeconds();
    if (secs <= 0) return 1;
    return std.math.mul(u64, @intCast(secs), std.time.ms_per_s) catch std.math.maxInt(u64);
}

fn formatClapDiagnostic(
    gpa: std.mem.Allocator,
    diag: *const clap.Diagnostic,
    err: anyerror,
) std.mem.Allocator.Error![]u8 {
    var buf: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    diag.report(&w, err) catch {
        return try std.fmt.allocPrint(gpa, "invalid arguments: {s}", .{@errorName(err)});
    };
    const trimmed = std.mem.trimEnd(u8, w.buffered(), "\r\n");
    if (trimmed.len == 0) {
        return try std.fmt.allocPrint(gpa, "invalid arguments: {s}", .{@errorName(err)});
    }
    return try gpa.dupe(u8, trimmed);
}

test "args: --idle-timeout defaults to 10m, parses durations, and rejects on --close and --explain" {
    const gpa = std.testing.allocator;

    // 1. Default idle_timeout_ms is 10m (600_000 ms) on fresh and resume turns.
    {
        var parsed = try parseSlice(gpa, &.{"hello"});
        switch (parsed) {
            .ok => |*ok| {
                defer ok.deinit();
                try std.testing.expectEqual(@as(u64, 10 * 60 * 1000), ok.command.fresh.idle_timeout_ms);
            },
            .usage_error => |msg| {
                gpa.free(msg);
                return error.TestUnexpectedResult;
            },
        }
    }
    {
        const sid = "session_0123456789abcdef0123456789abcdef";
        var parsed = try parseSlice(gpa, &.{ "--resume", sid, "follow-up" });
        switch (parsed) {
            .ok => |*ok| {
                defer ok.deinit();
                try std.testing.expectEqual(@as(u64, 10 * 60 * 1000), ok.command.resume_session.idle_timeout_ms);
            },
            .usage_error => |msg| {
                gpa.free(msg);
                return error.TestUnexpectedResult;
            },
        }
    }

    // 2. Explicit --idle-timeout parses seconds/minutes/hours.
    {
        var parsed = try parseSlice(gpa, &.{ "--idle-timeout", "90s", "hello" });
        switch (parsed) {
            .ok => |*ok| {
                defer ok.deinit();
                try std.testing.expectEqual(@as(u64, 90_000), ok.command.fresh.idle_timeout_ms);
            },
            .usage_error => |msg| {
                gpa.free(msg);
                return error.TestUnexpectedResult;
            },
        }
    }

    // 3. Reject --idle-timeout on --close and --explain.
    {
        const sid = "session_0123456789abcdef0123456789abcdef";
        var parsed = try parseSlice(gpa, &.{ "--close", sid, "--idle-timeout", "10s" });
        switch (parsed) {
            .ok => |*ok| {
                ok.deinit();
                return error.TestUnexpectedResult;
            },
            .usage_error => |msg| {
                defer gpa.free(msg);
                try std.testing.expect(std.mem.indexOf(u8, msg, "--close cannot be combined with --idle-timeout") != null);
            },
        }
    }
    {
        var parsed = try parseSlice(gpa, &.{ "--explain", "--idle-timeout", "10s" });
        switch (parsed) {
            .ok => |*ok| {
                ok.deinit();
                return error.TestUnexpectedResult;
            },
            .usage_error => |msg| {
                defer gpa.free(msg);
                try std.testing.expect(std.mem.indexOf(u8, msg, "--idle-timeout") != null);
            },
        }
    }
}
