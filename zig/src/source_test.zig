const std = @import("std");
test "production dependencies stay within the result region boundary" {
    inline for (.{ "facts", "cursor", "diag", "text", "number", "skip", "key", "node", "encode", "schema", "root", "region" }) |name| {
        const bytes = @embedFile(name ++ ".zig");
        inline for (.{ "std.json", "std.heap", "ArrayList", "BitStack", "Stringify", "Allocator" }) |term| {
            if (comptime std.mem.eql(u8, term, "Allocator") and (std.mem.eql(u8, name, "root") or std.mem.eql(u8, name, "region"))) continue;
            if (std.mem.find(u8, bytes, term) != null) {
                std.debug.print("{s}.zig contains {s}\n", .{ name, term });
                return error.DependencyViolation;
            }
        }
    }
}
