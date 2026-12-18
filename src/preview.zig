//! Typed preview builder: argv bytes in, a `contracts.Plan` out.
//!
//! This module is deliberately dumb and total. It does not parse, split, quote,
//! unquote, expand, glob, decode or execute anything. Each incoming argv entry
//! becomes exactly one `contracts.Field` whose bytes are *borrowed* from the
//! caller's argv slice: no allocation, no copying, no normalisation.
//!
//! Consequences that are intentional:
//!   * an empty argument stays an empty field (it is never dropped);
//!   * spaces and tabs inside an entry are ordinary bytes, not separators;
//!   * quotes and backslashes are kept verbatim;
//!   * `$H` is the two bytes `$H`, never a variable reference;
//!   * `*`, `?` and `[` are literal bytes, never a glob;
//!   * invalid UTF-8 is opaque bytes and is never validated or replaced.
//!
//! Every field is tagged `Origin.typed` because the caller supplied an already
//! separated vector, and the plan's decision is always `Decision.pending`: a
//! preview carries no authority.
//!
//! Validation happens before any write, so a rejected call leaves `storage`
//! byte-for-byte untouched. Rejections are: no argv at all, an empty executable
//! name, a NUL byte anywhere in any entry, and storage too small to hold one
//! field per entry.

const std = @import("std");
const contracts = @import("contracts.zig");

/// Refusals. Each one is a refusal to guess, not a recovery.
pub const Error = error{
    /// `argv` is empty: there is no executable name to preview.
    NoArgv,
    /// `argv[0]` is the empty string.
    EmptyExecutable,
    /// A NUL byte appears in some entry; it cannot be carried as a field.
    EmbeddedNul,
    /// `storage.len < argv.len`; the plan would not fit.
    InsufficientStorage,
};

/// Build a pending plan from `argv`, writing fields into `storage`.
///
/// The returned plan borrows both `argv` bytes and `storage`; neither may be
/// mutated or freed while the plan is in use. Only `storage[0..argv.len]` is
/// written, so a larger buffer keeps its tail untouched.
pub fn preview(argv: []const []const u8, storage: []contracts.Field) Error!contracts.Plan {
    // --- validate everything first; nothing is written on any error path ---
    if (argv.len == 0) return Error.NoArgv;
    if (argv[0].len == 0) return Error.EmptyExecutable;
    for (argv) |arg| {
        if (std.mem.indexOfScalar(u8, arg, 0) != null) return Error.EmbeddedNul;
    }
    if (storage.len < argv.len) return Error.InsufficientStorage;

    // --- commit: one field per entry, bytes borrowed, origin typed ---
    for (argv, storage[0..argv.len]) |arg, *field| {
        field.* = .{ .bytes = arg, .origin = .typed };
    }
    return .{ .argv = storage[0..argv.len], .decision = .pending };
}

// ---------------------------------------------------------------------------
// Tests. Fixed buffers only; the builder itself never allocates.
// ---------------------------------------------------------------------------

const testing = std.testing;

/// A field value that no successful call can produce, used to prove that a
/// rejected call did not write.
const sentinel: contracts.Field = .{ .bytes = "UNTOUCHED", .origin = .literal };

fn expectStorageUntouched(storage: []const contracts.Field) !void {
    for (storage) |field| {
        try testing.expectEqualStrings(sentinel.bytes, field.bytes);
        try testing.expectEqual(sentinel.origin, field.origin);
    }
}

fn expectRejected(argv: []const []const u8, storage: []contracts.Field, expected: Error) !void {
    for (storage) |*field| field.* = sentinel;
    try testing.expectError(expected, preview(argv, storage));
    try expectStorageUntouched(storage);
}

