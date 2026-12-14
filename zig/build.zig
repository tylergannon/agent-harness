const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const harness = b.addModule("agent_harness", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
    });
    const check = b.step("check", "Run offline tests in Debug and ReleaseSafe");

    for ([_]std.builtin.Optimize{ .debug, .safe }) |mode| {
        const tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("tests.zig"),
            .target = target,
            .optimize = mode,
            .imports = &.{.{ .name = "agent_harness", .module = harness }},
        }) });
        const run = b.addRunArtifact(tests);
        check.dependOn(&run.step);
        if (mode == .debug) b.default_step.dependOn(&run.step);
    }
}
