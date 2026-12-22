//! Persistent secret-redacting shell history and safe auto-quoting tab completion.
//! Uses raw `std.os.linux` syscalls with zero libc dependency.
const std = @import("std");
const receipt = @import("receipt.zig");
const linux = std.os.linux;

pub const default_max_entries: usize = 2000;
const max_history_file_bytes: usize = 4 * 1024 * 1024;
const max_candidates: usize = 256;
const max_git_ref_depth: usize = 32;

const extra_sensitive_keys = [_][]const u8{
    "PRIVATE_KEY",
};

const token_prefixes = [_][]const u8{
    "ghp_",
    "gho_",
    "github_pat_",
    "sk-",
    "AIza",
    "xoxb-",
    "xoxp-",
    "AKIA",
};

const git_branch_subcommands = [_][]const u8{
    "checkout",
    "switch",
    "merge",
    "rebase",
    "branch",
};

// ---------------------------------------------------------------------------
// Secret Redaction for History
// ---------------------------------------------------------------------------

fn isHistoryWhitespace(c: u8) bool {
    return c == ' ' or c == '\t' or c == 0x0b or c == 0x0c;
}

fn isQuote(c: u8) bool {
    return c == '"' or c == '\'';
}

fn startsWithTokenPrefix(s: []const u8) bool {
    for (token_prefixes) |prefix| {
        if (std.mem.startsWith(u8, s, prefix)) return true;
    }
    return false;
}

fn containsExtraSensitiveKey(key: []const u8) bool {
    if (key.len == 0 or key.len > 128) return false;
    var upper_buf: [128]u8 = undefined;
    for (key, 0..) |c, i| upper_buf[i] = std.ascii.toUpper(c);
    const upper = upper_buf[0..key.len];
    for (extra_sensitive_keys) |needle| {
        if (std.mem.indexOf(u8, upper, needle) != null) return true;
    }
    return false;
}

fn isBearerMarker(tok: []const u8) bool {
    const trimmed = if (tok.len > 0 and isQuote(tok[0])) tok[1..] else tok;
    if (std.ascii.eqlIgnoreCase(trimmed, "Bearer")) return true;
    if (trimmed.len >= 7 and std.ascii.eqlIgnoreCase(trimmed[trimmed.len - 7 ..], ":Bearer")) return true;
    return false;
}

fn redactUrlToken(allocator: std.mem.Allocator, tok: []const u8) !?[]u8 {
    const scheme_sep = std.mem.indexOf(u8, tok, "://") orelse return null;
    const after_scheme = scheme_sep + 3;
    if (after_scheme >= tok.len) return null;
    if (!startsWithTokenPrefix(tok[after_scheme..])) return null;

    var end = after_scheme;
    while (end < tok.len) : (end += 1) {
        const c = tok[end];
        if (c == '@' or c == '/' or c == '?' or c == '#' or isQuote(c)) break;
    }
    const out = try std.fmt.allocPrint(allocator, "{s}[REDACTED]{s}", .{ tok[0..after_scheme], tok[end..] });
    return out;
}

fn redactStandaloneTokenPrefix(allocator: std.mem.Allocator, tok: []const u8) !?[]u8 {
    var start: usize = 0;
    var end: usize = tok.len;
    if (start < end and isQuote(tok[start])) start += 1;
    if (end > start and isQuote(tok[end - 1])) end -= 1;
    if (start >= end) return null;
    if (!startsWithTokenPrefix(tok[start..end])) return null;
    const out = try std.fmt.allocPrint(allocator, "{s}[REDACTED]{s}", .{ tok[0..start], tok[end..] });
    return out;
}

fn redactSingleToken(allocator: std.mem.Allocator, tok: []const u8) ![]u8 {
    if (std.mem.indexOfScalar(u8, tok, '=')) |eq| {
        const key = tok[0..eq];
        if (containsExtraSensitiveKey(key)) {
            return std.fmt.allocPrint(allocator, "{s}=[REDACTED]", .{key});
        }
        const by_receipt = try receipt.redactArg(allocator, tok);
        if (!std.mem.eql(u8, by_receipt, tok)) return by_receipt;
        allocator.free(by_receipt);

        const val = tok[eq + 1 ..];
        var vstart: usize = 0;
        var vend: usize = val.len;
        if (vstart < vend and isQuote(val[vstart])) vstart += 1;
        if (vend > vstart and isQuote(val[vend - 1])) vend -= 1;
        if (vstart < vend and startsWithTokenPrefix(val[vstart..vend])) {
            return std.fmt.allocPrint(allocator, "{s}={s}[REDACTED]{s}", .{ key, val[0..vstart], val[vend..] });
        }
        if (try redactUrlToken(allocator, val)) |redacted_val| {
            defer allocator.free(redacted_val);
            return std.fmt.allocPrint(allocator, "{s}={s}", .{ key, redacted_val });
        }
        return allocator.dupe(u8, tok);
    }

    if (try redactStandaloneTokenPrefix(allocator, tok)) |redacted| return redacted;
    if (try redactUrlToken(allocator, tok)) |redacted| return redacted;
    return receipt.redactArg(allocator, tok);
}

