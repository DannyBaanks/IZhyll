//! Landlock-safe heredocs (`<<EOF`, `<<-EOF`, quoted delimiters), here-string
//! file descriptors, and the `set` builtin option model.
//!
//! Heredoc and here-string bodies never touch the filesystem: they are served
//! from `memfd_create` (falling back to a pipe), so they keep working under the
//! `readonly` Landlock profile where `/tmp` is unwritable.
//! Built directly on `std.os.linux`; no `@cImport`, so
//! `zig test src/heredoc.zig -j1` needs no `-lc`.
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;

pub const Error = error{
    InvalidDelimiter,
    UnterminatedHeredoc,
    HeredocTooLarge,
    TooManyHeredocs,
    InvalidSetOption,
    PipeCreateFailed,
    WriteFailed,
    OutOfMemory,
};

pub const max_heredoc_bytes: usize = 256 * 1024;
pub const max_heredocs_per_script: usize = 64;

/// Largest payload the pipe fallback accepts: it must fit in the default pipe
/// buffer so the write never blocks before a reader exists.
pub const pipe_fallback_max_bytes: usize = 65536;

/// Marker prefix/suffix written in place of each heredoc delimiter.
pub const marker_prefix = "__IZHYLL_HD_";
pub const marker_suffix = "__";

pub const Heredoc = struct {
    delimiter: []const u8,
    strip_tabs: bool,
    /// True if the delimiter contained `'`, `"`, or `\`: suppress `$VAR`,
    /// `$(...)` and `$((...))` expansion of the body.
    quoted: bool,
    body: []const u8,
};

pub const DelimiterInfo = struct {
    delimiter: []const u8,
    quoted: bool,
};

pub const Options = struct {
    errexit: bool = false,
    nounset: bool = true, // IZhyll fail-closed default
    pipefail: bool = false,
};

pub const SetResult = struct {
    options: Options,
    new_positional: ?[]const []const u8 = null,
    print_options: bool = false,
};

pub const ReadBodyResult = struct {
    body: []u8,
    consumed: usize,
};

pub const ExtractResult = struct {
    rewritten: []u8,
    docs: []Heredoc,

    /// Release `rewritten`, every doc's `delimiter`/`body`, and `docs`.
    pub fn deinit(self: *ExtractResult, allocator: std.mem.Allocator) void {
        for (self.docs) |doc| freeDoc(allocator, doc);
        allocator.free(self.docs);
        allocator.free(self.rewritten);
        self.* = undefined;
    }
};

fn freeDoc(allocator: std.mem.Allocator, doc: Heredoc) void {
    allocator.free(doc.delimiter);
    allocator.free(doc.body);
}

// ---------------------------------------------------------------------------
// Delimiter parsing
// ---------------------------------------------------------------------------

/// Apply shell quote removal to a heredoc delimiter word. The returned
/// `delimiter` is owned by the caller. `quoted` is true when any `'`, `"` or
/// `\` appeared in `raw_word`.
pub fn parseDelimiter(allocator: std.mem.Allocator, raw_word: []const u8) Error!DelimiterInfo {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var quoted = false;
    var i: usize = 0;
    while (i < raw_word.len) {
        const c = raw_word[i];
        switch (c) {
            0, '\n' => return Error.InvalidDelimiter,
            '\'' => {
                quoted = true;
                const rel = std.mem.indexOfScalar(u8, raw_word[i + 1 ..], '\'') orelse
                    return Error.InvalidDelimiter;
                const inner = raw_word[i + 1 .. i + 1 + rel];
                if (std.mem.indexOfAny(u8, inner, "\x00\n") != null) return Error.InvalidDelimiter;
                try out.appendSlice(allocator, inner);
                i += rel + 2;
            },
            '"' => {
                quoted = true;
                i += 1;
                var closed = false;
                while (i < raw_word.len) {
                    const d = raw_word[i];
                    switch (d) {
                        0, '\n' => return Error.InvalidDelimiter,
                        '"' => {
                            closed = true;
                            i += 1;
                            break;
                        },
                        '\\' => {
                            if (i + 1 >= raw_word.len) return Error.InvalidDelimiter;
                            const n = raw_word[i + 1];
                            switch (n) {
                                '"', '\\', '$', '`' => {
                                    try out.append(allocator, n);
                                    i += 2;
                                },
                                else => {
                                    // Inside double quotes other backslashes are literal.
                                    try out.append(allocator, '\\');
                                    i += 1;
                                },
                            }
                        },
                        else => {
                            try out.append(allocator, d);
                            i += 1;
                        },
                    }
                }
                if (!closed) return Error.InvalidDelimiter;
            },
            '\\' => {
                quoted = true;
                if (i + 1 >= raw_word.len) return Error.InvalidDelimiter;
                const n = raw_word[i + 1];
                if (n == 0 or n == '\n') return Error.InvalidDelimiter;
                try out.append(allocator, n);
                i += 2;
            },
            else => {
                try out.append(allocator, c);
                i += 1;
            },
        }
    }
    if (out.items.len == 0) return Error.InvalidDelimiter;
    return .{ .delimiter = try out.toOwnedSlice(allocator), .quoted = quoted };
}

