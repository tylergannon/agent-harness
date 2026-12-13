const Bad = struct {
    pub const json_schema = 123;
};
comptime {
    _ = @import("agent_harness").Codec(Bad);
}
