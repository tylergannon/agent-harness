const std = @import("std");
const t = std.testing;
const fixtures = @import("fixtures");
const f = fixtures.types;
const ws = @import("workspace.zig");
const layout = @import("layout.zig");
const sizing = @import("bounds.zig");
const codec = @import("codec.zig");
const Codec = codec.Codec;
const limits = sizing.Limits{ .items = 8, .text_bytes = 64 };

const report = f.Report{ .groups = &.{
    .{ .name = "Alice", .scores = &.{ 1, 2, 3 } },
    .{ .name = "Bob", .scores = &.{ 4, 5 } },
} };

test "shared report has three facts, five live cells and 92 result bytes" {
    var cells: [5]u16 = undefined;
    var w = ws.Fixed(u16, .suffix){ .buffer = .{ .cells = &cells } };
    const r = try Codec(f.Report).run(.projected, &report, limits, t.allocator, &w);
    defer t.allocator.free(r.block);
    try t.expectEqualDeep(report, r.value);
    try t.expectEqualSlices(u16, &.{ 2, 3, 2 }, (try w.seal()).remaining);
    try t.expectEqual(5, r.peak);
    try t.expectEqual(92, r.block.len);
    try t.expectEqualStrings("AliceBob", r.block[84..]);
    try t.expectEqual(@intFromPtr(r.block.ptr) + 64, @intFromPtr(r.value.groups[0].scores.ptr));
    try t.expectEqual(@intFromPtr(r.block.ptr) + 76, @intFromPtr(r.value.groups[1].scores.ptr));
}

// Independent handwritten oracle. First add extents, then check every
// nonempty pointer against an absolute address, including equal-sized runs.
const Oracle = struct {
    eight: usize = 0,
    four: usize = 0,
    two: usize = 0,
    text: usize = 0,
    facts: [32]usize = undefined,
    used: usize = 0,
    check: bool = false,

    fn claim(o: *Oracle, cursor: *usize, items: anytype, stride: usize) !void {
        if (o.check and items.len != 0) try t.expectEqual(cursor.*, @intFromPtr(items.ptr));
        cursor.* += items.len * stride;
        o.facts[o.used] = items.len;
        o.used += 1;
    }

    fn string(o: *Oracle, s: []const u8) !void {
        if (o.check and s.len != 0) try t.expectEqual(o.text, @intFromPtr(s.ptr));
        o.text += s.len;
    }

    fn employee(o: *Oracle, e: f.Employee) !void {
        try o.string(e.name);
        try o.claim(&o.eight, e.aliases, 16);
        for (e.aliases) |alias| try o.string(alias);
        try o.claim(&o.eight, e.scores, 8);
        try o.claim(&o.two, e.permissions, 2);
    }

    fn walk(o: *Oracle, value: anytype) !void {
        switch (@TypeOf(value)) {
            f.Employee => try o.employee(value),
            f.Company => {
                try o.claim(&o.eight, value.employees, 64);
                for (value.employees) |e| try o.employee(e);
                try o.claim(&o.eight, value.revenue, 8);
            },
            f.Committee => {
                try o.employee(value.chair);
                try o.claim(&o.eight, value.members, 64);
                for (value.members) |e| try o.employee(e);
                try o.claim(&o.four, value.votes, 4);
            },
            else => unreachable,
        }
    }

    fn verify(o: *const Oracle, value: anytype, r: anytype) !void {
        try t.expectEqualDeep(value, r.value);
        try t.expectEqual(o.used, r.sealed);
        try t.expectEqual(o.eight + o.four + o.two + o.text, r.block.len);
        const base = @intFromPtr(r.block.ptr);
        var offsets = Oracle{
            .check = true,
            .eight = base,
            .four = base + o.eight,
            .two = base + o.eight + o.four,
            .text = base + o.eight + o.four + o.two,
        };
        try offsets.walk(r.value);
    }
};

