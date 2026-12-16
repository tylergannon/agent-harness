//! Export real visits with runtime inputs. Leave all inlining decisions to Zig.
const f = @import("fixtures").types;
const ws = @import("workspace.zig");
const layout = @import("layout.zig");
const codec = @import("codec.zig");
const limits = @import("bounds.zig").Limits{ .items = 1000, .text_bytes = 1024 };

fn Probe(comptime T: type, comptime Cell: type, comptime mode: codec.Mode, comptime placement: ws.Pending) type {
    return struct {
        fn measure(in: *const T, storage: *ws.Storage(Cell, placement), l: *layout.Layout(T)) callconv(.c) bool {
            const work = if (mode == .concrete_storage) storage else storage.interface();
            codec.Codec(T).visit(.measure, in, work, l.view(mode != .parent_layout), limits, {}) catch return false;
            return true;
        }
        fn construct(in: *const T, storage: *ws.Storage(Cell, placement), l: *layout.Layout(T), out: *T) callconv(.c) bool {
            const work = if (mode == .concrete_storage) storage else storage.interface();
            codec.Codec(T).visit(.construct, in, work, l.view(mode != .parent_layout), limits, out) catch return false;
            return true;
        }
    };
}

comptime {
    for (.{ f.Company, f.Committee, f.Employee }, .{ "company", "committee", "employee" }) |T, name| {
        for (.{ u16, u32 }) |Cell| {
            for (.{ codec.Mode.shared, .concrete_storage, .parent_layout }) |mode| {
                for (.{ ws.Pending.frame, .suffix }) |placement| {
                    const P = Probe(T, Cell, mode, placement);
                    const stem = @tagName(mode) ++ "_" ++ name ++ "_" ++ @typeName(Cell) ++ "_" ++ @tagName(placement);
                    @export(&P.measure, .{ .name = stem ++ "_measure" });
                    @export(&P.construct, .{ .name = stem ++ "_construct" });
                }
            }
        }
    }
}
