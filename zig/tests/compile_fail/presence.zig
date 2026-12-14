comptime {
    @import("internal").facts.validate(struct {
        x: bool,
        pub const json_schema = .{ .fields = .{ .x = .{ .required = false } } };
    });
}