// ---------------------------------------------------------------------------
// Body reading
// ---------------------------------------------------------------------------

/// Read a heredoc body starting right after the operator line's `\n`, up to
/// (and consuming) the line equal to `delimiter`. With `strip_tabs`, leading
/// tabs (never spaces) are removed from body lines and the delimiter line.
pub fn readBody(
    allocator: std.mem.Allocator,
    lines_after_newline: []const u8,
    delimiter: []const u8,
    strip_tabs: bool,
) Error!ReadBodyResult {
    const input = lines_after_newline;
    var body: std.ArrayList(u8) = .empty;
    errdefer body.deinit(allocator);

    var pos: usize = 0;
    while (pos < input.len) {
        const nl = std.mem.indexOfScalarPos(u8, input, pos, '\n');
        const line_end = nl orelse input.len;
        const next = if (nl) |n| n + 1 else input.len;
        var line = input[pos..line_end];
        if (strip_tabs) line = std.mem.trimStart(u8, line, "\t");

        if (std.mem.eql(u8, line, delimiter)) {
            return .{ .body = try body.toOwnedSlice(allocator), .consumed = next };
        }
        // A final line without `\n` that is not the delimiter: unterminated.
        if (nl == null) break;

        if (body.items.len + line.len + 1 > max_heredoc_bytes) return Error.HeredocTooLarge;
        try body.appendSlice(allocator, line);
        try body.append(allocator, '\n');
        pos = next;
    }
    return Error.UnterminatedHeredoc;
}

// ---------------------------------------------------------------------------
// Script preprocessing
// ---------------------------------------------------------------------------

const Pending = struct {
    delimiter: []const u8,
    quoted: bool,
    strip_tabs: bool,
};

fn isWordBreak(c: u8) bool {
    return switch (c) {
        ' ', '\t', '\n', ';', '&', '|', '(', ')', '<', '>' => true,
        else => false,
    };
}

fn atWordStart(s: []const u8, i: usize) bool {
    return i == 0 or isWordBreak(s[i - 1]);
}

/// Index just past the `))` closing an arithmetic expression whose body
/// starts at `start` (i.e. after `$((` or `((`), or `s.len` if unclosed.
fn skipArith(s: []const u8, start: usize) usize {
    var depth: usize = 0;
    var j = start;
    while (j < s.len) : (j += 1) {
        switch (s[j]) {
            '(' => depth += 1,
            ')' => {
                if (depth == 0) {
                    if (j + 1 < s.len and s[j + 1] == ')') return j + 2;
                } else depth -= 1;
            },
            else => {},
        }
    }
    return s.len;
}

/// End index of the delimiter word starting at `start` (quotes kept intact).
fn scanWord(s: []const u8, start: usize) usize {
    var j = start;
    while (j < s.len) {
        const c = s[j];
        switch (c) {
            '\'' => {
                const rel = std.mem.indexOfScalar(u8, s[j + 1 ..], '\'') orelse return s.len;
                j += rel + 2;
            },
            '"' => {
                j += 1;
                while (j < s.len and s[j] != '"') : (j += 1) {
                    if (s[j] == '\\') j += 1;
                }
                j = @min(j + 1, s.len);
            },
            '\\' => j = @min(j + 2, s.len),
            else => {
                if (isWordBreak(c)) return j;
                j += 1;
            },
        }
    }
    return s.len;
}

