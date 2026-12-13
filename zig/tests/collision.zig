const Bad = union(enum) { item: struct { type: u32 } };
comptime {
    _ = @import("agent_harness").Codec(Bad);
}
