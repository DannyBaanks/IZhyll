//! Extended POSIX-style shell builtin helpers for IZhyll Console M5.
//! Covers `printf`, `read`, `type`/`command`, `source`/`.`, function-scoped
//! `local` variables, and `shift`. Zero libc dependency (raw `std.os.linux`).

const std = @import("std");
const vars = @import("vars.zig");

const linux = std.os.linux;

const max_printf_width: usize = 65536;
const max_read_line_len: usize = 64 * 1024;
const max_source_bytes: usize = 2 * 1024 * 1024;
const max_scope_depth: usize = 64;
const path_stack_buf_len: usize = 4096;

// ===========================================================================
// 1. printf Formatter
// ===========================================================================

pub const PrintfError = error{
    MissingFormat,
    InvalidFormat,
    InvalidNumber,
    OutOfMemory,
};

const FormatFlags = struct {
    left_align: bool = false,
    zero_pad: bool = false,
    plus: bool = false,
    space: bool = false,
    width: ?usize = null,
    precision: ?usize = null,
};

fn trimLeadingAsciiWs(s: []const u8) []const u8 {
    var i: usize = 0;
    while (i < s.len and std.ascii.isWhitespace(s[i])) : (i += 1) {}
    return s[i..];
}

fn parsePrintfSigned(arg: []const u8) PrintfError!i64 {
    const trimmed = trimLeadingAsciiWs(arg);
    if (trimmed.len == 0) return 0;
    // POSIX character constant: 'A or "A yields ASCII code of A.
    if ((trimmed[0] == '\'' or trimmed[0] == '"') and trimmed.len >= 2) {
        return @intCast(trimmed[1]);
    }
    if (std.mem.indexOfScalar(u8, trimmed, '_') != null) return PrintfError.InvalidNumber;
    return std.fmt.parseInt(i64, trimmed, 0) catch PrintfError.InvalidNumber;
}

fn parsePrintfUnsigned(arg: []const u8) PrintfError!u64 {
    const trimmed = trimLeadingAsciiWs(arg);
    if (trimmed.len == 0) return 0;
    if ((trimmed[0] == '\'' or trimmed[0] == '"') and trimmed.len >= 2) {
        return @intCast(trimmed[1]);
    }
    if (std.mem.indexOfScalar(u8, trimmed, '_') != null) return PrintfError.InvalidNumber;
    if (trimmed[0] == '-') {
        const s = std.fmt.parseInt(i64, trimmed, 0) catch return PrintfError.InvalidNumber;
        return @bitCast(s);
    }
    return std.fmt.parseInt(u64, trimmed, 0) catch PrintfError.InvalidNumber;
}

fn parsePrintfFloat(arg: []const u8) PrintfError!f64 {
    const trimmed = trimLeadingAsciiWs(arg);
    if (trimmed.len == 0) return 0.0;
    if (std.mem.indexOfScalar(u8, trimmed, '_') != null) return PrintfError.InvalidNumber;
    return std.fmt.parseFloat(f64, trimmed) catch PrintfError.InvalidNumber;
}

fn consumeArg(args: []const []const u8, arg_idx: *usize) ?[]const u8 {
    if (arg_idx.* >= args.len) return null;
    const val = args[arg_idx.*];
    arg_idx.* += 1;
    return val;
}

fn hexDigitValue(c: u8) ?u8 {
    return switch (c) {
        '0'...'9' => c - '0',
        'a'...'f' => c - 'a' + 10,
        'A'...'F' => c - 'A' + 10,
        else => null,
    };
}

/// Appends the backslash-escape sequence starting at `src[idx.*]` (where
/// `src[idx.*] == '\\'`). Returns `true` when `\c` requests immediate stop.
fn appendEscape(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    src: []const u8,
    idx: *usize,
    stop_on_c: bool,
) PrintfError!bool {
    idx.* += 1;
    if (idx.* >= src.len) {
        try out.append(allocator, '\\');
        return false;
    }
    const e = src[idx.*];
    idx.* += 1;
    switch (e) {
        'n' => try out.append(allocator, '\n'),
        'r' => try out.append(allocator, '\r'),
        't' => try out.append(allocator, '\t'),
        '\\' => try out.append(allocator, '\\'),
        '"' => try out.append(allocator, '"'),
        '\'' => try out.append(allocator, '\''),
        'a' => try out.append(allocator, 0x07),
        'b' => try out.append(allocator, 0x08),
        'e' => try out.append(allocator, 0x1B),
        'f' => try out.append(allocator, 0x0C),
        'v' => try out.append(allocator, 0x0B),
        'c' => {
            if (stop_on_c) return true;
            try out.append(allocator, '\\');
            try out.append(allocator, 'c');
        },
        '0' => {
            var val: u32 = 0;
            var count: usize = 0;
            while (count < 3 and idx.* < src.len) : (count += 1) {
                const d = src[idx.*];
                if (d < '0' or d > '7') break;
                val = (val * 8) + (d - '0');
                idx.* += 1;
            }
            try out.append(allocator, @truncate(val));
        },
        '1'...'7' => {
            var val: u32 = e - '0';
            var count: usize = 1;
            while (count < 3 and idx.* < src.len) : (count += 1) {
                const d = src[idx.*];
                if (d < '0' or d > '7') break;
                val = (val * 8) + (d - '0');
                idx.* += 1;
            }
            try out.append(allocator, @truncate(val));
        },
        'x' => {
            if (idx.* < src.len) {
                if (hexDigitValue(src[idx.*])) |hi| {
                    var val: u8 = hi;
                    idx.* += 1;
                    if (idx.* < src.len) {
                        if (hexDigitValue(src[idx.*])) |lo| {
                            val = (val << 4) | lo;
                            idx.* += 1;
                        }
                    }
                    try out.append(allocator, val);
                    return false;
                }
            }
            try out.append(allocator, '\\');
            try out.append(allocator, 'x');
        },
        else => {
            try out.append(allocator, '\\');
            try out.append(allocator, e);
        },
    }
    return false;
}

fn appendRepeated(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    byte: u8,
    count: usize,
) PrintfError!void {
    if (count == 0) return;
    try out.ensureUnusedCapacity(allocator, count);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        out.appendAssumeCapacity(byte);
    }
}

fn appendPaddedString(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    text: []const u8,
    flags: FormatFlags,
) PrintfError!void {
    const slice = if (flags.precision) |p|
        if (p < text.len) text[0..p] else text
    else
        text;
    const width = flags.width orelse 0;
    const pad = if (width > slice.len) width - slice.len else 0;
    if (!flags.left_align) {
        try appendRepeated(allocator, out, ' ', pad);
    }
    try out.appendSlice(allocator, slice);
    if (flags.left_align) {
        try appendRepeated(allocator, out, ' ', pad);
    }
}

