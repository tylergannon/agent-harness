//! Typed values supply events in declaration order. No parser or wire grammar.
const std = @import("std");
const layout = @import("layout.zig");
const ws = @import("workspace.zig");
const sizing = @import("bounds.zig");
const Error = ws.Error;
const Limits = sizing.Limits;
const Phase = enum { measure, construct };

// Controls change only the types passed to the very same generated visit.
pub const Mode = enum { shared, concrete_storage, parent_layout };

pub fn Codec(comptime T: type) type {
    const Layout = layout.Layout(T);
    return struct {
        pub const Result = struct {
            value: T,
            block: Layout.Block, // retained by the test harness for inspection and cleanup
            peak: usize,
            sealed: usize,
        };

        pub fn visit(
            comptime phase: Phase,
            source: *const T,
            work: anytype,
            view: anytype,
            limits: Limits,
            out: if (phase == .measure) void else *T,
        ) Error!void {
            const measure = phase == .measure;
            if (T == layout.Text) {
                if (measure) {
                    if (source.len > limits.text_bytes) return error.LimitExceeded;
                    try view.text.count(u8, source.len);
                } else {
                    const bytes = try view.text.claim(u8, source.len);
                    @memcpy(bytes, source.*);
                    out.* = bytes;
                }
                return;
            }
            switch (@typeInfo(T)) {
                .int, .float, .bool => if (!measure) {
                    out.* = source.*;
                },
                .@"struct" => |s| {
                    inline for (s.field_names, s.field_types) |name, F| {
                        try Codec(F).visit(phase, &@field(source.*, name), work, view.child(F), limits, if (measure) {} else &@field(out.*, name));
                    }
                },
                .array => |a| {
                    if (a.len == 0) return;
                    for (source, 0..) |*elem, i| {
                        try Codec(a.child).visit(phase, elem, work, view.child(a.child), limits, if (measure) {} else &out[i]);
                    }
                },
                .pointer => |p| {
                    const E = p.child;
                    const bucket = view.bucket(E);
                    if (measure) {
                        const slot = try work.open();
                        if (source.len > limits.items) return error.LimitExceeded;
                        for (source.*) |*elem| try Codec(E).visit(.measure, elem, work, view.child(E), limits.child(), {});
                        try work.resolve(slot, source.len);
                        try bucket.count(E, source.len);
                    } else {
                        const n = try work.read();
                        if (n != source.len) return error.Inconsistent;
                        const rows = try bucket.claim(E, n);
                        for (source.*, rows) |*elem, *row|
                            try Codec(E).visit(.construct, elem, work, view.child(E), limits.child(), row);
                        out.* = rows;
                    }
                },
                else => @compileError("outside experiment: " ++ @typeName(T)),
            }
        }

        // The root owns the concrete workspace for one call. Children never
        // start a new one, rebase the fact sequence or allocate a result.
        pub fn run(
            comptime mode: Mode,
            source: *const T,
            limits: Limits,
            allocator: std.mem.Allocator,
            storage: anytype,
        ) Error!Result {
            storage.* = .{ .backing = storage.backing };
            const work = if (mode == .concrete_storage) storage else storage.interface();
            var l: Layout = .{};
            const v = l.view(mode != .parent_layout);
            try visit(.measure, source, work, v, limits, {});
            if (storage.pending != 0) return error.Inconsistent;
            const block = try l.allocate(allocator);
            errdefer allocator.free(block);
            var value: T = undefined;
            try visit(.construct, source, work, v, limits, &value);
            if (storage.pos != storage.used) return error.Inconsistent;
            try l.finish();
            return .{ .value = value, .block = block, .peak = storage.peak, .sealed = storage.used };
        }

        // Only for the small, bounded fixture declarations used in this proof.
        pub fn automatic(comptime placement: ws.Pending, source: *const T, comptime limits: Limits, allocator: std.mem.Allocator) Error!Result {
            const b = comptime sizing.requirements(T, limits);
            const Cell = b.cell(placement);
            var cells: [if (placement == .suffix) b.peak else b.sealed]Cell = undefined;
            var storage: ws.Storage(Cell, placement) = .{ .backing = .{ .fixed = &cells } };
            return run(.shared, source, limits, allocator, &storage);
        }
    };
}
