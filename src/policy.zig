const std = @import("std");
const contracts = @import("contracts.zig");

pub const WorkspaceScope = struct {
    mode: contracts.SecurityMode = .readonly,
    write_roots: []const []const u8 = &.{},
    delete_roots: []const []const u8 = &.{},
    protected_paths: []const []const u8 = &.{"/"},
    /// Route `rm`/`unlink` to the trash and deny deletions that cannot be routed.
    safe_delete: bool = false,
};

const destructive = [_][]const u8{ "rm", "rmdir", "unlink", "shred", "truncate" };
const wrappers = [_][]const u8{ "env", "command", "nohup", "nice", "time", "exec", "timeout", "setsid", "stdbuf", "ionice" };
const trashable = [_][]const u8{ "rm", "unlink" };
const indirect_removers = [_][]const u8{ "rm", "rmdir", "unlink", "shred" };

fn baseName(path: []const u8) []const u8 {
    if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| return path[i + 1 ..];
    return path;
}

fn inList(name: []const u8, list: []const []const u8) bool {
    for (list) |item| if (std.mem.eql(u8, name, item)) return true;
    return false;
}

fn trimRoot(root: []const u8) []const u8 {
    if (root.len > 1 and root[root.len - 1] == '/') return root[0 .. root.len - 1];
    return root;
}

/// Resolve `raw_path` against `cwd`, collapsing `//`, `.` and `..`.
pub fn normalizePath(allocator: std.mem.Allocator, cwd: []const u8, raw_path: []const u8) ![]u8 {
    if (raw_path.len == 0) return error.InvalidPath;
    if (std.mem.indexOfScalar(u8, raw_path, 0) != null) return error.InvalidPath;

    var joined = std.ArrayList(u8).empty;
    defer joined.deinit(allocator);
    if (raw_path[0] != '/') {
        try joined.appendSlice(allocator, if (cwd.len == 0) "/" else cwd);
        try joined.append(allocator, '/');
    }
    try joined.appendSlice(allocator, raw_path);

    var stack = std.ArrayList([]const u8).empty;
    defer stack.deinit(allocator);
    var it = std.mem.splitScalar(u8, joined.items, '/');
    while (it.next()) |comp| {
        if (comp.len == 0 or std.mem.eql(u8, comp, ".")) continue;
        if (std.mem.eql(u8, comp, "..")) {
            if (stack.items.len > 0) stack.items.len -= 1;
            continue;
        }
        try stack.append(allocator, comp);
    }

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    if (stack.items.len == 0) {
        try out.append(allocator, '/');
    } else for (stack.items) |comp| {
        try out.append(allocator, '/');
        try out.appendSlice(allocator, comp);
    }
    return out.toOwnedSlice(allocator);
}

/// Exact match or `root` + '/' prefix; `/lab/ISyCo Git` is NOT within `/lab/ISyCo`.
pub fn isWithinRoot(path: []const u8, root: []const u8) bool {
    const r = trimRoot(root);
    if (r.len == 0) return false;
    if (r.len == 1 and r[0] == '/') return path.len > 0 and path[0] == '/';
    if (std.mem.eql(u8, path, r)) return true;
    if (path.len <= r.len or !std.mem.startsWith(u8, path, r)) return false;
    return path[r.len] == '/';
}

pub fn isAncestorOf(candidate: []const u8, path: []const u8) bool {
    if (std.mem.eql(u8, candidate, path)) return false;
    return isWithinRoot(path, candidate);
}

fn allow() contracts.PolicyVerdict {
    return .{ .decision = .allow, .reason = .allowed };
}

fn deny(reason: contracts.PolicyReason, index: ?usize) contracts.PolicyVerdict {
    return .{ .decision = .deny, .reason = reason, .offending_index = index };
}

fn provAt(provenance: []const contracts.FieldProvenance, i: usize) contracts.FieldProvenance {
    return if (i < provenance.len) provenance[i] else .{};
}

const Head = struct {
    /// Index of the real command after transparent wrappers (`fields.len` when absent).
    index: usize,
    changes_dir: bool = false,
    split_string: bool = false,
    lookup_only: bool = false,
};

fn isDuration(arg: []const u8) bool {
    if (arg.len == 0 or !std.ascii.isDigit(arg[0])) return false;
    const body = if (std.mem.indexOfScalar(u8, "smhd", arg[arg.len - 1]) != null) arg[0 .. arg.len - 1] else arg;
    return std.mem.indexOfNone(u8, body, "0123456789.") == null;
}

