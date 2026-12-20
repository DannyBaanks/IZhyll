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

    // Optional native GPU terminal emulator (`izhyll-console`).
    // Built separately via `zig build console` so CLI `izhyll` keeps zero GUI links.
    const console_mod = b.createModule(.{
        .root_source_file = b.path("src/console_main.zig"),
        .target = target,
        .optimize = optimize,
    });
    console_mod.link_libc = true;
    console_mod.linkSystemLibrary("SDL2", .{});
    console_mod.linkSystemLibrary("GL", .{});
    console_mod.linkSystemLibrary("fontconfig", .{});
    console_mod.linkSystemLibrary("freetype", .{});
    console_mod.linkSystemLibrary("harfbuzz", .{});
    console_mod.addIncludePath(.{ .cwd_relative = "/usr/include/SDL2" });
    console_mod.addIncludePath(.{ .cwd_relative = "/usr/include/freetype2" });
    console_mod.addIncludePath(.{ .cwd_relative = "/usr/include/harfbuzz" });

    const console_exe = b.addExecutable(.{
        .name = "izhyll-console",
        .root_module = console_mod,
    });
    const install_console = b.addInstallArtifact(console_exe, .{});
    b.step("console", "Build native GPU IZhyll Console (SDL2 + OpenGL + FreeType + HarfBuzz)")
        .dependOn(&install_console.step);

    const console_tests = b.addTest(.{ .root_module = console_mod });
    const run_console_tests = b.addRunArtifact(console_tests);
    b.step("test-console", "Run unit tests for IZhyll Console UI/graphics modules")
        .dependOn(&run_console_tests.step);
}
