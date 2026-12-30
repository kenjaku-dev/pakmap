const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // C header translations (Zig 0.17.1 TranslateC pipeline)
    const alpm_c = b.addTranslateC(.{
        .root_source_file = b.path("c/alpm.h"),
        .target = target,
        .optimize = optimize,
    });
    const alpm_mod = alpm_c.createModule();
    alpm_mod.linkSystemLibrary("alpm", .{});

    const pcre2_c = b.addTranslateC(.{
        .root_source_file = b.path("c/pcre2.h"),
        .target = target,
        .optimize = optimize,
    });
    const pcre2_mod = pcre2_c.createModule();
    pcre2_mod.linkSystemLibrary("pcre2-8", .{});

    const vaxis_dep = b.dependency("vaxis", .{
        .target = target,
        .optimize = optimize,
    });
    const vaxis_mod = vaxis_dep.module("vaxis");

    const root_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "c_alpm", .module = alpm_mod },
            .{ .name = "c_pcre2", .module = pcre2_mod },
            .{ .name = "vaxis", .module = vaxis_mod },
        },
    });

    const exe = b.addExecutable(.{
        .name = "pakmap-zig",
        .root_module = root_mod,
    });
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    run_cmd.addPassthruArgs();
    const run_step = b.step("run", "Run pakmap-zig");
    run_step.dependOn(&run_cmd.step);

    const tests = b.addTest(.{
        .root_module = root_mod,
    });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run pakmap-zig unit tests");
    test_step.dependOn(&run_tests.step);
}
