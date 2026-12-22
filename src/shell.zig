const std = @import("std");
const host = @import("linux.zig");
const c = host.c;
const engine = @import("execute.zig");
const contracts = @import("contracts.zig");
const policy = @import("policy.zig");
const sandbox = @import("sandbox.zig");
const agent = @import("agent.zig");
const profile = @import("profile.zig");
const completion = @import("completion.zig");
const eql = std.mem.eql;
const max_input = 256 * 1024;

const usage =
    \\Usage: izhyll [OPTIONS] [-i | -c TEXT | --agent | SCRIPT]
    \\       izhyll --lex TEXT | --preview-argv COMMAND [ARG ...] | --verify-receipts PATH
    \\
    \\Security modes (Linux Landlock ABI 3+ + Provenance Policy):
    \\  (default) / --readonly     Read-only Landlock everywhere; zero writes or deletions.
    \\  -w / --workspace DIR       Allow writes/redirects inside DIR; kernel blocks ALL deletions.
    \\  -W / --workspace-dev DIR   Allow dev work inside DIR; outside DIR stays read-only at kernel level,
    \\                             and unquoted/empty/outside-scope deletions are still denied.
    \\  --allow-write DIR          Add an extra writable root (repeatable).
    \\  --codex | --agy | --claude Preset: workspace_dev (.) + --safe-delete + minimal agent state dirs.
    \\  --safe-delete              Route approved `rm` targets inside workspace_dev to bounded safe-trash;
    \\                             deny `find -delete`, `xargs rm` and similar forms it cannot route.
    \\  --allow-home-workspace     Permit workspace_dev on $HOME or a parent of it (refused by default).
    \\  --profile PATH             Load declarative `.izhyll.json` workspace policy (never weakens CLI mode).
    \\  --receipts PATH            Append SHA-256 hash-chained JSONL execution receipts (O_CLOEXEC).
    \\  --agent                    Run structured JSONL v1 agent protocol over stdin/stdout inside Landlock.
    \\
    \\A terminal starts an interactive session. Piped input is read as a script.
    \\Type `help` or `workspace` inside IZhyll for the supported subset and active policy.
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
    if (err == error.HomeAsWorkspace) host.write(2, "izhyll: refusing workspace_dev on $HOME or a parent of it. " ++
        "cd into a project (or pass its directory); --allow-home-workspace overrides.\n");
    if (err == error.ProfileEscapesWorkspace) host.write(2, "izhyll: a profile can only name paths inside the workspace; " ++
        "pass --allow-write or --receipts yourself for anything else.\n");
    if (err == error.NotAReceiptJournal) host.write(2, "izhyll: refusing to append receipts: the file exists and does not end in a valid entry.\n");
    return switch (err) {
        error.RemovalOrTruncationDenied, error.PlanNotAllowed, error.PolicyDenied, error.RedirectDenied => 126,
        error.LandlockAbi3Required, error.LandlockCreate, error.LandlockAddRule, error.LandlockRestrict, error.InvalidRootPath, error.EmptyWriteRoots, error.HomeAsWorkspace, error.ProfileEscapesWorkspace, error.NotAReceiptJournal => 125,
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
    const term = host.env("TERM") orelse "dumb";
    const no_color = host.env("NO_COLOR") orelse "";
    const color = no_color.len == 0 and !std.mem.eql(u8, term, "dumb");
    var out = std.Io.Writer.fixed(buf);
    writePrompt(&out, label, prefix, dir, status, color) catch return "IZhyll > ";
    return out.buffered()[0 .. out.end - 1 :0];
}

/// `label [dir] !status > ` plus a final NUL. Readline needs \x01 and \x02 around
/// escapes to know they take no columns.
fn writePrompt(out: *std.Io.Writer, label: []const u8, prefix: []const u8, dir: []const u8, status: u8, color: bool) !void {
    const reset = if (color) "\x01\x1b[0m\x02" else "";
    try writePlain(out, label);
    try out.writeAll(" [");
    if (color) try out.writeAll("\x01\x1b[36m\x02");
    try out.writeAll(prefix);
    try writePlain(out, dir);
    try out.writeAll(reset);
    try out.writeAll("]");
    if (status != 0) {
        try out.writeAll(" ");
        if (color) try out.writeAll("\x01\x1b[1;31m\x02");
        try out.print("!{d}", .{status});
        try out.writeAll(reset);
    }
    try out.writeAll(" > ");
    try out.writeByte(0);
}

