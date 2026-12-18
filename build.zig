const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const core = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    const exe = b.addExecutable(.{ .name = "izhyll", .root_module = core });
    b.installArtifact(exe);
    const tests = b.addTest(.{ .root_module = core });
    b.step("test", "Check IZhyll contracts").dependOn(&b.addRunArtifact(tests).step);
}
