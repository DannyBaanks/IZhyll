//! Provenance-aware pipeline executor with workspace policy, redirections,
//! shell-local variables, and tamper-evident SHA-256 receipts.
const std = @import("std");
const host = @import("linux.zig");
const c = host.c;
const write = host.write;
const parser = @import("parse.zig");
const contracts = @import("contracts.zig");
const policy = @import("policy.zig");
const vars = @import("vars.zig");
const receipt = @import("receipt.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

pub const State = struct {
    status: u8 = 0,
    exiting: bool = false,
    scope: policy.WorkspaceScope = .{},
    store: vars.Store,
    receipts: receipt.Chain = .{},
    receipt_fd: ?c_int = null,
    script_name: []const u8 = "izhyll",
    positional: []const []const u8 = &.{},

    pub fn init(allocator: Allocator) State {
        return .{ .store = vars.Store.init(allocator) };
    }

    pub fn deinit(self: *State) void {
        if (self.receipt_fd) |fd| _ = c.close(fd);
        self.store.deinit();
    }
};

const ExpandedAssignment = struct {
    name: [:0]const u8,
    value: [:0]const u8,
};

const ExpandedRedirect = struct {
    kind: contracts.RedirectKind,
    target: ?[:0]const u8,
    provenance: contracts.FieldProvenance,
};

const PreparedCommand = struct {
    plan: contracts.Plan,
    assignments: []const ExpandedAssignment,
    args: []const [:0]const u8,
    argv: [:null]const ?[*:0]const u8,
    redirects: []const ExpandedRedirect,
};

fn currentDir(buf: *[4096]u8) []const u8 {
    if (std.c.getcwd(buf, buf.len)) |ptr| {
        const z: [*:0]const u8 = @ptrCast(ptr);
        return std.mem.span(z);
    }
    return host.env("PWD") orelse "/";
}

fn emitReceipt(
    a: Allocator,
    state: *State,
    cwd: []const u8,
    args: []const [:0]const u8,
    verdict: contracts.PolicyVerdict,
    exit_code: u8,
) void {
    const fd = state.receipt_fd orelse return;
    const raw_argv = a.alloc([]const u8, args.len) catch return;
    for (args, 0..) |arg, idx| raw_argv[idx] = arg;
    const line = state.receipts.recordLine(a, .{
        .timestamp_ms = host.nowMillis(),
        .mode = state.scope.mode,
        .cwd = cwd,
        .argv = raw_argv,
        .decision = verdict.decision,
        .reason = verdict.reason,
        .exit_code = exit_code,
    }) catch return;
    write(fd, line);
    write(fd, "\n");
}

fn printPolicyDenial(kind_label: []const u8, verdict: contracts.PolicyVerdict, detail: ?[]const u8) void {
    write(2, "izhyll: ");
    write(2, kind_label);
    write(2, " denied (");
    write(2, @tagName(verdict.reason));
    write(2, ")");
    if (detail) |d| {
        write(2, ": ");
        write(2, d);
    }
    write(2, "\n");
}

fn prepare(a: Allocator, state: *State, cmd: parser.Command, cwd: []const u8) !PreparedCommand {
    const ctx: vars.LookupContext = .{
        .store = &state.store,
        .env_fallback = host.envSlice,
        .last_status = state.status,
        .pid = host.getPid(),
        .positional = state.positional,
        .script_name = state.script_name,
    };

    const asgns = try a.alloc(ExpandedAssignment, cmd.assignments.len);
    for (cmd.assignments, 0..) |asgn, i| {
        const exp = try vars.expandWord(a, asgn.value_word, ctx);
        asgns[i] = .{
            .name = try a.dupeZ(u8, asgn.name),
            .value = exp.bytes,
        };
    }

    const args = try a.alloc([:0]const u8, cmd.words.len);
    const fields = try a.alloc(contracts.Field, cmd.words.len);
    const provs = try a.alloc(contracts.FieldProvenance, cmd.words.len);
    const argv = try a.allocSentinel(?[*:0]const u8, cmd.words.len, null);
    for (cmd.words, 0..) |raw_word, i| {
        const exp = try vars.expandWord(a, raw_word, ctx);
        args[i] = exp.bytes;
        fields[i] = .{ .bytes = exp.bytes, .origin = exp.provenance.origin };
        provs[i] = exp.provenance;
        argv[i] = exp.bytes.ptr;
    }

    const redirs = try a.alloc(ExpandedRedirect, cmd.redirects.len);
    for (cmd.redirects, 0..) |r, i| {
        if (r.target_word) |tw| {
            const exp = try vars.expandWord(a, tw, ctx);
            if (exp.bytes.len == 0) return error.InvalidRedirectTarget;
            redirs[i] = .{ .kind = r.kind, .target = exp.bytes, .provenance = exp.provenance };
        } else {
            redirs[i] = .{ .kind = r.kind, .target = null, .provenance = .{} };
        }
    }

    if (args.len > 0 and args[0].len == 0) return error.EmptyExecutable;

    // Provenance-aware command policy check BEFORE any fork or file open.
    if (fields.len > 0) {
        const verdict = try policy.evaluateCommand(a, state.scope, fields, provs, cwd);
        if (verdict.decision != .allow) {
            const offending = if (verdict.offending_index) |idx|
                (if (idx < args.len) @as(?[]const u8, args[idx]) else null)
            else
                null;
            emitReceipt(a, state, cwd, args, verdict, 126);
            printPolicyDenial("policy", verdict, offending);
            if (verdict.reason == .destructive_denied_in_readonly) {
                return error.RemovalOrTruncationDenied;
            }
            return error.PolicyDenied;
        }
    }

    // Redirect policy check BEFORE opening any target file.
    for (redirs) |r| {
        const verdict = try policy.evaluateRedirect(a, state.scope, r.kind, r.target orelse "", r.provenance, cwd);
        if (verdict.decision != .allow) {
            emitReceipt(a, state, cwd, args, verdict, 126);
            printPolicyDenial("redirect", verdict, r.target);
            return error.RedirectDenied;
        }
    }

    return .{
        .plan = .{ .argv = fields, .decision = .allow },
        .assignments = asgns,
        .args = args,
        .argv = argv,
        .redirects = redirs,
    };
}

pub fn syncPwd() !void {
    var buf: [4096]u8 = undefined;
    const cwd = std.c.getcwd(&buf, buf.len) orelse return error.WorkingDirectory;
    if (c.setenv("PWD", cwd, 1) != 0) return error.Environment;
}

fn applyRedirects(redirects: []const ExpandedRedirect) !void {
    for (redirects) |r| {
        if (r.kind == .err_to_out) {
            if (c.dup2(1, 2) < 0) return error.RedirectFailed;
            continue;
        }
        const target = r.target orelse return error.InvalidRedirectTarget;
        const fd = try host.openRedirect(target.ptr, r.kind);
        defer _ = c.close(fd);
        const dest: c_int = switch (r.kind) {
            .in => 0,
            .out_trunc, .out_append => 1,
            .err_trunc, .err_append => 2,
            .err_to_out => unreachable,
        };
        if (c.dup2(fd, dest) < 0) return error.RedirectFailed;
    }
}

fn printWorkspaceInfo(state: *const State) void {
    write(1, "mode: ");
    write(1, @tagName(state.scope.mode));
    write(1, "\nwrite_roots:");
    if (state.scope.write_roots.len == 0) {
        write(1, " (none)\n");
    } else {
        write(1, "\n");
        for (state.scope.write_roots) |r| {
            write(1, "  - ");
            write(1, r);
            write(1, "\n");
        }
    }
    write(1, "delete_roots:");
    if (state.scope.delete_roots.len == 0) {
        write(1, " (none — kernel & policy blocked)\n");
    } else {
        write(1, "\n");
        for (state.scope.delete_roots) |r| {
            write(1, "  - ");
            write(1, r);
            write(1, "\n");
        }
    }
    var buf: [128]u8 = undefined;
    const rec = std.fmt.bufPrint(&buf, "receipts: seq={d} head={s}\n", .{
        state.receipts.seq,
        state.receipts.last_hash[0..16],
    }) catch return;
    write(1, rec);
}

fn builtin(a: Allocator, state: *State, args: []const [:0]const u8) !?u8 {
    const name = args[0];
    if (eql(u8, name, "true")) return 0;
    if (eql(u8, name, "false")) return 1;
    if (eql(u8, name, "exit")) {
        if (args.len > 2) return error.ExpectedExitCode;
        const code = if (args.len == 2) try std.fmt.parseInt(u8, args[1], 10) else state.status;
        state.exiting = true;
        return code;
    }
    if (eql(u8, name, "cd")) {
        if (args.len > 2) return error.ExpectedDirectory;
        const previous = args.len == 2 and eql(u8, args[1], "-");
        const target = if (args.len == 1)
            host.env("HOME") orelse return error.MissingHome
        else if (previous)
            host.env("OLDPWD") orelse return error.MissingOldPwd
        else
            args[1];
        var buf: [4096]u8 = undefined;
        const old = std.c.getcwd(&buf, buf.len) orelse return error.WorkingDirectory;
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
    if (eql(u8, name, "export")) {
        if (args.len < 2) return error.ExpectedOneVariable;
        for (args[1..]) |item| {
            if (std.mem.indexOfScalar(u8, item, '=')) |eq| {
                const key = try a.dupeZ(u8, item[0..eq]);
                if (!parser.validName(key)) return error.InvalidName;
                if (eql(u8, key, "PWD") or eql(u8, key, "OLDPWD")) return error.ManagedDirectory;
                const val = item[eq + 1 ..];
                try state.store.setExport(key, val);
                if (c.setenv(key.ptr, item.ptr + eq + 1, 1) != 0) return error.Environment;
            } else {
                if (!parser.validName(item)) return error.InvalidName;
                if (eql(u8, item, "PWD") or eql(u8, item, "OLDPWD")) return error.ManagedDirectory;
                if (state.store.get(item)) |existing| {
                    try state.store.markExport(item);
                    const val_z = try a.dupeZ(u8, existing);
                    if (c.setenv(item.ptr, val_z.ptr, 1) != 0) return error.Environment;
                } else if (host.env(item.ptr) == null) {
                    return error.UnsetParameter;
                }
            }
        }
        return 0;
    }
    if (eql(u8, name, "unset")) {
        if (args.len < 2) return error.ExpectedOneVariable;
        for (args[1..]) |key| {
            if (!parser.validName(key)) return error.InvalidName;
            if (eql(u8, key, "PWD") or eql(u8, key, "OLDPWD")) return error.ManagedDirectory;
            state.store.unset(key);
            if (c.unsetenv(key.ptr) != 0) return error.Environment;
        }
        return 0;
    }
    if (eql(u8, name, "echo")) {
        var idx: usize = 1;
        var trailing_newline = true;
        if (args.len > 1 and eql(u8, args[1], "-n")) {
            trailing_newline = false;
            idx = 2;
        }
        for (args[idx..], 0..) |arg, i| {
            if (i != 0) write(1, " ");
            write(1, arg);
        }
        if (trailing_newline) write(1, "\n");
        return 0;
    }
    if (eql(u8, name, "workspace") or eql(u8, name, "policy")) {
        if (args.len != 1) return error.UnexpectedArgument;
        printWorkspaceInfo(state);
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
            \\IZhyll  |  Linux  |  Landlock + Provenance Policy
            \\cd [dir|-]   pwd   export K[=V]   unset K   echo [-n]   true   false
            \\workspace   policy   history   help   exit [0..255]
            \\Syntax: PATH cmds  |  &&  ||  ;  <  >  >>  2>  2>>  2>&1  K=V  # comments
            \\Expansions (no word-splitting!): $NAME  ${NAME:-def}  ${NAME:+alt}  ${#NAME}  $?  $$  ~
            \\Modes: default=readonly  |  -w/--workspace DIR (write in repo, no delete)  |  -W/--workspace-dev DIR
            \\In a terminal use Tab, arrows, Ctrl-C and Ctrl-D. Set IZHYLL_PROMPT to customize.
            \\
        );
        return 0;
    }
    return null;
}

fn external(a: Allocator, cmd: PreparedCommand) u8 {
    const name = cmd.args[0];
    const direct = std.mem.indexOfScalar(u8, name, '/') != null;
    var dirs = std.mem.splitScalar(u8, host.env("PATH") orelse "/usr/bin:/bin", ':');
    var code: u8 = 127;
    while (dirs.next()) |dir| {
        const path = if (direct or dir.len == 0)
            name
        else
            std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ dir, name }, 0) catch return 126;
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

fn runSingleBuiltinWithRedirects(a: Allocator, state: *State, cmd: PreparedCommand) !?u8 {
    if (cmd.assignments.len != 0) return null; // Run with per-command env in child.
    if (cmd.redirects.len == 0) return builtin(a, state, cmd.args);

    // Peek whether this is actually a builtin before touching parent fds.
    const name = cmd.args[0];
    const is_builtin = for ([_][]const u8{
        "true", "false", "exit", "cd", "pwd", "export", "unset", "echo", "workspace", "policy", "history", "help",
    }) |b| {
        if (eql(u8, name, b)) break true;
    } else false;
    if (!is_builtin) return null;

    const saved0 = try host.dupCloexec(0);
    defer {
        _ = c.dup2(saved0, 0);
        _ = c.close(saved0);
    }
    const saved1 = try host.dupCloexec(1);
    defer {
        _ = c.dup2(saved1, 1);
        _ = c.close(saved1);
    }
    const saved2 = try host.dupCloexec(2);
    defer {
        _ = c.dup2(saved2, 2);
        _ = c.close(saved2);
    }
    try applyRedirects(cmd.redirects);
    return builtin(a, state, cmd.args);
}

fn run(a: Allocator, state: *State, commands: []const PreparedCommand) !u8 {
    for (commands) |cmd| if (cmd.plan.decision != .allow) return error.PlanNotAllowed;

    if (commands.len == 1) {
        const only = commands[0];
        if (only.args.len == 0) {
            // Standalone variable assignment(s) and/or pure redirections.
            for (only.assignments) |asgn| {
                if (eql(u8, asgn.name, "PWD") or eql(u8, asgn.name, "OLDPWD")) return error.ManagedDirectory;
                try state.store.setLocal(asgn.name, asgn.value);
                if (state.store.isExported(asgn.name)) {
                    if (c.setenv(asgn.name.ptr, asgn.value.ptr, 1) != 0) return error.Environment;
                }
            }
            if (only.redirects.len > 0) {
                for (only.redirects) |r| {
                    if (r.kind == .err_to_out) continue;
                    const fd = try host.openRedirect(r.target.?.ptr, r.kind);
                    _ = c.close(fd);
                }
            }
            return 0;
        }
        if (try runSingleBuiltinWithRedirects(a, state, only)) |code| return code;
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
        if (i + 1 < commands.len) try host.pipe(&fds);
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
            applyRedirects(cmd.redirects) catch |err| {
                write(2, "izhyll: ");
                write(2, @errorName(err));
                write(2, "\n");
                c._exit(1);
            };
            for (cmd.assignments) |asgn| {
                if (c.setenv(asgn.name.ptr, asgn.value.ptr, 1) != 0) c._exit(125);
            }
            if (cmd.args.len == 0) c._exit(0);
            if (commands.len != 1 or cmd.assignments.len != 0) {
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
        var cwd_buf: [4096]u8 = undefined;
        const cwd = currentDir(&cwd_buf);
        var commands: [parser.max_stages]PreparedCommand = undefined;
        for (pipeline.commands, 0..) |cmd, i| {
            commands[i] = try prepare(scratch.allocator(), state, cmd, cwd);
        }
        const slice = commands[0..pipeline.commands.len];
        state.status = try run(scratch.allocator(), state, slice);
        for (slice) |cmd| {
            if (cmd.args.len > 0) {
                emitReceipt(scratch.allocator(), state, cwd, cmd.args, .{
                    .decision = .allow,
                    .reason = .allowed,
                }, state.status);
            }
        }
        if (state.exiting or state.status == 130) break;
    }
}
