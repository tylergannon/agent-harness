pub fn equal(comptime T: type, a: T, b: T) bool {
    switch (@typeInfo(T)) {
        .float => {
            const Bits = @Int(.unsigned, @bitSizeOf(T));
            return @as(Bits, @bitCast(a)) == @as(Bits, @bitCast(b));
        },
        .optional => |o| return if (a) |v| b != null and equal(o.child, v, b.?) else b == null,
        .pointer, .array => {
            if (a.len != b.len) return false;
            for (a, b) |x, y| if (!equal(@TypeOf(x), x, y)) return false;
        },
        .@"struct" => |s| {
            inline for (s.field_names, s.field_types) |name, Child| if (!equal(Child, @field(a, name), @field(b, name))) return false;
        },
        .@"union" => |u| {
            inline for (u.field_names, u.field_types) |name, Child| {
                const tag = @field(u.tag_type.?, name);
                if (a == tag) return b == tag and equal(Child, @field(a, name), @field(b, name));
            }
            unreachable;
        },
        else => return a == b,
    }
    return true;
}