/// Neither filenames nor a custom prompt may inject terminal escapes.
fn writePlain(out: *std.Io.Writer, text: []const u8) !void {
    for (text) |ch| try out.writeByte(if (ch < 32 or ch == 127) '?' else ch);
}

test "prompt colors are optional and names cannot inject escapes" {
    var buf: [256]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    try writePrompt(&out, "IZhyll", "~", "/a\x1b[31m\x01", 2, false);
    try std.testing.expectEqualStrings("IZhyll [~/a?[31m?] !2 > \x00", out.buffered());
    out = std.Io.Writer.fixed(&buf);
    try writePrompt(&out, "I\x1b", "~", "/a", 0, true);
    try std.testing.expectEqualStrings("I? [\x01\x1b[36m\x02~/a\x01\x1b[0m\x02] > \x00", out.buffered());
}

fn interactive(state: *engine.State, history_fd: ?i32) u8 {
    _ = c.setlocale(c.LC_CTYPE, "");
    _ = c.signal(c.SIGINT, interrupt);
    _ = c.signal(c.SIGQUIT, c.SIG_IGN);
    _ = c.signal(c.SIGTSTP, c.SIG_IGN);
    c.rl_catch_signals = 0;
    c.rl_event_hook = pollInterrupt;
    c.using_history();
    c.stifle_history(2000);
    const hist_alloc = std.heap.page_allocator;
    var hist_store = completion.HistoryStore.init(completion.default_max_entries);
    defer hist_store.deinit(hist_alloc);
    const hist_path: ?[]u8 = if (host.env("HOME")) |home|
        completion.defaultHistoryPath(hist_alloc, home) catch null
    else
        null;
    defer if (hist_path) |p| hist_alloc.free(p);
    if (hist_path) |p| {
        _ = hist_store.loadFromFile(hist_alloc, p) catch 0;
        for (hist_store.entries.items) |entry| {
            if (hist_alloc.dupeZ(u8, entry)) |z| {
                defer hist_alloc.free(z);
                c.add_history(z.ptr);
            } else |_| {}
        }
    }
    state.interactive = true;
    host.write(2, "IZhyll  |  Landlock:");
    host.write(2, @tagName(state.scope.mode));
    host.write(2, "  |  help · workspace · exit\n");
    while (!state.exiting) {
        var poll_arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        engine.pollAndPrintJobs(poll_arena.allocator(), state);
        poll_arena.deinit();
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
        if (line[0] != ' ') {
            if (completion.sanitizeHistoryLine(hist_alloc, line)) |sanitized| {
                defer hist_alloc.free(sanitized);
                if (hist_alloc.dupeZ(u8, sanitized)) |z| {
                    defer hist_alloc.free(z);
                    c.add_history(z.ptr);
                } else |_| {}
            } else |_| {}
            const recorded = hist_store.record(hist_alloc, line, null) catch false;
            if (recorded) if (history_fd) |fd| {
                completion.appendHistoryLine(hist_alloc, fd, hist_store.entries.items[hist_store.entries.items.len - 1]) catch {};
            };
        }
        var arena = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena.deinit();
        engine.evaluate(arena.allocator(), state, line) catch |err| {
            state.status = report(err);
        };
        if (state.status == 130) host.write(2, "\n");
    }
    return state.status;
}

fn openHistory(a: std.mem.Allocator) ?i32 {
    const home = host.env("HOME") orelse return null;
    const path = completion.defaultHistoryPath(a, home) catch return null;
    return completion.openHistoryForAppend(a, path) catch {
        host.write(2, "izhyll: warning: cannot open ");
        host.write(2, path);
        host.write(2, "; this session's history will not be saved\n");
        return null;
    };
}

fn script(a: std.mem.Allocator, path: ?[:0]const u8) ![]const u8 {
    const fd = if (path) |p| try host.openScript(p.ptr) else 0;
    defer if (path != null) {
        _ = c.close(fd);
    };
    const data = try a.alloc(u8, max_input + 1);
    var used: usize = 0;
    while (used < data.len) {
        const n = std.c.read(fd, data.ptr + used, data.len - used);
        if (n < 0) {
            if (c.__errno_location().* == c.EINTR) continue;
            return error.CannotReadScript;
        }
        if (n == 0) return data[0..used];
        used += @intCast(n);
    }
    return error.InputTooLong;
}

