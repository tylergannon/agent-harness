const std = @import("std");

const harness_suites = .{
    .{ "test-harness", "Run Wave 0 harness types, codec integration, and Linux syscall probes", "tests/harness.zig" },
    .{ "test-os", "Run comptime OS platform layer (fs, ProcessGroup, SignalTrap, waitReadable) tests", "tests/os_test.zig" },
    .{ "test-catalog", "Run 16-family offline catalog tests", "tests/catalog_test.zig" },
    .{ "test-config", "Run config, starter, selection, and timeout tests", "tests/config_test.zig" },
    .{ "test-store", "Run private session store and durability tests", "tests/store_test.zig" },
    .{ "test-proc", "Run portable process supervision tests", "tests/proc_test.zig" },
    .{ "test-event-stream", "Run EventStream ring buffer, backpressure, cancel, and leak tests", "tests/event_stream_test.zig" },
    .{ "test-agent-harness", "Run store-free AgentHarness, runTurnTyped, and cancel tests", "tests/agent_harness_test.zig" },
    .{ "test-codex-provider", "Run Codex CLI provider tests", "tests/codex_provider_test.zig" },
    .{ "test-session", "Run end-to-end Session API integration tests", "tests/session_test.zig" },
    .{ "test-workflow", "Run Workflow Run/Scope/Session, TapeDriver, RecordDriver, and LiveDriver tests", "tests/workflow_test.zig" },
    .{ "test-cli-args", "Run CLI argument parser inline tests", "src/cli/args.zig" },
    .{ "test-cli-rex", "Run OSC 7501 Rex status emitter inline tests", "src/cli/rex.zig" },
    .{ "test-cli-signals", "Run CLI POSIX signal watcher inline tests", "src/cli/signals.zig" },
    .{ "test-cli", "Run single-process CLI integration tests", "tests/cli_test.zig" },
};

const ModeArtifacts = struct {
    codec_mod: *std.Build.Module,
    clap_mod: *std.Build.Module,
    agent_mod: *std.Build.Module,
    agent_exe: *std.Build.Step.Compile,
    fake_codex_exe: *std.Build.Step.Compile,
    harness_opts: *std.Build.Step.Options,
};

fn buildModeArtifacts(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    export_modules: bool,
) ModeArtifacts {
    const json_dep = b.dependency("json", .{
        .target = target,
        .optimize = optimize,
    });
    const codec_mod = json_dep.module("json");

    const agent_mod = if (export_modules)
        b.addModule("agent", .{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        })
    else
        b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = optimize,
        });
    agent_mod.addImport("codec", codec_mod);

    const clap_dep = b.dependency("clap", .{
        .target = target,
        .optimize = optimize,
    });

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    cli_mod.addImport("agent", agent_mod);
    cli_mod.addImport("codec", codec_mod);
    cli_mod.addImport("clap", clap_dep.module("clap"));

    const agent_exe = b.addExecutable(.{
        .name = "agent",
        .root_module = cli_mod,
    });

    const fake_codex_mod = b.createModule(.{
        .root_source_file = b.path("tests/helpers/fake_codex.zig"),
        .target = target,
        .optimize = optimize,
    });
    const fake_codex_exe = b.addExecutable(.{
        .name = "fake-codex",
        .root_module = fake_codex_mod,
    });

    const harness_opts = b.addOptions();
    harness_opts.addOptionPath("agent_bin", agent_exe.getEmittedBin());
    harness_opts.addOptionPath("fake_codex_bin", fake_codex_exe.getEmittedBin());

    return .{
        .codec_mod = codec_mod,
        .clap_mod = clap_dep.module("clap"),
        .agent_mod = agent_mod,
        .agent_exe = agent_exe,
        .fake_codex_exe = fake_codex_exe,
        .harness_opts = harness_opts,
    };
}

/// `examples/workflow_demo.zig`: one generic workflow function run on `TapeDriver` or `LiveDriver`.
fn addWorkflowDemo(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    arts: ModeArtifacts,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .root_source_file = b.path("examples/workflow_demo.zig"),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("agent", arts.agent_mod);
    return b.addExecutable(.{ .name = "workflow-demo", .root_module = mod });
}

fn addHarnessSuiteRun(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    arts: ModeArtifacts,
    src_path: []const u8,
) *std.Build.Step.Run {
    const mod = b.createModule(.{
        .root_source_file = b.path(src_path),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("agent", arts.agent_mod);
    mod.addImport("codec", arts.codec_mod);
    if (std.mem.eql(u8, src_path, "src/cli/args.zig")) {
        mod.addImport("clap", arts.clap_mod);
    }
    mod.addOptions("build_options", arts.harness_opts);

    const tests = b.addTest(.{ .root_module = mod });
    return b.addRunArtifact(tests);
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const primary = buildModeArtifacts(b, target, optimize, true);

    b.installArtifact(primary.agent_exe);

    const run_cmd = b.addRunArtifact(primary.agent_exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run the agent CLI");
    run_step.dependOn(&run_cmd.step);

    // `zig build workflow-demo [-- --mode live ...]` installs and runs the demo (default `--mode tape`).
    const demo_exe = addWorkflowDemo(b, target, optimize, primary);
    b.installArtifact(demo_exe);
    const demo_run = b.addRunArtifact(demo_exe);
    demo_run.addPassthruArgs();
    const demo_step = b.step("workflow-demo", "Run the Workflow demo (offline tape by default; `-- --mode live` for real codex)");
    demo_step.dependOn(&b.addInstallArtifact(demo_exe, .{}).step);
    demo_step.dependOn(&demo_run.step);

    const test_all = b.step("test", "Run all harness test suites");

    inline for (harness_suites) |suite| {
        const step_name, const desc, const src_path = suite;
        const run_tests = addHarnessSuiteRun(b, target, optimize, primary, src_path);
        const step = b.step(step_name, desc);
        step.dependOn(&run_tests.step);
        test_all.dependOn(&run_tests.step);
    }

    // Default `zig build` installs `agent` and runs the Debug test suite on native targets
    // (keeps `just zig-watch` fast and useful while letting cross-compile `zig build -Dtarget=...` exit 0).
    if (target.query.isNative()) {
        b.getInstallStep().dependOn(test_all);
    }

    // `zig build check` runs all harness suites in both Debug and ReleaseSafe.
    const check_step = b.step("check", "Run all harness suites in Debug and ReleaseSafe");
    inline for (.{ std.builtin.OptimizeMode.Debug, std.builtin.OptimizeMode.ReleaseSafe }) |mode| {
        const mode_arts = buildModeArtifacts(b, target, mode, false);

        inline for (harness_suites) |suite| {
            _, _, const src_path = suite;
            const run_tests = addHarnessSuiteRun(b, target, mode, mode_arts, src_path);
            check_step.dependOn(&run_tests.step);
        }

        // Offline tape demo must pass with zero leaks in every checked mode.
        const mode_demo = b.addRunArtifact(addWorkflowDemo(b, target, mode, mode_arts));
        // The demo resets only its own default cache, isolated by optimization mode.
        mode_demo.addArgs(&.{ "--mode", "tape" });
        check_step.dependOn(&mode_demo.step);
    }
}
