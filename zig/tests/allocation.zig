const std = @import("std");
const t = std.testing;
const Codec = @import("agent_harness").Codec;
const f = @import("fixtures.zig");
const r = @import("public.zig");
const Allocator = std.mem.Allocator;

fn dispose(a: Allocator, v: anytype) void {
    switch (@TypeOf(v)) {
        f.Config => {
            a.free(v.name);
            if (v.nickname) |s| a.free(s);
            if (v.metadata) |d| a.free(d.message);
            if (v.backup) |d| a.free(d.message);
            if (v.tags) |tags| {
                for (tags) |s| a.free(s);
                a.free(tags);
            }
            if (v.pet) |pet| if (pet == .Dog) a.free(pet.Dog.name);
            if (v.detail) |d| a.free(d.message);
        },
        f.Batch => {
            for (v.events) |event| switch (event) {
                .Created => |x| a.free(x.name),
                .Deleted => |x| a.free(x.id),
            };
            a.free(v.events);
        },
        r.Review => {
            a.free(v.summary);
            if (v.recommendation) |s| a.free(s);
            for (v.findings) |finding| a.free(finding.message);
            a.free(v.findings);
        },
        else => unreachable,
    }
}

fn Sweep(comptime T: type) type {
    return struct {
        fn run(failing: Allocator, fail_result: bool, input: []const u8, expected: ?anyerror) !void {
            const a = if (fail_result) failing else t.allocator;
            const scratch = if (fail_result) t.allocator else failing;
            const v = Codec(T).decode(a, scratch, input) catch |err| {
                if (err == error.OutOfMemory) return err;
                try t.expect(expected != null and expected.? == err);
                return;
            };
            defer dispose(a, v);
            try t.expect(expected == null);
        }
    };
}

test "independent scratch and result failures on success and partial initialization" {
    inline for (.{ f.Config, f.Batch, r.Review }, .{ f.config, f.batch, r.first }, .{
        "{\"name\":\"x\",\"tags\":[\"first\",\"other\"],\"pet\":{\"!kind\":\"Dog\",\"name\":\"dog\"},\"timeout\":0,\"detail\":{\"message\":false}}",
        "{\"events\":[{\"!kind\":\"Created\",\"name\":\"x\"},{\"!kind\":\"Deleted\",\"id\":true}]}",
        r.late,
    }) |T, good, bad| {
        for ([_]bool{ false, true }) |result| {
            try t.checkAllAllocationFailures(t.allocator, Sweep(T).run, .{ result, good, null });
            try t.checkAllAllocationFailures(t.allocator, Sweep(T).run, .{ result, bad, if (T == r.Review) error.Overflow else error.WrongType });
        }
    }
}
