//! Export real visits with runtime inputs. Leave all inlining decisions to Zig.
const f = @import("fixtures").types;
const ws = @import("workspace.zig");
const layout = @import("layout.zig");
const codec = @import("codec.zig");
const limits = @import("bounds.zig").Limits{ .items = 1000, .text_bytes = 1024 };

fn Probe(comptime T: type, comptime Writer: type, comptime mode: codec.Mode) type {
    return struct {
        fn measure(in: *const T, writer: *Writer, l: *layout.Layout(T)) callconv(.c) bool {
            codec.Codec(T).visit(.measure, in, writer, l.view(mode == .projected), limits, {}) catch return false;
            return true;
        }
        fn construct(in: *const T, writer: *const Writer, l: *layout.Layout(T), out: *T) callconv(.c) bool {
            var reader = writer.seal() catch return false;
            codec.Codec(T).visit(.construct, in, &reader, l.view(mode == .projected), limits, out) catch return false;
            return reader.remaining.len == 0;
        }
    };
}

comptime {
    for (.{ f.Company, f.Committee, f.Employee }, .{ "company", "committee", "employee" }) |T, name| {
        for (.{ u16, u32 }) |Cell| {
            for (.{ codec.Mode.projected, .parent_layout }) |mode| {
                for (.{ ws.Pending.frame, .suffix }) |placement| {
                    for (.{ ws.Fixed(Cell, placement), ws.Expandable(Cell, placement) }, .{ "fixed", "expandable" }) |Writer, policy| {
                        const P = Probe(T, Writer, mode);
                        const stem = @tagName(mode) ++ "_" ++ name ++ "_" ++ @typeName(Cell) ++ "_" ++ @tagName(placement) ++ "_" ++ policy;
                        @export(&P.measure, .{ .name = stem ++ "_measure" });
                        @export(&P.construct, .{ .name = stem ++ "_construct" });
                    }
                }
            }
        }
    }
}