fn canonicalRoot(a: std.mem.Allocator, raw: []const u8) ![:0]const u8 {
    var cwd_buf: [4096]u8 = undefined;
    const cwd_ptr: [*:0]const u8 = @ptrCast(std.c.getcwd(&cwd_buf, cwd_buf.len) orelse return error.WorkingDirectory);
    const cwd = std.mem.span(cwd_ptr);
    const norm = try policy.normalizePath(a, cwd, raw);
    const norm_z = try a.dupeZ(u8, norm);
    // Prefer kernel realpath when the directory already exists so symlinks match Landlock.
    if (try host.realpathAlloc(a, norm_z)) |resolved| {
        return resolved;
    }
    return norm_z;
}

/// A profile may come from a cloned repository: only the CLI can grant paths elsewhere.
fn requireInsideRoots(path: []const u8, ws_base: []const u8, cli_roots: []const []const u8) !void {
    if (policy.isWithinRoot(path, ws_base)) return;
    for (cli_roots) |r| if (policy.isWithinRoot(path, r)) return;
    host.write(2, "izhyll: profile path outside the workspace: ");
    host.write(2, path);
    host.write(2, "\n");
    return error.ProfileEscapesWorkspace;
}

/// The journal may not exist yet, so resolve symlinks in its directory only;
/// the file itself is opened with O_NOFOLLOW.
fn profileReceiptPath(a: std.mem.Allocator, ws_base: []const u8, raw: []const u8) ![:0]const u8 {
    const norm = policy.normalizePath(a, ws_base, raw) catch return error.ProfileEscapesWorkspace;
    const dir = std.fs.path.dirname(norm) orelse return error.ProfileEscapesWorkspace;
    const real_dir = (try host.realpathAlloc(a, try a.dupeZ(u8, dir))) orelse return error.CannotOpenReceiptFile;
    return std.fmt.allocPrintSentinel(a, "{s}/{s}", .{ std.mem.trimEnd(u8, real_dir, "/"), std.fs.path.basename(norm) }, 0);
}