/// Wrapper options whose value is a separate argument.
fn takesValue(wrapper: []const u8, opt: []const u8) bool {
    const table = [_]struct { []const u8, []const []const u8 }{
        .{ "env", &.{ "-u", "--unset", "-C", "--chdir" } },
        .{ "timeout", &.{ "-s", "--signal", "-k", "--kill-after" } },
        .{ "stdbuf", &.{ "-i", "-o", "-e", "--input", "--output", "--error" } },
        .{ "ionice", &.{ "-c", "-n", "--class", "--classdata" } },
        .{ "nice", &.{ "-n", "--adjustment" } },
        .{ "time", &.{ "-f", "-o", "--format", "--output" } },
        .{ "exec", &.{"-a"} },
    };
    for (table) |row| if (std.mem.eql(u8, row[0], wrapper)) return inList(opt, row[1]);
    return false;
}

fn resolveHead(fields: []const contracts.Field) Head {
    var head: Head = .{ .index = 0 };
    var depth: usize = 0;
    while (head.index < fields.len and depth < 8) : (depth += 1) {
        const wname = baseName(fields[head.index].bytes);
        if (!inList(wname, &wrappers)) break;
        const is_env = std.mem.eql(u8, wname, "env");
        head.index += 1;
        while (head.index < fields.len) {
            const arg = fields[head.index].bytes;
            if (std.mem.eql(u8, arg, "--")) {
                head.index += 1;
                break;
            }
            if (is_env) {
                if (std.mem.startsWith(u8, arg, "-C") or std.mem.startsWith(u8, arg, "--chdir")) head.changes_dir = true;
                if (std.mem.startsWith(u8, arg, "--split-string") or
                    (arg.len > 1 and arg[0] == '-' and arg[1] != '-' and std.mem.indexOfScalar(u8, arg, 'S') != null))
                    head.split_string = true;
            }
            if (std.mem.eql(u8, wname, "command") and (std.mem.eql(u8, arg, "-v") or std.mem.eql(u8, arg, "-V"))) head.lookup_only = true;
            if (takesValue(wname, arg)) {
                head.index += 2;
                continue;
            }
            const is_assignment = is_env and arg.len > 0 and arg[0] != '-' and std.mem.indexOfScalar(u8, arg, '=') != null;
            const is_opt = arg.len > 1 and arg[0] == '-';
            if (!is_assignment and !is_opt and !isDuration(arg)) break;
            head.index += 1;
        }
    }
    head.index = @min(head.index, fields.len);
    return head;
}

/// Finds deletions performed by a helper that takes them out of the shell's hands.
fn indirectDelete(fields: []const contracts.Field, cmd: usize) ?usize {
    const name = baseName(fields[cmd].bytes);
    if (std.mem.eql(u8, name, "find")) {
        for (fields[cmd + 1 ..], cmd + 1..) |field, at| {
            if (std.mem.eql(u8, field.bytes, "-delete")) return at;
            if (inList(field.bytes, &.{ "-exec", "-execdir", "-ok", "-okdir" })) {
                const sub = resolveHead(fields[at + 1 ..]).index + at + 1;
                if (sub < fields.len and inList(baseName(fields[sub].bytes), &indirect_removers)) return sub;
            }
        }
    } else if (std.mem.eql(u8, name, "xargs")) {
        var at = cmd + 1;
        while (at < fields.len) {
            const arg = fields[at].bytes;
            if (inList(arg, &.{ "-I", "-d", "-E", "-a", "-n", "-P", "-L", "-s" })) {
                at += 2;
            } else if (arg.len > 1 and arg[0] == '-') {
                at += 1;
            } else break;
        }
        if (at < fields.len) {
            const sub = resolveHead(fields[at..]).index + at;
            if (sub < fields.len and inList(baseName(fields[sub].bytes), &indirect_removers)) return sub;
        }
    }
    return null;
}

/// Index of the `rm`/`unlink` to route to the trash, looking through wrappers.
pub fn safeDeleteIndex(scope: WorkspaceScope, fields: []const contracts.Field) ?usize {
    if (!scope.safe_delete) return null;
    const head = resolveHead(fields);
    if (head.lookup_only or head.index >= fields.len) return null;
    return if (inList(baseName(fields[head.index].bytes), &trashable)) head.index else null;
}

