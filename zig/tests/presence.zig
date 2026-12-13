const Bad = struct {
    count: u32,
    pub const json_schema = .{ .fields = .{ .count = .{ .required = false } } };
};
comptime {
    _ = @import("agent_harness").Codec(Bad);
}
