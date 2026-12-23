//! What runs inside a pane, read from /proc: which agent, which program is in
//! front, and how much memory the whole process tree uses.

const std = @import("std");
const linux = std.os.linux;

pub const Provider = enum { terminal, claude, codex, agy };

const max_processes = 256;
/// The kernel cuts process names to 15 bytes.
const max_comm = 15;

pub const Sample = struct {
    /// The agent closest to the shell; one started by another agent does not count.
    provider: Provider = .terminal,
    /// Its process, or 0 without an agent.
    agent_pid: i32 = 0,
    /// Proportional set size of the whole tree, so shared pages count once. Null when not measured.
    memory_kib: ?u64 = null,
    program_buf: [max_comm]u8 = undefined,
    program_len: u8 = 0,

    /// Name of the newest program the shell started, or "".
    pub fn program(self: *const Sample) []const u8 {
        return self.program_buf[0..self.program_len];
    }
};

pub fn providerOf(comm: []const u8) Provider {
    inline for (.{ Provider.claude, Provider.codex, Provider.agy }) |known| {
        if (std.mem.eql(u8, comm, @tagName(known))) return known;
    }
    return .terminal;
}

/// `with_memory` costs about 5 ms per large agent; the rest is a few small reads.
pub fn sample(shell: i32, with_memory: bool) Sample {
    var out = Sample{ .memory_kib = if (with_memory) 0 else null };
    if (shell <= 0) return out;
    var pids: [max_processes]i32 = undefined;
    pids[0] = shell;
    var count: usize = 1;
    var next: usize = 0;
    // Breadth first, so the first agent found is the outermost.
    while (next < count) : (next += 1) {
        if (out.memory_kib) |*total| total.* += memoryKib(pids[next]);
        const first_child = count;
        appendChildren(pids[next], &pids, &count);
        for (pids[first_child..count]) |pid| {
            var buf: [32]u8 = undefined;
            const comm = readComm(pid, &buf);
            if (out.provider == .terminal) {
                out.provider = providerOf(comm);
                if (out.provider != .terminal) out.agent_pid = pid;
            }
            if (next == 0) {
                out.program_len = @intCast(@min(comm.len, max_comm));
                @memcpy(out.program_buf[0..out.program_len], comm[0..out.program_len]);
            }
        }
    }
    return out;
}

pub fn readFile(path: [:0]const u8, buf: []u8) []const u8 {
    const opened = linux.open(path.ptr, .{ .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return "";
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);
    const n = linux.read(fd, buf.ptr, buf.len);
    return if (linux.errno(n) == .SUCCESS) buf[0..n] else "";
}

fn readComm(pid: i32, buf: []u8) []const u8 {
    var path: [64]u8 = undefined;
    const text = readFile(std.fmt.bufPrintZ(&path, "/proc/{d}/comm", .{pid}) catch return "", buf);
    return std.mem.trimEnd(u8, text, "\n");
}

/// Any thread can start a process, and each one lists only its own children.
fn appendChildren(pid: i32, pids: *[max_processes]i32, count: *usize) void {
    var path: [96]u8 = undefined;
    const opened = linux.open((std.fmt.bufPrintZ(&path, "/proc/{d}/task", .{pid}) catch return).ptr, .{ .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return;
    const fd: i32 = @intCast(opened);
    defer _ = linux.close(fd);
    var entries: [4096]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &entries, entries.len);
        if (linux.errno(n) != .SUCCESS or n == 0) return;
        var at: usize = 0;
        while (at < n) {
            const entry: *align(1) const linux.dirent64 = @ptrCast(&entries[at]);
            const name = std.mem.sliceTo(@as([*:0]const u8, @ptrCast(&entries[at + @offsetOf(linux.dirent64, "name")])), 0);
            at += entry.reclen;
            if (name[0] == '.') continue;
            var list: [4096]u8 = undefined;
            const children = readFile(std.fmt.bufPrintZ(&path, "/proc/{d}/task/{s}/children", .{ pid, name }) catch continue, &list);
            var it = std.mem.tokenizeScalar(u8, children, ' ');
            while (it.next()) |text| {
                if (count.* == pids.len) return;
                pids[count.*] = std.fmt.parseInt(i32, text, 10) catch continue;
                count.* += 1;
            }
        }
    }
}

fn memoryKib(pid: i32) u64 {
    var path: [64]u8 = undefined;
    var buf: [1024]u8 = undefined;
    const rollup = readFile(std.fmt.bufPrintZ(&path, "/proc/{d}/smaps_rollup", .{pid}) catch return 0, &buf);
    if (std.mem.indexOf(u8, rollup, "\nPss:")) |at| {
        var fields = std.mem.tokenizeScalar(u8, rollup[at + "\nPss:".len ..], ' ');
        return std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0;
    }
    // Processes that hide their maps still show their resident pages.
    const statm = readFile(std.fmt.bufPrintZ(&path, "/proc/{d}/statm", .{pid}) catch return 0, &buf);
    var fields = std.mem.tokenizeScalar(u8, statm, ' ');
    _ = fields.next();
    const pages = std.fmt.parseInt(u64, fields.next() orelse "0", 10) catch 0;
    return pages * std.heap.pageSize() / 1024;
}

test "only an exact process name is an agent" {
    try std.testing.expectEqual(Provider.claude, providerOf("claude"));
    try std.testing.expectEqual(Provider.codex, providerOf("codex"));
    try std.testing.expectEqual(Provider.terminal, providerOf("claude-dash"));
    try std.testing.expectEqual(Provider.terminal, providerOf(""));
}

test "a sample covers this process and survives a missing one" {
    const own = sample(linux.getpid(), true);
    try std.testing.expect(own.memory_kib.? > 0);
    try std.testing.expectEqual(@as(?u64, 0), sample(std.math.maxInt(i32), true).memory_kib);
}
