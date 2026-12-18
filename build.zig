const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const core = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    core.link_libc = true;
    core.linkSystemLibrary("readline", .{});
    const exe = b.addExecutable(.{ .name = "izhyll", .root_module = core });
    b.installArtifact(exe);
    const tests = b.addTest(.{ .root_module = core });
    const check = b.step("test", "Check IZhyll contracts and canary");
    check.dependOn(&b.addRunArtifact(tests).step);

    const canary = b.addTest(.{ .root_module = b.createModule(.{
        .root_source_file = b.path("tests/canary/argv.zig"),
        .target = target,
        .optimize = optimize,
    }) });
    const run_canary = b.addRunArtifact(canary);
    b.step("canary", "Check literal incident fixtures").dependOn(&run_canary.step);
    check.dependOn(&run_canary.step);
}
