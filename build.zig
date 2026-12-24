// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const bundle_opt = b.option([]const u8, "bundle", "Also package native binaries and dictionary into a .tar.gz archive during 'prepare'");
    const cache_dir_opt = b.option([]const u8, "cache-dir", "Download cache directory for 'prepare' (default: .cache/downloads)");

    const library = b.addModule("mecab_ko", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const test_step = b.step("test", "Run core, concurrency, OOM, and CLI process contract tests");
    const lib_tests = b.addTest(.{ .root_module = library });
    test_step.dependOn(&b.addRunArtifact(lib_tests).step);

    const cli_mod = b.createModule(.{
        .root_source_file = b.path("cli/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "mecab_ko", .module = library }},
    });
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    cli_mod.addOptions("build_options", options);

    const cli_exe = b.addExecutable(.{ .name = "mecab-ko-zig", .root_module = cli_mod });
    b.installArtifact(cli_exe);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cli_mod })).step);

    const prepare_mod = b.createModule(.{
        .root_source_file = b.path("cli/prepare_main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "mecab_ko", .module = library }},
    });
    const prepare_exe = b.addExecutable(.{ .name = "mecab-ko-zig-prepare", .root_module = prepare_mod });
    b.installArtifact(prepare_exe);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = prepare_mod })).step);

    const contract_runner = b.addExecutable(.{
        .name = "cli-contract-test",
        .root_module = b.createModule(.{
            .root_source_file = b.path("cli/contract_test.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    const run_contracts = b.addRunArtifact(contract_runner);
    run_contracts.addArtifactArg(cli_exe);
    run_contracts.addArtifactArg(prepare_exe);
    run_contracts.addDirectoryArg(b.path("tests/fixtures/tiny"));
    test_step.dependOn(&run_contracts.step);

    const test_cli_step = b.step("test-cli", "Run end-to-end CLI process contract tests only");
    test_cli_step.dependOn(&run_contracts.step);

    const prepare_step = b.step("prepare", "Build CLI and compile/install the default mecab-ko-dic dictionary in pure Zig");
    const run_prepare = b.addRunArtifact(prepare_exe);
    run_prepare.step.dependOn(b.getInstallStep());
    run_prepare.addArgs(&.{ "--install-default", "--prefix" });
    run_prepare.addDirectoryArg(.{ .relative = .{ .base = .install_prefix, .sub_path = "" } });
    if (cache_dir_opt) |cache_dir| {
        run_prepare.addArgs(&.{ "--cache-dir", cache_dir });
    }
    if (bundle_opt) |bundle_path| {
        run_prepare.addArgs(&.{ "--bundle", bundle_path });
    }
    prepare_step.dependOn(&run_prepare.step);

    const bench_exe = b.addExecutable(.{
        .name = "mecab-ko-zig-bench",
        .root_module = b.createModule(.{
            .root_source_file = b.path("cli/bench_main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "mecab_ko", .module = library }},
        }),
    });
    const bench_step = b.step("bench", "Run pure-Zig throughput and user dictionary build benchmarks");
    const run_bench = b.addRunArtifact(bench_exe);
    run_bench.addPassthruArgs();
    bench_step.dependOn(&run_bench.step);
}
