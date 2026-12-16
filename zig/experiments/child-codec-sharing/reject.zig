//! Negative controls. inspect_calls.py checks the compiler diagnostics.
const example = @import("proof.zig");
const C = @import("codec.zig").Codec(example.Rows);
const Layout = @import("layout.zig").Layout(example.Rows);

test "measure needs resolve" {
    const Incomplete = struct {
        pub fn open(_: *@This()) error{}!usize {
            return 0;
        }
    };
    var writer: Incomplete = .{};
    var layout: Layout = .{};
    try C.visit(.measure, &example.rows, &writer, layout.view(true), example.limits, {});
}

test "construct needs read" {
    var observer: example.Observer = .{};
    var layout: Layout = .{};
    var result: example.Rows = undefined;
    try C.visit(.construct, &example.rows, &observer, layout.view(true), example.limits, &result);
}