test "valid: ISyCo Git stays one typed field with a pending decision" {
    const argv = [_][]const u8{ "printf", "ISyCo Git" };
    var storage: [2]contracts.Field = undefined;

    const plan = try preview(&argv, &storage);

    try testing.expectEqual(contracts.Decision.pending, plan.decision);
    try testing.expectEqual(@as(usize, 2), plan.argv.len);
    try testing.expectEqualStrings("printf", plan.argv[0].bytes);
    try testing.expectEqualStrings("ISyCo Git", plan.argv[1].bytes);
    try testing.expectEqual(@as(usize, 9), plan.argv[1].bytes.len);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, plan.argv[1].bytes, " "));
    for (plan.argv) |field| try testing.expectEqual(contracts.Origin.typed, field.origin);
}

test "valid: bytes are borrowed, not copied" {
    const argv = [_][]const u8{ "printf", "ISyCo Git" };
    var storage: [2]contracts.Field = undefined;

    const plan = try preview(&argv, &storage);

    try testing.expectEqual(@intFromPtr(argv[0].ptr), @intFromPtr(plan.argv[0].bytes.ptr));
    try testing.expectEqual(@intFromPtr(argv[1].ptr), @intFromPtr(plan.argv[1].bytes.ptr));
    try testing.expectEqual(@intFromPtr(&storage[0]), @intFromPtr(&plan.argv[0]));
    try testing.expectEqual(@intFromPtr(&storage[1]), @intFromPtr(&plan.argv[1]));
}

test "valid: empty arguments are preserved as empty fields" {
    const argv = [_][]const u8{ "printf", "", "x", "" };
    var storage: [4]contracts.Field = undefined;

    const plan = try preview(&argv, &storage);

    try testing.expectEqual(@as(usize, 4), plan.argv.len);
    try testing.expectEqual(@as(usize, 0), plan.argv[1].bytes.len);
    try testing.expectEqualStrings("", plan.argv[1].bytes);
    try testing.expectEqualStrings("x", plan.argv[2].bytes);
    try testing.expectEqual(@as(usize, 0), plan.argv[3].bytes.len);
    for (plan.argv) |field| try testing.expectEqual(contracts.Origin.typed, field.origin);
}

test "valid: spaces, tabs, quotes and backslashes are literal bytes" {
    const argv = [_][]const u8{
        "printf",
        "a b\tc",
        "\"a b\"",
        "'a b'",
        "a\\ b",
        "a\"b\"'c'",
        "  ",
        "\t",
    };
    var storage: [8]contracts.Field = undefined;

    const plan = try preview(&argv, &storage);

    try testing.expectEqual(argv.len, plan.argv.len);
    for (argv, plan.argv) |want, field| {
        try testing.expectEqualStrings(want, field.bytes);
        try testing.expectEqual(contracts.Origin.typed, field.origin);
    }
    try testing.expectEqualStrings("a b\tc", plan.argv[1].bytes);
    try testing.expectEqualStrings("\"a b\"", plan.argv[2].bytes);
    try testing.expectEqualStrings("'a b'", plan.argv[3].bytes);
    try testing.expectEqualStrings("a\\ b", plan.argv[4].bytes);
    try testing.expectEqualStrings("  ", plan.argv[6].bytes);
    try testing.expectEqualStrings("\t", plan.argv[7].bytes);
}

test "valid: dollar words are literal, never interpolated" {
    const argv = [_][]const u8{ "echo", "$H", "${H:-x}", "$1$2", "\"$H\"", "'$H'" };
    var storage: [6]contracts.Field = undefined;

    const plan = try preview(&argv, &storage);

    try testing.expectEqualStrings("$H", plan.argv[1].bytes);
    try testing.expectEqual(@as(u8, '$'), plan.argv[1].bytes[0]);
    try testing.expectEqual(@as(u8, 'H'), plan.argv[1].bytes[1]);
    try testing.expectEqualStrings("${H:-x}", plan.argv[2].bytes);
    try testing.expectEqualStrings("$1$2", plan.argv[3].bytes);
    try testing.expectEqualStrings("\"$H\"", plan.argv[4].bytes);
    try testing.expectEqualStrings("'$H'", plan.argv[5].bytes);
}

