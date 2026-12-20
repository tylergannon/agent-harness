//! Zero-dependency Superlogical Program Status Protocol v0.4 (OSC 7501) emitter.
//!
//! Gated on non-empty `REX_BLOCK` AND stderr being a TTY (probed before turn start).
//! Emits `\x1b]7501;state=<working|done|error|idle>:app=agent\x1b\\` best-effort
//! on stderr with `app=agent` repeated on every report and deduplicated `.working`
//! transitions so repeated pulses never flood the terminal.

const std = @import("std");

pub const State = enum {
    working,
    done,
    @"error",
    idle,

    pub fn sequence(self: State) []const u8 {
        return switch (self) {
            .working => "\x1b]7501;state=working:app=agent\x1b\\",
            .done => "\x1b]7501;state=done:app=agent\x1b\\",
            .@"error" => "\x1b]7501;state=error:app=agent\x1b\\",
            .idle => "\x1b]7501;state=idle:app=agent\x1b\\",
        };
    }
};

pub const Reporter = struct {
    enabled: bool,
    last_state: ?State = null,

    /// Enables OSC 7501 emission iff `REX_BLOCK` is non-empty AND stderr is a TTY.
    /// Any TTY probe error is treated as disabled without consuming cancellation.
    pub fn init(io: std.Io, env: *const std.process.Environ.Map) Reporter {
        const rex_block = env.get("REX_BLOCK") orelse return .{ .enabled = false };
        if (rex_block.len == 0) return .{ .enabled = false };
        const is_tty = std.Io.File.stderr().isTty(io) catch false;
        return .{ .enabled = is_tty };
    }

    pub fn initWithFlag(enabled: bool) Reporter {
        return .{ .enabled = enabled };
    }

    /// Best-effort OSC 7501 status write to stderr; never fails a turn.
    pub fn report(self: *Reporter, io: std.Io, state: State) void {
        if (!self.shouldEmit(state)) return;
        std.Io.File.stderr().writeStreamingAll(io, state.sequence()) catch {};
        self.last_state = state;
    }

    /// Writes OSC 7501 status into an explicit writer (for unit testing).
    pub fn reportToWriter(self: *Reporter, writer: *std.Io.Writer, state: State) std.Io.Writer.Error!void {
        if (!self.shouldEmit(state)) return;
        try writer.writeAll(state.sequence());
        self.last_state = state;
    }

    fn shouldEmit(self: *const Reporter, state: State) bool {
        if (!self.enabled) return false;
        if (state == .working and self.last_state == .working) return false;
        return true;
    }
};

test "rex: OSC 7501 sequences, working deduplication, and gating" {
    var buf: [512]u8 = undefined;

    // Gated off emits nothing.
    {
        var w = std.Io.Writer.fixed(&buf);
        var rep = Reporter.initWithFlag(false);
        try rep.reportToWriter(&w, .working);
        try rep.reportToWriter(&w, .done);
        try rep.reportToWriter(&w, .@"error");
        try rep.reportToWriter(&w, .idle);
        try std.testing.expectEqualStrings("", w.buffered());
    }

    // Enabled emits exact sequences and deduplicates consecutive working pulses.
    {
        var w = std.Io.Writer.fixed(&buf);
        var rep = Reporter.initWithFlag(true);
        try rep.reportToWriter(&w, .working);
        try rep.reportToWriter(&w, .working);
        try rep.reportToWriter(&w, .working);
        try rep.reportToWriter(&w, .done);
        try rep.reportToWriter(&w, .@"error");
        try rep.reportToWriter(&w, .idle);
        try std.testing.expectEqualStrings(
            "\x1b]7501;state=working:app=agent\x1b\\" ++
                "\x1b]7501;state=done:app=agent\x1b\\" ++
                "\x1b]7501;state=error:app=agent\x1b\\" ++
                "\x1b]7501;state=idle:app=agent\x1b\\",
            w.buffered(),
        );
    }
}
