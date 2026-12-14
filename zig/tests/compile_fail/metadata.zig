comptime {
    @import("internal").facts.validate(struct {
        x: u8,
        pub const json_schema = .{ .fields = .{ .x = .{ .required = 2 } } };
    });
}