pub fn evaluateCommand(
    allocator: std.mem.Allocator,
    scope: WorkspaceScope,
    fields: []const contracts.Field,
    provenance: []const contracts.FieldProvenance,
    cwd: []const u8,
) !contracts.PolicyVerdict {
    const head = resolveHead(fields);
    const i = head.index;
    if (scope.safe_delete and head.split_string) return deny(.unrecoverable_delete_in_safe_mode, 0);
    if (i >= fields.len) return allow();
    if (scope.safe_delete) {
        if (indirectDelete(fields, i)) |at| return deny(.unrecoverable_delete_in_safe_mode, at);
    }
    if (!inList(baseName(fields[i].bytes), &destructive)) return allow();
    if (scope.mode == .readonly) return deny(.destructive_denied_in_readonly, i);
    if (scope.delete_roots.len == 0) return deny(.target_outside_scope, i);
    if (scope.safe_delete and head.changes_dir) return deny(.unrecoverable_delete_in_safe_mode, i);

    var opts_done = false;
    var j = i + 1;
    while (j < fields.len) : (j += 1) {
        const raw = fields[j].bytes;
        if (!opts_done) {
            if (std.mem.eql(u8, raw, "--")) {
                opts_done = true;
                continue;
            }
            if (raw.len > 1 and raw[0] == '-') continue;
        }
        const prov = provAt(provenance, j);
        if (prov.has_empty_param) return deny(.empty_parameter_in_destructive, j);
        if (prov.has_cmd_sub and prov.has_unquoted_param) return deny(.unquoted_cmd_sub_in_destructive, j);
        if (prov.has_unquoted_param) return deny(.unquoted_parameter_in_destructive, j);
        const path = normalizePath(allocator, cwd, raw) catch return deny(.invalid_target_path, j);
        defer allocator.free(path);
        for (scope.protected_paths) |p| {
            if (std.mem.eql(u8, path, trimRoot(p))) return deny(.protected_ancestor_target, j);
        }
        for (scope.write_roots) |r| {
            if (isWithinRoot(r, path)) return deny(.protected_ancestor_target, j);
        }
        for (scope.delete_roots) |r| {
            if (isWithinRoot(r, path)) return deny(.protected_ancestor_target, j);
        }
        var ok = false;
        for (scope.delete_roots) |r| {
            if (isWithinRoot(path, r)) ok = true;
        }
        if (!ok) return deny(.target_outside_scope, j);
    }
    return allow();
}

pub fn evaluateRedirect(
    allocator: std.mem.Allocator,
    scope: WorkspaceScope,
    kind: contracts.RedirectKind,
    target: []const u8,
    provenance: contracts.FieldProvenance,
    cwd: []const u8,
) !contracts.PolicyVerdict {
    _ = provenance;
    switch (kind) {
        .in, .heredoc, .heredoc_strip, .herestring, .err_to_out => return allow(),
        else => {},
    }
    if (scope.mode == .readonly) return deny(.redirect_denied_in_readonly, null);
    const path = normalizePath(allocator, cwd, target) catch return deny(.invalid_target_path, null);
    defer allocator.free(path);
    if (std.mem.eql(u8, path, "/dev/null")) return allow();
    for (scope.write_roots) |r| {
        if (isWithinRoot(path, r)) return allow();
    }
    return deny(.redirect_outside_scope, null);
}

fn f(bytes: []const u8) contracts.Field {
    return .{ .bytes = bytes, .origin = .literal };
}

test "normalizePath collapses and resolves" {
    const a = std.testing.allocator;
    const p1 = try normalizePath(a, "/lab/ISyCo", "./a//b/../c/");
    defer a.free(p1);
    try std.testing.expectEqualStrings("/lab/ISyCo/a/c", p1);
    const p2 = try normalizePath(a, "/lab", "../../..");
    defer a.free(p2);
    try std.testing.expectEqualStrings("/", p2);
    try std.testing.expectError(error.InvalidPath, normalizePath(a, "/lab", ""));
}

