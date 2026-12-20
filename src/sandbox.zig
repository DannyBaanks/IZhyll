//! Scoped Landlock workspace sandbox (ABI >= 3) built directly on `std.os.linux`.
//! No `@cImport`, so `zig test src/sandbox.zig -j1` needs no `-lc`.
const std = @import("std");
const contracts = @import("contracts.zig");
const linux = std.os.linux;
const testing = std.testing;

pub const Error = error{
    LandlockAbi3Required,
    LandlockCreate,
    LandlockAddRule,
    LandlockRestrict,
    InvalidRootPath,
    EmptyWriteRoots,
};

pub const Config = struct {
    mode: contracts.SecurityMode = .readonly,
    write_roots: []const [:0]const u8 = &.{},
    allow_dev_null: bool = true,
};

const LANDLOCK_CREATE_RULESET_VERSION: usize = 1 << 0;
const LANDLOCK_RULE_PATH_BENEATH: usize = 1;
const PR_SET_NO_NEW_PRIVS: i32 = 38;

const WRITE_FILE: u64 = 1 << 1;
const REMOVE_DIR: u64 = 1 << 4;
const REMOVE_FILE: u64 = 1 << 5;
const MAKE_CHAR: u64 = 1 << 6;
const MAKE_DIR: u64 = 1 << 7;
const MAKE_REG: u64 = 1 << 8;
const MAKE_SOCK: u64 = 1 << 9;
const MAKE_FIFO: u64 = 1 << 10;
const MAKE_BLOCK: u64 = 1 << 11;
const MAKE_SYM: u64 = 1 << 12;
const REFER: u64 = 1 << 13;
const TRUNCATE: u64 = 1 << 14;

/// Every filesystem right this sandbox mediates. Anything not granted below is
/// denied by the kernel for the whole process tree, including grandchildren.
const handled: u64 = WRITE_FILE | REMOVE_DIR | REMOVE_FILE | MAKE_CHAR | MAKE_DIR |
    MAKE_REG | MAKE_SOCK | MAKE_FIFO | MAKE_BLOCK | MAKE_SYM | REFER | TRUNCATE;

/// `.workspace_safe` grants creation/truncation but never removal or reparenting.
const safe_access: u64 = WRITE_FILE | TRUNCATE | MAKE_CHAR | MAKE_DIR | MAKE_REG |
    MAKE_SOCK | MAKE_FIFO | MAKE_BLOCK | MAKE_SYM;

const RulesetAttr = extern struct {
    handled_access_fs: u64,
};

const PathBeneathAttr = extern struct {
    allowed_access: u64 align(1),
    parent_fd: i32 align(1),
};

comptime {
    std.debug.assert(@sizeOf(PathBeneathAttr) == 12);
}

/// Kernel Landlock ABI version; 3 is the first with `TRUNCATE`.
pub fn queryAbiVersion() Error!u32 {
    const rc = linux.syscall3(.landlock_create_ruleset, 0, 0, LANDLOCK_CREATE_RULESET_VERSION);
    if (linux.errno(rc) != .SUCCESS) return Error.LandlockCreate;
    return @intCast(rc);
}

/// Confine the calling process (and its future children) to `config`.
/// Irreversible: call it in the child that is about to run untrusted work.
pub fn apply(config: Config) Error!void {
    const abi = try queryAbiVersion();
    if (abi < 3) return Error.LandlockAbi3Required;
    if (config.mode != .readonly and config.write_roots.len == 0) return Error.EmptyWriteRoots;

    const ruleset = RulesetAttr{ .handled_access_fs = handled };
    const fd_rc = linux.syscall3(
        .landlock_create_ruleset,
        @intFromPtr(&ruleset),
        @sizeOf(RulesetAttr),
        0,
    );
    if (linux.errno(fd_rc) != .SUCCESS) return Error.LandlockCreate;
    const ruleset_fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(ruleset_fd);

    switch (config.mode) {
        // Every handled right is denied everywhere except optional /dev/null sink.
        .readonly => {
            if (config.allow_dev_null) try addPathRule(ruleset_fd, "/dev/null", WRITE_FILE | TRUNCATE);
        },
        .workspace_safe => {
            for (config.write_roots) |root| try addPathRule(ruleset_fd, root, safe_access);
            if (config.allow_dev_null) try addPathRule(ruleset_fd, "/dev/null", WRITE_FILE | TRUNCATE);
        },
        .workspace_dev => {
            for (config.write_roots) |root| try addPathRule(ruleset_fd, root, handled);
            if (config.allow_dev_null) try addPathRule(ruleset_fd, "/dev/null", WRITE_FILE | TRUNCATE);
        },
    }

    if (linux.prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0) return Error.LandlockRestrict;
    const restrict_rc = linux.syscall2(.landlock_restrict_self, @intCast(ruleset_fd), 0);
    if (linux.errno(restrict_rc) != .SUCCESS) return Error.LandlockRestrict;
}

const file_access: u64 = WRITE_FILE | TRUNCATE;