/// Extract every heredoc body from `script_input`. Each `<<WORD` / `<<-WORD`
/// becomes `<<__IZHYLL_HD_N__` / `<<-__IZHYLL_HD_N__` (`N` indexes `docs`) and
/// the raw body lines are removed from `rewritten`. Scripts without heredocs
/// are returned byte-for-byte identical. Free with `ExtractResult.deinit`.
pub fn extractAll(allocator: std.mem.Allocator, script_input: []const u8) Error!ExtractResult {
    const s = script_input;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(allocator);
    var docs: std.ArrayList(Heredoc) = .empty;
    errdefer {
        for (docs.items) |doc| freeDoc(allocator, doc);
        docs.deinit(allocator);
    }
    var pending: std.ArrayList(Pending) = .empty;
    defer {
        for (pending.items) |p| allocator.free(p.delimiter);
        pending.deinit(allocator);
    }

    const Quote = enum { none, single, double };
    var quote: Quote = .none;
    var i: usize = 0;
    while (i < s.len) {
        const c = s[i];
        switch (quote) {
            .single => {
                try out.append(allocator, c);
                i += 1;
                if (c == '\'') quote = .none;
                continue;
            },
            .double => {
                if (c == '\\' and i + 1 < s.len) {
                    try out.appendSlice(allocator, s[i .. i + 2]);
                    i += 2;
                    continue;
                }
                try out.append(allocator, c);
                i += 1;
                if (c == '"') quote = .none;
                continue;
            },
            .none => {},
        }

        switch (c) {
            '\\' => {
                const end = @min(i + 2, s.len);
                try out.appendSlice(allocator, s[i..end]);
                i = end;
            },
            '\'' => {
                quote = .single;
                try out.append(allocator, c);
                i += 1;
            },
            '"' => {
                quote = .double;
                try out.append(allocator, c);
                i += 1;
            },
            '#' => {
                const end = if (atWordStart(s, i))
                    std.mem.indexOfScalarPos(u8, s, i, '\n') orelse s.len
                else
                    i + 1;
                try out.appendSlice(allocator, s[i..end]);
                i = end;
            },
            '$' => {
                const end = if (std.mem.startsWith(u8, s[i..], "$((")) skipArith(s, i + 3) else i + 1;
                try out.appendSlice(allocator, s[i..end]);
                i = end;
            },
            '(' => {
                const end = if (std.mem.startsWith(u8, s[i..], "((") and atWordStart(s, i))
                    skipArith(s, i + 2)
                else
                    i + 1;
                try out.appendSlice(allocator, s[i..end]);
                i = end;
            },
            '<' => {
                if (std.mem.startsWith(u8, s[i..], "<<<")) {
                    try out.appendSlice(allocator, "<<<");
                    i += 3;
                } else if (std.mem.startsWith(u8, s[i..], "<<")) {
                    var j = i + 2;
                    var strip = false;
                    if (j < s.len and s[j] == '-') {
                        strip = true;
                        j += 1;
                    }
                    while (j < s.len and (s[j] == ' ' or s[j] == '\t')) j += 1;
                    const word_end = scanWord(s, j);
                    if (word_end == j) return Error.InvalidDelimiter;
                    const info = try parseDelimiter(allocator, s[j..word_end]);
                    errdefer allocator.free(info.delimiter);

                    const index = docs.items.len + pending.items.len;
                    if (index >= max_heredocs_per_script) return Error.TooManyHeredocs;
                    try pending.append(allocator, .{
                        .delimiter = info.delimiter,
                        .quoted = info.quoted,
                        .strip_tabs = strip,
                    });

                    var buf: [64]u8 = undefined;
                    const marker = std.fmt.bufPrint(&buf, marker_prefix ++ "{d}" ++ marker_suffix, .{index}) catch unreachable;
                    try out.appendSlice(allocator, if (strip) "<<-" else "<<");
                    try out.appendSlice(allocator, marker);
                    i = word_end;
                } else {
                    try out.append(allocator, c);
                    i += 1;
                }
            },
            '\n' => {
                try out.append(allocator, c);
                i += 1;
                for (pending.items) |*p| {
                    try docs.ensureUnusedCapacity(allocator, 1);
                    const rb = try readBody(allocator, s[i..], p.delimiter, p.strip_tabs);
                    docs.appendAssumeCapacity(.{
                        .delimiter = p.delimiter,
                        .strip_tabs = p.strip_tabs,
                        .quoted = p.quoted,
                        .body = rb.body,
                    });
                    p.delimiter = &.{}; // ownership moved into `docs`
                    i += rb.consumed;
                }
                pending.clearRetainingCapacity();
            },
            else => {
                try out.append(allocator, c);
                i += 1;
            },
        }
    }
    if (pending.items.len != 0) return Error.UnterminatedHeredoc;

    const rewritten = try out.toOwnedSlice(allocator);
    errdefer allocator.free(rewritten);
    return .{ .rewritten = rewritten, .docs = try docs.toOwnedSlice(allocator) };
}