/// Sanitizes a shell command line for history persistence:
/// - strips raw `\r` and `\n` control characters so each command stays on one line
/// - preserves whitespace between tokens
/// - redacts sensitive `KEY=VALUE` assignments, `Bearer <token>`, and known token prefixes
pub fn sanitizeHistoryLine(allocator: std.mem.Allocator, raw_line: []const u8) ![]u8 {
    const has_crlf = std.mem.indexOfAny(u8, raw_line, "\r\n") != null;
    var stripped_owned: ?[]u8 = null;
    defer if (stripped_owned) |buf| allocator.free(buf);

    const line = if (has_crlf) blk: {
        var tmp: std.ArrayList(u8) = .empty;
        errdefer tmp.deinit(allocator);
        try tmp.ensureTotalCapacity(allocator, raw_line.len);
        for (raw_line) |c| {
            if (c != '\r' and c != '\n') tmp.appendAssumeCapacity(c);
        }
        const owned = try tmp.toOwnedSlice(allocator);
        stripped_owned = owned;
        break :blk owned;
    } else raw_line;

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.ensureTotalCapacity(allocator, line.len);

    var i: usize = 0;
    var redact_next_bearer = false;
    while (i < line.len) {
        if (isHistoryWhitespace(line[i])) {
            const ws_start = i;
            while (i < line.len and isHistoryWhitespace(line[i])) : (i += 1) {}
            try out.appendSlice(allocator, line[ws_start..i]);
            continue;
        }

        const tok_start = i;
        while (i < line.len and !isHistoryWhitespace(line[i])) : (i += 1) {}
        const tok = line[tok_start..i];

        if (redact_next_bearer) {
            redact_next_bearer = false;
            if (tok.len == 1 and isQuote(tok[0])) {
                try out.appendSlice(allocator, tok);
                continue;
            }
            const trailing_quote: []const u8 = if (tok.len > 1 and isQuote(tok[tok.len - 1])) tok[tok.len - 1 ..] else "";
            try out.appendSlice(allocator, "[REDACTED]");
            try out.appendSlice(allocator, trailing_quote);
            continue;
        }

        if (isBearerMarker(tok)) {
            redact_next_bearer = true;
            try out.appendSlice(allocator, tok);
            continue;
        }

        const redacted = try redactSingleToken(allocator, tok);
        defer allocator.free(redacted);
        try out.appendSlice(allocator, redacted);
    }

    return out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Raw Linux FS Helpers
// ---------------------------------------------------------------------------

fn isDir(path_z: [:0]const u8) bool {
    var stx: linux.Statx = undefined;
    const rc = linux.statx(linux.AT.FDCWD, path_z.ptr, 0, .{ .TYPE = true }, &stx);
    if (linux.errno(rc) != .SUCCESS) return false;
    return (stx.mode & linux.S.IFMT) == linux.S.IFDIR;
}

fn writeAllFd(fd: i32, data: []const u8) !void {
    var offset: usize = 0;
    while (offset < data.len) {
        const rc = linux.write(fd, data[offset..].ptr, data.len - offset);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS or rc == 0) return error.IoError;
        offset += rc;
    }
}

fn ensureParentDirs(allocator: std.mem.Allocator, path: []const u8) !void {
    const last_slash = std.mem.lastIndexOfScalar(u8, path, '/') orelse return;
    if (last_slash == 0) return;
    const parent = path[0..last_slash];

    var i: usize = 1;
    while (i <= parent.len) : (i += 1) {
        if (i < parent.len and parent[i] != '/') continue;
        if (parent[i - 1] == '/') continue;
        const prefix_z = try allocator.dupeZ(u8, parent[0..i]);
        defer allocator.free(prefix_z);
        const rc = linux.mkdir(prefix_z.ptr, 0o700);
        const err = linux.errno(rc);
        if (err != .SUCCESS and err != .EXIST) return error.MkdirFailed;
    }
}

/// Opens (creating it, 0600) the history file for appending. Must run before
/// Landlock: the file lies outside every workspace.
pub fn openHistoryForAppend(allocator: std.mem.Allocator, path: []const u8) !i32 {
    try ensureParentDirs(allocator, path);
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const fd_rc = linux.open(
        path_z.ptr,
        .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true },
        0o600,
    );
    if (linux.errno(fd_rc) != .SUCCESS) return error.OpenFailed;
    return @intCast(fd_rc);
}

/// One write per entry, so concurrent sessions do not interleave lines.
pub fn appendHistoryLine(allocator: std.mem.Allocator, fd: i32, line: []const u8) !void {
    const bytes = try std.mem.concat(allocator, u8, &.{ line, "\n" });
    defer allocator.free(bytes);
    try writeAllFd(fd, bytes);
}

fn appendLineToFile(allocator: std.mem.Allocator, path: []const u8, line: []const u8) !void {
    const fd = try openHistoryForAppend(allocator, path);
    defer _ = linux.close(fd);
    try appendHistoryLine(allocator, fd, line);
}

fn readFileCapped(allocator: std.mem.Allocator, path: []const u8, max_bytes: usize) !?[]u8 {
    const path_z = try allocator.dupeZ(u8, path);
    defer allocator.free(path_z);

    const fd_rc = linux.open(path_z.ptr, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    const open_err = linux.errno(fd_rc);
    if (open_err != .SUCCESS) {
        if (open_err == .NOENT or open_err == .NOTDIR) return null;
        return error.OpenFailed;
    }
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var skipped_partial_line = false;
    const end_rc = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(end_rc) == .SUCCESS and end_rc > max_bytes) {
        const start_off: i64 = @intCast(end_rc - max_bytes);
        if (linux.errno(linux.lseek(fd, start_off, linux.SEEK.SET)) == .SUCCESS) {
            skipped_partial_line = true;
        } else {
            _ = linux.lseek(fd, 0, linux.SEEK.SET);
        }
    } else {
        _ = linux.lseek(fd, 0, linux.SEEK.SET);
    }

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var chunk: [8192]u8 = undefined;
    while (out.items.len < max_bytes) {
        const remaining = max_bytes - out.items.len;
        const to_read = @min(remaining, chunk.len);
        const rc = linux.read(fd, &chunk, to_read);
        const err = linux.errno(rc);
        if (err == .INTR) continue;
        if (err != .SUCCESS) return error.ReadFailed;
        if (rc == 0) break;
        try out.appendSlice(allocator, chunk[0..rc]);
    }

    if (skipped_partial_line) {
        if (std.mem.indexOfScalar(u8, out.items, '\n')) |nl| {
            const tail = out.items[nl + 1 ..];
            std.mem.copyForwards(u8, out.items[0..tail.len], tail);
            out.items.len = tail.len;
        } else {
            out.items.len = 0;
        }
    }

    return try out.toOwnedSlice(allocator);
}

// ---------------------------------------------------------------------------
// Persistent Bounded History Store
// ---------------------------------------------------------------------------

/// Builds `"{home_dir}/.local/share/izhyll/history"`.
pub fn defaultHistoryPath(allocator: std.mem.Allocator, home_dir: []const u8) ![]u8 {
    const trimmed = std.mem.trimEnd(u8, home_dir, "/");
    return std.fmt.allocPrint(allocator, "{s}/.local/share/izhyll/history", .{trimmed});
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;
    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        if (std.ascii.eqlIgnoreCase(haystack[i .. i + needle.len], needle)) return true;
    }
    return false;
}

