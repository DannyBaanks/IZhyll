IZhyll Linux shell in Zig 0.16.0. Your isolated clone is /work. Do NOT explore other files or /opt/zig. Immediately create ONLY src/test_expr.zig (~180-230 lines total; NO `@cImport`, use `std.os.linux` directly so `zig test src/test_expr.zig -j1` needs no `-lc`).
Exact Zig 0.16.0 `std.os.linux` APIs:
- `var stx: linux.Statx = undefined; const rc = linux.statx(linux.AT.FDCWD, path_z, flags, .{ .TYPE = true, .MODE = true, .SIZE = true }, &stx);` (use `flags = 0` to follow symlinks, `flags = linux.AT.SYMLINK_NOFOLLOW` for `-L`/`-h`). Check `linux.errno(rc) == .SUCCESS`.
- File types: `(stx.mode & linux.S.IFMT) == linux.S.IFREG`, `linux.S.IFDIR`, `linux.S.IFLNK`; size is `stx.size`.
- Access checks: `linux.errno(linux.access(path_z, linux.R_OK)) == .SUCCESS` (and `linux.W_OK`, `linux.X_OK`).
- Test fixture helpers: `linux.mkdir(path_z, 0o755)`, `linux.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o755)`, `linux.write(fd, ptr, len)`, `linux.close(fd)`, `linux.unlink(path_z)`, `linux.rmdir(path_z)`.

Export in src/test_expr.zig:
- `pub const Error = error{ MissingClosingBracket, UnexpectedToken, ExpectedExpression, InvalidInteger, UnclosedParen, NestingTooDeep };`
- `pub fn evaluate(args: []const [:0]const u8, bracket_mode: bool) Error!bool`:
  - `args` are the operands AFTER `test` or `[` (do NOT include the command name itself).
  - If `bracket_mode` is true: require `args.len > 0` and last arg equals `"]"` (else `Error.MissingClosingBracket`), and evaluate `args[0 .. args.len - 1]`.
  - Empty expression -> return `false`.
  - Recursive-descent precedence (max depth 32 -> `NestingTooDeep`):
    1. `-o` (logical OR, lowest precedence)
    2. `-a` (logical AND)
    3. `!` (logical NOT, unary prefix)
    4. Primary: `( expr )` (`UnclosedParen` if missing `)`), unary operators, binary operators, or single non-empty string test!
  - Unary operators (when followed by an operand):
    - `-z STR` (len == 0), `-n STR` (len > 0)
    - `-e PATH` (exists via statx), `-f PATH` (regular file), `-d PATH` (directory), `-L PATH` / `-h PATH` (symlink via `AT.SYMLINK_NOFOLLOW`), `-s PATH` (exists and `size > 0`), `-r PATH` (readable), `-w PATH` (writable), `-x PATH` (executable)
  - Binary operators (peek `args[pos + 1]`):
    - String: `=`, `==`, `!=`
    - Integer (`std.fmt.parseInt(i64, s, 10)` -> `Error.InvalidInteger` on failure): `-eq`, `-ne`, `-lt`, `-le`, `-gt`, `-ge`
  - Single operand `STR` -> `STR.len > 0`.
  - Any leftover tokens after parsing expression -> `Error.UnexpectedToken`.

Include concise unit tests using `/tmp/izhyll-testexpr` (create dir, non-empty file, empty file):
- Bracket mode checks (`[ "a" = "a" ]`, missing `]` -> `MissingClosingBracket`, empty `[ ]` -> `false`).
- String tests (`-z ""`, `-n "x"`, `"a" != "b"`, bare `"nonempty"`, bare `""`).
- Integer comparisons (`-eq`, `-ne`, `-lt`, `-le`, `-gt`, `-ge`, negative numbers, invalid int -> `InvalidInteger`).
- File tests (`-e`, `-d`, `-f`, `-s` on non-empty vs empty file, `-r`, missing path -> `false`).
- Combinators (`!`, `-a`, `-o`, `( ... )` precedence: `a = b -o c = c -a d = d` -> true).
- Errors: missing `)`, stray token, deep nesting.
Run `zig fmt src/test_expr.zig` and `zig test src/test_expr.zig -j1`. Commit ONLY src/test_expr.zig via `git add src/test_expr.zig && git commit -m "Add POSIX test and bracket expression evaluator" -- src/test_expr.zig`. Report SHA and test output.
