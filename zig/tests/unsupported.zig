const Codec = @import("agent_harness").Codec;
const Bad = struct { handle: *u32 };
comptime {
    _ = Codec(Bad);
}