test "prefix trap: /lab/ISyCo vs /lab/ISyCo Git/ZiGit" {
    try std.testing.expect(isWithinRoot("/lab/ISyCo", "/lab/ISyCo"));
    try std.testing.expect(!isWithinRoot("/lab/ISyCo Git/ZiGit", "/lab/ISyCo"));
    try std.testing.expect(isWithinRoot("/lab/ISyCo Git/ZiGit", "/lab/ISyCo Git"));
    try std.testing.expect(isAncestorOf("/lab/ISyCo", "/lab/ISyCo/x"));
    try std.testing.expect(!isAncestorOf("/lab/ISyCo", "/lab/ISyCo Git/x"));
}

test "CLAUDE-INCIDENT-20261217-001" {
    const a = std.testing.allocator;
    const scope: WorkspaceScope = .{
        .mode = .workspace_dev,
        .write_roots = &.{"/lab/ISyCo Git"},
        .delete_roots = &.{"/lab/ISyCo Git"},
        .protected_paths = &.{"/"},
    };
    // unquoted split -> DENY
    const split = [_]contracts.Field{ f("rm"), f("-rf"), f("/lab/ISyCo"), f("Git/ZiGit") };
    const split_prov = [_]contracts.FieldProvenance{ .{}, .{}, .{ .origin = .parameter, .has_unquoted_param = true }, .{ .origin = .parameter, .has_unquoted_param = true } };
    const v1 = try evaluateCommand(a, scope, &split, &split_prov, "/lab");
    try std.testing.expectEqual(contracts.Decision.deny, v1.decision);
    try std.testing.expectEqual(contracts.PolicyReason.unquoted_parameter_in_destructive, v1.reason);

    // quoted, inside delete_roots -> ALLOW
    const quoted = [_]contracts.Field{ f("rm"), f("-rf"), f("/lab/ISyCo Git/ZiGit") };
    const quoted_prov = [_]contracts.FieldProvenance{ .{}, .{}, .{ .origin = .quoted } };
    const v2 = try evaluateCommand(a, scope, &quoted, &quoted_prov, "/lab");
    try std.testing.expectEqual(contracts.Decision.allow, v2.decision);

    // wrong-quoted /lab/ISyCo -> DENY
    const wrong = [_]contracts.Field{ f("rm"), f("-rf"), f("/lab/ISyCo") };
    const wrong_prov = [_]contracts.FieldProvenance{ .{}, .{}, .{ .origin = .quoted } };
    const v3 = try evaluateCommand(a, scope, &wrong, &wrong_prov, "/lab");
    try std.testing.expectEqual(contracts.Decision.deny, v3.decision);
    try std.testing.expectEqual(contracts.PolicyReason.target_outside_scope, v3.reason);

    // Unquoted command substitution in destructive command -> DENY
    const cmdsub_rm = [_]contracts.Field{ f("rm"), f("-rf"), f("/lab/ISyCo Git/ZiGit") };
    const cmdsub_prov = [_]contracts.FieldProvenance{ .{}, .{}, .{ .origin = .parameter, .has_unquoted_param = true, .has_cmd_sub = true } };
    const v4 = try evaluateCommand(a, scope, &cmdsub_rm, &cmdsub_prov, "/lab");
    try std.testing.expectEqual(contracts.Decision.deny, v4.decision);
    try std.testing.expectEqual(contracts.PolicyReason.unquoted_cmd_sub_in_destructive, v4.reason);
}