pub const HistoryStore = struct {
    entries: std.ArrayList([]u8) = .empty,
    max_entries: usize = default_max_entries,

    pub fn init(max_entries: usize) HistoryStore {
        return .{
            .entries = .empty,
            .max_entries = max_entries,
        };
    }

    pub fn deinit(self: *HistoryStore, allocator: std.mem.Allocator) void {
        for (self.entries.items) |entry| allocator.free(entry);
        self.entries.deinit(allocator);
        self.entries = .empty;
    }

    fn trimToBound(self: *HistoryStore, allocator: std.mem.Allocator) void {
        if (self.entries.items.len <= self.max_entries) return;
        const drop_count = self.entries.items.len - self.max_entries;
        for (self.entries.items[0..drop_count]) |entry| allocator.free(entry);
        const keep_count = self.entries.items.len - drop_count;
        std.mem.copyForwards(
            []u8,
            self.entries.items[0..keep_count],
            self.entries.items[drop_count..],
        );
        self.entries.items.len = keep_count;
    }

    /// Loads history lines from `path` via raw `std.os.linux` syscalls.
    /// Returns `0` when the file does not exist. Reads at most 4 MiB and keeps
    /// at most `max_entries` newest entries.
    pub fn loadFromFile(self: *HistoryStore, allocator: std.mem.Allocator, path: []const u8) !usize {
        if (self.max_entries == 0) return 0;
        const raw = (try readFileCapped(allocator, path, max_history_file_bytes)) orelse return 0;
        defer allocator.free(raw);

        var lines: std.ArrayList([]const u8) = .empty;
        defer lines.deinit(allocator);

        var it = std.mem.splitScalar(u8, raw, '\n');
        while (it.next()) |raw_line| {
            const line = std.mem.trimEnd(u8, raw_line, "\r");
            if (line.len == 0) continue;
            try lines.append(allocator, line);
        }

        const start = if (lines.items.len > self.max_entries)
            lines.items.len - self.max_entries
        else
            0;

        var loaded: usize = 0;
        for (lines.items[start..]) |line| {
            const clean = try sanitizeHistoryLine(allocator, line);
            if (clean.len == 0) {
                allocator.free(clean);
                continue;
            }
            errdefer allocator.free(clean);
            try self.entries.append(allocator, clean);
            loaded += 1;
        }
        self.trimToBound(allocator);
        return loaded;
    }

    /// Records a command line applying `ignorespace`, secret sanitization,
    /// `ignoredups`, bounded eviction, and optional append-only persistence.
    pub fn record(
        self: *HistoryStore,
        allocator: std.mem.Allocator,
        raw_line: []const u8,
        persist_path: ?[]const u8,
    ) !bool {
        if (raw_line.len == 0 or raw_line[0] == ' ') return false;
        if (std.mem.trim(u8, raw_line, " \t\r\n").len == 0) return false;

        const clean = try sanitizeHistoryLine(allocator, raw_line);
        errdefer allocator.free(clean);
        if (clean.len == 0 or std.mem.trim(u8, clean, " \t").len == 0) {
            allocator.free(clean);
            return false;
        }

        if (self.entries.items.len > 0 and
            std.mem.eql(u8, self.entries.items[self.entries.items.len - 1], clean))
        {
            allocator.free(clean);
            return false;
        }

        if (persist_path) |path| {
            try appendLineToFile(allocator, path, clean);
        }

        if (self.max_entries == 0) {
            allocator.free(clean);
            return true;
        }

        try self.entries.append(allocator, clean);
        self.trimToBound(allocator);
        return true;
    }

    /// Returns up to `limit` matching entries starting with `prefix`, newest first.
    /// Caller owns only the returned outer slice.
    pub fn searchPrefix(
        self: *const HistoryStore,
        allocator: std.mem.Allocator,
        prefix: []const u8,
        limit: usize,
    ) ![][]const u8 {
        var results: std.ArrayList([]const u8) = .empty;
        errdefer results.deinit(allocator);
        if (limit == 0) return results.toOwnedSlice(allocator);

        var i = self.entries.items.len;
        while (i > 0 and results.items.len < limit) {
            i -= 1;
            const entry = self.entries.items[i];
            if (std.mem.startsWith(u8, entry, prefix)) {
                try results.append(allocator, entry);
            }
        }
        return results.toOwnedSlice(allocator);
    }

    /// Returns up to `limit` entries containing `needle` (case-insensitive), newest first.
    /// Caller owns only the returned outer slice.
    pub fn searchSubstring(
        self: *const HistoryStore,
        allocator: std.mem.Allocator,
        needle: []const u8,
        limit: usize,
    ) ![][]const u8 {
        var results: std.ArrayList([]const u8) = .empty;
        errdefer results.deinit(allocator);
        if (limit == 0) return results.toOwnedSlice(allocator);

        var i = self.entries.items.len;
        while (i > 0 and results.items.len < limit) {
            i -= 1;
            const entry = self.entries.items[i];
            if (containsIgnoreCase(entry, needle)) {
                try results.append(allocator, entry);
            }
        }
        return results.toOwnedSlice(allocator);
    }
};

// ---------------------------------------------------------------------------
// Safe Auto-Quoting Tab Completion
// ---------------------------------------------------------------------------

pub const CandidateKind = enum {
    builtin,
    alias,
    function,
    command,
    file,
    directory,
    git_branch,
};

pub const Candidate = struct {
    text: []u8,
    display: []u8,
    kind: CandidateKind,

    pub fn deinit(self: *Candidate, allocator: std.mem.Allocator) void {
        allocator.free(self.text);
        allocator.free(self.display);
    }
};

pub const CompletionContext = struct {
    cwd: []const u8,
    home_dir: []const u8 = "",
    path_env: []const u8 = "/usr/bin:/bin",
    builtins: []const []const u8 = &.{},
    aliases: []const []const u8 = &.{},
    functions: []const []const u8 = &.{},
};

pub const CompletionResult = struct {
    replace_start: usize,
    replace_end: usize,
    common_prefix: []u8,
    candidates: []Candidate,

    pub fn deinit(self: *CompletionResult, allocator: std.mem.Allocator) void {
        allocator.free(self.common_prefix);
        for (self.candidates) |*c| c.deinit(allocator);
        allocator.free(self.candidates);
    }
};

fn isSafeUnquotedChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.' or c == '/' or c == ':' or c == '-';
}

/// Leaves `[A-Za-z0-9_./:-]` unquoted; wraps anything else in POSIX single quotes,
/// escaping embedded `'` as `'\''`.
pub fn shellQuoteIfNeeded(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var needs_quote = false;
    for (raw) |c| {
        if (!isSafeUnquotedChar(c)) {
            needs_quote = true;
            break;
        }
    }
    if (!needs_quote) return allocator.dupe(u8, raw);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    try out.append(allocator, '\'');
    for (raw) |c| {
        if (c == '\'') {
            try out.appendSlice(allocator, "'\\''");
        } else {
            try out.append(allocator, c);
        }
    }
    try out.append(allocator, '\'');
    return out.toOwnedSlice(allocator);
}