fn appendPaddedNumber(
    allocator: std.mem.Allocator,
    out: *std.ArrayList(u8),
    sign_prefix: []const u8,
    digits: []const u8,
    flags: FormatFlags,
    allow_zero_pad: bool,
) PrintfError!void {
    const zero_prec_pad = if (flags.precision) |p|
        if (p > digits.len) p - digits.len else 0
    else
        0;
    const core_len = sign_prefix.len + zero_prec_pad + digits.len;
    const width = flags.width orelse 0;
    const width_pad = if (width > core_len) width - core_len else 0;
    const use_zero_pad = allow_zero_pad and flags.zero_pad and !flags.left_align and flags.precision == null;

    if (!flags.left_align and !use_zero_pad) {
        try appendRepeated(allocator, out, ' ', width_pad);
    }
    try out.appendSlice(allocator, sign_prefix);
    if (use_zero_pad) {
        try appendRepeated(allocator, out, '0', width_pad);
    }
    try appendRepeated(allocator, out, '0', zero_prec_pad);
    try out.appendSlice(allocator, digits);
    if (flags.left_align) {
        try appendRepeated(allocator, out, ' ', width_pad);
    }
}

fn formatUnsignedDigits(buf: []u8, value: u64, base: u8, uppercase: bool) []const u8 {
    if (value == 0) {
        buf[buf.len - 1] = '0';
        return buf[buf.len - 1 ..];
    }
    const alphabet = if (uppercase) "0123456789ABCDEF" else "0123456789abcdef";
    var v = value;
    var i = buf.len;
    while (v > 0) {
        i -= 1;
        buf[i] = alphabet[@intCast(v % base)];
        v /= base;
    }
    return buf[i..];
}

fn parseSpecWidth(
    fmt_str: []const u8,
    i: *usize,
    args: []const []const u8,
    arg_idx: *usize,
    flags: *FormatFlags,
) PrintfError!void {
    if (i.* < fmt_str.len and fmt_str[i.*] == '*') {
        i.* += 1;
        const w_arg = consumeArg(args, arg_idx) orelse "0";
        const w_val = try parsePrintfSigned(w_arg);
        if (w_val < 0) {
            flags.left_align = true;
            const abs_w: u64 = if (w_val == std.math.minInt(i64))
                @as(u64, std.math.maxInt(i64)) + 1
            else
                @intCast(-w_val);
            if (abs_w > max_printf_width) return PrintfError.InvalidFormat;
            flags.width = @intCast(abs_w);
        } else {
            if (w_val > max_printf_width) return PrintfError.InvalidFormat;
            flags.width = @intCast(w_val);
        }
        return;
    }
    var has_digits = false;
    var width: usize = 0;
    while (i.* < fmt_str.len and std.ascii.isDigit(fmt_str[i.*])) : (i.* += 1) {
        has_digits = true;
        const d: usize = fmt_str[i.*] - '0';
        if (width > (max_printf_width - d) / 10) return PrintfError.InvalidFormat;
        width = width * 10 + d;
    }
    if (has_digits) flags.width = width;
}

fn parseSpecPrecision(
    fmt_str: []const u8,
    i: *usize,
    args: []const []const u8,
    arg_idx: *usize,
    flags: *FormatFlags,
) PrintfError!void {
    if (i.* >= fmt_str.len or fmt_str[i.*] != '.') return;
    i.* += 1;
    if (i.* < fmt_str.len and fmt_str[i.*] == '*') {
        i.* += 1;
        const p_arg = consumeArg(args, arg_idx) orelse "0";
        const p_val = try parsePrintfSigned(p_arg);
        if (p_val < 0) {
            flags.precision = null;
        } else {
            if (p_val > max_printf_width) return PrintfError.InvalidFormat;
            flags.precision = @intCast(p_val);
        }
        return;
    }
    var prec: usize = 0;
    while (i.* < fmt_str.len and std.ascii.isDigit(fmt_str[i.*])) : (i.* += 1) {
        const d: usize = fmt_str[i.*] - '0';
        if (prec > (max_printf_width - d) / 10) return PrintfError.InvalidFormat;
        prec = prec * 10 + d;
    }
    flags.precision = prec;
}

