const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const agent = b.addModule("agent", .{
        .root_source_file = b.path("src/agent/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    agent.addImport("codec", b.dependency("codec", .{ .target = target, .optimize = optimize }).module("codec"));

    const cli = b.createModule(.{
        .root_source_file = b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli.addImport("agent", agent);
    cli.addImport("axolotl", b.dependency("axolotl", .{ .target = target, .optimize = optimize }).module("axolotl"));
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    options.addOption([]const u8, "revision", b.option([]const u8, "revision", "Development build Git revision") orelse "");
    cli.addOptions("build_options", options);
    cli.addAnonymousImport("catalog", .{ .root_source_file = b.path("../catalog/models.json") });
    // The committed skills, which a test compares with what the CLI generates.
    for ([_][]const u8{ "agent-boards-peer", "agent-orchestrator" }) |name| {
        cli.addAnonymousImport(b.fmt("skill-{s}", .{name}), .{ .root_source_file = b.path(b.fmt("skills/{s}/SKILL.md", .{name})) });
    }
    const exe = b.addExecutable(.{ .name = "agent", .root_module = cli });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the harness").dependOn(&run.step);

    const example = b.createModule(.{
        .root_source_file = b.path("examples/chat.zig"),
        .target = target,
        .optimize = optimize,
    });
    example.addImport("agent", agent);
    const chat = b.addExecutable(.{ .name = "chat", .root_module = example });
    b.step("chat", "Build the interactive example").dependOn(&b.addInstallArtifact(chat, .{}).step);

    const test_filters = b.option([]const []const u8, "test-filter", "Run only tests whose name contains this substring") orelse &.{};

    const lib_tests = b.addTest(.{ .root_module = agent, .filters = test_filters });
    const run_lib_tests = b.addRunArtifact(lib_tests);
    b.step("test-lib", "Run agent library tests").dependOn(&run_lib_tests.step);

    const cli_tests = b.addTest(.{ .root_module = cli, .filters = test_filters });
    const run_cli_tests = b.addRunArtifact(cli_tests);
    b.step("test-cli", "Run CLI tests").dependOn(&run_cli_tests.step);

    const check = b.step("check", "Build the CLI and run tests");
    check.dependOn(&exe.step);
    check.dependOn(&chat.step);
    check.dependOn(&run_lib_tests.step);
    check.dependOn(&run_cli_tests.step);
}
