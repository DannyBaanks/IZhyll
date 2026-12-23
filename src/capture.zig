//! Runs a helper program in the background and collects what it prints.

const std = @import("std");
const linux = std.os.linux;

extern "c" var environ: [*:null]const ?[*:0]const u8;

pub const Capture = struct {
    pid: i32 = 0,
    fd: i32 = -1,
    len: usize = 0,

    pub const Outcome = union(enum) {
        pending,
        /// Exit code; null when a signal ended it or it printed more than fits.
        done: ?u8,
    };

    pub fn isRunning(self: *const Capture) bool {
        return self.fd >= 0;
    }

    /// The program must be an absolute path. Exit code 127 means it could not start.
    pub fn start(self: *Capture, argv: [*:null]const ?[*:0]const u8) !void {
        std.debug.assert(!self.isRunning());
        var fds: [2]i32 = undefined;
        if (linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true, .NONBLOCK = true })) != .SUCCESS) return error.PipeFailed;
        const child = linux.fork();
        if (linux.errno(child) != .SUCCESS) {
            _ = linux.close(fds[0]);
            _ = linux.close(fds[1]);
            return error.ForkFailed;
        }
        if (child == 0) {
            // A program that prints a lot expects its output to block, not to fail.
            _ = linux.fcntl(fds[1], linux.F.SETFL, 0);
            _ = linux.dup2(fds[1], 1);
            // Warnings would land on the user's terminal.
            const null_fd = linux.open("/dev/null", .{ .ACCMODE = .WRONLY }, 0);
            if (linux.errno(null_fd) == .SUCCESS) _ = linux.dup2(@intCast(null_fd), 2);
            _ = linux.execve(argv[0].?, argv, environ);
            linux.exit_group(127);
        }
        _ = linux.close(fds[1]);
        self.* = .{ .pid = @intCast(child), .fd = fds[0] };
    }

    /// Never blocks while the program runs. The output is `buf[0..len]`; pass the same
    /// buffer every time.
    pub fn poll(self: *Capture, buf: []u8) Outcome {
        if (!self.isRunning()) return .pending;
        while (true) {
            if (self.len == buf.len) {
                self.stop();
                return .{ .done = null };
            }
            const n = linux.read(self.fd, buf[self.len..].ptr, buf.len - self.len);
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
        return .{ .done = if (linux.W.IFEXITED(status)) linux.W.EXITSTATUS(status) else null };
    }

    pub fn stop(self: *Capture) void {
        if (!self.isRunning()) return;
        _ = linux.kill(self.pid, .KILL);
        _ = self.finish();
    }

    fn finish(self: *Capture) u32 {
        var status: u32 = 0;
        while (linux.errno(linux.waitpid(self.pid, &status, 0)) == .INTR) {}
        _ = linux.close(self.fd);
        self.fd = -1;
        self.pid = 0;
        return status;
    }
};

fn waitFor(capture: *Capture, buf: []u8) Capture.Outcome {
    while (true) {
        var ready = [_]linux.pollfd{.{ .fd = capture.fd, .events = linux.POLL.IN, .revents = 0 }};
        _ = linux.poll(&ready, ready.len, -1);
        const outcome = capture.poll(buf);
        if (outcome != .pending) return outcome;
    }
}

test "output, exit code and too much output" {
    var buf: [4096]u8 = undefined;
    var capture = Capture{};
    try capture.start(&[_:null]?[*:0]const u8{ "/bin/sh", "-c", "echo hola; exit 3" });
    try std.testing.expectEqual(Capture.Outcome{ .done = 3 }, waitFor(&capture, &buf));
    try std.testing.expectEqualStrings("hola\n", buf[0..capture.len]);

    try capture.start(&[_:null]?[*:0]const u8{ "/bin/sh", "-c", "while :; do echo mucho; done" });
    try std.testing.expectEqual(Capture.Outcome{ .done = null }, waitFor(&capture, &buf));
    try std.testing.expect(!capture.isRunning());
}
