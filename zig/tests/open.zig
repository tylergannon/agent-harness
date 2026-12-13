const Codec = @import("agent_harness").Codec;
const Open = struct {
    pub const json_schema = .{ .additional_properties = true };
};
comptime {
    _ = Codec(struct { nested: Open });
}
