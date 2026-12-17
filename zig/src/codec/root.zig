const std = @import("std");
const diag = @import("diag.zig");
const meta = @import("meta.zig");
const layout = @import("layout.zig");
const workspace = @import("workspace.zig");
const decode_mod = @import("decode.zig");
const encode_mod = @import("encode.zig");
const schema_mod = @import("schema.zig");

pub const max_depth: usize = diag.max_depth;
pub const default_stack_threshold: usize = 4096;

pub const WireError = diag.WireError;
pub const Reason = diag.Reason;
pub const ResourceError = diag.ResourceError;
pub const DecodeError = diag.DecodeError;
pub const EncodeError = diag.EncodeError;
pub const Segment = diag.Segment;
pub const Diagnostic = diag.Diagnostic;
pub const SchemaOptions = meta.SchemaOptions;
pub const FixedWorkspace = workspace.FixedWorkspace;
pub const ExpandableWorkspace = workspace.ExpandableWorkspace;

/// Bounded dynamic JSON string-keyed map (max 256 entries) decoded in a single
/// result allocation alongside the enclosing type.
pub fn Map(comptime V: type) type {
    return struct {
        pub const Entry = struct {
            key: []const u8,
            value: V,
        };
        pub const Value = V;
        pub const max_entries: usize = 256;
        pub const __codec_map_marker = {};

        entries: []const Entry = &.{},

        pub fn get(self: @This(), key: []const u8) ?*const V {
            for (self.entries) |*e| {
                if (e.key.len == key.len and std.mem.eql(u8, e.key, key)) return &e.value;
            }
            return null;
        }

        pub fn len(self: @This()) usize {
            return self.entries.len;
        }
    };
}

pub fn Codec(comptime T: type) type {
    // Eagerly validates T, its reachable graph, json_schema, and any .bounded / .max_bytes claims.
    const info = comptime meta.analyze(T);

    return struct {
        pub const Workspace = workspace.Workspace(info.bounds, info.max_name_bytes);

        /// Automatic fixed stack workspace for small bounded types.
        /// Checked lazily inside decode() so Codec(RecursiveType) still compiles for
        /// decodeWithWorkspace / encode / writeSchema.
        pub fn decode(
            result_allocator: std.mem.Allocator,
            input: []const u8,
            diagnostic: ?*Diagnostic,
        ) DecodeError!T {
            comptime {
                if (!Workspace.is_fixed) {
                    @compileError(@typeName(T) ++ " requires an expandable workspace; use decodeWithWorkspace");
                }
                if (@sizeOf(Workspace) > default_stack_threshold) {
                    @compileError(std.fmt.comptimePrint(
                        "{s} workspace is {d} bytes (exceeds default_stack_threshold {d}); use decodeWithWorkspace",
                        .{ @typeName(T), @sizeOf(Workspace), default_stack_threshold },
                    ));
                }
            }

            if (comptime info.is_fixed_shape) {
                var name_buf: [info.max_name_bytes]u8 = undefined;
                return decode_mod.decodeFixedRoot(T, input, &name_buf, diagnostic);
            }

            var ws: Workspace = .{};
            return decodeWithWorkspace(result_allocator, &ws, input, diagnostic);
        }

        /// Caller-supplied workspace (reusable across calls).
        /// Accepts *Codec(T).Workspace, *FixedWorkspace(Cell), or *ExpandableWorkspace(Cell).
        pub fn decodeWithWorkspace(
            result_allocator: std.mem.Allocator,
            ws: anytype,
            input: []const u8,
            diagnostic: ?*Diagnostic,
        ) DecodeError!T {
            const W = comptime workspace.validateWorkspacePtr(@TypeOf(ws), info.bounds.largest_value);
            const name_buf = try ws.borrowNames(info.max_name_bytes);

            if (comptime info.is_fixed_shape) {
                return decode_mod.decodeFixedRoot(T, input, name_buf, diagnostic);
            }

            if (comptime @typeInfo(T) == .@"union") {
                if (try decode_mod.tryDecodeFixedUnionRoot(T, input, name_buf, diagnostic)) |val| {
                    return val;
                }
            }

            var mctx = ws.makeMeasureCtx(name_buf, workspace.probeBudget(input.len));
            try decode_mod.measureRoot(T, input, &mctx, diagnostic);

            const facts = try mctx.seal();
            const total = try mctx.buckets.total();

            const block: []align(info.max_align) u8 = if (total == 0)
                &.{}
            else
                result_allocator.alignedAlloc(u8, .fromByteUnits(info.max_align), total) catch return error.OutOfMemory;
            errdefer if (total != 0) result_allocator.free(block);

            const cursors = try layout.BucketCursors.init(mctx.buckets, block);
            var cctx: workspace.ConstructCtx(W.Cell) = .{
                .facts = facts,
                .name_buf = name_buf,
                .cursors = cursors,
            };
            return decode_mod.constructRoot(T, input, &cctx, diagnostic);
        }

        pub fn encode(writer: *std.Io.Writer, value: T) EncodeError!void {
            return encode_mod.encode(T, writer, value);
        }

        pub fn writeSchema(writer: *std.Io.Writer, options: SchemaOptions) std.Io.Writer.Error!void {
            return schema_mod.writeSchema(T, info, writer, options);
        }
    };
}
