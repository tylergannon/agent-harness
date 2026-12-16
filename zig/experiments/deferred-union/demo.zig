//! Run the nested example and print the actual workspace after each store.
const std = @import("std");
const r = @import("reader.zig");
const print = std.debug.print;
const Body = struct { message: []const u8 };
const Note = union(enum) { info: Body, warning: Body };
const Children = struct { children: []const Note };
const Outer = union(enum) { a: Children, b: Children, report: Children };

pub fn main() !void {
    var c = r.Cursor{ .input =
        \\{"children":[{"message":"hello","type":"warning"}],"type":"report"}
    };
    var cells: [8]usize = undefined;
    var bytes: [128]u8 align(8) = undefined;
    var log: r.Work.Log = .{};
    var work = r.Work{ .fixed = &cells, .observer = &log };
    var tr: r.Trace = .{};
    var a = r.Call{ .tail = &bytes, .work = &work, .tr = &tr };
    try a.capture(Outer, &c);
    try c.finish();
    try a.seal();
    print("{s}\n", .{c.input});
    for (log.events[0..log.len]) |event| {
        const pending = event.indices[0..event.depth];
        print("{s:5} {d}   facts", .{ @tagName(event.event), event.slot });
        for (event.prefix[0..event.n], 0..) |value, i| {
            if (std.mem.findScalar(usize, pending, i) != null) print(" ?", .{}) else print(" {d}", .{value});
        }
        print("   pending {any}   text \"{s}\"\n", .{ pending, bytes[0..event.text_end] });
    }
    var out: Outer = undefined;
    c.at = 0;
    try a.fill(Outer, &c, &out, .replay);
    try c.finish();
    try a.finish();
    const note = out.report.children[0];
    print("Replay {s}.{s} \"{s}\" with {d} lookups ahead and {d} peak cells\n", .{ @tagName(out), @tagName(note), note.warning.message, tr.probes, work.peak });
}
