// SPDX-License-Identifier: BSD-3-Clause
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const dependency = b.dependency("mecab_ko", .{ .target = target, .optimize = optimize });
    const exe = b.addExecutable(.{
        .name = "mecab-consumer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "mecab_ko", .module = dependency.module("mecab_ko") }},
        }),
    });
    b.installArtifact(exe);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Analyze input using separately loaded dictionary assets").dependOn(&run.step);

    const demo = b.addExecutable(.{
        .name = "hotswap-multitenant-demo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("hotswap_multitenant.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "mecab_ko", .module = dependency.module("mecab_ko") }},
        }),
    });
    b.installArtifact(demo);
    const run_demo = b.addRunArtifact(demo);
    run_demo.addPassthruArgs();
    b.step("run-hotswap", "Run zero-downtime hot-swap and multi-tenant isolation demo").dependOn(&run_demo.step);
}
