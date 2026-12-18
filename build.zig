const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const test_filter = b.option([]const u8, "test-filter", "Skip tests that do not match this filter");
    const test_filters: []const []const u8 = if (test_filter) |f| b.dupeStrings(&.{f}) else &.{};

    const zmux_dep = b.dependency("zmux", .{
        .target = target,
        .optimize = optimize,
    });
    const zmux_mod = zmux_dep.module("zmux");

    const platform = b.createModule(.{ .root_source_file = b.path("src/platform.zig"), .link_libc = true });
    const repeat = b.createModule(.{ .root_source_file = b.path("src/repeat.zig") });

    const claude_p = b.addModule("claude_p", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    claude_p.addImport("zmux", zmux_mod);
    claude_p.addImport("repeat", repeat);
    claude_p.addImport("platform", platform);
    // zmux's PTY code needs these; attach them to the exported module so
    // external Zig consumers link them without rediscovering the list.
    if (target.result.os.tag == .linux) claude_p.linkSystemLibrary("util", .{});
    if (target.result.os.tag == .macos) claude_p.linkSystemLibrary("proc", .{});

    const exe = b.addExecutable(.{
        .name = "claude-p",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "claude_p", .module = claude_p },
                .{ .name = "zmux", .module = zmux_mod },
            },
        }),
    });

    exe.root_module.addImport("platform", platform);
    b.installArtifact(exe);

    // ------------------------------------------------------------------
    // run
    // ------------------------------------------------------------------
    const run_step = b.step("run", "Run claude-p");
    const run_cmd = b.addRunArtifact(exe);
    run_step.dependOn(&run_cmd.step);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();

    // ------------------------------------------------------------------
    // tests
    // ------------------------------------------------------------------
    const mod_tests = b.addTest(.{ .root_module = claude_p, .filters = test_filters });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const platform_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/platform.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
        }),
        .filters = test_filters,
    });
    const run_platform_tests = b.addRunArtifact(platform_tests);

    const repeat_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/repeat.zig"),
            .target = target,
            .optimize = optimize,
        }),
        .filters = test_filters,
    });
    const run_repeat_tests = b.addRunArtifact(repeat_tests);

    const exe_tests = b.addTest(.{ .root_module = exe.root_module, .filters = test_filters });
    const run_exe_tests = b.addRunArtifact(exe_tests);

    const fixture_options = b.addOptions();
    fixture_options.addOptionPath("claude_p_bin", exe.getEmittedBin());
    const fixture_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fixtures.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "claude_p", .module = claude_p },
                .{ .name = "zmux", .module = zmux_mod },
            },
        }),
        .filters = test_filters,
    });
    fixture_tests.root_module.addImport("repeat", repeat);
    fixture_tests.root_module.addImport("platform", platform);
    fixture_tests.root_module.addOptions("fixture_options", fixture_options);
    const run_fixture_tests = b.addRunArtifact(fixture_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_mod_tests.step);
    test_step.dependOn(&run_platform_tests.step);
    test_step.dependOn(&run_repeat_tests.step);
    test_step.dependOn(&run_exe_tests.step);
    test_step.dependOn(&run_fixture_tests.step);

    // ------------------------------------------------------------------
    // Property-based & fuzz tests (corpus replay in `zig build test-prop`,
    // coverage-guided fuzzing via `zig build test-prop --fuzz`).
    // ------------------------------------------------------------------
    const prop_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/prop_fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "claude_p", .module = claude_p },
                .{ .name = "zmux", .module = zmux_mod },
            },
        }),
        .filters = test_filters,
        // Zig 0.15.2 SanCov PC-guard instrumentation (`--fuzz`) requires the
        // LLVM backend; x86_64-linux Debug defaults to self-hosted without it.
        .use_llvm = true,
    });
    prop_tests.root_module.addImport("repeat", repeat);
    prop_tests.root_module.addImport("platform", platform);
    const run_prop_tests = b.addRunArtifact(prop_tests);
    const prop_step = b.step("test-prop", "Run property-based and fuzz tests (pass --fuzz for live coverage-guided fuzzing)");
    prop_step.dependOn(&run_prop_tests.step);
    test_step.dependOn(&run_prop_tests.step);

    // ------------------------------------------------------------------
    // Real-claude integration tests (no mocks). Gated on CLAUDE_P_E2E=1.
    // ------------------------------------------------------------------
    const integ_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/integration.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "claude_p", .module = claude_p },
            },
        }),
        .filters = test_filters,
    });
    integ_tests.root_module.addImport("repeat", repeat);
    integ_tests.root_module.addImport("platform", platform);
    integ_tests.root_module.addOptions("fixture_options", fixture_options);
    const run_integ_tests = b.addRunArtifact(integ_tests);
    run_integ_tests.has_side_effects = true;
    const integ_step = b.step("test-integration", "Run integration tests against the real `claude` binary (set CLAUDE_P_E2E=1)");
    integ_step.dependOn(&run_integ_tests.step);

    // ------------------------------------------------------------------
    // Standalone deterministic adversarial fuzzer (`zig build fuzz`)
    // ------------------------------------------------------------------
    const fuzz_exe = b.addExecutable(.{
        .name = "claude-p-fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "claude_p", .module = claude_p },
                .{ .name = "zmux", .module = zmux_mod },
            },
        }),
    });
    fuzz_exe.root_module.addImport("repeat", repeat);
    fuzz_exe.root_module.addImport("platform", platform);
    const run_fuzz = b.addRunArtifact(fuzz_exe);
    run_fuzz.addPassthruArgs();
    const fuzz_step = b.step("fuzz", "Run deterministic adversarial fuzz harness across CLI args, flags, env, transcript JSONL, and PTY framing");
    fuzz_step.dependOn(&run_fuzz.step);

    // ------------------------------------------------------------------
    // OOM-injection and multi-threaded havoc fuzzer (`zig build fuzz-havoc`)
    // ------------------------------------------------------------------
    const havoc_exe = b.addExecutable(.{
        .name = "claude-p-havoc",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/havoc.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "claude_p", .module = claude_p },
                .{ .name = "zmux", .module = zmux_mod },
            },
        }),
    });
    havoc_exe.root_module.addImport("repeat", repeat);
    havoc_exe.root_module.addImport("platform", platform);
    const run_havoc = b.addRunArtifact(havoc_exe);
    run_havoc.addPassthruArgs();
    const havoc_step = b.step("fuzz-havoc", "Run allocation-failure injection and multi-threaded havoc fuzzing (pass -- --smoke)");
    havoc_step.dependOn(&run_havoc.step);

    // ------------------------------------------------------------------
    // Zig side of the Lean differential oracle (`zig build oracle -p <dir>`)
    // ------------------------------------------------------------------
    const oracle_exe = b.addExecutable(.{
        .name = "claude-p-oracle",
        .root_module = b.createModule(.{
            .root_source_file = b.path("verify/oracle.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{.{ .name = "claude_p", .module = claude_p }},
        }),
    });
    oracle_exe.root_module.addImport("repeat", repeat);
    oracle_exe.root_module.addImport("platform", platform);
    const oracle_step = b.step("oracle", "Install the production oracle used by verify/differential.py");
    oracle_step.dependOn(&b.addInstallArtifact(oracle_exe, .{}).step);

    // ------------------------------------------------------------------
    // Microbenchmark suite (`zig build bench`)
    // ------------------------------------------------------------------
    const bench_exe = b.addExecutable(.{
        .name = "claude-p-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("bench/bench.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "claude_p", .module = claude_p },
                .{ .name = "zmux", .module = zmux_mod },
            },
        }),
    });
    bench_exe.root_module.addImport("repeat", repeat);
    bench_exe.root_module.addImport("platform", platform);
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    const bench_step = b.step("bench", "Run CLI, transcript JSONL, and PTY framing benchmarks (pass -- --smoke for fast CI mode)");
    bench_step.dependOn(&run_bench.step);
}