fn addPathRule(ruleset_fd: i32, path: [:0]const u8, access: u64) Error!void {
    const open_rc = linux.open(path.ptr, .{ .PATH = true, .CLOEXEC = true }, 0);
    if (linux.errno(open_rc) != .SUCCESS) return Error.InvalidRootPath;
    const parent_fd: i32 = @intCast(open_rc);
    defer _ = linux.close(parent_fd);

    var attr = PathBeneathAttr{ .allowed_access = access, .parent_fd = parent_fd };
    var rc = linux.syscall4(
        .landlock_add_rule,
        @intCast(ruleset_fd),
        LANDLOCK_RULE_PATH_BENEATH,
        @intFromPtr(&attr),
        0,
    );
    // Landlock rejects directory-only rights (MAKE_*, REMOVE_*, REFER) on files/char devices
    // such as /dev/ptmx or single-file roots with EINVAL; retry with file-only rights.
    if (linux.errno(rc) == .INVAL and (access & ~file_access) != 0) {
        attr.allowed_access = access & file_access;
        rc = linux.syscall4(
            .landlock_add_rule,
            @intCast(ruleset_fd),
            LANDLOCK_RULE_PATH_BENEATH,
            @intFromPtr(&attr),
            0,
        );
    }
    if (linux.errno(rc) != .SUCCESS) return Error.LandlockAddRule;
}

// ---------------------------------------------------------------------------
// Tests: every `apply` runs in a forked child so the test runner stays free.
// ---------------------------------------------------------------------------

const base = "/tmp/izhyll-sb-test";
const ws_root: [:0]const u8 = base ++ "/ws";
const outside_root: [:0]const u8 = base ++ "/outside";

const Op = enum { write_ws, write_dev_null, write_outside, unlink_ws };

fn errnoByte(rc: usize) u8 {
    return @intCast(@min(@intFromEnum(linux.errno(rc)), 255));
}

fn writeFile(path: [:0]const u8) u8 {
    const rc = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(rc) != .SUCCESS) return errnoByte(rc);
    const fd: i32 = @intCast(rc);
    defer _ = linux.close(fd);
    const msg = "sandbox";
    const written = linux.write(fd, msg.ptr, msg.len);
    if (linux.errno(written) != .SUCCESS) return errnoByte(written);
    return 0;
}

/// Fixture setup runs before any sandbox is applied, so plain syscalls suffice.
fn reset() void {
    _ = linux.mkdir(base, 0o755);
    _ = linux.mkdir(ws_root, 0o755);
    _ = linux.mkdir(outside_root, 0o755);
    for ([_][:0]const u8{ ws_root ++ "/keep.txt", outside_root ++ "/keep.txt" }) |keep| {
        _ = linux.unlink(keep);
        _ = writeFile(keep);
    }
    _ = linux.unlink(ws_root ++ "/new.txt");
    _ = linux.unlink(outside_root ++ "/new.txt");
}

/// 0 on success, otherwise the errno of the denied syscall.
fn attempt(op: Op) u8 {
    return switch (op) {
        .write_ws => writeFile(ws_root ++ "/new.txt"),
        .write_dev_null => writeFile("/dev/null"),
        .write_outside => writeFile(outside_root ++ "/new.txt"),
        .unlink_ws => blk: {
            const rc = linux.unlink(ws_root ++ "/keep.txt");
            break :blk if (linux.errno(rc) == .SUCCESS) 0 else errnoByte(rc);
        },
    };
}

fn runChild(config: Config, op: Op) !u8 {
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.ForkFailed;
    const pid: linux.pid_t = @intCast(pid_rc);
    if (pid == 0) {
        apply(config) catch |err| linux.exit(switch (err) {
            Error.LandlockAbi3Required => 200,
            Error.LandlockCreate => 201,
            Error.LandlockAddRule => 202,
            Error.LandlockRestrict => 203,
            Error.InvalidRootPath => 204,
            Error.EmptyWriteRoots => 205,
        });
        linux.exit(attempt(op));
    }
    var status: u32 = 0;
    if (linux.errno(linux.waitpid(pid, &status, 0)) != .SUCCESS) return error.WaitFailed;
    if ((status & 0x7f) != 0) return error.ChildSignaled;
    return @intCast((status >> 8) & 0xff);
}

const eacces: u8 = @intFromEnum(linux.E.ACCES);

test "kernel exposes Landlock ABI 3 or newer" {
    try testing.expect(try queryAbiVersion() >= 3);
}

test "readonly blocks writes inside the workspace" {
    reset();
    const code = try runChild(.{ .mode = .readonly, .write_roots = &.{ws_root} }, .write_ws);
    try testing.expectEqual(eacces, code);
}

test "workspace_safe allows writes in roots and /dev/null, blocks removal and outside writes" {
    reset();
    const config = Config{ .mode = .workspace_safe, .write_roots = &.{ws_root} };
    try testing.expectEqual(@as(u8, 0), try runChild(config, .write_ws));
    try testing.expectEqual(@as(u8, 0), try runChild(config, .write_dev_null));
    try testing.expectEqual(eacces, try runChild(config, .unlink_ws));
    try testing.expectEqual(eacces, try runChild(config, .write_outside));
}

test "workspace_dev allows writes and removals in roots, blocks outside writes" {
    reset();
    const config = Config{ .mode = .workspace_dev, .write_roots = &.{ws_root} };
    try testing.expectEqual(@as(u8, 0), try runChild(config, .write_ws));
    try testing.expectEqual(@as(u8, 0), try runChild(config, .unlink_ws));
    try testing.expectEqual(eacces, try runChild(config, .write_outside));
}

test "workspace modes require at least one write root" {
    try testing.expectError(Error.EmptyWriteRoots, apply(.{ .mode = .workspace_safe }));
    try testing.expectError(Error.EmptyWriteRoots, apply(.{ .mode = .workspace_dev }));
}

test "non-directory write root falls back to file-only Landlock rights" {
    reset();
    const config = Config{
        .mode = .workspace_dev,
        .write_roots = &.{ ws_root, "/dev/ptmx" },
    };
    try testing.expectEqual(@as(u8, 0), try runChild(config, .write_ws));
    try testing.expectEqual(eacces, try runChild(config, .write_outside));
}