fn session(a: std.mem.Allocator, args: []const [:0]const u8) !u8 {
    var mode: contracts.SecurityMode = .readonly;
    var cli_mode_explicit = false;
    var safe_delete = false;
    var allow_home = false;
    var profile_path: ?[:0]const u8 = null;
    var raw_roots: std.ArrayList([]const u8) = .empty;
    var receipt_path: ?[:0]const u8 = null;
    var receipt_from_profile = false;
    var force = false;
    var agent_mode = false;
    var command_text: ?[:0]const u8 = null;
    var script_path: ?[:0]const u8 = null;
    var positional: std.ArrayList([]const u8) = .empty;

    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (eql(u8, arg, "--help") or eql(u8, arg, "-h")) {
            host.write(1, usage);
            return 0;
        }
        if (eql(u8, arg, "--version")) {
            host.write(1, "IZhyll 1.0.0 (Linux, Landlock ABI 3+, Provenance Policy, Shell + Console)\n");
            return 0;
        }
        if (eql(u8, arg, "--agent")) {
            agent_mode = true;
            continue;
        }
        if (eql(u8, arg, "--codex") or eql(u8, arg, "--agy") or eql(u8, arg, "--claude")) {
            mode = .workspace_dev;
            cli_mode_explicit = true;
            safe_delete = true;
            try raw_roots.append(a, ".");
            if (host.env("HOME")) |home| {
                const sub_paths: []const []const u8 = if (eql(u8, arg, "--codex"))
                    &.{"/.codex"}
                else if (eql(u8, arg, "--agy"))
                    &.{ "/.gemini/antigravity-cli", "/.gemini/state.json" }
                else
                    &.{ "/.claude", "/.claude.json" };
                for (sub_paths) |sub| {
                    const candidate = try std.fmt.allocPrintSentinel(a, "{s}{s}", .{ home, sub }, 0);
                    if (c.access(candidate.ptr, c.F_OK) == 0) {
                        try raw_roots.append(a, candidate);
                    }
                }
            }
            for ([_][:0]const u8{ "/dev/ptmx", "/dev/pts" }) |dev_path| {
                if (c.access(dev_path.ptr, c.F_OK) == 0) {
                    try raw_roots.append(a, dev_path);
                }
            }
            continue;
        }
        if (eql(u8, arg, "--safe-delete")) {
            safe_delete = true;
            continue;
        }
        if (eql(u8, arg, "--allow-home-workspace")) {
            allow_home = true;
            continue;
        }
        if (eql(u8, arg, "--profile")) {
            i += 1;
            if (i >= args.len) return error.BadArguments;
            profile_path = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--profile=")) {
            profile_path = try a.dupeZ(u8, arg["--profile=".len..]);
            continue;
        }
        if (eql(u8, arg, "--readonly")) {
            mode = .readonly;
            cli_mode_explicit = true;
            continue;
        }
        if (eql(u8, arg, "-w")) {
            if (mode == .readonly) mode = .workspace_safe;
            cli_mode_explicit = true;
            try raw_roots.append(a, ".");
            continue;
        }
        if (eql(u8, arg, "-W")) {
            mode = .workspace_dev;
            cli_mode_explicit = true;
            try raw_roots.append(a, ".");
            continue;
        }
        if (eql(u8, arg, "--workspace")) {
            i += 1;
            if (i >= args.len) return error.BadArguments;
            if (mode == .readonly) mode = .workspace_safe;
            cli_mode_explicit = true;
            try raw_roots.append(a, args[i]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--workspace=")) {
            if (mode == .readonly) mode = .workspace_safe;
            cli_mode_explicit = true;
            try raw_roots.append(a, arg["--workspace=".len..]);
            continue;
        }
        if (eql(u8, arg, "--workspace-dev")) {
            i += 1;
            if (i >= args.len) return error.BadArguments;
            mode = .workspace_dev;
            cli_mode_explicit = true;
            try raw_roots.append(a, args[i]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--workspace-dev=")) {
            mode = .workspace_dev;
            cli_mode_explicit = true;
            try raw_roots.append(a, arg["--workspace-dev=".len..]);
            continue;
        }
        if (eql(u8, arg, "--allow-write")) {
            i += 1;
            if (i >= args.len) return error.BadArguments;
            if (mode == .readonly) mode = .workspace_safe;
            try raw_roots.append(a, args[i]);
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--allow-write=")) {
            if (mode == .readonly) mode = .workspace_safe;
            try raw_roots.append(a, arg["--allow-write=".len..]);
            continue;
        }
        if (eql(u8, arg, "--receipts")) {
            i += 1;
            if (i >= args.len) return error.BadArguments;
            receipt_path = args[i];
            continue;
        }
        if (std.mem.startsWith(u8, arg, "--receipts=")) {
            receipt_path = try a.dupeZ(u8, arg["--receipts=".len..]);
            continue;
        }
        if (eql(u8, arg, "-i")) {
            force = true;
            continue;
        }
        if (eql(u8, arg, "-c")) {
            i += 1;
            if (i >= args.len) return error.BadArguments;
            command_text = args[i];
            // Remaining args after `-c TEXT` become `$0`, `$1`, ...
            if (i + 1 < args.len) {
                for (args[i + 1 ..]) |parg| try positional.append(a, parg);
            }
            break;
        }
        if (std.mem.startsWith(u8, arg, "-")) return error.BadArguments;
        script_path = arg;
        for (args[i + 1 ..]) |parg| try positional.append(a, parg);
        break;
    }

    if (force and (command_text != null or script_path != null or agent_mode)) return error.BadArguments;
    if (agent_mode and (command_text != null or script_path != null)) return error.BadArguments;
    const tty = c.isatty(0) == 1;
    if (force and !tty) return error.TerminalRequired;

    // Load optional declarative `.izhyll.json` profile BEFORE Landlock restriction.
    var loaded_profile: ?profile.Profile = null;
    defer if (loaded_profile) |*p| p.deinit(a);
    if (profile_path) |pp| {
        const raw_json = try script(a, pp);
        const ws_base = try canonicalRoot(a, if (raw_roots.items.len > 0) raw_roots.items[0] else ".");
        const prof = try profile.parseProfile(a, raw_json, ws_base);
        loaded_profile = prof;
        mode = profile.effectiveMode(mode, cli_mode_explicit, prof.mode);
        if (prof.safe_delete) safe_delete = true;
        const cli_roots = try a.alloc([]const u8, raw_roots.items.len);
        for (raw_roots.items, cli_roots) |r, *out| out.* = try canonicalRoot(a, r);
        if (prof.receipts) |pr| {
            if (receipt_path == null) {
                const rp = try profileReceiptPath(a, ws_base, pr);
                try requireInsideRoots(rp, ws_base, cli_roots);
                receipt_path = rp;
                receipt_from_profile = true;
            }
        }
        for (prof.allow_write) |aw| {
            const canon = try canonicalRoot(a, aw);
            try requireInsideRoots(canon, ws_base, cli_roots);
            try raw_roots.append(a, canon);
        }
        if (mode != .readonly and raw_roots.items.len == 0) {
            try raw_roots.append(a, ws_base);
        }
    }

    // Resolve workspace roots & open receipt file BEFORE Landlock restriction.
    var roots_z: std.ArrayList([:0]const u8) = .empty;
    var roots_slice: std.ArrayList([]const u8) = .empty;
    for (raw_roots.items) |r| {
        const canon = try canonicalRoot(a, r);
        try roots_z.append(a, canon);
        try roots_slice.append(a, canon);
    }

    // An agent launched from a desktop icon starts in $HOME: never make that deletable by accident.
    if (mode == .workspace_dev and !allow_home) {
        if (host.env("HOME")) |home| {
            if (home.len > 0) {
                const home_canon = try canonicalRoot(a, home);
                for (roots_slice.items) |r| {
                    if (policy.isWithinRoot(home_canon, r)) return error.HomeAsWorkspace;
                }
            }
        }
    }

    var state = engine.State.init(a);
    defer state.deinit();

    if (receipt_path) |rp| {
        const fd = try host.openReceiptFile(rp.ptr, !receipt_from_profile);
        state.receipt_fd = fd;
        state.receipts.attach(a, fd) catch |err| return if (err == error.InvalidJournalTail) error.NotAReceiptJournal else err;
    }

    var protected: std.ArrayList([]const u8) = .empty;
    try protected.append(a, "/");
    if (loaded_profile) |prof| {
        for (prof.protected_paths) |p| try protected.append(a, p);
    }
    if (host.env("HOME")) |home| {
        const home_is_root = for (roots_slice.items) |r| {
            if (eql(u8, r, home)) break true;
        } else false;
        if (!home_is_root) try protected.append(a, home);
    }

    state.scope = .{
        .mode = mode,
        .write_roots = roots_slice.items,
        .delete_roots = if (mode == .workspace_dev) roots_slice.items else &.{},
        .protected_paths = protected.items,
        .safe_delete = safe_delete and mode == .workspace_dev,
    };

    // Like receipts, history lives outside the workspace: open it before Landlock
    // and append through the descriptor, which executed programs never inherit.
    const is_interactive = !agent_mode and command_text == null and script_path == null and (tty or force);
    const history_fd: ?i32 = if (is_interactive) openHistory(a) else null;

    try host.protect(.{
        .mode = mode,
        .write_roots = roots_z.items,
        .allow_dev_null = true,
    });
    try engine.syncPwd();

    if (agent_mode) {
        var agent_cfg = agent.Config{
            .scope = state.scope,
            .cwd = host.env("PWD") orelse "/",
            .shell_runner = engine.runCommandForAgent,
            .shell_ctx = @ptrCast(&state),
            .trash_runner = engine.runTrashForAgent,
            .receipts = &state.receipts,
            .receipt_fd = if (state.receipt_fd) |fd| @intCast(fd) else null,
        };
        try agent.serveFd(a, &agent_cfg, 0, 1);
        return 0;
    }

    if (command_text) |text| {
        if (text.len > max_input) return error.InputTooLong;
        if (positional.items.len > 0) {
            state.script_name = positional.items[0];
            state.positional = positional.items[1..];
        }
        try engine.evaluate(a, &state, text);
        engine.runExitTrap(a, &state);
        return state.status;
    }
    if (script_path) |sp| {
        state.script_name = sp;
        state.positional = positional.items;
        const input = try script(a, sp);
        try engine.evaluate(a, &state, input);
        engine.runExitTrap(a, &state);
        return state.status;
    }
    if (is_interactive) {
        const rc = interactive(&state, history_fd);
        engine.runExitTrap(a, &state);
        return rc;
    }

    const input = try script(a, null);
    try engine.evaluate(a, &state, input);
    engine.runExitTrap(a, &state);
    return state.status;
}

pub fn start(a: std.mem.Allocator, args: []const [:0]const u8) u8 {
    return session(a, args) catch |err| report(err);
}

test {
    _ = @import("policy.zig");
    _ = @import("vars.zig");
    _ = @import("sandbox.zig");
    _ = @import("receipt.zig");
    _ = @import("glob.zig");
    _ = @import("arith.zig");
    _ = @import("cmdsub.zig");
    _ = @import("test_expr.zig");
    _ = @import("script.zig");
}