fn quotePathPreservingTilde(allocator: std.mem.Allocator, raw_path: []const u8) ![]u8 {
    if (std.mem.startsWith(u8, raw_path, "~/")) {
        const quoted_tail = try shellQuoteIfNeeded(allocator, raw_path[2..]);
        defer allocator.free(quoted_tail);
        return std.fmt.allocPrint(allocator, "~/{s}", .{quoted_tail});
    }
    return shellQuoteIfNeeded(allocator, raw_path);
}

const ParsedInput = struct {
    replace_start: usize,
    word_index: usize,
    cmd: []const u8,
    subcmd: []const u8,
    prefix: []u8,
};

fn unquoteToken(allocator: std.mem.Allocator, raw: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        const c = raw[i];
        if (in_single) {
            if (c == '\'') {
                in_single = false;
            } else {
                try out.append(allocator, c);
            }
        } else if (in_double) {
            if (c == '"') {
                in_double = false;
            } else if (c == '\\' and i + 1 < raw.len) {
                i += 1;
                try out.append(allocator, raw[i]);
            } else {
                try out.append(allocator, c);
            }
        } else {
            if (c == '\'') {
                in_single = true;
            } else if (c == '"') {
                in_double = true;
            } else if (c == '\\' and i + 1 < raw.len) {
                i += 1;
                try out.append(allocator, raw[i]);
            } else {
                try out.append(allocator, c);
            }
        }
    }
    return out.toOwnedSlice(allocator);
}

fn parseCommandSegment(allocator: std.mem.Allocator, line: []const u8, cursor: usize) !ParsedInput {
    const before = line[0..cursor];
    var seg_start: usize = 0;
    var in_single = false;
    var in_double = false;
    var i: usize = 0;
    while (i < before.len) : (i += 1) {
        const c = before[i];
        if (in_single) {
            if (c == '\'') in_single = false;
            continue;
        }
        if (in_double) {
            if (c == '\\' and i + 1 < before.len) {
                i += 1;
                continue;
            }
            if (c == '"') in_double = false;
            continue;
        }
        if (c == '\\' and i + 1 < before.len) {
            i += 1;
            continue;
        }
        if (c == '\'') {
            in_single = true;
        } else if (c == '"') {
            in_double = true;
        } else if (c == ';' or c == '|') {
            if (c == '|' and i + 1 < before.len and before[i + 1] == '|') {
                i += 1;
            }
            seg_start = i + 1;
        } else if (c == '&' and i + 1 < before.len and before[i + 1] == '&') {
            i += 1;
            seg_start = i + 1;
        }
    }

    const Span = struct { start: usize, end: usize };
    var spans: std.ArrayList(Span) = .empty;
    defer spans.deinit(allocator);

    in_single = false;
    in_double = false;
    i = seg_start;
    while (i < before.len) {
        while (i < before.len and isHistoryWhitespace(before[i])) : (i += 1) {}
        if (i >= before.len) break;
        const wstart = i;
        while (i < before.len) : (i += 1) {
            const c = before[i];
            if (in_single) {
                if (c == '\'') in_single = false;
            } else if (in_double) {
                if (c == '\\' and i + 1 < before.len) {
                    i += 1;
                } else if (c == '"') {
                    in_double = false;
                }
            } else {
                if (c == '\\' and i + 1 < before.len) {
                    i += 1;
                } else if (c == '\'') {
                    in_single = true;
                } else if (c == '"') {
                    in_double = true;
                } else if (isHistoryWhitespace(c)) {
                    break;
                }
            }
        }
        try spans.append(allocator, .{ .start = wstart, .end = i });
    }

    const ends_with_unquoted_ws = before.len > seg_start and
        !in_single and !in_double and isHistoryWhitespace(before[before.len - 1]) and
        !(before.len >= seg_start + 2 and before[before.len - 2] == '\\');

    var replace_start = cursor;
    var word_index: usize = spans.items.len;
    var raw_prefix: []const u8 = "";

    if (!ends_with_unquoted_ws and spans.items.len > 0) {
        const last = spans.items[spans.items.len - 1];
        replace_start = last.start;
        word_index = spans.items.len - 1;
        raw_prefix = before[last.start..last.end];
    }

    const cmd = if (spans.items.len > 0 and word_index > 0)
        before[spans.items[0].start..spans.items[0].end]
    else
        "";
    const subcmd = if (spans.items.len > 1 and word_index > 1)
        before[spans.items[1].start..spans.items[1].end]
    else
        "";

    const prefix = try unquoteToken(allocator, raw_prefix);
    return .{
        .replace_start = replace_start,
        .word_index = word_index,
        .cmd = cmd,
        .subcmd = subcmd,
        .prefix = prefix,
    };
}

fn isGitBranchSubcommand(subcmd: []const u8) bool {
    for (git_branch_subcommands) |sc| {
        if (std.mem.eql(u8, subcmd, sc)) return true;
    }
    return false;
}

fn computeCommonPrefix(allocator: std.mem.Allocator, candidates: []const Candidate) ![]u8 {
    if (candidates.len == 0) return allocator.dupe(u8, "");
    const first = candidates[0].text;
    var len = first.len;
    for (candidates[1..]) |cand| {
        const max_cmp = @min(len, cand.text.len);
        var j: usize = 0;
        while (j < max_cmp and first[j] == cand.text[j]) : (j += 1) {}
        len = j;
        if (len == 0) break;
    }
    return allocator.dupe(u8, first[0..len]);
}

fn appendCandidateUnique(
    allocator: std.mem.Allocator,
    list: *std.ArrayList(Candidate),
    seen: *std.StringHashMapUnmanaged(void),
    text: []u8,
    display: []u8,
    kind: CandidateKind,
) !void {
    if (seen.contains(display)) {
        allocator.free(text);
        allocator.free(display);
        return;
    }
    errdefer {
        allocator.free(text);
        allocator.free(display);
    }
    try seen.put(allocator, display, {});
    errdefer _ = seen.remove(display);
    try list.append(allocator, .{
        .text = text,
        .display = display,
        .kind = kind,
    });
}

