comptime {
    @import("internal").facts.validate(struct { bad: ??u8 });
}
