//! One foreground pipeline at a time. The shell and children share the
//! terminal's foreground group. No worker threads, shell fallback or eval.
const std = @import("std");
const host = @import("linux.zig");
const c = host.c;
const write = host.write;
const parser = @import("parse.zig");
const contracts = @import("contracts.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;
pub const State = struct { status: u8 = 0, exiting: bool = false };

const Command = struct {
    plan: contracts.Plan,
    args: []const [:0]const u8,
    argv: [:null]const ?[*:0]const u8,
};

fn prepare(a: Allocator, words: parser.Command, status: u8) !Command {
    const args = try a.alloc([:0]const u8, words.len);
    const fields = try a.alloc(contracts.Field, words.len);
    const argv = try a.allocSentinel(?[*:0]const u8, words.len, null);
    for (words, 0..) |word, i| {
        args[i] = try parser.expand(a, word, status);
        var origin: contracts.Origin = .literal;
        for (word) |piece| if (piece != .bytes) {
            origin = .parameter;
            break;
        };
        fields[i] = .{ .bytes = args[i], .origin = origin };
        argv[i] = args[i].ptr;
    }
    if (args[0].len == 0) return error.EmptyExecutable;
    var plan: contracts.Plan = .{ .argv = fields };
    // Early feedback for direct destructive commands. The OS restriction
    // is inherited even by a renamed or nested program.
    const base = std.fs.path.basename(args[0]);
    for ([_][]const u8{ "rm", "rmdir", "unlink", "shred", "truncate" }) |name| {
        if (eql(u8, base, name)) {
            plan.decision = .deny;
            return error.RemovalOrTruncationDenied;
        }
    }
    plan.decision = .allow;
    return .{ .plan = plan, .args = args, .argv = argv };
}

pub fn syncPwd() !void {
    var buf: [4096]u8 = undefined;
    const cwd = c.getcwd(&buf, buf.len) orelse return error.WorkingDirectory;
    if (c.setenv("PWD", cwd, 1) != 0) return error.Environment;
}

fn builtin(a: Allocator, state: *State, args: []const [:0]const u8) !?u8 {
    const name = args[0];
    if (eql(u8, name, "exit")) {
        if (args.len > 2) return error.ExpectedExitCode;
        const code = if (args.len == 2) try std.fmt.parseInt(u8, args[1], 10) else state.status;
        state.exiting = true;
        return code;
    }
    if (eql(u8, name, "cd")) {
        if (args.len > 2) return error.ExpectedDirectory;
        const previous = args.len == 2 and eql(u8, args[1], "-");
        const target = if (args.len == 1) host.env("HOME") orelse return error.MissingHome else if (previous) host.env("OLDPWD") orelse return error.MissingOldPwd else args[1];
        var buf: [4096]u8 = undefined;
        const old = c.getcwd(&buf, buf.len) orelse return error.WorkingDirectory;
        if (c.chdir(target.ptr) != 0) {
            c.perror("izhyll: cd");
            return 1;
        }
        try syncPwd();
        if (c.setenv("OLDPWD", old, 1) != 0) return error.Environment;
        if (previous) {
            write(1, host.env("PWD").?);
            write(1, "\n");
        }
        return 0;
    }
    if (eql(u8, name, "pwd")) {
        if (args.len != 1) return error.UnexpectedArgument;
        try syncPwd();
        write(1, host.env("PWD").?);
        write(1, "\n");
        return 0;
    }
    if (eql(u8, name, "export") or eql(u8, name, "unset")) {
        if (args.len != 2) return error.ExpectedOneVariable;
        const setting = name[0] == 'e';
        const end = if (setting) std.mem.indexOfScalar(u8, args[1], '=') orelse return error.ExpectedAssignment else args[1].len;
        const key = try a.dupeZ(u8, args[1][0..end]);
        if (!parser.validName(key)) return error.InvalidName;
        if (eql(u8, key, "PWD") or eql(u8, key, "OLDPWD")) return error.ManagedDirectory;
        const rc = if (setting) c.setenv(key.ptr, args[1].ptr + end + 1, 1) else c.unsetenv(key.ptr);
        if (rc != 0) return error.Environment;
        return 0;
    }
    if (eql(u8, name, "echo")) {
        for (args[1..], 0..) |arg, i| {
            if (i != 0) write(1, " ");
            write(1, arg);
        }
        write(1, "\n");
        return 0;
    }
    if (eql(u8, name, "history")) {
        if (args.len != 1) return error.UnexpectedArgument;
        const entries = c.history_list();
        if (entries != null) {
            var i: usize = 0;
            while (entries[i] != null) : (i += 1) {
                write(1, std.mem.span(entries[i].*.line));
                write(1, "\n");
            }
        }
        return 0;
    }
    if (eql(u8, name, "help")) {
        write(1,
            \\IZhyll  |  Linux  |  Landlock
            \\cd [dir|-]   pwd   export K=V   unset K   echo   history   help   exit [0..255]
            \\PATH commands   |   &&   ||   ;   $NAME   $?   ~   quotes   # comments
            \\No file creation, writable opens, removal or truncation. No job control.
            \\In a terminal use Tab, arrows, Ctrl-C and Ctrl-D. Set IZHYLL_PROMPT to customize.
            \\
        );
        return 0;
    }
    return null;
}

fn external(a: Allocator, cmd: Command) u8 {
    const name = cmd.args[0];
    const direct = std.mem.indexOfScalar(u8, name, '/') != null;
    var dirs = std.mem.splitScalar(u8, host.env("PATH") orelse "/usr/bin:/bin", ':');
    var code: u8 = 127;
    while (dirs.next()) |dir| {
        const path = if (direct or dir.len == 0) name else std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0) catch return 126;
        _ = c.execv(path.ptr, @ptrCast(cmd.argv.ptr));
        switch (c.__errno_location().*) {
            c.ENOENT, c.ENOTDIR => {},
            c.EACCES => code = 126,
            else => {
                code = 126;
                break;
            },
        }
        if (direct) break;
    }
    write(2, if (code == 127) "izhyll: command not found\n" else "izhyll: cannot execute\n");
    return code;
}