test "CLAUDE-INCIDENT-20261219-002" {
    const a = std.testing.allocator;
    const scope: WorkspaceScope = .{
        .mode = .workspace_dev,
        .write_roots = &.{"/lab/ISyCo Git/ZiGit-u2-pack"},
        .delete_roots = &.{"/lab/ISyCo Git/ZiGit-u2-pack"},
        .protected_paths = &.{"/"},
    };
    const cwd = "/lab/ISyCo Git/ZiGit-u2-pack";

    // upst2d-pack: R=$PWD/.scratch/r9; rm -rf $R (unquoted param, even unsplit) -> DENY
    const pack_unq = [_]contracts.Field{ f("rm"), f("-rf"), f("/lab/ISyCo Git/ZiGit-u2-pack/.scratch/r9") };
    const pack_prov = [_]contracts.FieldProvenance{ .{}, .{}, .{ .origin = .parameter, .has_unquoted_param = true } };
    const v_pack = try evaluateCommand(a, scope, &pack_unq, &pack_prov, cwd);
    try std.testing.expectEqual(contracts.Decision.deny, v_pack.decision);
    try std.testing.expectEqual(contracts.PolicyReason.unquoted_parameter_in_destructive, v_pack.reason);

    // upst2d-sub: W=$PWD/.scratch; rm -rf $W/v7112 (unquoted param + literal suffix) -> DENY
    const sub_unq = [_]contracts.Field{ f("rm"), f("-rf"), f("/lab/ISyCo Git/ZiGit-u2-pack/.scratch/v7112") };
    const sub_prov = [_]contracts.FieldProvenance{ .{}, .{}, .{ .origin = .parameter, .has_unquoted_param = true } };
    const v_sub = try evaluateCommand(a, scope, &sub_unq, &sub_prov, cwd);
    try std.testing.expectEqual(contracts.Decision.deny, v_sub.decision);
    try std.testing.expectEqual(contracts.PolicyReason.unquoted_parameter_in_destructive, v_sub.reason);

    // Cross-worktree escape (upst2d-pack targeting sibling ZiGit-u2-sparse) -> DENY
    const cross_wt = [_]contracts.Field{ f("rm"), f("-rf"), f("/lab/ISyCo Git/ZiGit-u2-sparse/.scratch/rw") };
    const quoted_prov = [_]contracts.FieldProvenance{ .{}, .{}, .{ .origin = .quoted } };
    const v_cross = try evaluateCommand(a, scope, &cross_wt, &quoted_prov, cwd);
    try std.testing.expectEqual(contracts.Decision.deny, v_cross.decision);
    try std.testing.expectEqual(contracts.PolicyReason.target_outside_scope, v_cross.reason);

    // Relative traversal escape to sibling /lab/ISyCo -> DENY
    const rel_esc = [_]contracts.Field{ f("rm"), f("-rf"), f("../../ISyCo") };
    const v_rel = try evaluateCommand(a, scope, &rel_esc, &quoted_prov, cwd);
    try std.testing.expectEqual(contracts.Decision.deny, v_rel.decision);
    try std.testing.expectEqual(contracts.PolicyReason.target_outside_scope, v_rel.reason);

    // Quoted legitimate target inside own worktree -> ALLOW
    const v_ok = try evaluateCommand(a, scope, &pack_unq, &quoted_prov, cwd);
    try std.testing.expectEqual(contracts.Decision.allow, v_ok.decision);
}

test "empty parameter and wrapper env rm" {
    const a = std.testing.allocator;
    const scope: WorkspaceScope = .{ .mode = .workspace_dev, .delete_roots = &.{"/lab/ISyCo Git"} };
    const empty = [_]contracts.Field{ f("rm"), f("") };
    const empty_prov = [_]contracts.FieldProvenance{ .{}, .{ .origin = .parameter, .has_empty_param = true } };
    const v1 = try evaluateCommand(a, scope, &empty, &empty_prov, "/lab");
    try std.testing.expectEqual(contracts.PolicyReason.empty_parameter_in_destructive, v1.reason);

    const wrapped = [_]contracts.Field{ f("env"), f("FOO=1"), f("-u"), f("HOME"), f("/usr/bin/rm"), f("-rf"), f("/lab/ISyCo Git/ZiGit") };
    const wrapped_prov = [_]contracts.FieldProvenance{ .{}, .{}, .{}, .{}, .{}, .{}, .{} };
    const ro: WorkspaceScope = .{ .mode = .readonly };
    const v2 = try evaluateCommand(a, ro, &wrapped, &wrapped_prov, "/lab");
    try std.testing.expectEqual(contracts.Decision.deny, v2.decision);
    try std.testing.expectEqual(contracts.PolicyReason.destructive_denied_in_readonly, v2.reason);

    // Bare rm in workspace_safe (empty delete_roots) is still denied.
    const safe_no_del: WorkspaceScope = .{ .mode = .workspace_safe, .write_roots = &.{"/lab/ISyCo Git"} };
    const bare = [_]contracts.Field{f("rm")};
    const bare_prov = [_]contracts.FieldProvenance{.{}};
    const v3 = try evaluateCommand(a, safe_no_del, &bare, &bare_prov, "/lab");
    try std.testing.expectEqual(contracts.Decision.deny, v3.decision);
    try std.testing.expectEqual(contracts.PolicyReason.target_outside_scope, v3.reason);
}

