# Wave 3 Task: `src/heredoc.zig` — Landlock-Safe Heredocs, Here-Strings & `set` Options

## Objective
Implement `src/heredoc.zig` in Zig 0.16.0 providing:
1. Heredoc (`<<EOF`, `<<'EOF'`, `<<"EOF"`, `<<\EOF`, `<<-EOF`) parsing/preprocessing.
2. Zero-filesystem readable FD creation (`memfd_create` with pipe fallback) so heredocs and here-strings (`<<< word`) work even inside **`readonly` Landlock** where `/tmp` is completely unwritable!
3. `set` builtin option model (`-e`/`errexit`, `-u`/`nounset`, `-o pipefail`, `+e`, `+u`, `+o pipefail`, `-- positional...`).

Read `src/contracts.zig`, `src/sandbox.zig`, and `src/vars.zig` first to match exact Zig 0.16.0 APIs (`std.os.linux`, `std.ArrayList(T).empty`, NO `@cImport`).

## Scope & Strict Ownership
- Create ONLY `src/heredoc.zig`. Do NOT modify any other file.
- Must compile and pass standalone with `zig test src/heredoc.zig -j1` (no `-lc`, pure `std.os.linux`).

## Required Public API

```zig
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

pub const Heredoc = struct {
    delimiter: []const u8,
    strip_tabs: bool,
    quoted: bool, // true if delimiter contained ', ", or \ -> suppress $VAR/$(...)/$((...)) expansion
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
```

### Required Functions
1. `pub fn parseDelimiter(allocator: std.mem.Allocator, raw_word: []const u8) Error!DelimiterInfo`
   - Strips matching quotes (`'EOF'`, `"EOF"`, `\EOF`, `E'O'F`), sets `quoted = true` if any quote or backslash appeared, rejects empty delimiter, NUL, or unclosed quote with `Error.InvalidDelimiter`.
2. `pub fn readBody(allocator: std.mem.Allocator, lines_after_newline: []const u8, delimiter: []const u8, strip_tabs: bool) Error!struct { body: []u8, consumed: usize }`
   - Scans line-by-line starting at `lines_after_newline` until a line whose content (after stripping leading `\t` if `strip_tabs`, and optional trailing `\r`? No, Unix `\n` only) equals `delimiter` exactly.
   - If `strip_tabs` is true, strips all leading `\t` (NOT spaces!) from every body line.
   - Enforces `max_heredoc_bytes`.
   - Returns `Error.UnterminatedHeredoc` if EOF is reached before the delimiter line.
   - `consumed` is the exact byte offset right after the delimiter line's `\n` (or end of input if delimiter was on the final line without trailing `\n`).
3. `pub fn extractAll(allocator: std.mem.Allocator, script_input: []const u8) Error!struct { rewritten: []u8, docs: []Heredoc }`
   - Scans a script for unquoted `<<` / `<<-` operators (ignoring `<<<` here-strings, comments `#...`, and anything inside `'...'` or `"..."`), captures each pending heredoc's delimiter on that line, and immediately after that line's `\n`, extracts the heredoc bodies in FIFO order!
   - Rewrites each `<<DELIM` / `<<-DELIM` occurrence in `rewritten` to a compact deterministic marker token `__IZHYLL_HD_N__` (or replaces `<<DELIM` with `<__IZHYLL_HD_N__`? No: keep `<<` / `<<-` syntax clean by rewriting `<<DELIM` -> `<<__IZHYLL_HD_N__` where `N` is the 0-based index into `docs`, and removing the raw body lines from `rewritten` so the parser sees clean statements!).
   - Enforces `max_heredocs_per_script`.
   - Leaves scripts without heredocs byte-for-byte identical.
4. `pub fn createReadableFd(content: []const u8) Error!i32`
   - Creates an in-memory readable file descriptor containing `content` WITHOUT touching the filesystem:
     - First attempts Linux `memfd_create("izhyll-heredoc", MFD_CLOEXEC)`, writes all bytes, seeks to offset 0 (`lseek(fd, 0, SEEK_SET)`), returns `fd`.
     - If `memfd_create` fails (e.g. restricted kernel) and `content.len <= 65536`, falls back to `pipe2(O_CLOEXEC)`, writes `content`, closes write end, returns read end.
   - Note: caller can `dup2(fd, 0)` in child (clearing `CLOEXEC` on fd 0) and close `fd`.
5. `pub fn parseSetArgs(current: Options, args: []const []const u8) Error!SetResult`
   - `args` is the argv slice AFTER `"set"` (e.g. `&.{ "-eu", "-o", "pipefail" }`).
   - Empty `args` -> `print_options = true`.
   - Supports combined short flags (`-eu`, `+e`, `-u`, `+u`), `-o pipefail`, `+o pipefail`, `-o errexit`, `+o errexit`, `-o nounset`, `+o nounset`, `--` (everything after `--` becomes `new_positional`), and bare positional args when not starting with `-`/`+`.
   - Rejects unknown options (`-z`, `-o bogus`) with `Error.InvalidSetOption`.
6. `pub fn formatOptions(allocator: std.mem.Allocator, opts: Options) ![]u8`
   - Formats human-readable `errexit         on/off\nnounset         on/off\npipefail        on/off\n`.

## Required Standalone Tests (`zig test src/heredoc.zig -j1`)
1. `parseDelimiter`: `EOF` (unquoted), `'EOF'` (quoted), `"EOF"` (quoted), `\EOF` (quoted), `E'O'F` (quoted), `""` -> error.
2. `readBody`: normal body, `<<-EOF` strips leading tabs but preserves spaces, unterminated heredoc fails with `UnterminatedHeredoc`, delimiter at final line without trailing `\n`.
3. `extractAll`: single heredoc, multiple heredocs on one line (FIFO order), quoted `<<` inside `"..."` ignored, `<<<` here-string left untouched, script without heredocs unchanged.
4. `createReadableFd` works with empty string, multiline UTF-8, AND **inside a forked child confined by `sandbox.apply(.{ .mode = .readonly })`** (proving zero-filesystem Landlock compatibility!).
5. `parseSetArgs`: `-euo pipefail`, `+e`, `+o pipefail`, `-- foo bar`, empty args -> `print_options`, unknown option -> `InvalidSetOption`.

## Verification & Commit
Run:
```sh
zig fmt src/heredoc.zig
zig test src/heredoc.zig -j1
git add src/heredoc.zig
git commit -m "Add Landlock-safe heredoc, here-string FD, and set-options module (src/heredoc.zig)" -- src/heredoc.zig
```
Report commit SHA and test results, then stop.