/// Formats `fmt_str` with `args` following POSIX `printf` semantics.
/// Reuses `fmt_str` while extra arguments remain and each pass consumes at least one argument.
pub fn formatPrintf(
    allocator: std.mem.Allocator,
    fmt_str: []const u8,
    args: []const []const u8,
) PrintfError![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);

    var arg_idx: usize = 0;
    var iterations: usize = 0;
    const max_iterations = args.len + 1;

    while (iterations < max_iterations) : (iterations += 1) {
        const start_arg_idx = arg_idx;
        var i: usize = 0;

        while (i < fmt_str.len) {
            const c = fmt_str[i];
            if (c == '\\') {
                _ = try appendEscape(allocator, &out, fmt_str, &i, false);
                continue;
            }
            if (c != '%') {
                try out.append(allocator, c);
                i += 1;
                continue;
            }
            i += 1;
            if (i >= fmt_str.len) return PrintfError.InvalidFormat;

            var flags: FormatFlags = .{};
            while (i < fmt_str.len) : (i += 1) {
                switch (fmt_str[i]) {
                    '-' => flags.left_align = true,
                    '0' => flags.zero_pad = true,
                    '+' => flags.plus = true,
                    ' ' => flags.space = true,
                    else => break,
                }
            }
            try parseSpecWidth(fmt_str, &i, args, &arg_idx, &flags);
            try parseSpecPrecision(fmt_str, &i, args, &arg_idx, &flags);

            if (i >= fmt_str.len) return PrintfError.InvalidFormat;
            const spec = fmt_str[i];
            i += 1;

            switch (spec) {
                '%' => try out.append(allocator, '%'),
                's' => {
                    const arg = consumeArg(args, &arg_idx) orelse "";
                    try appendPaddedString(allocator, &out, arg, flags);
                },
                'b' => {
                    const arg = consumeArg(args, &arg_idx) orelse "";
                    var expanded: std.ArrayList(u8) = .empty;
                    defer expanded.deinit(allocator);
                    var j: usize = 0;
                    var stopped = false;
                    while (j < arg.len) {
                        if (arg[j] == '\\') {
                            if (try appendEscape(allocator, &expanded, arg, &j, true)) {
                                stopped = true;
                                break;
                            }
                        } else {
                            try expanded.append(allocator, arg[j]);
                            j += 1;
                        }
                    }
                    try appendPaddedString(allocator, &out, expanded.items, flags);
                    if (stopped) return try out.toOwnedSlice(allocator);
                },
                'c' => {
                    const arg = consumeArg(args, &arg_idx) orelse "";
                    const ch_slice = if (arg.len > 0) arg[0..1] else "";
                    try appendPaddedString(allocator, &out, ch_slice, flags);
                },
                'd', 'i' => {
                    const arg = consumeArg(args, &arg_idx) orelse "0";
                    const val = try parsePrintfSigned(arg);
                    const is_neg = val < 0;
                    const mag: u64 = if (is_neg)
                        if (val == std.math.minInt(i64))
                            @as(u64, std.math.maxInt(i64)) + 1
                        else
                            @intCast(-val)
                    else
                        @intCast(val);
                    const sign_prefix: []const u8 = if (is_neg)
                        "-"
                    else if (flags.plus)
                        "+"
                    else if (flags.space)
                        " "
                    else
                        "";
                    var num_buf: [64]u8 = undefined;
                    const digits: []const u8 = if (mag == 0 and flags.precision != null and flags.precision.? == 0)
                        ""
                    else
                        formatUnsignedDigits(&num_buf, mag, 10, false);
                    try appendPaddedNumber(allocator, &out, sign_prefix, digits, flags, true);
                },
                'u', 'x', 'X', 'o' => {
                    const arg = consumeArg(args, &arg_idx) orelse "0";
                    const val = try parsePrintfUnsigned(arg);
                    const base: u8 = switch (spec) {
                        'u' => 10,
                        'o' => 8,
                        else => 16,
                    };
                    var num_buf: [64]u8 = undefined;
                    const digits: []const u8 = if (val == 0 and flags.precision != null and flags.precision.? == 0)
                        ""
                    else
                        formatUnsignedDigits(&num_buf, val, base, spec == 'X');
                    try appendPaddedNumber(allocator, &out, "", digits, flags, true);
                },
                'f' => {
                    const arg = consumeArg(args, &arg_idx) orelse "0";
                    const val = try parsePrintfFloat(arg);
                    const prec = flags.precision orelse 6;
                    const is_nan = std.math.isNan(val);
                    const is_inf = std.math.isInf(val);
                    const is_neg = !is_nan and std.math.signbit(val);
                    const sign_prefix: []const u8 = if (is_neg)
                        "-"
                    else if (!is_nan and flags.plus)
                        "+"
                    else if (!is_nan and flags.space)
                        " "
                    else
                        "";

                    var stack_buf: [std.fmt.float.bufferSize(.decimal, f64)]u8 = undefined;
                    var heap_buf: ?[]u8 = null;
                    defer if (heap_buf) |hb| allocator.free(hb);

                    const rendered: []const u8 = if (is_nan)
                        "nan"
                    else if (is_inf)
                        "inf"
                    else blk: {
                        const abs_val = @abs(val);
                        if (std.fmt.float.render(&stack_buf, abs_val, .{
                            .mode = .decimal,
                            .precision = prec,
                        })) |s| {
                            break :blk s;
                        } else |_| {
                            const needed = std.fmt.float.bufferSize(.decimal, f64) + prec + 8;
                            const hb = try allocator.alloc(u8, needed);
                            heap_buf = hb;
                            break :blk std.fmt.float.render(hb, abs_val, .{
                                .mode = .decimal,
                                .precision = prec,
                            }) catch return PrintfError.InvalidFormat;
                        }
                    };

                    const float_flags: FormatFlags = .{
                        .left_align = flags.left_align,
                        .zero_pad = flags.zero_pad,
                        .plus = flags.plus,
                        .space = flags.space,
                        .width = flags.width,
                        .precision = null,
                    };
                    try appendPaddedNumber(allocator, &out, sign_prefix, rendered, float_flags, !is_nan and !is_inf);
                },
                else => return PrintfError.InvalidFormat,
            }
        }

        if (arg_idx == start_arg_idx or arg_idx >= args.len) break;
    }

    return try out.toOwnedSlice(allocator);
}

// ===========================================================================
// 2. read Helper
// ===========================================================================

pub const ReadOptions = struct {
    raw: bool = false,
    prompt: ?[]const u8 = null,
    max_chars: ?usize = null,
    var_names: []const []const u8,
};

pub const ReadError = error{
    UnknownOption,
    MissingOptionArgument,
    InvalidMaxChars,
    InvalidIdentifier,
    LineTooLong,
    ReadFailed,
    OutOfMemory,
};

const default_reply_vars = [_][]const u8{"REPLY"};

/// Parses arguments to the `read` builtin: `-r`, `-p PROMPT`, `-n N`, `--`,
/// and variable names (validated via `vars.isValidName`; defaults to `REPLY`).
pub fn parseReadArgs(args: []const []const u8) ReadError!ReadOptions {
    var opts: ReadOptions = .{ .var_names = &default_reply_vars };
    var i: usize = 0;

    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (arg.len < 2 or arg[0] != '-') break;
        if (std.mem.eql(u8, arg, "--")) {
            i += 1;
            break;
        }
        var j: usize = 1;
        while (j < arg.len) : (j += 1) {
            switch (arg[j]) {
                'r' => opts.raw = true,
                'p' => {
                    if (j + 1 < arg.len) {
                        opts.prompt = arg[j + 1 ..];
                        break;
                    }
                    i += 1;
                    if (i >= args.len) return ReadError.MissingOptionArgument;
                    opts.prompt = args[i];
                    break;
                },
                'n' => {
                    const num_str = if (j + 1 < arg.len) arg[j + 1 ..] else blk: {
                        i += 1;
                        if (i >= args.len) return ReadError.MissingOptionArgument;
                        break :blk args[i];
                    };
                    if (num_str.len == 0) return ReadError.InvalidMaxChars;
                    for (num_str) |ch| {
                        if (!std.ascii.isDigit(ch)) return ReadError.InvalidMaxChars;
                    }
                    opts.max_chars = std.fmt.parseInt(usize, num_str, 10) catch return ReadError.InvalidMaxChars;
                    break;
                },
                else => return ReadError.UnknownOption,
            }
        }
    }

    if (i < args.len) {
        const names = args[i..];
        for (names) |name| {
            if (!vars.isValidName(name)) return ReadError.InvalidIdentifier;
        }
        opts.var_names = names;
    }

    return opts;
}

pub const ReadLineResult = struct {
    line: []u8,
    eof: bool,
};

