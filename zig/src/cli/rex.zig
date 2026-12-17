//! Zero-dependency OSC 7501 Program Status emitter (Wave 3B).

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
