//! Host interfaces for the single-threaded Linux shell.
const std = @import("std");
const contracts = @import("contracts.zig");
const sandbox = @import("sandbox.zig");

pub const c = @cImport({
    @cDefine("_GNU_SOURCE", "1");
    @cInclude("stdio.h");
    @cInclude("locale.h");
    @cInclude("stdlib.h");
    @cInclude("unistd.h");
    @cInclude("signal.h");
    @cInclude("sys/wait.h");
    @cInclude("errno.h");
    @cInclude("termios.h");
    @cInclude("readline/readline.h");
    @cInclude("readline/history.h");
});

pub fn env(name: [*:0]const u8) ?[:0]const u8 {
    const value = c.getenv(name) orelse return null;
    return std.mem.span(value);
}

pub fn envSlice(name: []const u8) ?[]const u8 {
    if (name.len == 0 or name.len >= 256) return null;
    var buf: [256]u8 = undefined;
    @memcpy(buf[0..name.len], name);
    buf[name.len] = 0;
    const z: [*:0]const u8 = @ptrCast(&buf);
    const val = env(z) orelse return null;
    return val;
}

pub fn write(fd: c_int, bytes: []const u8) void {
    var rest = bytes;
    while (rest.len != 0) {
        const count = std.c.write(fd, rest.ptr, rest.len);
        if (count < 0 and c.__errno_location().* == c.EINTR) continue;
        if (count <= 0) return;
        rest = rest[@intCast(count)..];
    }
}

pub fn protect(config: sandbox.Config) sandbox.Error!void {
    try sandbox.apply(config);
}

/// Keep glibc's variadic fortified fcntl wrappers out of translate-c.
pub fn openScript(path: [*:0]const u8) !c_int {
    const linux = std.os.linux;
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return error.CannotOpenScript;
    return @intCast(fd);
}

pub fn openRedirect(path: [*:0]const u8, kind: contracts.RedirectKind) !c_int {
    const linux = std.os.linux;
    const fd = switch (kind) {
        .in => linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0),
        .out_trunc, .err_trunc => linux.open(
            path,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true },
            0o644,
        ),
        .out_append, .err_append => linux.open(
            path,
            .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true },
            0o644,
        ),
        .err_to_out, .heredoc, .heredoc_strip, .herestring => return error.InvalidRedirect,
    };
    if (linux.errno(fd) != .SUCCESS) return error.CannotOpenRedirect;
    return @intCast(fd);
}

/// Opened BEFORE Landlock restriction with O_CLOEXEC so executed programs never inherit it.
/// Readable too: the hash chain resumes from the last entry.
pub fn openReceiptFile(path: [*:0]const u8, follow_symlink: bool) !c_int {
    const linux = std.os.linux;
    const fd = linux.open(
        path,
        .{ .ACCMODE = .RDWR, .CREAT = true, .APPEND = true, .CLOEXEC = true, .NOFOLLOW = !follow_symlink },
        0o600,
    );
    if (linux.errno(fd) != .SUCCESS) return error.CannotOpenReceiptFile;
    return @intCast(fd);
}

pub fn dupCloexec(fd: c_int) !c_int {
    const linux = std.os.linux;
    const rc = linux.fcntl(fd, linux.F.DUPFD_CLOEXEC, 3);
    if (linux.errno(rc) != .SUCCESS) return error.DupFailed;
    return @intCast(rc);
}

pub fn pipe(fds: *[2]c_int) !void {
    const linux = std.os.linux;
    if (linux.errno(linux.pipe2(fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
}

pub fn nowMillis() i64 {
    const linux = std.os.linux;
    var ts: linux.timespec = undefined;
    if (linux.errno(linux.clock_gettime(.REALTIME, &ts)) != .SUCCESS) return 0;
    return @as(i64, ts.sec) * 1000 + @divFloor(@as(i64, ts.nsec), 1_000_000);
}

extern "c" fn realpath(path: [*:0]const u8, resolved: ?[*]u8) ?[*:0]u8;

pub fn realpathAlloc(a: std.mem.Allocator, path: [:0]const u8) !?[:0]u8 {
    const resolved = realpath(path.ptr, null) orelse return null;
    defer c.free(resolved);
    return try a.dupeZ(u8, std.mem.span(resolved));
}

pub fn getPid() i32 {
    return @intCast(c.getpid());
}