// ---------------------------------------------------------------------------
// Zero-filesystem readable file descriptors
// ---------------------------------------------------------------------------

fn writeAll(fd: i32, content: []const u8) Error!void {
    var off: usize = 0;
    while (off < content.len) {
        const rc = linux.write(fd, content.ptr + off, content.len - off);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) return Error.WriteFailed;
                off += rc;
            },
            .INTR => continue,
            else => return Error.WriteFailed,
        }
    }
}

fn createMemfd(content: []const u8) Error!i32 {
    const rc = linux.memfd_create("izhyll-heredoc", linux.MFD.CLOEXEC);
    if (linux.errno(rc) != .SUCCESS) return Error.PipeCreateFailed;
    const fd: i32 = @intCast(rc);
    errdefer _ = linux.close(fd);
    try writeAll(fd, content);
    const seek_rc = linux.lseek(fd, 0, linux.SEEK.SET);
    if (linux.errno(seek_rc) != .SUCCESS) return Error.WriteFailed;
    return fd;
}

fn createPipeFd(content: []const u8) Error!i32 {
    if (content.len > pipe_fallback_max_bytes) return Error.HeredocTooLarge;
    var fds: [2]i32 = undefined;
    const rc = linux.pipe2(&fds, .{ .CLOEXEC = true });
    if (linux.errno(rc) != .SUCCESS) return Error.PipeCreateFailed;
    defer _ = linux.close(fds[1]);
    errdefer _ = linux.close(fds[0]);
    try writeAll(fds[1], content);
    return fds[0];
}

/// In-memory, `O_CLOEXEC`, readable fd positioned at offset 0 holding
/// `content`. Never touches the filesystem: `memfd_create` first, then a pipe
/// (for `content.len <= pipe_fallback_max_bytes`). The caller owns the fd;
/// a child typically `dup2(fd, 0)` (which clears `CLOEXEC` on fd 0).
pub fn createReadableFd(content: []const u8) Error!i32 {
    if (createMemfd(content)) |fd| return fd else |_| {}
    return createPipeFd(content);
}

// ---------------------------------------------------------------------------
// `set` builtin
// ---------------------------------------------------------------------------

fn applyLongOption(opts: *Options, name: []const u8, on: bool) Error!void {
    if (std.mem.eql(u8, name, "errexit")) {
        opts.errexit = on;
    } else if (std.mem.eql(u8, name, "nounset")) {
        opts.nounset = on;
    } else if (std.mem.eql(u8, name, "pipefail")) {
        opts.pipefail = on;
    } else return Error.InvalidSetOption;
}

/// Interpret the argv after `set`. Positional slices alias `args`.
pub fn parseSetArgs(current: Options, args: []const []const u8) Error!SetResult {
    var result: SetResult = .{ .options = current };
    if (args.len == 0) {
        result.print_options = true;
        return result;
    }
    var i: usize = 0;
    while (i < args.len) {
        const a = args[i];
        if (std.mem.eql(u8, a, "--") or std.mem.eql(u8, a, "-")) {
            result.new_positional = args[i + 1 ..];
            return result;
        }
        if (a.len < 2 or (a[0] != '-' and a[0] != '+')) {
            result.new_positional = args[i..];
            return result;
        }
        const on = a[0] == '-';
        i += 1;
        for (a[1..]) |flag| {
            switch (flag) {
                'e' => result.options.errexit = on,
                'u' => result.options.nounset = on,
                'o' => {
                    if (i >= args.len) {
                        result.print_options = true;
                        continue;
                    }
                    try applyLongOption(&result.options, args[i], on);
                    i += 1;
                },
                else => return Error.InvalidSetOption,
            }
        }
    }
    return result;
}