fn wait(pid: c.pid_t) u8 {
    var status: c_int = 0;
    while (c.waitpid(pid, &status, 0) < 0) {
        if (c.__errno_location().* != c.EINTR) return 125;
    }
    const signal: u8 = @intCast(status & 127);
    return if (signal == 0) @intCast((status >> 8) & 255) else 128 + signal;
}

fn run(a: Allocator, state: *State, commands: []const Command) !u8 {
    for (commands) |cmd| if (cmd.plan.decision != .allow) return error.PlanNotAllowed;
    if (commands.len == 1) {
        if (try builtin(a, state, commands[0].args)) |code| return code;
    }
    var pids: [parser.max_stages]c.pid_t = undefined;
    var launched: usize = 0;
    var input: c_int = -1;
    var terminal: c.struct_termios = undefined;
    const tty = c.tcgetattr(0, &terminal) == 0;
    defer if (tty) {
        _ = c.tcsetattr(0, c.TCSANOW, &terminal);
    };
    errdefer {
        if (input >= 0) _ = c.close(input);
        for (pids[0..launched]) |pid| _ = c.kill(pid, c.SIGKILL);
        for (pids[0..launched]) |pid| _ = wait(pid);
    }
    for (commands, 0..) |cmd, i| {
        var fds: [2]c_int = .{ -1, -1 };
        if (i + 1 < commands.len and c.pipe2(&fds, c.O_CLOEXEC) != 0) return error.Pipe;
        const pid = c.fork();
        if (pid == 0) {
            _ = c.signal(c.SIGINT, c.SIG_DFL);
            _ = c.signal(c.SIGQUIT, c.SIG_DFL);
            _ = c.signal(c.SIGPIPE, c.SIG_DFL);
            if (input != -1 and c.dup2(input, 0) < 0) c._exit(125);
            if (fds[1] != -1 and c.dup2(fds[1], 1) < 0) c._exit(125);
            for ([_]c_int{ input, fds[0], fds[1] }) |fd| if (fd >= 0) {
                _ = c.close(fd);
            };
            if (commands.len != 1) {
                if (builtin(a, state, cmd.args) catch |err| {
                    write(2, @errorName(err));
                    write(2, "\n");
                    c._exit(2);
                }) |code| c._exit(code);
            }
            c._exit(external(a, cmd));
        }
        if (input >= 0) _ = c.close(input);
        if (fds[1] >= 0) _ = c.close(fds[1]);
        input = fds[0];
        if (pid < 0) return error.Fork;
        pids[launched] = pid;
        launched += 1;
    }
    var result: u8 = 0;
    for (pids[0..launched]) |pid| result = wait(pid);
    return result;
}

pub fn evaluate(a: Allocator, state: *State, input: []const u8) !void {
    const pipelines = try parser.parse(a, input);
    for (pipelines) |pipeline| {
        if ((pipeline.when == .and_and and state.status != 0) or
            (pipeline.when == .pipe_pipe and state.status == 0)) continue;
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        var commands: [parser.max_stages]Command = undefined;
        for (pipeline.commands, 0..) |words, i| commands[i] = try prepare(scratch.allocator(), words, state.status);
        state.status = try run(scratch.allocator(), state, commands[0..pipeline.commands.len]);
        if (state.exiting or state.status == 130) break;
    }
}
