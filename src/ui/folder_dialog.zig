//! GNOME's folder chooser, through `zenity`. It runs as a separate process, outside
//! the panes, so the terminals keep moving while it is open.

const std = @import("std");
const linux = std.os.linux;

extern "c" var environ: [*:null]const ?[*:0]const u8;

pub const Result = union(enum) {
    /// Still open.
    pending,
    cancelled,
    /// `zenity` is not installed or could not start.
    unavailable,
    /// Absolute path, valid until the next `start`.
    folder: []const u8,
};

pub const FolderDialog = struct {
    pid: i32 = 0,
    fd: i32 = -1,
    buf: [std.fs.max_path_bytes + 1]u8 = undefined,
    len: usize = 0,

    pub fn isOpen(self: *const FolderDialog) bool {
        return self.fd >= 0;
    }

    /// Opens the chooser at `folder`. Does nothing while another one is open.
    pub fn start(self: *FolderDialog, title: []const u8, folder: []const u8) !void {
        return self.startProgram("/usr/bin/zenity", title, folder);
    }

    fn startProgram(self: *FolderDialog, program: [*:0]const u8, title: []const u8, folder: []const u8) !void {
        if (self.isOpen()) return;
        var title_buf: [256]u8 = undefined;
        const title_arg = try std.fmt.bufPrintZ(&title_buf, "--title={s}", .{title});
        // A name that does not exist opens the folder itself; the bare folder would open
        // its parent with the folder selected.
        var folder_buf: [std.fs.max_path_bytes + 32]u8 = undefined;
        const folder_arg = try std.fmt.bufPrintZ(&folder_buf, "--filename={s}/.izhyll-pick", .{std.mem.trimEnd(u8, folder, "/")});
        const argv = [_:null]?[*:0]const u8{ program, "--file-selection", "--directory", title_arg.ptr, folder_arg.ptr };

        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.PipeFailed;
        const child = linux.fork();
        if (linux.errno(child) != .SUCCESS) {
            _ = linux.close(fds[0]);
            _ = linux.close(fds[1]);
            return error.ForkFailed;
        }
        if (child == 0) {
            _ = linux.dup2(fds[1], 1);
            // GTK warnings would land on the user's terminal.
            const null_fd = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
            if (linux.errno(null_fd) == .SUCCESS) _ = linux.dup2(@intCast(null_fd), 2);
            _ = linux.execve(program, &argv, environ);
            linux.exit_group(127);
        }
        _ = linux.close(fds[1]);
        self.pid = @intCast(child);
        self.fd = fds[0];
        self.len = 0;
    }

    /// Never blocks while the dialog is open. Reports each outcome once.
    pub fn poll(self: *FolderDialog) Result {
        if (!self.isOpen()) return .pending;
        while (true) {
            const n = linux.read(self.fd, self.buf[self.len..].ptr, self.buf.len - self.len);
            switch (linux.errno(n)) {
                .SUCCESS => {},
                .INTR => continue,
                .AGAIN => return .pending,
                else => break,
            }
            if (n == 0) break;
            self.len += n;
        }
        const status = self.finish();
        if (!linux.W.IFEXITED(status)) return .cancelled;
        switch (linux.W.EXITSTATUS(status)) {
            0 => {},
            127 => return .unavailable,
            else => return .cancelled,
        }
        const line = self.buf[0..self.len];
        const path = if (std.mem.endsWith(u8, line, "\n")) line[0 .. line.len - 1] else line;
        return if (path.len > 0 and path[0] == '/') .{ .folder = path } else .cancelled;
    }

    /// Waits for the user; for callers with nothing else to do meanwhile.
    pub fn wait(self: *FolderDialog) Result {
        while (self.isOpen()) {
            var ready = [_]linux.pollfd{.{ .fd = self.fd, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&ready, ready.len, -1);
            const result = self.poll();
            if (result != .pending) return result;
        }
        return .cancelled;
    }

    fn finish(self: *FolderDialog) u32 {
        var status: u32 = 0;
        while (linux.errno(linux.waitpid(self.pid, &status, 0)) == .INTR) {}
        _ = linux.close(self.fd);
        self.fd = -1;
        self.pid = 0;
        return status;
    }

    /// Closes the dialog together with the console.
    pub fn deinit(self: *FolderDialog) void {
        if (!self.isOpen()) return;
        _ = linux.kill(self.pid, .TERM);
        _ = self.finish();
    }
};

fn expectOutcome(program: [*:0]const u8, folder: []const u8) !Result {
    const state = struct {
        var dialog: FolderDialog = .{};
    };
    try state.dialog.startProgram(program, "t", folder);
    return state.dialog.wait();
}

test "a failed, missing or silent dialog gives no folder" {
    try std.testing.expectEqual(Result.cancelled, try expectOutcome("/bin/false", "/tmp"));
    try std.testing.expectEqual(Result.unavailable, try expectOutcome("/nonexistent/zenity", "/tmp"));
    try std.testing.expectEqual(Result.cancelled, try expectOutcome("/bin/true", "/tmp"));
    // Prints its arguments, which are not an absolute path.
    try std.testing.expectEqual(Result.cancelled, try expectOutcome("/bin/echo", "/tmp"));
}