/// Reads one line byte-by-byte from `fd` via `std.os.linux.read` (capped at 64 KiB).
/// When `raw == false`, handles backslash line continuations and strips escape backslashes.
pub fn readLineFromFd(
    allocator: std.mem.Allocator,
    fd: i32,
    raw: bool,
    max_chars: ?usize,
) ReadError!ReadLineResult {
    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    if (max_chars) |limit| {
        if (limit == 0) {
            return .{ .line = try buf.toOwnedSlice(allocator), .eof = false };
        }
    }

    var escaped = false;
    var byte: [1]u8 = undefined;
    var eof = false;

    while (true) {
        const rc = linux.read(fd, &byte, 1);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS) return ReadError.ReadFailed;
        if (rc == 0) {
            eof = true;
            break;
        }

        const c = byte[0];
        if (!raw and escaped) {
            escaped = false;
            if (c == '\n') {
                // Backslash-newline is a line continuation: discard both bytes.
                continue;
            }
            if (buf.items.len >= max_read_line_len) return ReadError.LineTooLong;
            try buf.append(allocator, c);
            if (max_chars) |limit| {
                if (buf.items.len >= limit) break;
            }
            continue;
        }

        if (!raw and c == '\\') {
            escaped = true;
            continue;
        }

        if (c == '\n') break;

        if (buf.items.len >= max_read_line_len) return ReadError.LineTooLong;
        try buf.append(allocator, c);
        if (max_chars) |limit| {
            if (buf.items.len >= limit) break;
        }
    }

    return .{ .line = try buf.toOwnedSlice(allocator), .eof = eof };
}

fn isIfsChar(ifs: []const u8, c: u8) bool {
    return std.mem.indexOfScalar(u8, ifs, c) != null;
}

fn isIfsWhitespace(ifs: []const u8, c: u8) bool {
    return (c == ' ' or c == '\t' or c == '\n') and isIfsChar(ifs, c);
}

/// Splits `line` using POSIX IFS rules into exactly `var_count` owned slices.
/// Leading and trailing IFS whitespace are trimmed; the final field receives the
/// remainder of the line with trailing IFS whitespace trimmed.
pub fn splitReadFields(
    allocator: std.mem.Allocator,
    line: []const u8,
    ifs: []const u8,
    var_count: usize,
) error{OutOfMemory}![][]u8 {
    if (var_count == 0) return try allocator.alloc([]u8, 0);

    var fields = try allocator.alloc([]u8, var_count);
    var initialized: usize = 0;
    errdefer {
        for (fields[0..initialized]) |f| allocator.free(f);
        allocator.free(fields);
    }

    if (ifs.len == 0) {
        fields[0] = try allocator.dupe(u8, line);
        initialized = 1;
        while (initialized < var_count) : (initialized += 1) {
            fields[initialized] = try allocator.dupe(u8, "");
        }
        return fields;
    }

    var pos: usize = 0;
    while (pos < line.len and isIfsWhitespace(ifs, line[pos])) : (pos += 1) {}

    var field_idx: usize = 0;
    while (field_idx < var_count) : (field_idx += 1) {
        if (pos >= line.len) {
            fields[field_idx] = try allocator.dupe(u8, "");
            initialized += 1;
            continue;
        }

        if (field_idx + 1 == var_count) {
            var end = line.len;
            while (end > pos and isIfsWhitespace(ifs, line[end - 1])) : (end -= 1) {}
            // Per POSIX, strip a single trailing non-whitespace IFS delimiter only
            // when it terminates the sole remaining field.
            if (end > pos and isIfsChar(ifs, line[end - 1]) and !isIfsWhitespace(ifs, line[end - 1])) {
                var earlier_delim = false;
                for (line[pos .. end - 1]) |ch| {
                    if (isIfsChar(ifs, ch)) {
                        earlier_delim = true;
                        break;
                    }
                }
                if (!earlier_delim) {
                    end -= 1;
                    while (end > pos and isIfsWhitespace(ifs, line[end - 1])) : (end -= 1) {}
                }
            }
            fields[field_idx] = try allocator.dupe(u8, line[pos..end]);
            initialized += 1;
            break;
        }

        const start = pos;
        while (pos < line.len and !isIfsChar(ifs, line[pos])) : (pos += 1) {}
        fields[field_idx] = try allocator.dupe(u8, line[start..pos]);
        initialized += 1;

        // Skip IFS whitespace, then at most one non-whitespace IFS delimiter,
        // then any trailing IFS whitespace.
        while (pos < line.len and isIfsWhitespace(ifs, line[pos])) : (pos += 1) {}
        if (pos < line.len and isIfsChar(ifs, line[pos]) and !isIfsWhitespace(ifs, line[pos])) {
            pos += 1;
            while (pos < line.len and isIfsWhitespace(ifs, line[pos])) : (pos += 1) {}
        }
    }

    return fields;
}

// ===========================================================================
// 3. type & command Lookup
// ===========================================================================

pub const CommandKind = union(enum) {
    alias: []const u8,
    function,
    builtin,
    external: []u8,
    not_found,
};

pub const LookupTables = struct {
    builtins: []const []const u8,
    functions: []const []const u8,
    aliases: []const struct { name: []const u8, value: []const u8 },
    path_env: []const u8,
};

fn pathToZ(
    allocator: std.mem.Allocator,
    path: []const u8,
    stack_buf: *[path_stack_buf_len]u8,
) error{OutOfMemory}!?struct { ptr: [*:0]const u8, heap: ?[:0]u8 } {
    if (path.len == 0 or std.mem.indexOfScalar(u8, path, 0) != null) return null;
    if (path.len < stack_buf.len) {
        @memcpy(stack_buf[0..path.len], path);
        stack_buf[path.len] = 0;
        return .{ .ptr = @ptrCast(stack_buf), .heap = null };
    }
    const heap = try allocator.dupeZ(u8, path);
    return .{ .ptr = heap.ptr, .heap = heap };
}

fn isExecutableRegularFile(allocator: std.mem.Allocator, path: []const u8) error{OutOfMemory}!bool {
    var stack_buf: [path_stack_buf_len]u8 = undefined;
    const z = (try pathToZ(allocator, path, &stack_buf)) orelse return false;
    defer if (z.heap) |h| allocator.free(h);

    if (linux.errno(linux.access(z.ptr, linux.X_OK)) != .SUCCESS) return false;

    var stx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, z.ptr, 0, .{ .TYPE = true }, &stx);
    if (linux.errno(rc) != .SUCCESS) return false;
    if (!stx.mask.TYPE) return false;
    return linux.S.ISREG(stx.mode);
}

fn joinPath(allocator: std.mem.Allocator, dir: []const u8, name: []const u8) error{OutOfMemory}![]u8 {
    if (dir.len == 0) return try allocator.dupe(u8, name);
    const needs_slash = dir[dir.len - 1] != '/';
    const total = dir.len + @as(usize, if (needs_slash) 1 else 0) + name.len;
    const out = try allocator.alloc(u8, total);
    @memcpy(out[0..dir.len], dir);
    var offset = dir.len;
    if (needs_slash) {
        out[offset] = '/';
        offset += 1;
    }
    @memcpy(out[offset..], name);
    return out;
}