test "valid: glob characters are literal bytes, never expanded" {
    const argv = [_][]const u8{ "ls", "*.zig", "a?b", "[abc]", "**/*" };
    var storage: [5]contracts.Field = undefined;

    const plan = try preview(&argv, &storage);

    try testing.expectEqualStrings("*.zig", plan.argv[1].bytes);
    try testing.expectEqualStrings("a?b", plan.argv[2].bytes);
    try testing.expectEqualStrings("[abc]", plan.argv[3].bytes);
    try testing.expectEqualStrings("**/*", plan.argv[4].bytes);
}

test "valid: invalid UTF-8 is opaque and preserved byte-for-byte" {
    const argv = [_][]const u8{ "printf", "\xff\xfe", "a\x80b", "\xc3" };
    var storage: [4]contracts.Field = undefined;

    const plan = try preview(&argv, &storage);

    try testing.expectEqualStrings("\xff\xfe", plan.argv[1].bytes);
    try testing.expectEqualStrings("a\x80b", plan.argv[2].bytes);
    try testing.expectEqualStrings("\xc3", plan.argv[3].bytes);
    try testing.expectEqual(@as(usize, 2), plan.argv[1].bytes.len);
    try testing.expect(!std.unicode.utf8ValidateSlice(plan.argv[1].bytes));
    for (plan.argv) |field| try testing.expectEqual(contracts.Origin.typed, field.origin);
}

test "valid: a larger storage buffer keeps its tail untouched" {
    const argv = [_][]const u8{ "printf", "ISyCo Git" };
    var storage: [4]contracts.Field = undefined;
    for (&storage) |*field| field.* = sentinel;

    const plan = try preview(&argv, &storage);

    try testing.expectEqual(@as(usize, 2), plan.argv.len);
    try testing.expectEqualStrings("ISyCo Git", plan.argv[1].bytes);
    try expectStorageUntouched(storage[2..]);
}

test "reject: no argv" {
    var storage: [2]contracts.Field = undefined;
    try expectRejected(&.{}, &storage, Error.NoArgv);
}

test "reject: empty executable name" {
    var storage: [2]contracts.Field = undefined;
    try expectRejected(&.{""}, &storage, Error.EmptyExecutable);
    try expectRejected(&.{ "", "ISyCo Git" }, &storage, Error.EmptyExecutable);
}

test "reject: NUL in the executable name" {
    var storage: [2]contracts.Field = undefined;
    try expectRejected(&.{"a\x00b"}, &storage, Error.EmbeddedNul);
    try expectRejected(&.{"\x00"}, &storage, Error.EmbeddedNul);
}

test "reject: NUL in a later argument" {
    var storage: [3]contracts.Field = undefined;
    try expectRejected(&.{ "printf", "a\x00b" }, &storage, Error.EmbeddedNul);
    try expectRejected(&.{ "printf", "ok", "\x00" }, &storage, Error.EmbeddedNul);
    try expectRejected(&.{ "printf", "ISyCo Git", "x\x00" }, &storage, Error.EmbeddedNul);
}

test "reject: insufficient storage" {
    var storage: [1]contracts.Field = undefined;
    try expectRejected(&.{ "printf", "ISyCo Git" }, &storage, Error.InsufficientStorage);

    var none: [0]contracts.Field = undefined;
    try expectRejected(&.{"printf"}, &none, Error.InsufficientStorage);
}

test "reject: errors are checked before any write, even with a full buffer" {
    const argv = [_][]const u8{ "printf", "a\x00b" };
    var storage: [2]contracts.Field = undefined;
    for (&storage) |*field| field.* = sentinel;

    try testing.expectError(Error.EmbeddedNul, preview(&argv, &storage));
    try expectStorageUntouched(&storage);
}
