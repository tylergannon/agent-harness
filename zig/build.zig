const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const harness = b.addModule("agent_harness", .{ .root_source_file = b.path("src/root.zig"), .target = target });
    const internal = b.createModule(.{ .root_source_file = b.path("src/internal.zig"), .target = target });
    const check = b.step("check", "Run offline tests in Debug and ReleaseSafe");
    for ([_]std.builtin.Optimize{ .debug, .safe }) |mode| {
        inline for (.{ .{ "tests.zig", "agent_harness", harness }, .{ "src/unit.zig", "internal", internal } }) |suite| {
            const tests = b.addTest(.{ .root_module = b.createModule(.{ .root_source_file = b.path(suite[0]), .target = target, .optimize = mode, .imports = &.{.{ .name = suite[1], .module = suite[2] }} }) });
            const run = b.addRunArtifact(tests);
            check.dependOn(&run.step);
            if (mode == .debug) b.default_step.dependOn(&run.step);
        }
    }
    inline for (.{
        .{ "cycle", "JSON $.children[]: cycle" },
        .{ "duplicate", "JSON $.a: duplicate wire name" },
        .{ "collision", "JSON $.a: discriminator collision" },
        .{ "address_space", "JSON $.bad: unsupported pointer" },
        .{ "pointer", "JSON $.bad: unsupported pointer" },
        .{ "optional", "JSON $.bad: nested optional" },
        .{ "presence", "JSON $.x: omittable non-nullable field" },
        .{ "metadata", "JSON $.x: bad metadata" },
        .{ "integer", "JSON $.x: integer width outside 1-64" },
        .{ "float", "JSON $.x: unsupported float" },
    }) |case| {
        const obj = b.addObject(.{ .name = case[0], .root_module = b.createModule(.{ .root_source_file = b.path("tests/compile_fail/" ++ case[0] ++ ".zig"), .target = target, .imports = &.{.{ .name = "internal", .module = internal }} }) });
        obj.expect_errors = .{ .contains = case[1] };
        check.dependOn(&obj.step);
    }
}