/// Resolves `name` to an executable regular file using `:`-separated `path_env`
/// (or directly when `name` contains `/`). Rejects directories and non-regular files.
pub fn resolveInPath(
    allocator: std.mem.Allocator,
    path_env: []const u8,
    name: []const u8,
) error{OutOfMemory}!?[]u8 {
    if (name.len == 0) return null;
    if (std.mem.indexOfScalar(u8, name, '/') != null) {
        if (try isExecutableRegularFile(allocator, name)) {
            return try allocator.dupe(u8, name);
        }
        return null;
    }

    if (path_env.len == 0) return null;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |raw_dir| {
        const dir = if (raw_dir.len == 0) "." else raw_dir;
        const candidate = try joinPath(allocator, dir, name);
        if (try isExecutableRegularFile(allocator, candidate)) {
            return candidate;
        }
        allocator.free(candidate);
    }
    return null;
}

/// Looks up `name` with precedence alias -> function -> builtin -> external -> not_found.
/// When `bypass_functions_and_aliases` is true (as for `command`), aliases and functions are skipped.
pub fn lookupCommand(
    allocator: std.mem.Allocator,
    name: []const u8,
    tables: LookupTables,
    bypass_functions_and_aliases: bool,
) error{OutOfMemory}!CommandKind {
    if (name.len == 0) return .not_found;

    if (!bypass_functions_and_aliases) {
        for (tables.aliases) |a| {
            if (std.mem.eql(u8, a.name, name)) return .{ .alias = a.value };
        }
        for (tables.functions) |fn_name| {
            if (std.mem.eql(u8, fn_name, name)) return .function;
        }
    }

    for (tables.builtins) |b| {
        if (std.mem.eql(u8, b, name)) return .builtin;
    }

    if (try resolveInPath(allocator, tables.path_env, name)) |ext| {
        return .{ .external = ext };
    }
    return .not_found;
}

/// Formats output for the `type` builtin (`short_mode = true` matches `type -t`).
pub fn formatTypeLine(
    allocator: std.mem.Allocator,
    name: []const u8,
    kind: CommandKind,
    short_mode: bool,
) error{OutOfMemory}![]u8 {
    if (short_mode) {
        return switch (kind) {
            .alias => try allocator.dupe(u8, "alias"),
            .function => try allocator.dupe(u8, "function"),
            .builtin => try allocator.dupe(u8, "builtin"),
            .external => try allocator.dupe(u8, "file"),
            .not_found => try allocator.dupe(u8, ""),
        };
    }
    return switch (kind) {
        .alias => |val| try std.fmt.allocPrint(allocator, "{s} is aliased to `{s}'", .{ name, val }),
        .function => try std.fmt.allocPrint(allocator, "{s} is a function", .{name}),
        .builtin => try std.fmt.allocPrint(allocator, "{s} is a shell builtin", .{name}),
        .external => |path| try std.fmt.allocPrint(allocator, "{s} is {s}", .{ name, path }),
        .not_found => try std.fmt.allocPrint(allocator, "{s}: not found", .{name}),
    };
}

// ===========================================================================
// 4. source / . Loader
// ===========================================================================

pub const SourceResult = struct {
    resolved_path: []u8,
    contents: []u8,
};

pub const SourceError = error{
    EmptyTarget,
    InvalidPath,
    FileNotFound,
    IsDirectory,
    FileTooLarge,
    AccessDenied,
    ReadFailed,
    OutOfMemory,
};

fn tryReadSourceCandidate(
    allocator: std.mem.Allocator,
    candidate: []const u8,
) SourceError![]u8 {
    var stack_buf: [path_stack_buf_len]u8 = undefined;
    const z = (try pathToZ(allocator, candidate, &stack_buf)) orelse return SourceError.InvalidPath;
    defer if (z.heap) |h| allocator.free(h);

    const open_rc = linux.open(z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const open_err = linux.errno(open_rc);
    if (open_err != .SUCCESS) {
        return switch (open_err) {
            .NOENT, .NOTDIR => SourceError.FileNotFound,
            .ISDIR => SourceError.IsDirectory,
            .ACCES, .PERM => SourceError.AccessDenied,
            else => SourceError.ReadFailed,
        };
    }
    const fd: i32 = @intCast(open_rc);
    defer _ = linux.close(fd);

    var stx: linux.Statx = undefined;
    const stat_rc = linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .TYPE = true, .SIZE = true }, &stx);
    if (linux.errno(stat_rc) != .SUCCESS) return SourceError.ReadFailed;
    if (stx.mask.TYPE and linux.S.ISDIR(stx.mode)) return SourceError.IsDirectory;
    if (stx.mask.TYPE and linux.S.ISREG(stx.mode) and stx.mask.SIZE and stx.size > max_source_bytes) {
        return SourceError.FileTooLarge;
    }

    var buf: std.ArrayList(u8) = .empty;
    errdefer buf.deinit(allocator);

    if (stx.mask.TYPE and linux.S.ISREG(stx.mode) and stx.mask.SIZE and stx.size > 0) {
        try buf.ensureTotalCapacity(allocator, @intCast(stx.size));
    }

    var chunk: [8192]u8 = undefined;
    while (true) {
        const read_rc = linux.read(fd, &chunk, chunk.len);
        const read_err = linux.errno(read_rc);
        if (read_err == .INTR) continue;
        if (read_err != .SUCCESS) {
            if (read_err == .ISDIR) return SourceError.IsDirectory;
            return SourceError.ReadFailed;
        }
        if (read_rc == 0) break;
        if (buf.items.len + read_rc > max_source_bytes) return SourceError.FileTooLarge;
        try buf.appendSlice(allocator, chunk[0..read_rc]);
    }

    return try buf.toOwnedSlice(allocator);
}

/// Loads a script file for `source` / `.`.
/// If `target` contains `/`, resolves it against `cwd`; otherwise tries `cwd/target`
/// first, then searches `PATH`. Rejects directories and files larger than 2 MiB.
pub fn readSourceFile(
    allocator: std.mem.Allocator,
    cwd: []const u8,
    path_env: []const u8,
    target: []const u8,
) SourceError!SourceResult {
    if (target.len == 0) return SourceError.EmptyTarget;
    if (std.mem.indexOfScalar(u8, target, 0) != null) return SourceError.InvalidPath;

    if (std.mem.indexOfScalar(u8, target, '/') != null) {
        const resolved = if (target[0] == '/')
            try allocator.dupe(u8, target)
        else
            try joinPath(allocator, cwd, target);
        errdefer allocator.free(resolved);
        const contents = try tryReadSourceCandidate(allocator, resolved);
        return .{ .resolved_path = resolved, .contents = contents };
    }

    // Bare name: try cwd/target first.
    {
        const resolved = try joinPath(allocator, cwd, target);
        errdefer allocator.free(resolved);
        if (tryReadSourceCandidate(allocator, resolved)) |contents| {
            return .{ .resolved_path = resolved, .contents = contents };
        } else |err| switch (err) {
            SourceError.FileNotFound => allocator.free(resolved),
            else => return err,
        }
    }

    // Fallback: search PATH entries.
    if (path_env.len == 0) return SourceError.FileNotFound;
    var it = std.mem.splitScalar(u8, path_env, ':');
    while (it.next()) |raw_dir| {
        const dir = if (raw_dir.len == 0) cwd else raw_dir;
        const resolved = try joinPath(allocator, dir, target);
        errdefer allocator.free(resolved);
        if (tryReadSourceCandidate(allocator, resolved)) |contents| {
            return .{ .resolved_path = resolved, .contents = contents };
        } else |err| switch (err) {
            SourceError.FileNotFound => allocator.free(resolved),
            else => return err,
        }
    }

    return SourceError.FileNotFound;
}