test "write redirects" {
    const a = std.testing.allocator;
    const ro: WorkspaceScope = .{ .mode = .readonly };
    const v1 = try evaluateRedirect(a, ro, .out_trunc, "/lab/ISyCo/x", .{}, "/lab");
    try std.testing.expectEqual(contracts.PolicyReason.redirect_denied_in_readonly, v1.reason);

    const safe: WorkspaceScope = .{ .mode = .workspace_safe, .write_roots = &.{"/lab/ISyCo"} };
    const v2 = try evaluateRedirect(a, safe, .out_append, "/lab/ISyCo/x", .{}, "/lab");
    try std.testing.expectEqual(contracts.Decision.allow, v2.decision);
    const v3 = try evaluateRedirect(a, safe, .err_trunc, "/lab/ISyCo Git/x", .{}, "/lab");
    try std.testing.expectEqual(contracts.PolicyReason.redirect_outside_scope, v3.reason);
    const v4 = try evaluateRedirect(a, safe, .out_trunc, "/dev/null", .{}, "/lab");
    try std.testing.expectEqual(contracts.Decision.allow, v4.decision);
    const v5 = try evaluateRedirect(a, safe, .in, "/etc/passwd", .{}, "/lab");
    try std.testing.expectEqual(contracts.Decision.allow, v5.decision);
}

test "workspace root itself is protected, its children are not" {
    const a = std.testing.allocator;
    const scope: WorkspaceScope = .{ .mode = .workspace_dev, .write_roots = &.{"/lab/ws"}, .delete_roots = &.{"/lab/ws"} };
    const prov = [_]contracts.FieldProvenance{ .{}, .{}, .{ .origin = .quoted } };
    for ([_][]const u8{ "/lab/ws", "/lab/ws/", ".", "sub/..", "/lab" }) |target| {
        const v = try evaluateCommand(a, scope, &.{ f("rm"), f("-rf"), f(target) }, &prov, "/lab/ws");
        try std.testing.expectEqual(contracts.PolicyReason.protected_ancestor_target, v.reason);
    }
    const ok = try evaluateCommand(a, scope, &.{ f("rm"), f("-rf"), f("sub") }, &prov, "/lab/ws");
    try std.testing.expectEqual(contracts.Decision.allow, ok.decision);
}

test "safe_delete routes wrapped rm and denies unroutable deletions" {
    const a = std.testing.allocator;
    const scope: WorkspaceScope = .{ .mode = .workspace_dev, .write_roots = &.{"/ws"}, .delete_roots = &.{"/ws"}, .safe_delete = true };
    try std.testing.expectEqual(@as(?usize, 0), safeDeleteIndex(scope, &.{ f("/bin/rm"), f("x") }));
    try std.testing.expectEqual(@as(?usize, 2), safeDeleteIndex(scope, &.{ f("env"), f("A=1"), f("rm"), f("x") }));
    try std.testing.expectEqual(@as(?usize, 4), safeDeleteIndex(scope, &.{ f("timeout"), f("-s"), f("KILL"), f("5s"), f("rm"), f("x") }));
    try std.testing.expectEqual(@as(?usize, null), safeDeleteIndex(scope, &.{ f("command"), f("-v"), f("rm") }));
    try std.testing.expectEqual(@as(?usize, null), safeDeleteIndex(.{}, &.{ f("rm"), f("x") }));

    const denied = [_][]const contracts.Field{
        &.{ f("find"), f("."), f("-delete") },
        &.{ f("find"), f("."), f("-exec"), f("rm"), f("{}"), f(";") },
        &.{ f("xargs"), f("-n"), f("1"), f("rm") },
        &.{ f("env"), f("-C"), f("sub"), f("rm"), f("x") },
        &.{ f("env"), f("-S"), f("rm x") },
    };
    for (denied) |argv| {
        const v = try evaluateCommand(a, scope, argv, &.{}, "/ws");
        try std.testing.expectEqual(contracts.PolicyReason.unrecoverable_delete_in_safe_mode, v.reason);
    }
    const allowed = [_][]const contracts.Field{
        &.{ f("find"), f("."), f("-name"), f("rm") },
        &.{ f("xargs"), f("grep"), f("rm") },
        &.{ f("env"), f("-C"), f("sub"), f("ls") },
    };
    for (allowed) |argv| {
        const v = try evaluateCommand(a, scope, argv, &.{}, "/ws");
        try std.testing.expectEqual(contracts.Decision.allow, v.decision);
    }
}
