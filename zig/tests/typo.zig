const Codec = @import("agent_harness").Codec;
const Bad = struct {
    value: ?u32,
    pub const json_schema = .{ .fields = .{ .vaule = .{ .required = false } } };
};
comptime {
    _ = Codec(Bad);
}