// ===========================================================================
// 5. local Variable Scope Stack
// ===========================================================================

pub const LocalError = error{
    NotInFunction,
    MaxScopeDepth,
    InvalidIdentifier,
    OutOfMemory,
};

const SavedVar = struct {
    existed: bool,
    prev_value: ?[]u8,
    prev_exported: bool,
};

const ScopeFrame = struct {
    saved: std.StringHashMapUnmanaged(SavedVar) = .empty,

    fn deinit(self: *ScopeFrame, allocator: std.mem.Allocator) void {
        var it = self.saved.iterator();
        while (it.next()) |kv| {
            allocator.free(kv.key_ptr.*);
            if (kv.value_ptr.prev_value) |pv| allocator.free(pv);
        }
        self.saved.deinit(allocator);
    }
};

/// Stack of saved variable states for shell function `local` declarations.
pub const LocalScopeStack = struct {
    frames: std.ArrayList(ScopeFrame) = .empty,

    pub fn init() LocalScopeStack {
        return .{};
    }

    pub fn deinit(self: *LocalScopeStack, allocator: std.mem.Allocator) void {
        for (self.frames.items) |*frame| {
            frame.deinit(allocator);
        }
        self.frames.deinit(allocator);
        self.* = .{};
    }

    pub fn pushScope(self: *LocalScopeStack, allocator: std.mem.Allocator) LocalError!void {
        if (self.frames.items.len >= max_scope_depth) return LocalError.MaxScopeDepth;
        try self.frames.append(allocator, .{});
    }

    /// Declares `name` as local to the current function frame, saving its
    /// pre-scope `(existed, value, exported)` state once per frame.
    pub fn declareLocal(
        self: *LocalScopeStack,
        allocator: std.mem.Allocator,
        store: *vars.Store,
        name: []const u8,
        value: ?[]const u8,
    ) LocalError!void {
        if (self.frames.items.len == 0) return LocalError.NotInFunction;
        if (!vars.isValidName(name)) return LocalError.InvalidIdentifier;

        const frame = &self.frames.items[self.frames.items.len - 1];
        if (!frame.saved.contains(name)) {
            const existing = store.get(name);
            const exported = store.isExported(name);
            const key_copy = try allocator.dupe(u8, name);
            errdefer allocator.free(key_copy);
            const val_copy: ?[]u8 = if (existing) |v| try allocator.dupe(u8, v) else null;
            errdefer if (val_copy) |vc| allocator.free(vc);

            try frame.saved.put(allocator, key_copy, .{
                .existed = existing != null,
                .prev_value = val_copy,
                .prev_exported = exported,
            });
        }

        if (value) |v| {
            try store.setLocal(name, v);
        } else if (store.get(name) == null) {
            try store.setLocal(name, "");
        }
    }

    /// Pops the top scope frame and restores all variables saved in it.
    pub fn popScope(
        self: *LocalScopeStack,
        allocator: std.mem.Allocator,
        store: *vars.Store,
    ) void {
        if (self.frames.items.len == 0) return;
        var frame = self.frames.pop().?;
        defer frame.deinit(allocator);

        var it = frame.saved.iterator();
        while (it.next()) |kv| {
            const name = kv.key_ptr.*;
            const sv = kv.value_ptr.*;
            if (!sv.existed) {
                store.unset(name);
                continue;
            }
            const pv = sv.prev_value orelse "";
            if (sv.prev_exported) {
                store.setExport(name, pv) catch {};
            } else {
                if (store.isExported(name)) {
                    store.unset(name);
                }
                store.setLocal(name, pv) catch {};
            }
        }
    }
};

// ===========================================================================
// 6. shift Helper
// ===========================================================================

pub const ShiftError = error{
    InvalidShiftCount,
    ShiftOutOfRange,
};

/// Shifts positional parameters by `count_arg` (default `1`).
pub fn computeShift(
    positional: []const []const u8,
    count_arg: ?[]const u8,
) ShiftError![]const []const u8 {
    const n: usize = if (count_arg) |arg| blk: {
        if (arg.len == 0) return ShiftError.InvalidShiftCount;
        for (arg) |ch| {
            if (!std.ascii.isDigit(ch)) return ShiftError.InvalidShiftCount;
        }
        break :blk std.fmt.parseInt(usize, arg, 10) catch return ShiftError.InvalidShiftCount;
    } else 1;

    if (n > positional.len) return ShiftError.ShiftOutOfRange;
    return positional[n..];
}

// ===========================================================================
// Unit Tests
// ===========================================================================

test "formatPrintf specifiers, flags, escapes, %b with \\c, and POSIX repetition" {
    const a = std.testing.allocator;

    const r1 = try formatPrintf(a, "%s", &.{"hello"});
    defer a.free(r1);
    try std.testing.expectEqualStrings("hello", r1);

    const r2 = try formatPrintf(a, "%04d", &.{"7"});
    defer a.free(r2);
    try std.testing.expectEqualStrings("0007", r2);

    const r3 = try formatPrintf(a, "%-6s|", &.{"hi"});
    defer a.free(r3);
    try std.testing.expectEqualStrings("hi    |", r3);

    const r4 = try formatPrintf(a, "%x %X %o", &.{ "255", "255", "64" });
    defer a.free(r4);
    try std.testing.expectEqualStrings("ff FF 100", r4);

    const r5 = try formatPrintf(a, "%.2f", &.{"3.14159"});
    defer a.free(r5);
    try std.testing.expectEqualStrings("3.14", r5);

    const r6 = try formatPrintf(a, "%b!", &.{"a\\nb\\cignored"});
    defer a.free(r6);
    try std.testing.expectEqualStrings("a\nb", r6);

    const r7 = try formatPrintf(a, "\\x41\\0101\\t\\n", &.{});
    defer a.free(r7);
    try std.testing.expectEqualStrings("AA\t\n", r7);

    // POSIX format-string reuse across multiple arguments.
    const r8 = try formatPrintf(a, "[%s=%d] ", &.{ "a", "1", "b", "2", "c" });
    defer a.free(r8);
    try std.testing.expectEqualStrings("[a=1] [b=2] [c=0] ", r8);

    // Format with no consuming specifiers must NOT repeat infinitely.
    const r9 = try formatPrintf(a, "100%%", &.{ "unused1", "unused2" });
    defer a.free(r9);
    try std.testing.expectEqualStrings("100%", r9);

    // Dynamic width/precision, +, space, %c, missing defaults, and errors.
    const r10 = try formatPrintf(a, "%+d|%-*s|%.*s|%c|%s|%u", &.{ "5", "4", "ok", "2", "abcd", "Z" });
    defer a.free(r10);
    try std.testing.expectEqualStrings("+5|ok  |ab|Z||0", r10);

    try std.testing.expectError(PrintfError.InvalidFormat, formatPrintf(a, "%q", &.{}));
    try std.testing.expectError(PrintfError.InvalidNumber, formatPrintf(a, "%d", &.{"nope"}));
}

