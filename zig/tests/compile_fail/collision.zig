comptime {
    @import("internal").facts.validate(union(enum) { a: struct { type: u8 } });
}