/// `errexit         on\nnounset         on\npipefail        off\n` style listing.
pub fn formatOptions(allocator: std.mem.Allocator, opts: Options) std.mem.Allocator.Error![]u8 {
    const onOff = struct {
        fn f(b: bool) []const u8 {
            return if (b) "on" else "off";
        }
    }.f;
    return std.fmt.allocPrint(
        allocator,
        "errexit         {s}\nnounset         {s}\npipefail        {s}\n",
        .{ onOff(opts.errexit), onOff(opts.nounset), onOff(opts.pipefail) },
    );
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

fn expectDelim(raw: []const u8, want: []const u8, want_quoted: bool) !void {
    const info = try parseDelimiter(testing.allocator, raw);
    defer testing.allocator.free(info.delimiter);
    try testing.expectEqualStrings(want, info.delimiter);
    try testing.expectEqual(want_quoted, info.quoted);
}

test "parseDelimiter handles unquoted, quoted, escaped and mixed delimiters" {
    try expectDelim("EOF", "EOF", false);
    try expectDelim("'EOF'", "EOF", true);
    try expectDelim("\"EOF\"", "EOF", true);
    try expectDelim("\\EOF", "EOF", true);
    try expectDelim("E'O'F", "EOF", true);
    try expectDelim("\"a\\\"b\"", "a\"b", true);
    try testing.expectError(Error.InvalidDelimiter, parseDelimiter(testing.allocator, "\"\""));
    try testing.expectError(Error.InvalidDelimiter, parseDelimiter(testing.allocator, ""));
    try testing.expectError(Error.InvalidDelimiter, parseDelimiter(testing.allocator, "''"));
    try testing.expectError(Error.InvalidDelimiter, parseDelimiter(testing.allocator, "'EOF"));
    try testing.expectError(Error.InvalidDelimiter, parseDelimiter(testing.allocator, "\"EOF"));
    try testing.expectError(Error.InvalidDelimiter, parseDelimiter(testing.allocator, "E\x00F"));
    try testing.expectError(Error.InvalidDelimiter, parseDelimiter(testing.allocator, "EOF\\"));
}

test "readBody reads a normal body" {
    const input = "hello\n  world $X\nEOF\necho after\n";
    const rb = try readBody(testing.allocator, input, "EOF", false);
    defer testing.allocator.free(rb.body);
    try testing.expectEqualStrings("hello\n  world $X\n", rb.body);
    try testing.expectEqualStrings("echo after\n", input[rb.consumed..]);
}

test "readBody with strip_tabs strips leading tabs but preserves spaces" {
    const input = "\t\tone\n  \ttwo\n\tEOF\nrest";
    const rb = try readBody(testing.allocator, input, "EOF", true);
    defer testing.allocator.free(rb.body);
    try testing.expectEqualStrings("one\n  \ttwo\n", rb.body);
    try testing.expectEqualStrings("rest", input[rb.consumed..]);
}

test "readBody fails on unterminated heredoc" {
    try testing.expectError(Error.UnterminatedHeredoc, readBody(testing.allocator, "a\nb\n", "EOF", false));
    try testing.expectError(Error.UnterminatedHeredoc, readBody(testing.allocator, "", "EOF", false));
    try testing.expectError(Error.UnterminatedHeredoc, readBody(testing.allocator, "a\n EOF\n", "EOF", false));
    try testing.expectError(Error.UnterminatedHeredoc, readBody(testing.allocator, "a\n\tEOF\n", "EOF", false));
}

test "readBody accepts delimiter on final line without trailing newline" {
    const input = "line\nEOF";
    const rb = try readBody(testing.allocator, input, "EOF", false);
    defer testing.allocator.free(rb.body);
    try testing.expectEqualStrings("line\n", rb.body);
    try testing.expectEqual(input.len, rb.consumed);
}

test "readBody enforces max_heredoc_bytes" {
    const big = try testing.allocator.alloc(u8, max_heredoc_bytes + 16);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    big[big.len / 2] = '\n';
    big[big.len - 1] = '\n';
    try testing.expectError(Error.HeredocTooLarge, readBody(testing.allocator, big, "EOF", false));
}

test "extractAll single heredoc" {
    var r = try extractAll(testing.allocator, "cat <<EOF\nhi $USER\nEOF\necho done\n");
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("cat <<__IZHYLL_HD_0__\necho done\n", r.rewritten);
    try testing.expectEqual(@as(usize, 1), r.docs.len);
    try testing.expectEqualStrings("EOF", r.docs[0].delimiter);
    try testing.expectEqualStrings("hi $USER\n", r.docs[0].body);
    try testing.expect(!r.docs[0].quoted);
    try testing.expect(!r.docs[0].strip_tabs);
}

test "extractAll multiple heredocs on one line in FIFO order" {
    const script = "paste <<A <<-'B' | sort\nfirst\nA\n\tsecond $X\n\tB\necho end";
    var r = try extractAll(testing.allocator, script);
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings("paste <<__IZHYLL_HD_0__ <<-__IZHYLL_HD_1__ | sort\necho end", r.rewritten);
    try testing.expectEqual(@as(usize, 2), r.docs.len);
    try testing.expectEqualStrings("A", r.docs[0].delimiter);
    try testing.expectEqualStrings("first\n", r.docs[0].body);
    try testing.expect(!r.docs[0].quoted);
    try testing.expectEqualStrings("B", r.docs[1].delimiter);
    try testing.expectEqualStrings("second $X\n", r.docs[1].body);
    try testing.expect(r.docs[1].quoted);
    try testing.expect(r.docs[1].strip_tabs);
}

test "extractAll ignores << inside quotes, comments and arithmetic" {
    const script = "echo \"a <<EOF b\" 'c <<EOF'\n# cat <<EOF\necho $((1 << 2))\n";
    var r = try extractAll(testing.allocator, script);
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings(script, r.rewritten);
    try testing.expectEqual(@as(usize, 0), r.docs.len);
}

test "extractAll leaves <<< here-strings untouched" {
    const script = "cat <<< \"hello <<EOF\"\ntr a b <<<word\n";
    var r = try extractAll(testing.allocator, script);
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings(script, r.rewritten);
    try testing.expectEqual(@as(usize, 0), r.docs.len);
}

test "extractAll leaves scripts without heredocs byte-for-byte identical" {
    const script = "x=1; echo \"$x\" > out.txt\nif [ -f a ]; then cat < a; fi\n";
    var r = try extractAll(testing.allocator, script);
    defer r.deinit(testing.allocator);
    try testing.expectEqualStrings(script, r.rewritten);
    try testing.expectEqual(@as(usize, 0), r.docs.len);
}

test "extractAll error cases" {
    try testing.expectError(Error.UnterminatedHeredoc, extractAll(testing.allocator, "cat <<EOF\nbody\n"));
    try testing.expectError(Error.UnterminatedHeredoc, extractAll(testing.allocator, "cat <<EOF"));
    try testing.expectError(Error.InvalidDelimiter, extractAll(testing.allocator, "cat <<\nx\n"));
    try testing.expectError(Error.InvalidDelimiter, extractAll(testing.allocator, "cat <<'EOF\n"));

    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(testing.allocator);
    for (0..max_heredocs_per_script + 1) |_| try script.appendSlice(testing.allocator, "cat <<E\nE\n");
    try testing.expectError(Error.TooManyHeredocs, extractAll(testing.allocator, script.items));
}

fn readAllFd(fd: i32, buf: []u8) ![]u8 {
    var n: usize = 0;
    while (n < buf.len) {
        const rc = linux.read(fd, buf.ptr + n, buf.len - n);
        switch (linux.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                n += rc;
            },
            .INTR => continue,
            else => return error.ReadFailed,
        }
    }
    return buf[0..n];
}

