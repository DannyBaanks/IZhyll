const std = @import("std");
const host = @import("linux.zig");
const c = host.c;
const engine = @import("execute.zig");
const eql = std.mem.eql;
const max_input = 256 * 1024;

const usage =
    \\Usage: izhyll [-i] | -c TEXT | SCRIPT | --lex TEXT | --preview-argv COMMAND [ARG ...]
    \\A terminal starts an interactive session. Piped input is read as a script.
    \\Linux Landlock ABI 3+ required for execution. Type help for the supported subset.
    \\
;

var interrupted: c.sig_atomic_t = 0;
fn interrupt(_: c_int) callconv(.c) void {
    @as(*volatile c.sig_atomic_t, &interrupted).* = 1;
}

fn pollInterrupt() callconv(.c) c_int {
    if (@as(*volatile c.sig_atomic_t, &interrupted).* != 0) {
        c.rl_replace_line("", 0);
        c.rl_done = 1;
    }
    return 0;
}

fn report(err: anyerror) u8 {
    host.write(2, "izhyll: ");
    host.write(2, @errorName(err));
    host.write(2, "\n");
    return switch (err) {
        error.RemovalOrTruncationDenied, error.PlanNotAllowed => 126,
        error.LandlockAbi3Required, error.LandlockCreate, error.LandlockRestrict => 125,
        else => 2,
    };
}

fn prompt(buf: []u8, status: u8) [:0]const u8 {
    const label = host.env("IZHYLL_PROMPT") orelse "IZhyll";
    const cwd = host.env("PWD") orelse "?";
    const home = host.env("HOME") orelse "";
    const short = home.len > 1 and std.mem.startsWith(u8, cwd, home) and
        (cwd.len == home.len or cwd[home.len] == '/');
    const prefix = if (short) "~" else "";
    const dir = if (short) cwd[home.len..] else cwd;
    const text = if (status == 0)
        std.fmt.bufPrintZ(buf, "{s} [{s}{s}] > ", .{ label, prefix, dir }) catch return "IZhyll > "
    else
        std.fmt.bufPrintZ(buf, "{s} [{s}{s}] !{d} > ", .{ label, prefix, dir, status }) catch return "IZhyll > ";
    // Neither filenames nor a custom prompt may inject terminal escapes.
    for (text) |*ch| if (ch.* < 32 or ch.* == 127) {
        ch.* = '?';
    };
    return text;
}

fn interactive() u8 {
    var state: engine.State = .{};
    _ = c.setlocale(c.LC_CTYPE, "");
    _ = c.signal(c.SIGINT, interrupt);
    _ = c.signal(c.SIGQUIT, c.SIG_IGN);
    _ = c.signal(c.SIGTSTP, c.SIG_IGN);
    c.rl_catch_signals = 0;
    c.rl_event_hook = pollInterrupt;
    c.using_history();
    c.stifle_history(500);
    host.write(2, "IZhyll  |  Landlock  |  help · exit\n");
    while (!state.exiting) {
        var buf: [8192]u8 = undefined;
        interrupted = 0;
        const raw = c.readline(prompt(&buf, state.status).ptr);
        defer c.free(raw);
        if (@as(*volatile c.sig_atomic_t, &interrupted).* != 0) {
            host.write(2, "\n");
            state.status = 130;
            continue;
        }
        if (raw == null) {
            host.write(2, "\n");
            break;
        }
        const line = std.mem.span(raw);
        if (line.len == 0) continue;
        if (line.len > max_input) {
            state.status = report(error.InputTooLong);
            continue;
        }
        if (line[0] != ' ') c.add_history(raw);
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        engine.evaluate(arena.allocator(), &state, line) catch |err| {
            state.status = report(err);
        };
        if (state.status == 130) host.write(2, "\n");
    }
    return state.status;
}

fn script(a: std.mem.Allocator, path: ?[:0]const u8) ![]const u8 {
    const fd = if (path) |p| c.open(p.ptr, c.O_RDONLY | c.O_CLOEXEC) else 0;
    if (fd < 0) return error.CannotOpenScript;
    defer if (path != null) {
        _ = c.close(fd);
    };
    const data = try a.alloc(u8, max_input + 1);
    var used: usize = 0;
    while (used < data.len) {
        const n = c.read(fd, data.ptr + used, data.len - used);
        if (n < 0) {
            if (c.__errno_location().* == c.EINTR) continue;
            return error.CannotReadScript;
        }
        if (n == 0) return data[0..used];
        used += @intCast(n);
    }
    return error.InputTooLong;
}

fn session(a: std.mem.Allocator, args: []const [:0]const u8) !u8 {
    if (args.len == 1 and eql(u8, args[0], "--help")) {
        host.write(1, usage);
        return 0;
    }
    if (args.len == 1 and eql(u8, args[0], "--version")) {
        host.write(1, "IZhyll 0.1.0-dev (Linux, Landlock)\n");
        return 0;
    }
    const tty = c.isatty(0) == 1;
    const force = args.len == 1 and eql(u8, args[0], "-i");
    const command = args.len == 2 and eql(u8, args[0], "-c");
    if (!force and !command and (args.len > 1 or (args.len == 1 and std.mem.startsWith(u8, args[0], "-"))))
        return error.BadArguments;
    if (force and !tty) return error.TerminalRequired;
    try host.protect();
    try engine.syncPwd();
    if (tty and (force or args.len == 0)) return interactive();
    const input = if (command) args[1] else try script(a, if (args.len == 0) null else args[0]);
    if (input.len > max_input) return error.InputTooLong;
    var state: engine.State = .{};
    try engine.evaluate(a, &state, input);
    return state.status;
}

pub fn start(a: std.mem.Allocator, args: []const [:0]const u8) u8 {
    return session(a, args) catch |err| report(err);
}

test {
    _ = @import("parse.zig");
}
