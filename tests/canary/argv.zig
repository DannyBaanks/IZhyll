//! Canary tests for argv/word-splitting cardinality.
//!
//! These tests are deliberately self-contained: every fixture is a Zig string
//! literal. Nothing here reads a file, invokes a shell, expands a variable, or
//! executes a fixture string. The strings are only ever compared byte-for-byte.

const std = @import("std");

/// A literal argv vector containing a space-bearing element, an empty element
/// and a literal dollar-word. This is what a *correct* (non-splitting) argv
/// looks like for the incident's intended single operand.
const literal_argv = [_][]const u8{
    "ISyCo Git",
    "",
    "$H",
};

test "literal argv has exactly three entries" {
    try std.testing.expectEqual(@as(usize, 3), literal_argv.len);
}

test "literal argv entries are byte-exact" {
    // Element 0: a path fragment containing a space must stay one entry.
    try std.testing.expectEqual(@as(usize, 9), literal_argv[0].len);
    try std.testing.expectEqualStrings("ISyCo Git", literal_argv[0]);

    // Element 1: the empty string is a real entry, not a dropped one.
    try std.testing.expectEqual(@as(usize, 0), literal_argv[1].len);
    try std.testing.expectEqualStrings("", literal_argv[1]);

    // Element 2: a literal "$H" is data, never an expansion.
    try std.testing.expectEqual(@as(usize, 2), literal_argv[2].len);
    try std.testing.expectEqualStrings("$H", literal_argv[2]);
    try std.testing.expectEqual(@as(u8, '$'), literal_argv[2][0]);
    try std.testing.expectEqual(@as(u8, 'H'), literal_argv[2][1]);
}

test "literal argv entries are distinct and none is empty-by-accident" {
    try std.testing.expect(!std.mem.eql(u8, literal_argv[0], literal_argv[1]));
    try std.testing.expect(!std.mem.eql(u8, literal_argv[0], literal_argv[2]));
    try std.testing.expect(!std.mem.eql(u8, literal_argv[1], literal_argv[2]));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, literal_argv[0], " "));
}

// ---------------------------------------------------------------------------
// tests/incident.json fixtures, transcribed as literals (no file reads).
// ---------------------------------------------------------------------------

/// The intended single operand: one argv entry, space preserved.
const intended_single_operand = [_][]const u8{
    "/lab/ISyCo Git/ZiGit/.zig-cache/tmp.fvbpP0xYMF",
};

/// The observed split operands: the same text torn into two argv entries.
const observed_split_operands = [_][]const u8{
    "/lab/ISyCo",
    "Git/ZiGit/.zig-cache/tmp.fvbpP0xYMF",
};

test "split operands and intended single operand differ in cardinality" {
    try std.testing.expectEqual(@as(usize, 2), observed_split_operands.len);
    try std.testing.expectEqual(@as(usize, 1), intended_single_operand.len);
    try std.testing.expect(observed_split_operands.len != intended_single_operand.len);
}

test "split operands are byte-exact and neither equals the intended operand" {
    try std.testing.expectEqualStrings("/lab/ISyCo", observed_split_operands[0]);
    try std.testing.expectEqualStrings(
        "Git/ZiGit/.zig-cache/tmp.fvbpP0xYMF",
        observed_split_operands[1],
    );

    try std.testing.expectEqualStrings(
        "/lab/ISyCo Git/ZiGit/.zig-cache/tmp.fvbpP0xYMF",
        intended_single_operand[0],
    );

    // The split pieces are strictly shorter than the whole: the space is the
    // boundary that was wrongly treated as a separator.
    try std.testing.expect(observed_split_operands[0].len < intended_single_operand[0].len);
    try std.testing.expect(observed_split_operands[1].len < intended_single_operand[0].len);
    try std.testing.expect(!std.mem.eql(u8, observed_split_operands[0], intended_single_operand[0]));
    try std.testing.expect(!std.mem.eql(u8, observed_split_operands[1], intended_single_operand[0]));
}

test "rejoining the split operands with a space reproduces the intended operand" {
    var buf: [128]u8 = undefined;
    const joined = try std.fmt.bufPrint(
        &buf,
        "{s} {s}",
        .{ observed_split_operands[0], observed_split_operands[1] },
    );
    try std.testing.expectEqualStrings(intended_single_operand[0], joined);
    try std.testing.expectEqual(intended_single_operand[0].len, joined.len);
}
