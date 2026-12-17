const std = @import("std");
const testing = std.testing;
const build_options = @import("build_options");

const CompileResult = struct {
    succeeded: bool,
    stderr: []u8,

    fn deinit(self: CompileResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stderr);
    }
};

fn compileSnippet(allocator: std.mem.Allocator, tmp: *testing.TmpDir, name: []const u8, source: []const u8) !CompileResult {
    const io = testing.io;
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = source });

    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(io, &dir_buf);
    const dir_path = dir_buf[0..dir_len];

    const root_arg = try std.fmt.allocPrint(allocator, "-Mroot={s}/{s}", .{ dir_path, name });
    defer allocator.free(root_arg);
    const codec_arg = try std.fmt.allocPrint(allocator, "-Mcodec={s}", .{build_options.codec_root});
    defer allocator.free(codec_arg);

    const res = try std.process.run(allocator, io, .{
        .argv = &.{
            build_options.zig_exe,
            "build-obj",
            "-fno-emit-bin",
            "--dep",
            "codec",
            root_arg,
            codec_arg,
        },
    });
    allocator.free(res.stdout);
    return .{
        .succeeded = res.term.success(),
        .stderr = res.stderr,
    };
}

fn expectCompileFail(tmp: *testing.TmpDir, name: []const u8, body: []const u8) !void {
    const source = try std.fmt.allocPrint(testing.allocator,
        \\const std = @import("std");
        \\const codec = @import("codec");
        \\{s}
        \\
    , .{body});
    defer testing.allocator.free(source);

    const res = try compileSnippet(testing.allocator, tmp, name, source);
    defer res.deinit(testing.allocator);

    if (res.succeeded) {
        std.debug.print("EXPECTED COMPILE FAILURE FOR {s}, BUT IT SUCCEEDED!\n", .{name});
        return error.TestUnexpectedResult;
    }
    // Guard against broken harness/syntax errors masquerading as semantic rejections
    if (std.mem.find(u8, res.stderr, "error:") == null or
        std.mem.find(u8, res.stderr, "expected ") != null or
        std.mem.find(u8, res.stderr, "FileNotFound") != null)
    {
        std.debug.print("UNEXPECTED STDERR FOR {s}:\n{s}\n", .{ name, res.stderr });
        return error.TestUnexpectedResult;
    }
}

fn expectCompilePass(tmp: *testing.TmpDir, name: []const u8, body: []const u8) !void {
    const source = try std.fmt.allocPrint(testing.allocator,
        \\const std = @import("std");
        \\const codec = @import("codec");
        \\{s}
        \\
    , .{body});
    defer testing.allocator.free(source);

    const res = try compileSnippet(testing.allocator, tmp, name, source);
    defer res.deinit(testing.allocator);

    if (!res.succeeded) {
        std.debug.print("EXPECTED COMPILE SUCCESS FOR {s}, FAILED WITH:\n{s}\n", .{ name, res.stderr });
        return error.TestUnexpectedResult;
    }
}

test "compile-fail positive control compiles cleanly" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    try expectCompilePass(&tmp, "positive.zig",
        \\const Ok = struct { x: u32, name: []const u8 };
        \\export fn force() usize {
        \\    return @sizeOf(codec.Codec(Ok).Workspace);
        \\}
    );
}