fn sortAndCapCandidates(allocator: std.mem.Allocator, list: *std.ArrayList(Candidate)) ![]Candidate {
    std.mem.sort(Candidate, list.items, {}, struct {
        fn lt(_: void, a: Candidate, b: Candidate) bool {
            const ord = std.mem.order(u8, a.display, b.display);
            if (ord != .eq) return ord == .lt;
            return std.mem.order(u8, a.text, b.text) == .lt;
        }
    }.lt);

    if (list.items.len > max_candidates) {
        for (list.items[max_candidates..]) |*c| c.deinit(allocator);
        list.items.len = max_candidates;
    }
    return list.toOwnedSlice(allocator);
}

fn completeCommands(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    ctx: CompletionContext,
    list: *std.ArrayList(Candidate),
    seen: *std.StringHashMapUnmanaged(void),
) !void {
    const groups = [_]struct { items: []const []const u8, kind: CandidateKind }{
        .{ .items = ctx.builtins, .kind = .builtin },
        .{ .items = ctx.aliases, .kind = .alias },
        .{ .items = ctx.functions, .kind = .function },
    };
    for (groups) |group| {
        for (group.items) |name| {
            if (!std.mem.startsWith(u8, name, prefix)) continue;
            const text = try shellQuoteIfNeeded(allocator, name);
            errdefer allocator.free(text);
            const display = try allocator.dupe(u8, name);
            try appendCandidateUnique(allocator, list, seen, text, display, group.kind);
        }
    }

    var dir_it = std.mem.splitScalar(u8, ctx.path_env, ':');
    while (dir_it.next()) |dir_raw| {
        if (dir_raw.len == 0) continue;
        const dir_z = try allocator.dupeZ(u8, dir_raw);
        defer allocator.free(dir_z);

        const fd_rc = linux.open(dir_z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
        if (linux.errno(fd_rc) != .SUCCESS) continue;
        const fd: i32 = @intCast(fd_rc);
        defer _ = linux.close(fd);

        var buf: [8192]u8 align(@alignOf(linux.dirent64)) = undefined;
        while (true) {
            const n = linux.getdents64(fd, &buf, buf.len);
            if (linux.errno(n) != .SUCCESS or n == 0) break;
            var off: usize = 0;
            while (off < n) {
                const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
                const reclen = ent.reclen;
                if (reclen == 0) break;
                const np: [*:0]const u8 = @ptrCast(buf[off + @offsetOf(linux.dirent64, "name") ..].ptr);
                const name = std.mem.span(np);
                off += reclen;

                if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
                if (!std.mem.startsWith(u8, name, prefix)) continue;
                if (seen.contains(name)) continue;
                if (ent.type == linux.DT.DIR) continue;

                const dir_trimmed = std.mem.trimEnd(u8, dir_raw, "/");
                const full_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ dir_trimmed, name }, 0);
                defer allocator.free(full_z);

                if (ent.type == linux.DT.UNKNOWN or ent.type == linux.DT.LNK) {
                    if (isDir(full_z)) continue;
                }
                if (linux.errno(linux.access(full_z.ptr, linux.X_OK)) != .SUCCESS) continue;

                const text = try shellQuoteIfNeeded(allocator, name);
                errdefer allocator.free(text);
                const display = try allocator.dupe(u8, name);
                try appendCandidateUnique(allocator, list, seen, text, display, .command);
            }
        }
    }
}

fn scanGitRefsDir(
    allocator: std.mem.Allocator,
    fs_dir: []const u8,
    rel_prefix: []const u8,
    match_prefix: []const u8,
    depth: usize,
    list: *std.ArrayList(Candidate),
    seen: *std.StringHashMapUnmanaged(void),
) !void {
    if (depth > max_git_ref_depth) return;

    const dir_z = try allocator.dupeZ(u8, fs_dir);
    defer allocator.free(dir_z);

    const fd_rc = linux.open(dir_z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var buf: [8192]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
            const reclen = ent.reclen;
            if (reclen == 0) break;
            const np: [*:0]const u8 = @ptrCast(buf[off + @offsetOf(linux.dirent64, "name") ..].ptr);
            const name = std.mem.span(np);
            off += reclen;

            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;

            const child_fs = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ fs_dir, name }, 0);
            defer allocator.free(child_fs);

            const child_rel = if (rel_prefix.len == 0)
                try allocator.dupe(u8, name)
            else
                try std.fmt.allocPrint(allocator, "{s}/{s}", .{ rel_prefix, name });
            defer allocator.free(child_rel);

            const is_dir = switch (ent.type) {
                linux.DT.DIR => true,
                linux.DT.REG => false,
                else => isDir(child_fs),
            };

            if (is_dir) {
                try scanGitRefsDir(allocator, child_fs, child_rel, match_prefix, depth + 1, list, seen);
                continue;
            }

            if (!std.mem.startsWith(u8, child_rel, match_prefix)) continue;
            const text = try shellQuoteIfNeeded(allocator, child_rel);
            errdefer allocator.free(text);
            const display = try allocator.dupe(u8, child_rel);
            try appendCandidateUnique(allocator, list, seen, text, display, .git_branch);
        }
    }
}

fn completeGitBranches(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    ctx: CompletionContext,
    list: *std.ArrayList(Candidate),
    seen: *std.StringHashMapUnmanaged(void),
) !void {
    const cwd_trimmed = std.mem.trimEnd(u8, ctx.cwd, "/");
    const refs_dir = try std.fmt.allocPrint(allocator, "{s}/.git/refs/heads", .{cwd_trimmed});
    defer allocator.free(refs_dir);
    try scanGitRefsDir(allocator, refs_dir, "", prefix, 0, list, seen);
}

