const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const agent = b.addModule("agent", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });
    agent.addImport("codec", b.dependency("codec", .{ .target = target, .optimize = optimize }).module("codec"));

    const cli = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli.addImport("agent", agent);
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

    const check = b.step("check", "Build the CLI and run tests");
    check.dependOn(&exe.step);
    check.dependOn(&chat.step);
    const tests = b.addTest(.{ .root_module = agent });
    check.dependOn(&b.addRunArtifact(tests).step);
    const cli_tests = b.addTest(.{ .root_module = cli });
    check.dependOn(&b.addRunArtifact(cli_tests).step);
}