fn writeAllFd(fd: i32, data: []const u8) !void {
    var rest = data;
    while (rest.len > 0) {
        const rc = linux.write(fd, rest.ptr, rest.len);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS) return error.WriteFailed;
        rest = rest[rc..];
    }
}

test "parseReadArgs, readLineFromFd via pipe2, and splitReadFields" {
    const a = std.testing.allocator;

    const o1 = try parseReadArgs(&.{ "-r", "-p", "Name: ", "-n", "4", "first", "second" });
    try std.testing.expect(o1.raw);
    try std.testing.expectEqualStrings("Name: ", o1.prompt.?);
    try std.testing.expectEqual(@as(?usize, 4), o1.max_chars);
    try std.testing.expectEqual(@as(usize, 2), o1.var_names.len);
    try std.testing.expectEqualStrings("first", o1.var_names[0]);
    try std.testing.expectEqualStrings("second", o1.var_names[1]);

    const o_default = try parseReadArgs(&.{});
    try std.testing.expectEqual(@as(usize, 1), o_default.var_names.len);
    try std.testing.expectEqualStrings("REPLY", o_default.var_names[0]);

    try std.testing.expectError(ReadError.InvalidIdentifier, parseReadArgs(&.{"1bad"}));

    // Raw mode preserves backslash.
    {
        var fds: [2]i32 = undefined;
        try std.testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
        defer _ = linux.close(fds[0]);
        try writeAllFd(fds[1], "a\\nb\n");
        _ = linux.close(fds[1]);
        const res = try readLineFromFd(a, fds[0], true, null);
        defer a.free(res.line);
        try std.testing.expectEqualStrings("a\\nb", res.line);
        try std.testing.expect(!res.eof);
    }

    // Non-raw mode strips escapes and joins backslash-newline continuations.
    {
        var fds: [2]i32 = undefined;
        try std.testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
        defer _ = linux.close(fds[0]);
        try writeAllFd(fds[1], "he\\\nllo\\ world\n");
        _ = linux.close(fds[1]);
        const res = try readLineFromFd(a, fds[0], false, null);
        defer a.free(res.line);
        try std.testing.expectEqualStrings("hello world", res.line);
        try std.testing.expect(!res.eof);
    }

    // -n 4 reads at most 4 characters.
    {
        var fds: [2]i32 = undefined;
        try std.testing.expectEqual(.SUCCESS, linux.errno(linux.pipe2(&fds, .{ .CLOEXEC = true })));
        defer _ = linux.close(fds[0]);
        try writeAllFd(fds[1], "abcdef\n");
        _ = linux.close(fds[1]);
        const res = try readLineFromFd(a, fds[0], true, 4);
        defer a.free(res.line);
        try std.testing.expectEqualStrings("abcd", res.line);
        try std.testing.expect(!res.eof);
    }

    // Multi-variable tail preservation.
    const fields = try splitReadFields(a, "  one   two   three four  ", " \t\n", 3);
    defer {
        for (fields) |f| a.free(f);
        a.free(fields);
    }
    try std.testing.expectEqual(@as(usize, 3), fields.len);
    try std.testing.expectEqualStrings("one", fields[0]);
    try std.testing.expectEqualStrings("two", fields[1]);
    try std.testing.expectEqualStrings("three four", fields[2]);
}

test "lookupCommand precedence, bypass, and resolveInPath rejects directories" {
    const a = std.testing.allocator;

    const tables: LookupTables = .{
        .builtins = &.{ "echo", "sh" },
        .functions = &.{"sh"},
        .aliases = &.{.{ .name = "sh", .value = "sh -e" }},
        .path_env = "/nonexistent:/bin:/usr/bin",
    };

    // Alias wins over function, builtin, and external.
    const k_alias = try lookupCommand(a, "sh", tables, false);
    try std.testing.expect(k_alias == .alias);
    try std.testing.expectEqualStrings("sh -e", k_alias.alias);

    const t_alias_short = try formatTypeLine(a, "sh", k_alias, true);
    defer a.free(t_alias_short);
    try std.testing.expectEqualStrings("alias", t_alias_short);

    // Function wins over builtin and external.
    const fn_only: LookupTables = .{
        .builtins = tables.builtins,
        .functions = tables.functions,
        .aliases = &.{},
        .path_env = tables.path_env,
    };
    const k_fn = try lookupCommand(a, "sh", fn_only, false);
    try std.testing.expect(k_fn == .function);

    // bypass_functions_and_aliases skips alias and function, hitting builtin.
    const k_builtin = try lookupCommand(a, "sh", tables, true);
    try std.testing.expect(k_builtin == .builtin);

    const t_builtin = try formatTypeLine(a, "echo", .builtin, false);
    defer a.free(t_builtin);
    try std.testing.expectEqualStrings("echo is a shell builtin", t_builtin);

    // External resolution finds /bin/sh when not shadowed.
    const ext_only: LookupTables = .{
        .builtins = &.{},
        .functions = &.{},
        .aliases = &.{},
        .path_env = "/nonexistent:/bin:/usr/bin",
    };
    const k_ext = try lookupCommand(a, "sh", ext_only, false);
    defer if (k_ext == .external) a.free(k_ext.external);
    try std.testing.expect(k_ext == .external);
    try std.testing.expectEqualStrings("/bin/sh", k_ext.external);

    const t_ext = try formatTypeLine(a, "sh", k_ext, false);
    defer a.free(t_ext);
    try std.testing.expectEqualStrings("sh is /bin/sh", t_ext);

    const t_ext_short = try formatTypeLine(a, "sh", k_ext, true);
    defer a.free(t_ext_short);
    try std.testing.expectEqualStrings("file", t_ext_short);

    // Directories on PATH must never match as executable commands.
    const dir_hit = try resolveInPath(a, "/", "bin");
    try std.testing.expect(dir_hit == null);
    const abs_dir_hit = try resolveInPath(a, "/bin", "/bin");
    try std.testing.expect(abs_dir_hit == null);

    // Not found.
    const k_miss = try lookupCommand(a, "definitely_no_such_cmd_izhyll", ext_only, false);
    try std.testing.expect(k_miss == .not_found);
    const t_miss_short = try formatTypeLine(a, "x", k_miss, true);
    defer a.free(t_miss_short);
    try std.testing.expectEqualStrings("", t_miss_short);
}