fn completePaths(
    allocator: std.mem.Allocator,
    prefix: []const u8,
    ctx: CompletionContext,
    list: *std.ArrayList(Candidate),
    seen: *std.StringHashMapUnmanaged(void),
) !void {
    if (std.mem.eql(u8, prefix, "~") and ctx.home_dir.len > 0) {
        const text = try allocator.dupe(u8, "~/");
        errdefer allocator.free(text);
        const display = try allocator.dupe(u8, "~/");
        try appendCandidateUnique(allocator, list, seen, text, display, .directory);
        return;
    }

    var dir_display_prefix: []const u8 = "";
    var name_prefix: []const u8 = prefix;
    if (std.mem.lastIndexOfScalar(u8, prefix, '/')) |slash| {
        dir_display_prefix = prefix[0 .. slash + 1];
        name_prefix = prefix[slash + 1 ..];
    }

    const fs_dir_owned: ?[]u8 = blk: {
        if (dir_display_prefix.len == 0) break :blk null;
        if (std.mem.startsWith(u8, dir_display_prefix, "~/")) {
            if (ctx.home_dir.len == 0) return;
            const home_trimmed = std.mem.trimEnd(u8, ctx.home_dir, "/");
            break :blk try std.fmt.allocPrint(allocator, "{s}/{s}", .{ home_trimmed, dir_display_prefix[2..] });
        }
        if (dir_display_prefix[0] == '/') break :blk null;
        const cwd_trimmed = std.mem.trimEnd(u8, ctx.cwd, "/");
        break :blk try std.fmt.allocPrint(allocator, "{s}/{s}", .{ cwd_trimmed, dir_display_prefix });
    };
    defer if (fs_dir_owned) |d| allocator.free(d);

    const fs_dir = fs_dir_owned orelse if (dir_display_prefix.len == 0) ctx.cwd else dir_display_prefix;
    const dir_z = try allocator.dupeZ(u8, fs_dir);
    defer allocator.free(dir_z);

    const fd_rc = linux.open(dir_z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);

    const show_dotfiles = name_prefix.len > 0 and name_prefix[0] == '.';
    const fs_dir_trimmed = std.mem.trimEnd(u8, fs_dir, "/");

    var buf: [8192]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
            const reclen = ent.reclen;
            if (reclen == 0) break;
            const np: [*:0]const u8 = @ptrCast(buf[off + @offsetOf(linux.dirent64, "name") ..].ptr);
            const name = std.mem.span(np);
            off += reclen;

            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            if (name.len > 0 and name[0] == '.' and !show_dotfiles) continue;
            if (!std.mem.startsWith(u8, name, name_prefix)) continue;

            const is_dir = switch (ent.type) {
                linux.DT.DIR => true,
                linux.DT.REG, linux.DT.FIFO, linux.DT.SOCK, linux.DT.CHR, linux.DT.BLK => false,
                else => blk: {
                    const child_z = try std.fmt.allocPrintSentinel(allocator, "{s}/{s}", .{ fs_dir_trimmed, name }, 0);
                    defer allocator.free(child_z);
                    break :blk isDir(child_z);
                },
            };

            const suffix: []const u8 = if (is_dir) "/" else "";
            const display = try std.fmt.allocPrint(allocator, "{s}{s}{s}", .{ dir_display_prefix, name, suffix });
            errdefer allocator.free(display);
            const text = try quotePathPreservingTilde(allocator, display);
            const kind: CandidateKind = if (is_dir) .directory else .file;
            try appendCandidateUnique(allocator, list, seen, text, display, kind);
        }
    }
}

