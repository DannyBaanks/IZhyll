//! Provenance-aware control-flow & pipeline executor with workspace policy,
//! redirections, globbing, arithmetic, command substitution, shell functions,
//! `test`/`[` builtin, and tamper-evident SHA-256 receipts.

const std = @import("std");
const host = @import("linux.zig");
const c = host.c;
const write = host.write;
const script = @import("script.zig");
const contracts = @import("contracts.zig");
const policy = @import("policy.zig");
const vars = @import("vars.zig");
const glob = @import("glob.zig");
const test_expr = @import("test_expr.zig");
const receipt = @import("receipt.zig");
const Allocator = std.mem.Allocator;
const eql = std.mem.eql;

const max_call_depth: u32 = 64;

pub const State = struct {
    status: u8 = 0,
    exiting: bool = false,
    returning: bool = false,
    break_levels: u32 = 0,
    continue_levels: u32 = 0,
    loop_depth: u32 = 0,
    call_depth: u32 = 0,
    scope: policy.WorkspaceScope = .{},
    store: vars.Store,
    func_arena: std.heap.ArenaAllocator,
    functions: std.StringHashMapUnmanaged(*const script.Node) = .empty,
    receipts: receipt.Chain = .{},
    receipt_fd: ?c_int = null,
    script_name: []const u8 = "izhyll",
    positional: []const []const u8 = &.{},

    pub fn init(allocator: Allocator) State {
        return .{
            .store = vars.Store.init(allocator),
            .func_arena = std.heap.ArenaAllocator.init(allocator),
        };
    }

    pub fn deinit(self: *State) void {
        if (self.receipt_fd) |fd| _ = c.close(fd);
        self.functions.deinit(self.store.allocator);
        self.func_arena.deinit();
        self.store.deinit();
    }

    pub fn shouldStop(self: *const State) bool {
        return self.exiting or self.returning or self.break_levels > 0 or self.continue_levels > 0 or self.status == 130;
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

fn cmdSubRunner(raw_ctx: *anyopaque, command: []const u8) u8 {
    const state: *State = @ptrCast(@alignCast(raw_ctx));
    // Child process inherits Landlock and workspace policy automatically.
    state.exiting = false;
    state.returning = false;
    state.break_levels = 0;
    state.continue_levels = 0;
    state.loop_depth = 0;
    var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena.deinit();
    evaluate(arena.allocator(), state, command) catch |err| {
        write(2, "izhyll: ");
        write(2, @errorName(err));
        write(2, "\n");
        return switch (err) {
            error.RemovalOrTruncationDenied, error.PlanNotAllowed, error.PolicyDenied, error.RedirectDenied => 126,
            else => 2,
        };
    };
    return state.status;
}

fn makeLookupCtx(state: *State) vars.LookupContext {
    return .{
        .store = &state.store,
        .env_fallback = host.envSlice,
        .last_status = state.status,
        .pid = host.getPid(),
        .positional = state.positional,
        .script_name = state.script_name,
        .cmd_sub_ctx = @ptrCast(state),
        .cmd_sub_runner = cmdSubRunner,
    };
}

fn expandRedirects(a: Allocator, state: *State, raw_redirs: []const script.Redirect, cwd: []const u8, args: []const [:0]const u8) anyerror![]const ExpandedRedirect {
    const ctx = makeLookupCtx(state);
    const redirs = try a.alloc(ExpandedRedirect, raw_redirs.len);
    for (raw_redirs, 0..) |r, i| {
        if (r.target_word) |tw| {
            const exp = try vars.expandWord(a, tw, ctx);
            if (exp.bytes.len == 0) return error.InvalidRedirectTarget;
            redirs[i] = .{ .kind = r.kind, .target = exp.bytes, .provenance = exp.provenance };
        } else {
            redirs[i] = .{ .kind = r.kind, .target = null, .provenance = .{} };
        }
    }
    for (redirs) |r| {
        const verdict = try policy.evaluateRedirect(a, state.scope, r.kind, r.target orelse "", r.provenance, cwd);
        if (verdict.decision != .allow) {
            emitReceipt(a, state, cwd, args, verdict, 126);
            printPolicyDenial("redirect", verdict, r.target);
            return error.RedirectDenied;
        }
    }
    return redirs;
}

fn prepareSimple(a: Allocator, state: *State, cmd: script.SimpleCommand, cwd: []const u8) anyerror!PreparedCommand {
    const ctx = makeLookupCtx(state);

    const asgns = try a.alloc(ExpandedAssignment, cmd.assignments.len);
    for (cmd.assignments, 0..) |asgn, i| {
        const exp = try vars.expandWord(a, asgn.value_word, ctx);
        asgns[i] = .{
            .name = try a.dupeZ(u8, asgn.name),
            .value = exp.bytes,
        };
    }

    var args_list: std.ArrayList([:0]const u8) = .empty;
    var fields_list: std.ArrayList(contracts.Field) = .empty;
    var provs_list: std.ArrayList(contracts.FieldProvenance) = .empty;
    for (cmd.words) |raw_word| {
        const exp = try vars.expandPattern(a, raw_word, ctx);
        if (glob.hasActiveGlob(exp.atoms)) {
            const matches = try glob.expand(a, cwd, exp.atoms);
            var gprov = exp.provenance;
            gprov.origin = .glob;
            gprov.has_glob = true;
            for (matches) |m| {
                try args_list.append(a, m);
                try fields_list.append(a, .{ .bytes = m, .origin = .glob });
                try provs_list.append(a, gprov);
            }
        } else {
            try args_list.append(a, exp.bytes);
            try fields_list.append(a, .{ .bytes = exp.bytes, .origin = exp.provenance.origin });
            try provs_list.append(a, exp.provenance);
        }
    }

    const args = args_list.items;
    const fields = fields_list.items;
    const provs = provs_list.items;
    const argv = try a.allocSentinel(?[*:0]const u8, args.len, null);
    for (args, 0..) |arg, i| argv[i] = arg.ptr;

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

    const redirs = try expandRedirects(a, state, cmd.redirects, cwd, args);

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

fn isBuiltinName(name: []const u8) bool {
    const names = [_][]const u8{
        "true", "false",     "exit",   "return",  "break",  "continue",
        "test", "[",         "cd",     "pwd",     "export", "unset",
        "echo", "workspace", "policy", "history", "help",
    };
    for (names) |b| if (eql(u8, name, b)) return true;
    return false;
}

fn builtin(a: Allocator, state: *State, args: []const [:0]const u8) !?u8 {
    const name = args[0];
    if (eql(u8, name, "true")) return 0;
    if (eql(u8, name, "false")) return 1;
    if (eql(u8, name, "test") or eql(u8, name, "[")) {
        const ok = try test_expr.evaluate(args[1..], eql(u8, name, "["));
        return if (ok) 0 else 1;
    }
    if (eql(u8, name, "exit")) {
        if (args.len > 2) return error.ExpectedExitCode;
        const code = if (args.len == 2) try std.fmt.parseInt(u8, args[1], 10) else state.status;
        state.exiting = true;
        return code;
    }
    if (eql(u8, name, "return")) {
        if (state.call_depth == 0) return error.ReturnOutsideFunction;
        if (args.len > 2) return error.ExpectedExitCode;
        const code = if (args.len == 2) try std.fmt.parseInt(u8, args[1], 10) else state.status;
        state.returning = true;
        return code;
    }
    if (eql(u8, name, "break")) {
        if (state.loop_depth == 0) return error.BreakOutsideLoop;
        if (args.len > 2) return error.UnexpectedArgument;
        const n = if (args.len == 2) try std.fmt.parseInt(u32, args[1], 10) else 1;
        if (n == 0) return error.InvalidLoopCount;
        state.break_levels = n;
        return 0;
    }
    if (eql(u8, name, "continue")) {
        if (state.loop_depth == 0) return error.ContinueOutsideLoop;
        if (args.len > 2) return error.UnexpectedArgument;
        const n = if (args.len == 2) try std.fmt.parseInt(u32, args[1], 10) else 1;
        if (n == 0) return error.InvalidLoopCount;
        state.continue_levels = n;
        return 0;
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
                if (!vars.isValidName(key)) return error.InvalidName;
                if (eql(u8, key, "PWD") or eql(u8, key, "OLDPWD")) return error.ManagedDirectory;
                const val = item[eq + 1 ..];
                try state.store.setExport(key, val);
                if (c.setenv(key.ptr, item.ptr + eq + 1, 1) != 0) return error.Environment;
            } else {
                if (!vars.isValidName(item)) return error.InvalidName;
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
            if (!vars.isValidName(key)) return error.InvalidName;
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
            \\IZhyll  |  Linux  |  Landlock + Provenance Policy (Bloque B)
            \\Builtins: cd [dir|-]  pwd  export K[=V]  unset K  echo [-n]  test/[ ]
            \\          true  false  return  break  continue  workspace  policy  history  help  exit
            \\Control:  if/elif/else/fi  for/in/do/done  while/until  case/in/esac  { ...; }  f() { ...; }  !
            \\Syntax:   |  &&  ||  ;  <  >  >>  2>  2>>  2>&1  K=V  # comments
            \\Expand:   $VAR  ${VAR:-def}  $((expr))  $(cmd)  globs (*.zig, fail-closed, never on $VAR)  ~
            \\Modes:    default=readonly  |  -w/--workspace DIR (no delete)  |  -W/--workspace-dev DIR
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

fn runFunction(a: Allocator, state: *State, func_body: *const script.Node, cmd: PreparedCommand) anyerror!u8 {
    if (state.call_depth >= max_call_depth) return error.RecursionTooDeep;

    const saved_pos = state.positional;
    const fn_args = try a.alloc([]const u8, cmd.args.len - 1);
    for (cmd.args[1..], 0..) |arg, idx| fn_args[idx] = arg;

    state.positional = fn_args;
    state.call_depth += 1;
    defer {
        state.call_depth -= 1;
        state.positional = saved_pos;
        state.returning = false;
    }

    if (cmd.redirects.len == 0) {
        try evalNode(a, state, func_body.*);
        return state.status;
    }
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
    try evalNode(a, state, func_body.*);
    return state.status;
}

fn runSingleBuiltinWithRedirects(a: Allocator, state: *State, cmd: PreparedCommand) anyerror!?u8 {
    if (cmd.assignments.len != 0) return null;
    if (cmd.redirects.len == 0) return builtin(a, state, cmd.args);
    if (!isBuiltinName(cmd.args[0])) return null;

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

fn runPreparedSimplePipeline(a: Allocator, state: *State, commands: []const PreparedCommand) anyerror!u8 {
    for (commands) |cmd| if (cmd.plan.decision != .allow) return error.PlanNotAllowed;

    if (commands.len == 1) {
        const only = commands[0];
        if (only.args.len == 0) {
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
        if (only.assignments.len == 0) {
            if (state.functions.get(only.args[0])) |func_body| {
                return try runFunction(a, state, func_body, only);
            }
        }
        if (try runSingleBuiltinWithRedirects(a, state, only)) |code| return code;
    }

    var pids: [script.max_stages]c.pid_t = undefined;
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
            if (state.functions.get(cmd.args[0])) |func_body| {
                const code = runFunction(a, state, func_body, .{
                    .plan = cmd.plan,
                    .assignments = &.{},
                    .args = cmd.args,
                    .argv = cmd.argv,
                    .redirects = &.{},
                }) catch |err| {
                    write(2, @errorName(err));
                    write(2, "\n");
                    c._exit(2);
                };
                c._exit(code);
            }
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

// ---------------------------------------------------------------------------
// AST deep-clone into State.func_arena so functions outlive line arenas
// ---------------------------------------------------------------------------

fn cloneRedirects(a: Allocator, rs: []const script.Redirect) ![]const script.Redirect {
    const out = try a.alloc(script.Redirect, rs.len);
    for (rs, 0..) |r, i| {
        out[i] = .{
            .kind = r.kind,
            .target_word = if (r.target_word) |tw| try a.dupe(u8, tw) else null,
        };
    }
    return out;
}

fn cloneList(a: Allocator, list: script.List) Allocator.Error!script.List {
    const out = try a.alloc(script.AndOr, list.len);
    for (list, 0..) |ao, i| {
        const rest = try a.alloc(script.CondPipeline, ao.rest.len);
        for (ao.rest, 0..) |cp, j| {
            rest[j] = .{ .op = cp.op, .pipeline = try clonePipeline(a, cp.pipeline) };
        }
        out[i] = .{ .first = try clonePipeline(a, ao.first), .rest = rest };
    }
    return out;
}

fn clonePipeline(a: Allocator, pl: script.Pipeline) Allocator.Error!script.Pipeline {
    const stages = try a.alloc(script.Node, pl.stages.len);
    for (pl.stages, 0..) |st, i| stages[i] = try cloneNode(a, st);
    return .{ .negated = pl.negated, .stages = stages };
}

fn cloneNode(a: Allocator, node: script.Node) Allocator.Error!script.Node {
    return switch (node) {
        .simple => |s| blk: {
            const asgns = try a.alloc(script.Assignment, s.assignments.len);
            for (s.assignments, 0..) |as, i| {
                asgns[i] = .{ .name = try a.dupe(u8, as.name), .value_word = try a.dupe(u8, as.value_word) };
            }
            const words = try a.alloc([]const u8, s.words.len);
            for (s.words, 0..) |w, i| words[i] = try a.dupe(u8, w);
            break :blk .{ .simple = .{
                .assignments = asgns,
                .words = words,
                .redirects = try cloneRedirects(a, s.redirects),
            } };
        },
        .if_stmt => |ifs| blk: {
            const branches = try a.alloc(script.IfBranch, ifs.branches.len);
            for (ifs.branches, 0..) |br, i| {
                branches[i] = .{ .cond = try cloneList(a, br.cond), .body = try cloneList(a, br.body) };
            }
            break :blk .{ .if_stmt = .{
                .branches = branches,
                .else_body = if (ifs.else_body) |eb| try cloneList(a, eb) else null,
                .redirects = try cloneRedirects(a, ifs.redirects),
            } };
        },
        .while_stmt => |lp| .{ .while_stmt = .{
            .until = lp.until,
            .cond = try cloneList(a, lp.cond),
            .body = try cloneList(a, lp.body),
            .redirects = try cloneRedirects(a, lp.redirects),
        } },
        .for_stmt => |fs| blk: {
            const ws = if (fs.words) |orig| wblk: {
                const copy = try a.alloc([]const u8, orig.len);
                for (orig, 0..) |w, i| copy[i] = try a.dupe(u8, w);
                break :wblk copy;
            } else null;
            break :blk .{ .for_stmt = .{
                .var_name = try a.dupe(u8, fs.var_name),
                .words = ws,
                .body = try cloneList(a, fs.body),
                .redirects = try cloneRedirects(a, fs.redirects),
            } };
        },
        .case_stmt => |cs| blk: {
            const arms = try a.alloc(script.CaseArm, cs.arms.len);
            for (cs.arms, 0..) |arm, i| {
                const pats = try a.alloc([]const u8, arm.patterns.len);
                for (arm.patterns, 0..) |p, j| pats[j] = try a.dupe(u8, p);
                arms[i] = .{ .patterns = pats, .body = try cloneList(a, arm.body) };
            }
            break :blk .{ .case_stmt = .{
                .word = try a.dupe(u8, cs.word),
                .arms = arms,
                .redirects = try cloneRedirects(a, cs.redirects),
            } };
        },
        .brace_group => |bg| .{ .brace_group = .{
            .body = try cloneList(a, bg.body),
            .redirects = try cloneRedirects(a, bg.redirects),
        } },
        .func_def => |fd| blk: {
            const body = try a.create(script.Node);
            body.* = try cloneNode(a, fd.body.*);
            break :blk .{ .func_def = .{ .name = try a.dupe(u8, fd.name), .body = body } };
        },
    };
}

// ---------------------------------------------------------------------------
// Recursive AST evaluation
// ---------------------------------------------------------------------------

fn withCompoundRedirects(
    a: Allocator,
    state: *State,
    raw_redirs: []const script.Redirect,
    comptime body_fn: anytype,
    payload: anytype,
) anyerror!void {
    if (raw_redirs.len == 0) return body_fn(a, state, payload);
    var cwd_buf: [4096]u8 = undefined;
    const cwd = currentDir(&cwd_buf);
    const redirs = try expandRedirects(a, state, raw_redirs, cwd, &.{});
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
    try applyRedirects(redirs);
    try body_fn(a, state, payload);
}

fn evalIfBody(a: Allocator, state: *State, ifs: script.IfStmt) anyerror!void {
    for (ifs.branches) |br| {
        try evalList(a, state, br.cond);
        if (state.shouldStop()) return;
        if (state.status == 0) {
            try evalList(a, state, br.body);
            return;
        }
    }
    if (ifs.else_body) |eb| {
        try evalList(a, state, eb);
    } else {
        state.status = 0;
    }
}

fn evalLoopBody(a: Allocator, state: *State, lp: script.LoopStmt) anyerror!void {
    state.loop_depth += 1;
    defer state.loop_depth -= 1;
    var last_body_status: u8 = 0;
    while (true) {
        try evalList(a, state, lp.cond);
        if (state.exiting or state.returning or state.status == 130) return;
        if (state.break_levels > 0) {
            state.break_levels -= 1;
            break;
        }
        if (state.continue_levels > 0) {
            state.continue_levels -= 1;
            if (state.continue_levels > 0) break;
            continue;
        }
        const keep_going = if (lp.until) state.status != 0 else state.status == 0;
        if (!keep_going) break;
        try evalList(a, state, lp.body);
        last_body_status = state.status;
        if (state.exiting or state.returning or state.status == 130) return;
        if (state.break_levels > 0) {
            state.break_levels -= 1;
            break;
        }
        if (state.continue_levels > 0) {
            state.continue_levels -= 1;
            if (state.continue_levels > 0) break;
            continue;
        }
    }
    state.status = last_body_status;
}

fn evalForBody(a: Allocator, state: *State, fs: script.ForStmt) anyerror!void {
    if (eql(u8, fs.var_name, "PWD") or eql(u8, fs.var_name, "OLDPWD")) return error.ManagedDirectory;
    var items: std.ArrayList([]const u8) = .empty;
    if (fs.words) |ws| {
        var cwd_buf: [4096]u8 = undefined;
        const cwd = currentDir(&cwd_buf);
        const ctx = makeLookupCtx(state);
        for (ws) |raw_word| {
            const exp = try vars.expandPattern(a, raw_word, ctx);
            if (glob.hasActiveGlob(exp.atoms)) {
                const matches = try glob.expand(a, cwd, exp.atoms);
                for (matches) |m| try items.append(a, m);
            } else {
                try items.append(a, exp.bytes);
            }
        }
    } else {
        for (state.positional) |p| try items.append(a, p);
    }

    state.loop_depth += 1;
    defer state.loop_depth -= 1;
    var last_status: u8 = 0;
    const name_z = try a.dupeZ(u8, fs.var_name);
    for (items.items) |val| {
        try state.store.setLocal(fs.var_name, val);
        if (state.store.isExported(fs.var_name)) {
            const val_z = try a.dupeZ(u8, val);
            if (c.setenv(name_z.ptr, val_z.ptr, 1) != 0) return error.Environment;
        }
        try evalList(a, state, fs.body);
        last_status = state.status;
        if (state.exiting or state.returning or state.status == 130) return;
        if (state.break_levels > 0) {
            state.break_levels -= 1;
            break;
        }
        if (state.continue_levels > 0) {
            state.continue_levels -= 1;
            if (state.continue_levels > 0) break;
            continue;
        }
    }
    state.status = last_status;
}

fn evalCaseBody(a: Allocator, state: *State, cs: script.CaseStmt) anyerror!void {
    const ctx = makeLookupCtx(state);
    const target = try vars.expandWord(a, cs.word, ctx);
    for (cs.arms) |arm| {
        for (arm.patterns) |raw_pat| {
            const pat = try vars.expandPattern(a, raw_pat, ctx);
            if (glob.matchPattern(pat.atoms, target.bytes)) {
                try evalList(a, state, arm.body);
                return;
            }
        }
    }
    state.status = 0;
}

fn evalBraceBody(a: Allocator, state: *State, bg: script.BraceGroup) anyerror!void {
    try evalList(a, state, bg.body);
}

fn evalNode(a: Allocator, state: *State, node: script.Node) anyerror!void {
    switch (node) {
        .simple => |s| {
            var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
            defer scratch.deinit();
            var cwd_buf: [4096]u8 = undefined;
            const cwd = currentDir(&cwd_buf);
            const prepared = try prepareSimple(scratch.allocator(), state, s, cwd);
            const slice = [_]PreparedCommand{prepared};
            state.status = try runPreparedSimplePipeline(scratch.allocator(), state, &slice);
            if (prepared.args.len > 0) {
                emitReceipt(scratch.allocator(), state, cwd, prepared.args, .{
                    .decision = .allow,
                    .reason = .allowed,
                }, state.status);
            }
        },
        .if_stmt => |ifs| try withCompoundRedirects(a, state, ifs.redirects, evalIfBody, ifs),
        .while_stmt => |lp| try withCompoundRedirects(a, state, lp.redirects, evalLoopBody, lp),
        .for_stmt => |fs| try withCompoundRedirects(a, state, fs.redirects, evalForBody, fs),
        .case_stmt => |cs| try withCompoundRedirects(a, state, cs.redirects, evalCaseBody, cs),
        .brace_group => |bg| try withCompoundRedirects(a, state, bg.redirects, evalBraceBody, bg),
        .func_def => |fd| {
            const fa = state.func_arena.allocator();
            const key = try fa.dupe(u8, fd.name);
            const cloned = try fa.create(script.Node);
            cloned.* = try cloneNode(fa, fd.body.*);
            try state.functions.put(state.store.allocator, key, cloned);
            state.status = 0;
        },
    }
}

fn allSimple(stages: []const script.Node) bool {
    for (stages) |st| if (st != .simple) return false;
    return true;
}

fn evalPipeline(a: Allocator, state: *State, pl: script.Pipeline) anyerror!void {
    if (pl.stages.len == 1) {
        try evalNode(a, state, pl.stages[0]);
    } else if (allSimple(pl.stages)) {
        // Preflight-expand & policy-check every simple stage BEFORE forking stage 0.
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        var cwd_buf: [4096]u8 = undefined;
        const cwd = currentDir(&cwd_buf);
        var commands: [script.max_stages]PreparedCommand = undefined;
        for (pl.stages, 0..) |st, i| {
            commands[i] = try prepareSimple(scratch.allocator(), state, st.simple, cwd);
        }
        const slice = commands[0..pl.stages.len];
        state.status = try runPreparedSimplePipeline(scratch.allocator(), state, slice);
        for (slice) |cmd| {
            if (cmd.args.len > 0) {
                emitReceipt(scratch.allocator(), state, cwd, cmd.args, .{
                    .decision = .allow,
                    .reason = .allowed,
                }, state.status);
            }
        }
    } else {
        // General pipeline containing one or more compound stages.
        var pids: [script.max_stages]c.pid_t = undefined;
        var launched: usize = 0;
        var input: c_int = -1;
        errdefer {
            if (input >= 0) _ = c.close(input);
            for (pids[0..launched]) |pid| _ = c.kill(pid, c.SIGKILL);
            for (pids[0..launched]) |pid| _ = wait(pid);
        }
        for (pl.stages, 0..) |stage, i| {
            var fds: [2]c_int = .{ -1, -1 };
            if (i + 1 < pl.stages.len) try host.pipe(&fds);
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
                evalNode(a, state, stage) catch |err| {
                    write(2, "izhyll: ");
                    write(2, @errorName(err));
                    write(2, "\n");
                    c._exit(switch (err) {
                        error.RemovalOrTruncationDenied, error.PlanNotAllowed, error.PolicyDenied, error.RedirectDenied => 126,
                        else => 2,
                    });
                };
                c._exit(state.status);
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
        state.status = result;
    }

    if (pl.negated) {
        state.status = if (state.status == 0) 1 else 0;
    }
}

fn evalAndOr(a: Allocator, state: *State, ao: script.AndOr) anyerror!void {
    try evalPipeline(a, state, ao.first);
    if (state.shouldStop()) return;
    for (ao.rest) |cp| {
        const should_run = switch (cp.op) {
            .and_if => state.status == 0,
            .or_if => state.status != 0,
        };
        if (!should_run) continue;
        try evalPipeline(a, state, cp.pipeline);
        if (state.shouldStop()) return;
    }
}

fn evalList(a: Allocator, state: *State, list: script.List) anyerror!void {
    for (list) |ao| {
        try evalAndOr(a, state, ao);
        if (state.shouldStop()) return;
    }
}

pub fn evaluate(a: Allocator, state: *State, input: []const u8) anyerror!void {
    const list = try script.parse(a, input);
    try evalList(a, state, list);
}
