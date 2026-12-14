const std = @import("std");
const shape = @import("shape.zig");
const write = @import("write.zig");
const read = @import("read.zig");
const Allocator = std.mem.Allocator;
const Json = std.json.Stringify;

/// Compile-time model answer contract. All functions operate on caller-owned state.
pub fn Codec(comptime T: type) type {
    @setEvalBranchQuota(500_000);
    const required = shape.check(T, @typeName(T), &.{});
    return struct {
        pub const Diagnostic = read.Diagnostic(T);

        /// Structural subset only. Provider-specific quotas still apply.
        pub const strict_shape = @typeInfo(T) == .@"struct" and required;

        /// Emit one value into the current JSON stream.
        pub fn writeSchema(w: *Json) !void {
            try write.checkOptions(w);
            try write.schema(T, w, null, null);
        }

        pub fn encode(w: *Json, value: T) !void {
            try write.checkOptions(w);
            try write.value(T, w, value, null);
        }

        /// All returned slices belong to result. Input and scratch may be reused on return.
        pub fn decode(result: Allocator, scratch: Allocator, input: []const u8) !T {
            return read.decode(T, result, scratch, input, null);
        }

        /// Same ownership as decode. On error, inspect the caller-owned location.
        pub fn decodeWithDiagnostic(result: Allocator, scratch: Allocator, input: []const u8, diagnostic: *Diagnostic) !T {
            return read.decode(T, result, scratch, input, diagnostic);
        }
    };
}