/// Computes deduplicated, sorted tab-completion candidates (capped at 256)
/// for command, git branch, or filesystem path positions.
pub fn completeInput(
    allocator: std.mem.Allocator,
    line: []const u8,
    cursor_pos: usize,
    ctx: CompletionContext,
) !CompletionResult {
    const cursor = @min(cursor_pos, line.len);
    const parsed = try parseCommandSegment(allocator, line, cursor);
    defer allocator.free(parsed.prefix);

    var list: std.ArrayList(Candidate) = .empty;
    errdefer {
        for (list.items) |*c| c.deinit(allocator);
        list.deinit(allocator);
    }
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(allocator);

    const is_cmd_pos = parsed.word_index == 0 and
        std.mem.indexOfScalar(u8, parsed.prefix, '/') == null and
        !(parsed.prefix.len > 0 and parsed.prefix[0] == '~');
    const is_git_branch_pos = parsed.word_index >= 2 and
        std.mem.eql(u8, parsed.cmd, "git") and
        isGitBranchSubcommand(parsed.subcmd) and
        !(parsed.prefix.len > 0 and parsed.prefix[0] == '-');

    if (is_cmd_pos) {
        try completeCommands(allocator, parsed.prefix, ctx, &list, &seen);
    } else if (is_git_branch_pos) {
        try completeGitBranches(allocator, parsed.prefix, ctx, &list, &seen);
    } else {
        try completePaths(allocator, parsed.prefix, ctx, &list, &seen);
    }

    const candidates = try sortAndCapCandidates(allocator, &list);
    errdefer {
        for (candidates) |*c| c.deinit(allocator);
        allocator.free(candidates);
    }
    const common_prefix = try computeCommonPrefix(allocator, candidates);

    return .{
        .replace_start = parsed.replace_start,
        .replace_end = cursor,
        .common_prefix = common_prefix,
        .candidates = candidates,
    };
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn testMakeTempDir(allocator: std.mem.Allocator, tag: []const u8) ![]u8 {
    const pid = linux.getpid();
    const tmp_path = try std.fmt.allocPrint(allocator, "/tmp/izhyll-completion-{d}-{s}", .{ pid, tag });
    const tmp_z = try allocator.dupeZ(u8, tmp_path);
    defer allocator.free(tmp_z);
    const tmp_rc = linux.mkdir(tmp_z.ptr, 0o700);
    const tmp_err = linux.errno(tmp_rc);
    if (tmp_err == .SUCCESS or tmp_err == .EXIST) {
        if (tmp_err == .EXIST) {
            try testRmTree(allocator, tmp_path);
            const retry_rc = linux.mkdir(tmp_z.ptr, 0o700);
            const retry_err = linux.errno(retry_rc);
            if (retry_err != .SUCCESS and retry_err != .EXIST) {
                allocator.free(tmp_path);
                return error.MkdirFailed;
            }
        }
        return tmp_path;
    }
    allocator.free(tmp_path);

    // Fallback inside workspace cache when /tmp is read-only (e.g. Landlock sandbox).
    var cwd_buf: [4096]u8 = undefined;
    const cwd_rc = linux.getcwd(&cwd_buf, cwd_buf.len);
    if (linux.errno(cwd_rc) != .SUCCESS or cwd_rc == 0) return error.MkdirFailed;
    const cwd = std.mem.sliceTo(cwd_buf[0..cwd_rc], 0);
    const local_path = try std.fmt.allocPrint(allocator, "{s}/.zig-cache/tmp/izhyll-completion-{d}-{s}", .{ cwd, pid, tag });
    errdefer allocator.free(local_path);
    try ensureParentDirs(allocator, local_path);
    try testRmTree(allocator, local_path);
    const local_z = try allocator.dupeZ(u8, local_path);
    defer allocator.free(local_z);
    const local_rc = linux.mkdir(local_z.ptr, 0o700);
    const local_err = linux.errno(local_rc);
    if (local_err != .SUCCESS and local_err != .EXIST) return error.MkdirFailed;
    return local_path;
}

fn testRmTree(allocator: std.mem.Allocator, path: []const u8) !void {
    const z = try allocator.dupeZ(u8, path);
    defer allocator.free(z);
    if (!isDir(z)) {
        _ = linux.unlink(z.ptr);
        return;
    }
    const fd_rc = linux.open(z.ptr, .{ .ACCMODE = .RDONLY, .DIRECTORY = true, .CLOEXEC = true }, 0);
    if (linux.errno(fd_rc) != .SUCCESS) return;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    var buf: [8192]u8 align(@alignOf(linux.dirent64)) = undefined;
    while (true) {
        const n = linux.getdents64(fd, &buf, buf.len);
        if (linux.errno(n) != .SUCCESS or n == 0) break;
        var off: usize = 0;
        while (off < n) {
            const ent: *align(1) const linux.dirent64 = @ptrCast(buf[off..].ptr);
            const reclen = ent.reclen;
            if (reclen == 0) break;
            const np: [*:0]const u8 = @ptrCast(buf[off + @offsetOf(linux.dirent64, "name") ..].ptr);
            const name = std.mem.span(np);
            off += reclen;
            if (std.mem.eql(u8, name, ".") or std.mem.eql(u8, name, "..")) continue;
            const child = try std.fmt.allocPrint(allocator, "{s}/{s}", .{ path, name });
            defer allocator.free(child);
            try testRmTree(allocator, child);
        }
    }
    _ = linux.rmdir(z.ptr);
}

fn testWriteFile(allocator: std.mem.Allocator, path: []const u8, content: []const u8) !void {
    try ensureParentDirs(allocator, path);
    const z = try allocator.dupeZ(u8, path);
    defer allocator.free(z);
    const fd_rc = linux.open(z.ptr, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(fd_rc) != .SUCCESS) return error.OpenFailed;
    const fd: i32 = @intCast(fd_rc);
    defer _ = linux.close(fd);
    try writeAllFd(fd, content);
}

fn testMkdir(allocator: std.mem.Allocator, path: []const u8) !void {
    try ensureParentDirs(allocator, path);
    const z = try allocator.dupeZ(u8, path);
    defer allocator.free(z);
    const rc = linux.mkdir(z.ptr, 0o700);
    const err = linux.errno(rc);
    if (err != .SUCCESS and err != .EXIST) return error.MkdirFailed;
}

test "sanitizeHistoryLine redacts secrets and preserves normal text" {
    const a = std.testing.allocator;

    const s1 = try sanitizeHistoryLine(a, "OPENAI_API_KEY=sk-123456 curl -H \"Authorization: Bearer eyJhbGciOi...\" https://api.example.com");
    defer a.free(s1);
    try std.testing.expectEqualStrings(
        "OPENAI_API_KEY=[REDACTED] curl -H \"Authorization: Bearer [REDACTED]\" https://api.example.com",
        s1,
    );

    const s2 = try sanitizeHistoryLine(a, "env  PASSWORD=hunter2\tghp_abc123def456\r\n");
    defer a.free(s2);
    try std.testing.expectEqualStrings("env  PASSWORD=[REDACTED]\t[REDACTED]", s2);

    const s3 = try sanitizeHistoryLine(a, "MY_PRIVATE_KEY=topsecret gho_123 github_pat_456 AIza789 xoxb-111 xoxp-222 AKIA333");
    defer a.free(s3);
    try std.testing.expectEqualStrings(
        "MY_PRIVATE_KEY=[REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED] [REDACTED]",
        s3,
    );

    const s4 = try sanitizeHistoryLine(a, "ls -la /home/user/project --task-name=demo ask-question");
    defer a.free(s4);
    try std.testing.expectEqualStrings("ls -la /home/user/project --task-name=demo ask-question", s4);

    const s5 = try sanitizeHistoryLine(a, "Bearer eyJhbGciOi...");
    defer a.free(s5);
    try std.testing.expectEqualStrings("Bearer [REDACTED]", s5);
}

test "HistoryStore ignorespace ignoredups eviction persistence and search" {
    const a = std.testing.allocator;
    const tmp = try testMakeTempDir(a, "history");
    defer {
        testRmTree(a, tmp) catch {};
        a.free(tmp);
    }

    const hist_path = try defaultHistoryPath(a, tmp);
    defer a.free(hist_path);
    const expected_suffix = "/.local/share/izhyll/history";
    try std.testing.expect(std.mem.endsWith(u8, hist_path, expected_suffix));

    var store = HistoryStore.init(3);
    defer store.deinit(a);

    // Missing file returns 0 cleanly.
    try std.testing.expectEqual(@as(usize, 0), try store.loadFromFile(a, hist_path));

    // Leading space & whitespace-only skipped.
    try std.testing.expect(!try store.record(a, " secret-cmd", hist_path));
    try std.testing.expect(!try store.record(a, "   \t\r\n", hist_path));

    // Record commands with secret redaction & consecutive dup skipping.
    try std.testing.expect(try store.record(a, "echo alpha", hist_path));
    try std.testing.expect(!try store.record(a, "echo alpha", hist_path));
    try std.testing.expect(try store.record(a, "OPENAI_API_KEY=sk-99999 curl https://x", hist_path));
    try std.testing.expect(try store.record(a, "git Status", hist_path));
    // Triggers eviction of "echo alpha" because max_entries == 3.
    try std.testing.expect(try store.record(a, "git commit -m ok", hist_path));

    try std.testing.expectEqual(@as(usize, 3), store.entries.items.len);
    try std.testing.expectEqualStrings("OPENAI_API_KEY=[REDACTED] curl https://x", store.entries.items[0]);
    try std.testing.expectEqualStrings("git Status", store.entries.items[1]);
    try std.testing.expectEqualStrings("git commit -m ok", store.entries.items[2]);

    // Prefix search newest-first.
    const pref = try store.searchPrefix(a, "git ", 10);
    defer a.free(pref);
    try std.testing.expectEqual(@as(usize, 2), pref.len);
    try std.testing.expectEqualStrings("git commit -m ok", pref[0]);
    try std.testing.expectEqualStrings("git Status", pref[1]);

    // Case-insensitive substring search newest-first.
    const sub = try store.searchSubstring(a, "status", 10);
    defer a.free(sub);
    try std.testing.expectEqual(@as(usize, 1), sub.len);
    try std.testing.expectEqualStrings("git Status", sub[0]);

    // Reload from persisted file into fresh store; verify redaction & newest bound.
    var reloaded = HistoryStore.init(3);
    defer reloaded.deinit(a);
    const loaded_count = try reloaded.loadFromFile(a, hist_path);
    try std.testing.expectEqual(@as(usize, 3), loaded_count);
    try std.testing.expectEqualStrings("OPENAI_API_KEY=[REDACTED] curl https://x", reloaded.entries.items[0]);
    try std.testing.expectEqualStrings("git Status", reloaded.entries.items[1]);
    try std.testing.expectEqualStrings("git commit -m ok", reloaded.entries.items[2]);
}

test "completeInput command position matches builtins aliases PATH and deduplicates" {
    const a = std.testing.allocator;
    const ctx: CompletionContext = .{
        .cwd = "/tmp",
        .path_env = "/usr/bin:/bin",
        .builtins = &.{ "shift", "show" },
        .aliases = &.{ "sh", "ship" },
        .functions = &.{"sh"},
    };

    var res = try completeInput(a, "ls | sh", 7, ctx);
    defer res.deinit(a);

    try std.testing.expectEqual(@as(usize, 5), res.replace_start);
    try std.testing.expectEqual(@as(usize, 7), res.replace_end);
    try std.testing.expectEqualStrings("sh", res.common_prefix);

    var found_sh: usize = 0;
    var sh_kind: ?CandidateKind = null;
    var found_shift = false;
    var found_show = false;
    var found_ship = false;
    for (res.candidates) |cand| {
        if (std.mem.eql(u8, cand.display, "sh")) {
            found_sh += 1;
            sh_kind = cand.kind;
        } else if (std.mem.eql(u8, cand.display, "shift")) {
            found_shift = true;
        } else if (std.mem.eql(u8, cand.display, "show")) {
            found_show = true;
        } else if (std.mem.eql(u8, cand.display, "ship")) {
            found_ship = true;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), found_sh);
    try std.testing.expectEqual(CandidateKind.alias, sh_kind.?);
    try std.testing.expect(found_shift);
    try std.testing.expect(found_show);
    try std.testing.expect(found_ship);
}

test "completeInput path position hides dotfiles and auto-quotes spaces and quotes" {
    const a = std.testing.allocator;
    const tmp = try testMakeTempDir(a, "paths");
    defer {
        testRmTree(a, tmp) catch {};
        a.free(tmp);
    }

    const space_dir = try std.fmt.allocPrint(a, "{s}/ISyCo Git", .{tmp});
    defer a.free(space_dir);
    try testMkdir(a, space_dir);

    const hidden_file = try std.fmt.allocPrint(a, "{s}/.hidden", .{tmp});
    defer a.free(hidden_file);
    try testWriteFile(a, hidden_file, "secret");

    const quote_file = try std.fmt.allocPrint(a, "{s}/a'b.txt", .{tmp});
    defer a.free(quote_file);
    try testWriteFile(a, quote_file, "q");

    const plain_file = try std.fmt.allocPrint(a, "{s}/notes.md", .{tmp});
    defer a.free(plain_file);
    try testWriteFile(a, plain_file, "n");

    const ctx: CompletionContext = .{ .cwd = tmp, .home_dir = tmp };

    // Empty prefix hides dotfiles.
    var all_res = try completeInput(a, "cd ", 3, ctx);
    defer all_res.deinit(a);
    try std.testing.expectEqual(@as(usize, 3), all_res.candidates.len);
    for (all_res.candidates) |c| {
        try std.testing.expect(c.display[0] != '.');
    }

    // Space directory is auto-quoted with trailing slash.
    var space_res = try completeInput(a, "cd IS", 5, ctx);
    defer space_res.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), space_res.candidates.len);
    try std.testing.expectEqual(CandidateKind.directory, space_res.candidates[0].kind);
    try std.testing.expectEqualStrings("'ISyCo Git/'", space_res.candidates[0].text);
    try std.testing.expectEqualStrings("'ISyCo Git/'", space_res.common_prefix);

    // Single quote in filename is escaped safely.
    var quote_res = try completeInput(a, "cat a", 5, ctx);
    defer quote_res.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), quote_res.candidates.len);
    try std.testing.expectEqualStrings("'a'\\''b.txt'", quote_res.candidates[0].text);

    // Dot prefix reveals dotfiles.
    var dot_res = try completeInput(a, "cat .", 5, ctx);
    defer dot_res.deinit(a);
    try std.testing.expectEqual(@as(usize, 1), dot_res.candidates.len);
    try std.testing.expectEqualStrings(".hidden", dot_res.candidates[0].text);

    // Shell quoting helper checks directly.
    const safe = try shellQuoteIfNeeded(a, "src/completion.zig");
    defer a.free(safe);
    try std.testing.expectEqualStrings("src/completion.zig", safe);

    const spaced = try shellQuoteIfNeeded(a, "ISyCo Git/");
    defer a.free(spaced);
    try std.testing.expectEqualStrings("'ISyCo Git/'", spaced);

    const quoted = try shellQuoteIfNeeded(a, "a'b.txt");
    defer a.free(quoted);
    try std.testing.expectEqualStrings("'a'\\''b.txt'", quoted);
}