test "compile-fail rejects unsupported Zig types" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const cases = [_]struct { file: []const u8, code: []const u8 }{
        .{
            .file = "packed_struct.zig",
            .code =
            \\const Bad = packed struct { a: u4, b: u4 };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "extern_struct.zig",
            .code =
            \\const Bad = extern struct { a: u32 };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "tuple.zig",
            .code =
            \\const Bad = struct { u32, bool };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "comptime_field.zig",
            .code =
            \\const Bad = struct { comptime x: u32 = 1, y: u32 };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "non_slice_ptr.zig",
            .code =
            \\const Bad = struct { p: *const u32 };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "sentinel_slice.zig",
            .code =
            \\const Bad = struct { s: [:0]const u8 };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "overaligned.zig",
            .code =
            \\const Big = struct { a: u8 align(128) };
            \\const Bad = struct { items: []const Big };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "nested_optional.zig",
            .code =
            \\const Bad = struct { x: ??u32 };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "omittable_non_nullable.zig",
            .code =
            \\const Bad = struct {
            \\    pub const json_schema = .{ .fields = .{ .x = .{ .required = false } } };
            \\    x: u32,
            \\};
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "empty_enum.zig",
            .code =
            \\const Bad = enum {};
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "non_exhaustive_enum.zig",
            .code =
            \\const Bad = enum(u8) { a = 0, _ };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "empty_union.zig",
            .code =
            \\const Bad = union(enum) {};
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "non_struct_union_payload.zig",
            .code =
            \\const Bad = union(enum) { a: u32 };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "invalid_utf8_field.zig",
            .code =
            \\const Bad = struct { @"\xff": u32 };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "discriminator_collision_default.zig",
            .code =
            \\const Bad = union(enum) { a: struct { type: u32 } };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "discriminator_collision_custom.zig",
            .code =
            \\const Bad = union(enum) {
            \\    pub const json_schema = .{ .discriminator = "kind" };
            \\    a: struct { kind: u32 },
            \\};
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "unknown_json_schema_key.zig",
            .code =
            \\const Bad = struct {
            \\    pub const json_schema = .{ .not_a_real_option = true };
            \\    x: u32,
            \\};
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "max_items_on_text.zig",
            .code =
            \\const Bad = struct {
            \\    pub const json_schema = .{ .fields = .{ .s = .{ .max_items = 4 } } };
            \\    s: []const u8,
            \\};
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "max_items_on_map.zig",
            .code =
            \\const Bad = struct {
            \\    pub const json_schema = .{ .fields = .{ .m = .{ .max_items = 4 } } };
            \\    m: codec.Map(u32),
            \\};
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "map_invalid_value.zig",
            .code =
            \\const Bad = codec.Map(*const u32);
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "map_overaligned_value.zig",
            .code =
            \\const Big = struct { x: u8 align(128) };
            \\const Bad = codec.Map(Big);
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
        .{
            .file = "union_map_payload.zig",
            .code =
            \\const Bad = union(enum) { a: codec.Map(u32) };
            \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
            ,
        },
    };

    for (cases) |tc| {
        try expectCompileFail(&tmp, tc.file, tc.code);
    }
}

