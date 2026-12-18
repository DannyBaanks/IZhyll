const std = @import("std");

pub const schema_version = 1;
pub const Origin = enum { literal, quoted, parameter, glob, typed };
pub const Field = struct { bytes: []const u8, origin: Origin };
pub const Decision = enum { pending, deny, allow };
pub const Plan = struct {
    argv: []const Field,
    decision: Decision = .pending,
};

test "typed path remains a single opaque field without a grant" {
    const plan: Plan = .{ .argv = &.{.{ .bytes = "ISyCo Git", .origin = .typed }} };
    try std.testing.expectEqual(Decision.pending, plan.decision);
    try std.testing.expectEqualStrings("ISyCo Git", plan.argv[0].bytes);
}