test "LocalScopeStack nested shadowing, mutation, restore, and outside-function guard" {
    const a = std.testing.allocator;
    var store = vars.Store.init(a);
    defer store.deinit();

    var stack = LocalScopeStack.init();
    defer stack.deinit(a);

    // Refuses declareLocal outside a function.
    try std.testing.expectError(LocalError.NotInFunction, stack.declareLocal(a, &store, "X", "1"));

    try store.setLocal("OUTER", "orig");
    try store.setExport("EXP", "global");

    // Outer function scope.
    try stack.pushScope(a);
    try stack.declareLocal(a, &store, "OUTER", "lvl1");
    try stack.declareLocal(a, &store, "OUTER", "lvl1b"); // second local must NOT overwrite saved "orig"
    try stack.declareLocal(a, &store, "EXP", "local_exp");
    try stack.declareLocal(a, &store, "ONLY_F1", "hello");
    try store.setLocal("ONLY_F1", "mutated1");

    try std.testing.expectEqualStrings("lvl1b", store.get("OUTER").?);
    try std.testing.expectEqualStrings("local_exp", store.get("EXP").?);
    try std.testing.expectEqualStrings("mutated1", store.get("ONLY_F1").?);

    // Nested inner function scope.
    try stack.pushScope(a);
    try stack.declareLocal(a, &store, "OUTER", "lvl2");
    try stack.declareLocal(a, &store, "ONLY_F2", "inner");
    try store.setExport("ONLY_F1", "from_inner"); // not declared local in inner -> leaks to outer scope!
    try std.testing.expectEqualStrings("lvl2", store.get("OUTER").?);

    // Pop inner scope: OUTER restored to lvl1b, ONLY_F2 unset, ONLY_F1 stays modified.
    stack.popScope(a, &store);
    try std.testing.expectEqualStrings("lvl1b", store.get("OUTER").?);
    try std.testing.expect(store.get("ONLY_F2") == null);
    try std.testing.expectEqualStrings("from_inner", store.get("ONLY_F1").?);

    // Pop outer scope: OUTER restored to orig, EXP restored with exported=true, ONLY_F1 unset.
    stack.popScope(a, &store);
    try std.testing.expectEqualStrings("orig", store.get("OUTER").?);
    try std.testing.expectEqualStrings("global", store.get("EXP").?);
    try std.testing.expect(store.isExported("EXP"));
    try std.testing.expect(store.get("ONLY_F1") == null);
    try std.testing.expect(!store.isExported("ONLY_F1"));

    // Outside function again.
    try std.testing.expectError(LocalError.NotInFunction, stack.declareLocal(a, &store, "X", "1"));
}

test "computeShift default, N, 0, and error cases" {
    const pos: []const []const u8 = &.{ "one", "two", "three" };

    const s1 = try computeShift(pos, null);
    try std.testing.expectEqual(@as(usize, 2), s1.len);
    try std.testing.expectEqualStrings("two", s1[0]);

    const s0 = try computeShift(pos, "0");
    try std.testing.expectEqual(@as(usize, 3), s0.len);

    const s3 = try computeShift(pos, "3");
    try std.testing.expectEqual(@as(usize, 0), s3.len);

    try std.testing.expectError(ShiftError.ShiftOutOfRange, computeShift(pos, "4"));
    try std.testing.expectError(ShiftError.InvalidShiftCount, computeShift(pos, "-1"));
    try std.testing.expectError(ShiftError.InvalidShiftCount, computeShift(pos, "abc"));
    try std.testing.expectError(ShiftError.InvalidShiftCount, computeShift(pos, ""));
}

test "readSourceFile loads temp script and rejects directory" {
    const a = std.testing.allocator;
    const pid = linux.getpid();
    var dir_buf: [128]u8 = undefined;
    var sub_buf: [160]u8 = undefined;
    var file_buf: [160]u8 = undefined;

    // Prefer /tmp, fall back to .zig-cache if /tmp is read-only under Landlock.
    var base: []const u8 = std.fmt.bufPrintSentinel(&dir_buf, "/tmp/izhyll_bext_{d}", .{pid}, 0) catch unreachable;
    var mkdir_rc = linux.mkdir(@ptrCast(base.ptr), 0o700);
    if (linux.errno(mkdir_rc) != .SUCCESS) {
        base = std.fmt.bufPrintSentinel(&dir_buf, ".zig-cache/izhyll_bext_{d}", .{pid}, 0) catch unreachable;
        mkdir_rc = linux.mkdir(@ptrCast(base.ptr), 0o700);
        try std.testing.expectEqual(.SUCCESS, linux.errno(mkdir_rc));
    }
    const base_z: [*:0]const u8 = @ptrCast(base.ptr);
    defer _ = linux.rmdir(base_z);

    const sub = std.fmt.bufPrintSentinel(&sub_buf, "{s}/subdir", .{base}, 0) catch unreachable;
    try std.testing.expectEqual(.SUCCESS, linux.errno(linux.mkdir(sub.ptr, 0o700)));
    defer _ = linux.rmdir(sub.ptr);

    const script_path = std.fmt.bufPrintSentinel(&file_buf, "{s}/hello.sh", .{base}, 0) catch unreachable;
    const fd_rc = linux.open(script_path.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
    try std.testing.expectEqual(.SUCCESS, linux.errno(fd_rc));
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.unlink(script_path.ptr);
    try writeAllFd(fd, "echo from source\n");
    _ = linux.close(fd);

    // Load bare name via cwd.
    const res = try readSourceFile(a, base, "", "hello.sh");
    defer a.free(res.resolved_path);
    defer a.free(res.contents);
    try std.testing.expectEqualStrings("echo from source\n", res.contents);
    try std.testing.expect(std.mem.endsWith(u8, res.resolved_path, "/hello.sh"));

    // Load bare name via PATH when cwd differs.
    const res_path = try readSourceFile(a, "/nonexistent_cwd", base, "hello.sh");
    defer a.free(res_path.resolved_path);
    defer a.free(res_path.contents);
    try std.testing.expectEqualStrings("echo from source\n", res_path.contents);

    // Directory must be rejected (bare name via cwd, relative path with '/', and absolute path).
    try std.testing.expectError(SourceError.IsDirectory, readSourceFile(a, base, "", "subdir"));
    try std.testing.expectError(SourceError.IsDirectory, readSourceFile(a, ".", "", sub));
    try std.testing.expectError(SourceError.IsDirectory, readSourceFile(a, base, "", "/bin"));
    try std.testing.expectError(SourceError.FileNotFound, readSourceFile(a, base, "", "missing_script.sh"));
    try std.testing.expectError(SourceError.EmptyTarget, readSourceFile(a, base, "", ""));
}
