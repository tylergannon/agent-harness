const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const harness = b.addModule("agent_harness", .{ .root_source_file = b.path("src/root.zig"), .target = target });
    const check = b.step("check", "Run offline tests in Debug and ReleaseSafe");

    var safe_bench_gen_run: *std.Build.Step.Run = undefined;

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

        const bench_tests = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path("bench_gen.zig"),
            .target = target,
            .optimize = mode,
        }) });
        const run_bench_tests = b.addRunArtifact(bench_tests);
        check.dependOn(&run_bench_tests.step);
        if (mode == .safe) safe_bench_gen_run = run_bench_tests;
    }

    for ([_][]const u8{ "unsupported", "open", "typo", "presence", "collision", "metadata", "recursive" }, [_][]const u8{
        "Bad.handle: unsupported pointer *u32",
        "Open: unsupported metadata additional_properties",
        "Bad: unknown field vaule",
        "Bad.count: only nullable fields may be omitted",
        "Bad.item: expected object without discriminator field",
        "Bad: json_schema must be a struct",
        "recursive.Node.children: recursive type recursive.Node",
    }) |name, diagnostic| {
        const negative = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("tests/{s}.zig", .{name})),
            .target = target,
            .imports = &.{.{ .name = "agent_harness", .module = harness }},
        }) });
        negative.expect_errors = .{ .contains = diagnostic };
        check.dependOn(&negative.step);
    }

    const git_rev = blk: {
        var code: u8 = 0;
        const out = b.runAllowFail(&.{ "git", "rev-parse", "--short", "HEAD" }, &code, .ignore) catch break :blk "unknown";
        break :blk std.mem.trim(u8, out, " \r\n\t");
    };
    const bench_opts = b.addOptions();
    bench_opts.addOption([]const u8, "git_rev", git_rev);

    const bench_exe = b.addExecutable(.{
        .name = "zig-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench.zig"),
            .target = target,
            .optimize = .safe,
            .imports = &.{.{ .name = "build_options", .module = bench_opts.createModule() }},
        }),
    });
    const install_bench = b.addInstallArtifact(bench_exe, .{});
    install_bench.step.dependOn(&safe_bench_gen_run.step);
    const bench_step = b.step("bench", "Build ReleaseSafe decoder benchmark after bench tests");
    bench_step.dependOn(&install_bench.step);

    const fuzz_tests = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("bench_gen.zig"),
        .target = target,
        .optimize = .safe,
    }) });
    const run_fuzz = b.addRunArtifact(fuzz_tests);
    const fuzz_step = b.step("fuzz", "Run ReleaseSafe decoder fuzz tests");
    fuzz_step.dependOn(&run_fuzz.step);
}
