//! check.sh selects each case independently. The rejection cases only
//! request a codec type. No invocation of decode can be required.
const Codec = @import("codec.zig").Codec;

const Plain = struct { values: []const u32 };
const exact = @sizeOf(Codec(Plain).Workspace);

fn Budgeted(comptime budget: usize) type {
    return struct {
        values: []const u32,
        pub const json_schema = .{ .scratch = .{ .max_bytes = budget } };
    };
}

test "exact budget" {
    comptime {
        const C = Codec(Budgeted(exact));
        if (@sizeOf(C.Workspace) != exact or !C.Workspace.bounded)
            @compileError("budget changed the implementation");
    }
}

test "one byte short" {
    comptime _ = Codec(Budgeted(exact - 1));
}

test "schema change" {
    const Group = struct { scores: []const u32 };
    const Report = struct {
        groups: []const Group,
        pub const json_schema = .{ .scratch = .bounded };
    };
    comptime _ = Codec(Report);
}

test "unresolved child" {
    const Opaque = struct {
        data: bool,
        pub const json_schema = .{ .scratch = .expandable };
    };
    const Parent = struct {
        child: Opaque,
        pub const json_schema = .{ .scratch = .{ .max_bytes = 4096 } };
    };
    comptime _ = Codec(Parent);
}

test "unsupported presence rule" {
    const Row = struct {
        comment: ?bool,
        pub const json_schema = .{ .fields = .{ .comment = .{ .required = false } } };
    };
    const List = struct {
        rows: []const Row,
        pub const json_schema = .{ .scratch = .bounded, .fields = .{ .rows = .{ .max_items = 0 } } };
    };
    comptime _ = Codec(List);
}