fn compare(comptime T: type, value: T, comptime Cell: type, comptime mode: codec.Mode, comptime placement: ws.Pending, oracle: *const Oracle) !void {
    var cells: [32]Cell = undefined;
    var list: std.ArrayList(Cell) = .empty;
    defer list.deinit(t.allocator);
    var fixed: ws.Fixed(Cell, placement) = .{ .buffer = .{ .cells = &cells } };
    var growing: ws.Expandable(Cell, placement) = .{ .buffer = .{ .list = &list, .allocator = t.allocator } };
    inline for (.{ &fixed, &growing }) |w| {
        const r = try Codec(T).run(mode, &value, limits, t.allocator, w);
        defer t.allocator.free(r.block);
        try oracle.verify(value, r);
        try t.expectEqual(oracle.used, w.used);
        for ((try w.seal()).remaining, oracle.facts[0..oracle.used]) |actual, expected|
            try t.expectEqual(expected, @as(usize, actual));
    }
}

test "same employee as root, chair and list element across widths, layouts and policies" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    inline for (.{ f.Employee, f.Company, f.Committee }) |T| {
        for (0..32) |seed| {
            defer _ = arena.reset(.retain_capacity);
            const value = try fixtures.generate(T, arena.allocator(), .{ .seed = seed, .escapes = true });
            var oracle: Oracle = .{};
            try oracle.walk(value);
            const auto = try Codec(T).automatic(.suffix, &value, limits, t.allocator);
            defer t.allocator.free(auto.block);
            try oracle.verify(value, auto);
            inline for (.{ u16, u32 }) |Cell| {
                inline for (.{ codec.Mode.projected, .parent_layout }) |mode|
                    inline for (.{ ws.Pending.frame, .suffix }) |placement|
                        try compare(T, value, Cell, mode, placement, &oracle);
            }
        }
    }
}

test "the same child borrows a different two-byte cursor in each parent" {
    var company: layout.Layout(f.Company) = .{};
    var committee: layout.Layout(f.Committee) = .{};
    const a = company.view(true).child(f.Employee);
    const b = committee.view(true).child(f.Employee);
    try t.expect(@TypeOf(a) == @TypeOf(b));
    try t.expect(@TypeOf(company.view(false)) != @TypeOf(committee.view(false)));
    try t.expect(a.bucket(u16) == &company.native[1]);
    try t.expect(b.bucket(u16) == &committee.native[2]);
    try t.expect(b.bucket(f64) == b.bucket([]const u8));
    try t.expect(b.text == &committee.text);
}

const employee = f.Employee{
    .name = "Al",
    .aliases = &.{ "aa", "bb" },
    .scores = &.{ 1, 2 },
    .permissions = &.{ 3, 4 },
};

test "root size combines inline and repeated children, text, rows and pending indices" {
    const cap = sizing.Limits{ .items = 2, .text_bytes = 2 };
    const e = comptime sizing.requirements(f.Employee, cap);
    const c = comptime sizing.requirements(f.Committee, cap);
    try t.expectEqualDeep(sizing.Bounds{ .sealed = 3, .peak = 4, .max_count = 2, .native = 52, .text = 6 }, e);
    try t.expectEqualDeep(sizing.Bounds{ .sealed = 11, .peak = 12, .max_count = 2, .native = 292, .text = 18 }, c);
    try t.expect(e.cell(.suffix) == u2 and c.cell(.suffix) == u4);
    const committee = f.Committee{ .chair = employee, .members = &.{ employee, employee }, .votes = &.{ 7, 8 } };
    const r = try Codec(f.Committee).automatic(.suffix, &committee, cap, t.allocator);
    defer t.allocator.free(r.block);
    try t.expectEqualDeep(committee, r.value);
    try t.expectEqual(310, r.block.len);
    try t.expectEqual(12, r.peak);
    try t.expectEqual(11, r.sealed);

    var bad = committee;
    bad.votes = &.{ 1, 2, 3 };
    try t.expectError(error.LimitExceeded, Codec(f.Committee).automatic(.suffix, &bad, cap, t.allocator));
    bad = committee;
    bad.chair.name = "Ali";
    try t.expectError(error.LimitExceeded, Codec(f.Committee).automatic(.suffix, &bad, cap, t.allocator));
}

