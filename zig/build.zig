const std = @import("std");

const codec_suites = .{
    .{ "test-unit", "Run codec unit and contract tests", "tests/main.zig", true, false },
    .{ "test-compile-fail", "Run codec compile-fail contract tests", "tests/compile_fail.zig", false, true },
    .{ "test-fuzz", "Run randomized round-trip stability tests", "tests/fuzz.zig", true, false },
    .{ "test-adversarial", "Run invalid and adversarial input tests", "tests/adversarial.zig", true, false },
};

const harness_suites = .{
    .{ "test-harness", "Run Wave 0 harness types and Linux syscall probes", "tests/harness.zig" },
    .{ "test-codec-map", "Run codec.Map(V) unit, encode-bounds, and UAF tests", "tests/codec_map_test.zig" },
    .{ "test-catalog", "Run 16-family offline catalog tests", "tests/catalog_test.zig" },
    .{ "test-config", "Run config, starter, selection, and timeout tests", "tests/config_test.zig" },
    .{ "test-store", "Run private session store and durability tests", "tests/store_test.zig" },
    .{ "test-proc", "Run Linux process supervision tests", "tests/proc_test.zig" },
    .{ "test-codex-provider", "Run Codex CLI provider tests", "tests/codex_provider_test.zig" },
    .{ "test-session", "Run end-to-end Session API integration tests", "tests/session_test.zig" },
    .{ "test-cli", "Run single-process CLI integration tests", "tests/cli_test.zig" },
};

const ModeArtifacts = struct {
    codec_mod: *std.Build.Module,
    agent_mod: *std.Build.Module,
    fixtures_mod: *std.Build.Module,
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
    const codec_mod = if (export_modules)
        b.addModule("codec", .{
            .root_source_file = b.path("src/codec/root.zig"),
            .target = target,
            .optimize = optimize,
        })
    else
        b.createModule(.{
            .root_source_file = b.path("src/codec/root.zig"),
            .target = target,
            .optimize = optimize,
        });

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

    const fixtures_mod = b.createModule(.{
        .root_source_file = b.path("experiments/fixtures/root.zig"),
        .target = target,
        .optimize = optimize,
    });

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
        .agent_mod = agent_mod,
        .fixtures_mod = fixtures_mod,
        .agent_exe = agent_exe,
        .fake_codex_exe = fake_codex_exe,
        .harness_opts = harness_opts,
    };
}

