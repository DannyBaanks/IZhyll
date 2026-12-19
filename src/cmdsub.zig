//! Landlock-preserving command substitution runner (`$(...)`).
//! Built directly on `std.os.linux` (no `@cImport`).

const std = @import("std");
const linux = std.os.linux;

/// Maximum bytes of command-substitution output retained before we abort.
pub const max_output_bytes: usize = 131071;
const max_scan_depth: u32 = 64;

pub const Error = error{
    UnclosedCommandSub,
    PipeFailed,
    ForkFailed,
    ReadFailed,
    WaitFailed,
    OutputTooLarge,
    EmbeddedNul,
    OutOfMemory,
};

/// Runs `command` on behalf of `ctx`; the returned byte is the exit code.
pub const RunnerFn = *const fn (ctx: *anyopaque, command: []const u8) u8;

pub const Result = struct {
    output: [:0]u8,
    status: u8,
};

/// Finds the index of the `)` matching the `(` at `open_paren_index`,
/// honoring quotes, backslash escapes, nested `$(...)`, `$((...))` and
/// balanced `(...)`.
pub fn findClosingParen(src: []const u8, open_paren_index: usize) Error!usize {
    return findClosingParenDepth(src, open_paren_index, 0);
}

fn findClosingParenDepth(src: []const u8, open_paren_index: usize, depth: u32) Error!usize {
    if (depth >= max_scan_depth) return Error.UnclosedCommandSub;
    if (open_paren_index >= src.len or src[open_paren_index] != '(') return Error.UnclosedCommandSub;
    var i = open_paren_index + 1;
    while (i < src.len) {
        switch (src[i]) {
            '\'' => {
                i += 1;
                while (i < src.len and src[i] != '\'') i += 1;
                if (i >= src.len) return Error.UnclosedCommandSub;
                i += 1;
            },
            '"' => {
                i += 1;
                var closed = false;
                while (i < src.len) {
                    const q = src[i];
                    if (q == '\\') {
                        if (i + 1 >= src.len) return Error.UnclosedCommandSub;
                        i += 2;
                    } else if (q == '$' and i + 1 < src.len and src[i + 1] == '(') {
                        i = try findClosingParenDepth(src, i + 1, depth + 1) + 1;
                    } else if (q == '"') {
                        i += 1;
                        closed = true;
                        break;
                    } else {
                        i += 1;
                    }
                }
                if (!closed) return Error.UnclosedCommandSub;
            },
            '\\' => {
                if (i + 1 >= src.len) return Error.UnclosedCommandSub;
                i += 2;
            },
            '$' => {
                if (i + 1 < src.len and src[i + 1] == '(') {
                    i = try findClosingParenDepth(src, i + 1, depth + 1) + 1;
                } else {
                    i += 1;
                }
            },
            '(' => i = try findClosingParenDepth(src, i, depth + 1) + 1,
            ')' => return i,
            else => i += 1,
        }
    }
    return Error.UnclosedCommandSub;
}

fn decodeStatus(status: u32) u8 {
    if ((status & 0x7f) == 0) return @intCast((status >> 8) & 0xff);
    return 128 + @as(u8, @intCast(status & 0x7f));
}

fn reapChild(pid: linux.pid_t) void {
    var status: u32 = 0;
    while (true) {
        const e = linux.errno(linux.waitpid(pid, &status, 0));
        if (e == .SUCCESS) return;
        if (e == .INTR) continue;
        return;
    }
}

