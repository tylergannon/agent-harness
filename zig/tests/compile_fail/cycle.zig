const T = struct { children: []const @This() };
comptime {
    @import("internal").facts.validate(T);
}