fn expectFdContent(fd: i32, want: []const u8) !void {
    var buf: [4096]u8 = undefined;
    const got = try readAllFd(fd, &buf);
    try testing.expectEqualStrings(want, got);
}

const utf8_sample = "héllo wörld ✓\n日本語の行\nlast line\n";

test "createReadableFd with empty string" {
    const fd = try createReadableFd("");
    defer _ = linux.close(fd);
    try expectFdContent(fd, "");
}

test "createReadableFd with multiline UTF-8" {
    const fd = try createReadableFd(utf8_sample);
    defer _ = linux.close(fd);
    try expectFdContent(fd, utf8_sample);
}

test "pipe fallback serves content and rejects oversized payloads" {
    const fd = try createPipeFd(utf8_sample);
    defer _ = linux.close(fd);
    try expectFdContent(fd, utf8_sample);
    const big = try testing.allocator.alloc(u8, pipe_fallback_max_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try testing.expectError(Error.HeredocTooLarge, createPipeFd(big));
}

fn childCheck(fd_res: Error!i32) u8 {
    const fd = fd_res catch return 210;
    defer _ = linux.close(fd);
    var buf: [4096]u8 = undefined;
    const got = readAllFd(fd, &buf) catch return 211;
    if (!std.mem.eql(u8, got, utf8_sample)) return 212;
    return 0;
}

fn childMain() u8 {
    const sandbox = @import("sandbox.zig");
    sandbox.apply(.{ .mode = .readonly }) catch return 200;
    // Prove the cage is real: creating a file in /tmp must be denied.
    const probe = linux.open("/tmp/izhyll-heredoc-probe", .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true }, 0o600);
    if (linux.errno(probe) == .SUCCESS) {
        _ = linux.close(@intCast(probe));
        return 201;
    }
    const memfd_code = childCheck(createReadableFd(utf8_sample));
    if (memfd_code != 0) return memfd_code;
    const pipe_code = childCheck(createPipeFd(utf8_sample));
    if (pipe_code != 0) return pipe_code + 10;
    return 0;
}