test "a u8 child opens slot 300 in a u9 parent" {
    const Parent = struct { earlier: [300][]const u32, last: f.Employee };
    const source = Parent{ .earlier = @splat(&.{}), .last = employee };
    const cap = sizing.Limits{ .items = 200, .text_bytes = 64 };
    const child = comptime sizing.requirements(f.Employee, cap);
    const parent = comptime sizing.requirements(Parent, cap);
    try t.expect(child.cell(.suffix) == u8 and parent.cell(.suffix) == u9);
    try t.expectEqual(304, parent.peak);
    const r = try Codec(Parent).automatic(.suffix, &source, cap, t.allocator);
    defer t.allocator.free(r.block);
    try t.expectEqualDeep(source.last, r.value.last);
    try t.expectEqual(303, r.sealed);
    try t.expectEqual(304, r.peak);
    try t.expect(parent.cell(.frame) == u8);
    const framed = try Codec(Parent).automatic(.frame, &source, cap, t.allocator);
    defer t.allocator.free(framed.block);
    try t.expectEqualDeep(source.last, framed.value.last);
    try t.expectEqual(303, framed.peak);
    var cells: [304]u8 = undefined;
    var w = ws.Fixed(u8, .suffix){ .buffer = .{ .cells = &cells } };
    try t.expectError(error.SizeOverflow, Codec(Parent).run(.projected, &source, cap, t.allocator, &w));
    try t.expectEqual(256, w.used);
}

test "a wide child count fails before narrowing with either backing policy" {
    const items: [256]u16 = @splat(123);
    var value = employee;
    value.permissions = &items;
    const cap = sizing.Limits{ .items = 256, .text_bytes = 64 };
    var cells: [4]u8 = undefined;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(t.allocator);
    var fixed: ws.Fixed(u8, .suffix) = .{ .buffer = .{ .cells = &cells } };
    var growing: ws.Expandable(u8, .suffix) = .{ .buffer = .{ .list = &list, .allocator = t.allocator } };
    inline for (.{ &fixed, &growing }) |w| {
        try t.expectError(error.SizeOverflow, Codec(f.Employee).run(.projected, &value, cap, t.allocator, w));
        try t.expectError(error.Inconsistent, w.seal());
        const ok = try Codec(f.Employee).run(.projected, &employee, cap, t.allocator, w);
        defer t.allocator.free(ok.block);
        try t.expectEqualDeep(employee, ok.value);
    }
    const r = try Codec(f.Employee).automatic(.suffix, &value, cap, t.allocator);
    defer t.allocator.free(r.block);
    try t.expectEqualDeep(value, r.value);
}

test "child growth relocates two parent slots, preserves ordering and recovers after failure" {
    const Root = struct { companies: []const f.Company };
    const input = Root{ .companies = &.{.{ .employees = &.{ employee, employee }, .revenue = &.{42} }} };
    inline for (.{ ws.Pending.suffix, .frame }) |placement| {
        const initial = if (placement == .suffix) 4 else 2;
        var short: [initial]u16 = undefined;
        var fixed: ws.Fixed(u16, placement) = .{ .buffer = .{ .cells = &short } };
        try t.expectError(error.PlanFull, Codec(Root).run(.projected, &input, limits, t.allocator, &fixed));
        try t.expectEqual(2, fixed.pending);

        var fail = t.FailingAllocator.init(t.allocator, .{ .resize_fail_index = 0, .fail_index = 1 });
        const a = fail.allocator();
        var list: std.ArrayList(u16) = .empty;
        defer list.deinit(a);
        try list.ensureTotalCapacityPrecise(a, initial);
        list.items.len = initial;
        var w: ws.Expandable(u16, placement) = .{ .buffer = .{ .list = &list, .allocator = a } };
        try t.expectError(error.OutOfMemory, Codec(Root).run(.projected, &input, limits, t.allocator, &w));
        try t.expectEqual(2, w.pending);
        fail.fail_index = std.math.maxInt(usize);
        const r = try Codec(Root).run(.projected, &input, limits, t.allocator, &w);
        defer t.allocator.free(r.block);
        try t.expectEqual(2, w.moved_with_pending);
        try t.expectEqualSlices(u16, &.{ 1, 2, 2, 2, 2, 2, 2, 2, 1 }, (try w.seal()).remaining);
        @memset(list.items, 0xffff);
        try t.expectEqualDeep(input, r.value);
    }
}