fn addCodecSuiteRun(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    codec_mod: *std.Build.Module,
    fixtures_mod: *std.Build.Module,
    cf_options: *std.Build.Step.Options,
    src_path: []const u8,
    needs_fixtures: bool,
    needs_opts: bool,
) *std.Build.Step.Run {
    const mod = b.createModule(.{
        .root_source_file = b.path(src_path),
        .target = target,
        .optimize = optimize,
    });
    mod.addImport("codec", codec_mod);
    if (needs_fixtures) mod.addImport("fixtures", fixtures_mod);
    if (needs_opts) mod.addOptions("build_options", cf_options);

    const tests = b.addTest(.{ .root_module = mod });
    const run_tests = b.addRunArtifact(tests);
    if (needs_opts) run_tests.has_side_effects = true;
    return run_tests;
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

    const cf_options = b.addOptions();
    cf_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    cf_options.addOptionPath("codec_root", b.path("src/codec/root.zig"));

    const test_all = b.step("test", "Run all codec and harness test suites");

    inline for (codec_suites) |suite| {
        const step_name, const desc, const src_path, const needs_fixtures, const needs_opts = suite;
        const run_tests = addCodecSuiteRun(
            b,
            target,
            optimize,
            primary.codec_mod,
            primary.fixtures_mod,
            cf_options,
            src_path,
            needs_fixtures,
            needs_opts,
        );
        const step = b.step(step_name, desc);
        step.dependOn(&run_tests.step);
        test_all.dependOn(&run_tests.step);
    }

    inline for (harness_suites) |suite| {
        const step_name, const desc, const src_path = suite;
        const run_tests = addHarnessSuiteRun(b, target, optimize, primary, src_path);
        const step = b.step(step_name, desc);
        step.dependOn(&run_tests.step);
        test_all.dependOn(&run_tests.step);
    }

    // Default `zig build` installs `agent` and runs the Debug test suite (keeps `just zig-watch` fast and useful).
    b.getInstallStep().dependOn(test_all);

    // `zig build check` runs all codec, fixture, and harness suites in both Debug and ReleaseSafe.
    const check_step = b.step("check", "Run all suites and fixture tests in Debug and ReleaseSafe");
    inline for (.{ std.builtin.OptimizeMode.Debug, std.builtin.OptimizeMode.ReleaseSafe }) |mode| {
        const mode_arts = buildModeArtifacts(b, target, mode, false);

        const fix_tests = b.addTest(.{
            .root_module = b.createModule(.{
                .root_source_file = b.path("experiments/fixtures/tests.zig"),
                .target = target,
                .optimize = mode,
            }),
        });
        check_step.dependOn(&b.addRunArtifact(fix_tests).step);

        inline for (codec_suites) |suite| {
            _, _, const src_path, const needs_fixtures, const needs_opts = suite;
            const run_tests = addCodecSuiteRun(
                b,
                target,
                mode,
                mode_arts.codec_mod,
                mode_arts.fixtures_mod,
                cf_options,
                src_path,
                needs_fixtures,
                needs_opts,
            );
            check_step.dependOn(&run_tests.step);
        }

        inline for (harness_suites) |suite| {
            _, _, const src_path = suite;
            const run_tests = addHarnessSuiteRun(b, target, mode, mode_arts, src_path);
            check_step.dependOn(&run_tests.step);
        }
    }

    // `zig build fuzz` runs fuzz, adversarial, and codec.Map suites in ReleaseSafe.
    const fuzz_step = b.step("fuzz", "Run randomized stability and adversarial suites in ReleaseSafe");
    {
        const rs_arts = buildModeArtifacts(b, target, .ReleaseSafe, false);
        inline for (.{ "tests/fuzz.zig", "tests/adversarial.zig" }) |src_path| {
            const run_tests = addCodecSuiteRun(b, target, .ReleaseSafe, rs_arts.codec_mod, rs_arts.fixtures_mod, cf_options, src_path, true, false);
            fuzz_step.dependOn(&run_tests.step);
        }
        const map_tests = addHarnessSuiteRun(b, target, .ReleaseSafe, rs_arts, "tests/codec_map_test.zig");
        fuzz_step.dependOn(&map_tests.step);
    }

    // `zig build bench` runs the standalone 5-workload TSV benchmark.
    const bench_mod = b.createModule(.{
        .root_source_file = b.path("bench.zig"),
        .target = target,
        .optimize = optimize,
    });
    bench_mod.addImport("codec", primary.codec_mod);
    bench_mod.addImport("fixtures", primary.fixtures_mod);
    const bench_exe = b.addExecutable(.{
        .name = "bench",
        .root_module = bench_mod,
    });
    const run_bench = b.addRunArtifact(bench_exe);
    const bench_step = b.step("bench", "Run codec benchmark suite");
    bench_step.dependOn(&run_bench.step);

    // `zig build bench-compare [-Dlalinsky=/path/to/src/json.zig]` compares ours vs lalinsky/json.zig & std.json.
    const lalinsky_path = b.option(
        []const u8,
        "lalinsky",
        "Path to lalinsky/json.zig src/json.zig for head-to-head comparison",
    );
    const compare_opts = b.addOptions();
    compare_opts.addOption(bool, "has_lalinsky", lalinsky_path != null);

    const compare_mod = b.createModule(.{
        .root_source_file = b.path("bench_compare.zig"),
        .target = target,
        .optimize = optimize,
    });
    compare_mod.addImport("codec", primary.codec_mod);
    compare_mod.addImport("fixtures", primary.fixtures_mod);
    compare_mod.addOptions("build_options", compare_opts);
    if (lalinsky_path) |lp| {
        const lalinsky_mod = b.createModule(.{
            .root_source_file = .{ .cwd_relative = lp },
            .target = target,
            .optimize = optimize,
        });
        compare_mod.addImport("lalinsky", lalinsky_mod);
    }

    const compare_exe = b.addExecutable(.{
        .name = "bench-compare",
        .root_module = compare_mod,
    });
    const run_compare = b.addRunArtifact(compare_exe);
    const compare_step = b.step("bench-compare", "Compare codec throughput and allocations vs lalinsky/json.zig and std.json");
    compare_step.dependOn(&run_compare.step);
}