/// Forks a child that runs `runner` with stdout captured through a pipe,
/// returning its NUL-terminated output (trailing newlines trimmed) and exit
/// status. Output beyond `max_bytes` aborts with `Error.OutputTooLarge`.
pub fn capture(
    allocator: std.mem.Allocator,
    command: []const u8,
    ctx: *anyopaque,
    runner: RunnerFn,
    max_bytes: usize,
) Error!Result {
    var fds: [2]i32 = undefined;
    if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })) != .SUCCESS) return Error.PipeFailed;

    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) {
        _ = linux.close(fds[0]);
        _ = linux.close(fds[1]);
        return Error.ForkFailed;
    }
    const pid: linux.pid_t = @intCast(pid_rc);

    if (pid == 0) {
        if (linux.errno(linux.dup2(fds[1], 1)) != .SUCCESS) linux.exit_group(125);
        _ = linux.close(fds[0]);
        if (fds[1] != 1) _ = linux.close(fds[1]);
        const code = runner(ctx, command);
        linux.exit_group(@intCast(code));
    }

    _ = linux.close(fds[1]);

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    var chunk: [4096]u8 = undefined;
    while (true) {
        const rc = linux.read(fds[0], &chunk, chunk.len);
        const n = switch (linux.errno(rc)) {
            .SUCCESS => rc,
            .INTR => continue,
            else => {
                _ = linux.close(fds[0]);
                reapChild(pid);
                return Error.ReadFailed;
            },
        };
        if (n == 0) break;
        buf.appendSlice(allocator, chunk[0..n]) catch {
            _ = linux.close(fds[0]);
            _ = linux.kill(pid, .KILL);
            reapChild(pid);
            return Error.OutOfMemory;
        };
        if (buf.items.len > max_bytes) {
            _ = linux.close(fds[0]);
            _ = linux.kill(pid, .KILL);
            reapChild(pid);
            return Error.OutputTooLarge;
        }
    }
    _ = linux.close(fds[0]);

    var status: u32 = 0;
    while (true) {
        const e = linux.errno(linux.waitpid(pid, &status, 0));
        if (e == .SUCCESS) break;
        if (e == .INTR) continue;
        return Error.WaitFailed;
    }

    if (std.mem.indexOfScalar(u8, buf.items, 0) != null) return Error.EmbeddedNul;

    var out_len = buf.items.len;
    while (out_len > 0 and buf.items[out_len - 1] == '\n') out_len -= 1;
    buf.shrinkRetainingCapacity(out_len);

    const owned = buf.toOwnedSliceSentinel(allocator, 0) catch return Error.OutOfMemory;
    return .{ .output = owned, .status = decodeStatus(status) };
}

// ---- tests ----

const TestCtx = struct {
    output: []const u8,
    code: u8 = 0,
};

fn echoRunner(ctx: *anyopaque, command: []const u8) u8 {
    _ = command;
    const self: *const TestCtx = @ptrCast(@alignCast(ctx));
    _ = linux.write(1, self.output.ptr, self.output.len);
    return self.code;
}

fn captureWith(ctx: *const TestCtx, max_bytes: usize) Error!Result {
    return capture(std.testing.allocator, "test-cmd", @constCast(ctx), echoRunner, max_bytes);
}

test "findClosingParen simple, nested, quotes, and arithmetic" {
    try std.testing.expectEqual(@as(usize, 9), try findClosingParen("$(echo hi)", 1));
    const nested = "$(echo $(printf ok))";
    try std.testing.expectEqual(@as(usize, nested.len - 1), try findClosingParen(nested, 1));
    const quoted = "$(echo \"a)b\" ')')";
    try std.testing.expectEqual(@as(usize, quoted.len - 1), try findClosingParen(quoted, 1));
    const dquoted_sub = "$(echo \"$(printf 'x)')\")";
    try std.testing.expectEqual(@as(usize, dquoted_sub.len - 1), try findClosingParen(dquoted_sub, 1));
    const arith_sub = "$(echo $((1+2)))";
    try std.testing.expectEqual(@as(usize, arith_sub.len - 1), try findClosingParen(arith_sub, 1));
    try std.testing.expectError(Error.UnclosedCommandSub, findClosingParen("$(echo hi", 1));
}

test "capture trims trailing newlines only" {
    var ctx = TestCtx{ .output = "hello world\n\n" };
    const res = try captureWith(&ctx, max_output_bytes);
    defer std.testing.allocator.free(res.output);
    try std.testing.expectEqualStrings("hello world", res.output);
    try std.testing.expectEqual(@as(u8, 0), res.status);

    ctx = .{ .output = "a\nb\n\n" };
    const res2 = try captureWith(&ctx, max_output_bytes);
    defer std.testing.allocator.free(res2.output);
    try std.testing.expectEqualStrings("a\nb", res2.output);

    ctx = .{ .output = "space \n" };
    const res3 = try captureWith(&ctx, max_output_bytes);
    defer std.testing.allocator.free(res3.output);
    try std.testing.expectEqualStrings("space ", res3.output);
}

test "capture propagates non-zero exit code, caps overflow, rejects NUL" {
    var ctx = TestCtx{ .output = "x\n", .code = 7 };
    const res = try captureWith(&ctx, max_output_bytes);
    defer std.testing.allocator.free(res.output);
    try std.testing.expectEqual(@as(u8, 7), res.status);

    var big = TestCtx{ .output = "0123456789" ** 10 };
    try std.testing.expectError(Error.OutputTooLarge, captureWith(&big, 10));

    var nul = TestCtx{ .output = "a\x00b\n" };
    try std.testing.expectError(Error.EmbeddedNul, captureWith(&nul, max_output_bytes));
}