test "compile-fail enforces scratch contracts and lazy decode() stack threshold" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // .scratch = .bounded on genuinely unbounded nested-slice type (cells == null)
    try expectCompileFail(&tmp, "bounded_on_unbounded.zig",
        \\const Inner = struct { ys: []const u32 };
        \\const Bad = struct {
        \\    pub const json_schema = .{ .scratch = .bounded };
        \\    xs: []const Inner,
        \\};
        \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
    );

    // .scratch = .bounded on recursive type
    try expectCompileFail(&tmp, "bounded_on_recursive.zig",
        \\const Node = struct {
        \\    pub const json_schema = .{ .scratch = .bounded };
        \\    name: []const u8,
        \\    next: []const Node,
        \\};
        \\export fn f() usize { return @sizeOf(codec.Codec(Node).Workspace); }
    );

    // .scratch = .bounded on struct containing codec.Map(V)
    try expectCompileFail(&tmp, "bounded_on_map.zig",
        \\const Bad = struct {
        \\    pub const json_schema = .{ .scratch = .bounded };
        \\    m: codec.Map(u32),
        \\};
        \\export fn f() usize { return @sizeOf(codec.Codec(Bad).Workspace); }
    );

    // codec.Map(V): decodeWithWorkspace + encode + writeSchema compile, decode() fails
    try expectCompilePass(&tmp, "map_other_methods.zig",
        \\const M = codec.Map(u32);
        \\fn useAll(a: std.mem.Allocator, w: *std.Io.Writer, inp: []const u8) !void {
        \\    const C = codec.Codec(M);
        \\    var ws = C.Workspace.init(a);
        \\    defer ws.deinit();
        \\    const v = try C.decodeWithWorkspace(a, &ws, inp, null);
        \\    try C.encode(w, v);
        \\    try C.writeSchema(w, .{});
        \\}
        \\export fn trigger() void {
        \\    var buf: [8]u8 = undefined;
        \\    var w = std.Io.Writer.fixed(&buf);
        \\    useAll(std.heap.page_allocator, &w, "") catch {};
        \\}
    );

    try expectCompileFail(&tmp, "map_decode_fails.zig",
        \\const M = codec.Map(u32);
        \\export fn trigger() void {
        \\    _ = codec.Codec(M).decode(std.heap.page_allocator, "", null) catch {};
        \\}
    );

    // .scratch = .{ .max_bytes = N } exact passes, 1-byte shortfall fails
    try expectCompilePass(&tmp, "max_bytes_exact.zig",
        \\const Base = struct {
        \\    pub const json_schema = .{ .fields = .{ .items = .{ .max_items = 10 } } };
        \\    items: []const u32,
        \\};
        \\const Exact = struct {
        \\    pub const json_schema = .{
        \\        .scratch = .{ .max_bytes = @sizeOf(codec.Codec(Base).Workspace) },
        \\        .fields = .{ .items = .{ .max_items = 10 } },
        \\    };
        \\    items: []const u32,
        \\};
        \\export fn f() usize { return @sizeOf(codec.Codec(Exact).Workspace); }
    );

    try expectCompileFail(&tmp, "max_bytes_shortfall.zig",
        \\const Base = struct {
        \\    pub const json_schema = .{ .fields = .{ .items = .{ .max_items = 10 } } };
        \\    items: []const u32,
        \\};
        \\const Short = struct {
        \\    pub const json_schema = .{
        \\        .scratch = .{ .max_bytes = @sizeOf(codec.Codec(Base).Workspace) - 1 },
        \\        .fields = .{ .items = .{ .max_items = 10 } },
        \\    };
        \\    items: []const u32,
        \\};
        \\export fn f() usize { return @sizeOf(codec.Codec(Short).Workspace); }
    );

    // Unbounded/recursive type: decodeWithWorkspace + encode + writeSchema compile, decode() fails
    try expectCompilePass(&tmp, "unbounded_other_methods.zig",
        \\const Node = struct { name: []const u8, next: []const Node };
        \\fn useAll(a: std.mem.Allocator, w: *std.Io.Writer, inp: []const u8) !void {
        \\    const C = codec.Codec(Node);
        \\    var ws = C.Workspace.init(a);
        \\    defer ws.deinit();
        \\    const v = try C.decodeWithWorkspace(a, &ws, inp, null);
        \\    try C.encode(w, v);
        \\    try C.writeSchema(w, .{});
        \\}
        \\export fn trigger() void {
        \\    var buf: [8]u8 = undefined;
        \\    var w = std.Io.Writer.fixed(&buf);
        \\    useAll(std.heap.page_allocator, &w, "") catch {};
        \\}
    );

    try expectCompileFail(&tmp, "unbounded_decode_fails.zig",
        \\const Node = struct { name: []const u8, next: []const Node };
        \\export fn trigger() void {
        \\    _ = codec.Codec(Node).decode(std.heap.page_allocator, "", null) catch {};
        \\}
    );

    // Bounded type with Workspace > 4096 bytes: decodeWithWorkspace/encode/writeSchema compile, decode() fails
    try expectCompilePass(&tmp, "large_bounded_other_methods.zig",
        \\const Item = struct {
        \\    pub const json_schema = .{ .fields = .{ .inner = .{ .max_items = 4 } } };
        \\    inner: []const u32,
        \\};
        \\const HugeBounded = struct {
        \\    pub const json_schema = .{ .fields = .{ .outer = .{ .max_items = 2500 } } };
        \\    outer: []const Item,
        \\};
        \\comptime {
        \\    if (@sizeOf(codec.Codec(HugeBounded).Workspace) <= codec.default_stack_threshold)
        \\        @compileError("test setup: expected Workspace > 4096B");
        \\}
        \\fn useAll(a: std.mem.Allocator, w: *std.Io.Writer, inp: []const u8) !void {
        \\    const C = codec.Codec(HugeBounded);
        \\    var ws: C.Workspace = .{};
        \\    defer ws.deinit();
        \\    const v = try C.decodeWithWorkspace(a, &ws, inp, null);
        \\    try C.encode(w, v);
        \\    try C.writeSchema(w, .{});
        \\}
        \\export fn trigger() void {
        \\    var buf: [8]u8 = undefined;
        \\    var w = std.Io.Writer.fixed(&buf);
        \\    useAll(std.heap.page_allocator, &w, "") catch {};
        \\}
    );

    try expectCompileFail(&tmp, "large_bounded_decode_fails.zig",
        \\const Item = struct {
        \\    pub const json_schema = .{ .fields = .{ .inner = .{ .max_items = 4 } } };
        \\    inner: []const u32,
        \\};
        \\const HugeBounded = struct {
        \\    pub const json_schema = .{ .fields = .{ .outer = .{ .max_items = 2500 } } };
        \\    outer: []const Item,
        \\};
        \\export fn trigger() void {
        \\    _ = codec.Codec(HugeBounded).decode(std.heap.page_allocator, "", null) catch {};
        \\}
    );
}