test "completeInput git branch completion scans refs/heads without subprocess" {
    const a = std.testing.allocator;
    const tmp = try testMakeTempDir(a, "git");
    defer {
        testRmTree(a, tmp) catch {};
        a.free(tmp);
    }

    const main_ref = try std.fmt.allocPrint(a, "{s}/.git/refs/heads/main", .{tmp});
    defer a.free(main_ref);
    try testWriteFile(a, main_ref, "0123456789abcdef0123456789abcdef01234567\n");

    const feat_ref = try std.fmt.allocPrint(a, "{s}/.git/refs/heads/feat/console", .{tmp});
    defer a.free(feat_ref);
    try testWriteFile(a, feat_ref, "89abcdef0123456789abcdef0123456789abcdef\n");

    const ctx: CompletionContext = .{ .cwd = tmp };

    var res = try completeInput(a, "git switch fe", 13, ctx);
    defer res.deinit(a);
    try std.testing.expectEqual(@as(usize, 11), res.replace_start);
    try std.testing.expectEqual(@as(usize, 13), res.replace_end);
    try std.testing.expectEqual(@as(usize, 1), res.candidates.len);
    try std.testing.expectEqual(CandidateKind.git_branch, res.candidates[0].kind);
    try std.testing.expectEqualStrings("feat/console", res.candidates[0].text);
    try std.testing.expectEqualStrings("feat/console", res.common_prefix);
}