test "createReadableFd works inside readonly Landlock (zero filesystem)" {
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return error.ForkFailed;
    const pid: linux.pid_t = @intCast(pid_rc);
    if (pid == 0) linux.exit(childMain());
    var status: u32 = 0;
    if (linux.errno(linux.waitpid(pid, &status, 0)) != .SUCCESS) return error.WaitFailed;
    try testing.expectEqual(@as(u32, 0), status & 0x7f);
    try testing.expectEqual(@as(u32, 0), (status >> 8) & 0xff);
}

test "parseSetArgs -euo pipefail" {
    const r = try parseSetArgs(.{ .nounset = false }, &.{ "-euo", "pipefail" });
    try testing.expect(r.options.errexit);
    try testing.expect(r.options.nounset);
    try testing.expect(r.options.pipefail);
    try testing.expect(r.new_positional == null);
    try testing.expect(!r.print_options);
}

test "parseSetArgs +e, +u and +o pipefail" {
    const start: Options = .{ .errexit = true, .nounset = true, .pipefail = true };
    const r1 = try parseSetArgs(start, &.{"+e"});
    try testing.expect(!r1.options.errexit);
    try testing.expect(r1.options.pipefail);
    const r2 = try parseSetArgs(start, &.{ "+o", "pipefail" });
    try testing.expect(!r2.options.pipefail);
    try testing.expect(r2.options.errexit);
    const r3 = try parseSetArgs(start, &.{ "+u", "-o", "errexit", "+o", "nounset" });
    try testing.expect(!r3.options.nounset);
    try testing.expect(r3.options.errexit);
}

test "parseSetArgs -- and bare positionals" {
    const r = try parseSetArgs(.{}, &.{ "-e", "--", "foo", "bar" });
    try testing.expect(r.options.errexit);
    try testing.expectEqual(@as(usize, 2), r.new_positional.?.len);
    try testing.expectEqualStrings("foo", r.new_positional.?[0]);
    try testing.expectEqualStrings("bar", r.new_positional.?[1]);

    const cleared = try parseSetArgs(.{}, &.{"--"});
    try testing.expectEqual(@as(usize, 0), cleared.new_positional.?.len);

    const bare = try parseSetArgs(.{}, &.{ "a", "-b" });
    try testing.expectEqual(@as(usize, 2), bare.new_positional.?.len);
    try testing.expectEqualStrings("-b", bare.new_positional.?[1]);
}

test "parseSetArgs empty args prints options" {
    const r = try parseSetArgs(.{}, &.{});
    try testing.expect(r.print_options);
    try testing.expect(r.options.nounset);
}

test "parseSetArgs rejects unknown options" {
    try testing.expectError(Error.InvalidSetOption, parseSetArgs(.{}, &.{"-z"}));
    try testing.expectError(Error.InvalidSetOption, parseSetArgs(.{}, &.{ "-o", "bogus" }));
    try testing.expectError(Error.InvalidSetOption, parseSetArgs(.{}, &.{"+ez"}));
}

test "formatOptions output" {
    const text = try formatOptions(testing.allocator, .{ .errexit = true, .pipefail = false });
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("errexit         on\nnounset         on\npipefail        off\n", text);
}