test "inline point needs neither metadata nor result allocation" {
    var fail = t.FailingAllocator.init(t.allocator, .{ .fail_index = 0 });
    const source = f.Point{ .x = 9, .y = 12, .visible = true };
    const r = try Codec(f.Point).automatic(.suffix, &source, limits, fail.allocator());
    try t.expectEqualDeep(source, r.value);
    try t.expectEqual(0, r.block.len);
    try t.expectEqual(0, r.peak);
    try t.expect(!fail.has_induced_failure);
}

test "a nested count alone widens a root with at most two employees" {
    const cap = sizing.Limits{ .items = 2, .text_bytes = 8, .elements = &.{ .items = 256, .text_bytes = 8 } };
    const b = comptime sizing.requirements(f.Company, cap);
    try t.expectEqual(8, b.sealed);
    try t.expectEqual(256, b.max_count);
    try t.expect(b.cell(.frame) == u9 and b.cell(.suffix) == u9);

    const permissions: [257]u16 = @splat(42);
    var staff = [_]f.Employee{employee};
    const company = f.Company{ .employees = &staff, .revenue = &.{ 1, 2 } };
    inline for (.{ ws.Pending.frame, .suffix }) |placement| {
        staff[0].permissions = permissions[0..256];
        const r = try Codec(f.Company).automatic(placement, &company, cap, t.allocator);
        defer t.allocator.free(r.block);
        try t.expectEqualDeep(company, r.value);
        staff[0].permissions = &permissions;
        try t.expectError(error.LimitExceeded, Codec(f.Company).automatic(placement, &company, cap, t.allocator));
        try t.expectEqual(256, r.value.employees[0].permissions.len);
    }
}

test "a measurement-only observer can replace the writer without storing any cells" {
    // Verify the order of closes instead of patching an array. No Cell,
    // buffer, read, reset or seal. The child only uses open and resolve.
    const Observer = struct {
        opened: usize = 0,
        closed: usize = 0,

        pub fn open(o: *@This()) ws.Error!usize {
            defer o.opened += 1;
            return o.opened;
        }

        pub fn resolve(o: *@This(), slot: usize, count: usize) ws.Error!void {
            const slots = [_]usize{ 1, 2, 0 };
            const counts = [_]usize{ 3, 2, 2 };
            if (o.closed == slots.len or slots[o.closed] != slot or counts[o.closed] != count)
                return error.Inconsistent;
            o.closed += 1;
        }
    };

    var observer: Observer = .{};
    var l: layout.Layout(f.Report) = .{};
    try Codec(f.Report).visit(.measure, &report, &observer, l.view(true), limits, {});
    try t.expectEqual(3, observer.opened);
    try t.expectEqual(3, observer.closed);
    try t.expectEqual(8, l.text.bytes);
}

test "different writers seal to one reader type per width" {
    var cells: [1]u8 = undefined;
    var fixed: ws.Fixed(u8, .frame) = .{ .buffer = .{ .cells = &cells } };
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(t.allocator);
    var growing: ws.Expandable(u8, .suffix) = .{ .buffer = .{ .list = &list, .allocator = t.allocator } };
    try t.expect(@TypeOf(fixed) != @TypeOf(growing));
    inline for (.{ &fixed, &growing }) |writer| {
        const slot = try writer.open();
        try t.expectError(error.Inconsistent, writer.seal());
        try t.expectError(error.SizeOverflow, writer.resolve(slot, 256));
        try writer.resolve(slot, 255);
        var reader = try writer.seal();
        try t.expect(@TypeOf(reader) == ws.Reader(u8));
        try t.expectEqual(@as(usize, 255), try reader.read());
        try t.expectError(error.Inconsistent, reader.read());
    }
}
