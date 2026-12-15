const std = @import("std");
const facts = @import("internal").facts;
const Shape = facts.Shape;
test "one code node, shared element class for sibling and nested lists" {
    const Row = struct { items: []const u16 };
    const T = struct { a: []const u16, b: []const u16, rows: []const Row };
    comptime {
        facts.validate(T);
        const f = Shape(T).fields;
        const g = Shape(Row).fields[0];
        if (Shape(f[0].T) != Shape(f[1].T) or Shape(f[1].T) != Shape(g.T)) @compileError("shared list");
        if (Shape(T).classes.len != 2) @compileError("expected two deduplicated classes");
        if (Shape(T).classes[0] != u16 or Shape(T).classes[1] != Row) @compileError("unexpected class order");
    }
}
test "string count differs from byte bound and placement" {
    const Text = []const u8;
    const U = union(enum) { a: struct { x: Text }, b: struct { x: Text, y: ?Text } };
    try std.testing.expect(Shape(U).variants("x") == 3 and Shape(U).variants("y") == 2);
    try std.testing.expect(Shape(U).strings.kind == .maximum and Shape(U).strings.n == 2);
    try std.testing.expect(Shape([3]Text).strings.n == 3 and Shape([3]Text).strings.kind == .exact);
    try std.testing.expect(Shape([]const U).strings.kind == .unbounded);
    try std.testing.expect(Shape([]const u32).strings.n == 0 and Shape([]const u32).mode == .size_and_fill);
}
