//! Host interfaces for the single-threaded Linux shell.
const std = @import("std");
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
    @cInclude("linux/landlock.h");
    @cInclude("sys/prctl.h");
    @cInclude("sys/syscall.h");
});

pub fn env(name: [*:0]const u8) ?[:0]const u8 {
    const value = c.getenv(name) orelse return null;
    return std.mem.span(value);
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

// ABI 3 introduced TRUNCATE. An empty allow-list restricts fresh opens,
// creation, removal and replacement, even in grandchildren. This does not
// revoke existing descriptors, protect metadata or isolate IPC/network.
pub fn protect() !void {
    const abi = c.syscall(c.SYS_landlock_create_ruleset, @as(usize, 0), @as(usize, 0), @as(usize, c.LANDLOCK_CREATE_RULESET_VERSION));
    if (abi < 3) return error.LandlockAbi3Required;
    const rules = c.struct_landlock_ruleset_attr{
        .handled_access_fs = c.LANDLOCK_ACCESS_FS_WRITE_FILE | c.LANDLOCK_ACCESS_FS_TRUNCATE |
            c.LANDLOCK_ACCESS_FS_REMOVE_DIR | c.LANDLOCK_ACCESS_FS_REMOVE_FILE |
            c.LANDLOCK_ACCESS_FS_MAKE_CHAR | c.LANDLOCK_ACCESS_FS_MAKE_DIR |
            c.LANDLOCK_ACCESS_FS_MAKE_REG | c.LANDLOCK_ACCESS_FS_MAKE_SOCK |
            c.LANDLOCK_ACCESS_FS_MAKE_FIFO | c.LANDLOCK_ACCESS_FS_MAKE_BLOCK |
            c.LANDLOCK_ACCESS_FS_MAKE_SYM | c.LANDLOCK_ACCESS_FS_REFER,
    };
    const fd = c.syscall(c.SYS_landlock_create_ruleset, &rules, @as(usize, @sizeOf(@TypeOf(rules))), @as(usize, 0));
    if (fd < 0) return error.LandlockCreate;
    defer _ = c.close(@intCast(fd));
    const zero: usize = 0;
    if (c.prctl(c.PR_SET_NO_NEW_PRIVS, @as(usize, 1), zero, zero, zero) != 0 or
        c.syscall(c.SYS_landlock_restrict_self, fd, zero) != 0) return error.LandlockRestrict;
}

// Keep glibc's variadic fortified fcntl wrappers out of translate-c.
pub fn openScript(path: [*:0]const u8) !c_int {
    const linux = std.os.linux;
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return error.CannotOpenScript;
    return @intCast(fd);
}

pub fn pipe(fds: *[2]c_int) !void {
    const linux = std.os.linux;
    if (linux.errno(linux.pipe2(fds, .{ .CLOEXEC = true })) != .SUCCESS) return error.Pipe;
}
