const std = @import("std");

pub const schema_version = 1;

pub const Origin = enum { literal, quoted, parameter, glob, typed };

pub const Field = struct {
    bytes: []const u8,
    origin: Origin,
};

/// Detailed provenance carried alongside a field for safety policy decisions.
/// Preserves whether an unquoted or empty variable contributed to the final argument.
pub const FieldProvenance = struct {
    origin: Origin = .literal,
    has_unquoted_param: bool = false,
    has_empty_param: bool = false,
    has_glob: bool = false,
    has_cmd_sub: bool = false,
};

pub const Decision = enum { pending, deny, allow };

pub const Plan = struct {
    argv: []const Field,
    decision: Decision = .pending,
};

/// Kernel & policy execution profile for an IZhyll session.
pub const SecurityMode = enum {
    /// Blanket read-only Landlock: blocks all writes, creates, truncates and removals everywhere.
    readonly,
    /// Writes/creates/truncates allowed ONLY inside workspace roots; kernel blocks all removals.
    workspace_safe,
    /// Full dev operations (including rename/unlink) confined strictly to workspace roots;
    /// everything outside workspace roots remains read-only at kernel level.
    workspace_dev,
};

/// Supported file descriptor redirections.
pub const RedirectKind = enum {
    /// `< path` (stdin read)
    in,
    /// `<<DELIM` (in-memory heredoc stdin read)
    heredoc,
    /// `<<-DELIM` (tab-stripped in-memory heredoc stdin read)
    heredoc_strip,
    /// `<<< word` (in-memory here-string stdin read)
    herestring,
    /// `> path` (stdout write/create/truncate)
    out_trunc,
    /// `>> path` (stdout write/create/append)
    out_append,
    /// `2> path` (stderr write/create/truncate)
    err_trunc,
    /// `2>> path` (stderr write/create/append)
    err_append,
    /// `2>&1` (duplicate stdout onto stderr)
    err_to_out,
};

/// Reason code emitted by the provenance-aware safety policy.
pub const PolicyReason = enum {
    allowed,
    destructive_denied_in_readonly,
    unquoted_parameter_in_destructive,
    unquoted_cmd_sub_in_destructive,
    empty_parameter_in_destructive,
    target_outside_scope,
    protected_ancestor_target,
    /// Deletion form that `--safe-delete` cannot route to the trash (find -delete, xargs rm, ...).
    unrecoverable_delete_in_safe_mode,
    redirect_outside_scope,
    redirect_denied_in_readonly,
    unsafe_wrapper_command,
    invalid_target_path,
};

pub const PolicyVerdict = struct {
    decision: Decision,
    reason: PolicyReason,
    /// Index of the offending argv or redirect entry, when applicable.
    offending_index: ?usize = null,
};

test "typed path remains a single opaque field without a grant" {
    const plan: Plan = .{ .argv = &.{.{ .bytes = "ISyCo Git", .origin = .typed }} };
    try std.testing.expectEqual(Decision.pending, plan.decision);
    try std.testing.expectEqualStrings("ISyCo Git", plan.argv[0].bytes);
}

test "policy verdict defaults and provenance invariants" {
    const prov: FieldProvenance = .{
        .origin = .parameter,
        .has_unquoted_param = true,
        .has_empty_param = false,
    };
    try std.testing.expect(prov.has_unquoted_param);
    try std.testing.expect(!prov.has_empty_param);
    const verdict: PolicyVerdict = .{
        .decision = .deny,
        .reason = .unquoted_parameter_in_destructive,
        .offending_index = 2,
    };
    try std.testing.expectEqual(Decision.deny, verdict.decision);
    try std.testing.expectEqual(@as(?usize, 2), verdict.offending_index);
}
