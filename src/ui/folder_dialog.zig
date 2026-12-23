//! GNOME's folder chooser, through `zenity`. It runs as a separate process, outside
//! the panes, so the terminals keep moving while it is open.

const std = @import("std");
const linux = std.os.linux;
const Capture = @import("../capture.zig").Capture;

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
    capture: Capture = .{},
    buf: [std.fs.max_path_bytes + 2]u8 = undefined,

    pub fn isOpen(self: *const FolderDialog) bool {
        return self.capture.isRunning();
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
        try self.capture.start(&argv);
    }

    /// Never blocks while the dialog is open. Reports each outcome once.
    pub fn poll(self: *FolderDialog) Result {
        switch (self.capture.poll(&self.buf)) {
            .pending => return .pending,
            .done => |code| switch (code orelse 1) {
                0 => {},
                127 => return .unavailable,
                else => return .cancelled,
            },
        }
        const line = self.buf[0..self.capture.len];
        const path = if (std.mem.endsWith(u8, line, "\n")) line[0 .. line.len - 1] else line;
        return if (path.len > 0 and path[0] == '/') .{ .folder = path } else .cancelled;
    }

    /// Waits for the user; for callers with nothing else to do meanwhile.
    pub fn wait(self: *FolderDialog) Result {
        while (self.isOpen()) {
            var ready = [_]linux.pollfd{.{ .fd = self.capture.fd, .events = linux.POLL.IN, .revents = 0 }};
            _ = linux.poll(&ready, ready.len, -1);
            const result = self.poll();
            if (result != .pending) return result;
        }
        return .cancelled;
    }

    /// Closes the dialog together with the console.
    pub fn deinit(self: *FolderDialog) void {
        self.capture.stop();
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
