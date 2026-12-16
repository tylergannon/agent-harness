const std = @import("std");
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const harness = b.addModule("agent_harness", .{ .root_source_file = b.path("src/root.zig"), .target = target });
    const internal = b.createModule(.{ .root_source_file = b.path("src/internal.zig"), .target = target });
    const guard = b.createModule(.{ .root_source_file = b.path("src/guard_test.zig"), .target = target });
    const bench = b.addExecutable(.{ .name = "json-bench", .root_module = b.createModule(.{
        .root_source_file = b.path("bench.zig"),
        .target = target,
        .optimize = .safe,
        .imports = &.{ .{ .name = "internal", .module = internal }, .{ .name = "guard", .module = guard } },
    }) });
    b.step("bench", "Measure five prepared JSON workloads").dependOn(&b.addRunArtifact(bench).step);
    const fuzz = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("fixtures/fuzz.zig"),
        .target = target,
        .optimize = .safe,
        .imports = &.{ .{ .name = "agent_harness", .module = harness }, .{ .name = "guard", .module = guard } },
    }) });
    b.step("fuzz", "Run extended typed answers and mutations").dependOn(&b.addRunArtifact(fuzz).step);
    const check = b.step("check", "Run offline tests in Debug and ReleaseSafe");
    const proofs = b.step("proofs", "Run private reader component tests in Debug and ReleaseSafe");
    const experiments = b.step("experiments", "Test the standalone alignment bucket experiment");
    for ([_]std.builtin.Optimize{ .debug, .safe }) |mode| {
        const memory = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("experiments/alignment-buckets/tests.zig"),
            .target = target,
            .optimize = mode,
        }) });
        const run_memory = b.addRunArtifact(memory);
        experiments.dependOn(&run_memory.step);
        check.dependOn(&run_memory.step);
        if (mode == .debug) b.default_step.dependOn(&run_memory.step);

        inline for (.{
            .{ "tests.zig", "agent_harness", harness },
            .{ "src/unit.zig", "internal", internal },
            .{ "proofs.zig", "internal", internal },
        }) |suite| {
            const tests = b.addTest(.{ .root_module = b.createModule(.{
                .root_source_file = b.path(suite[0]),
                .target = target,
                .optimize = mode,
                .imports = &.{ .{ .name = suite[1], .module = suite[2] }, .{ .name = "guard", .module = guard } },
            }) });
            const run = b.addRunArtifact(tests);
            check.dependOn(&run.step);
            if (comptime std.mem.eql(u8, suite[0], "proofs.zig")) proofs.dependOn(&run.step);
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
        const obj = b.addObject(.{ .name = case[0], .root_module = b.createModule(.{
            .root_source_file = b.path("tests/compile_fail/" ++ case[0] ++ ".zig"),
            .target = target,
            .imports = &.{.{ .name = "internal", .module = internal }},
        }) });
        obj.expect_errors = .{ .contains = case[1] };
        check.dependOn(&obj.step);
    }
}
