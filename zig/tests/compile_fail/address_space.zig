comptime {
    @import("internal").facts.validate(struct { bad: []addrspace(.gs) const u8 });
}
