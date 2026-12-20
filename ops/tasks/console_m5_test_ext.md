# Task: Console M5 — Extended `[[ ... ]]` Evaluator, Safe Regex & Non-Splitting `$@`/`$*` (`src/test_ext.zig`)

## Ownership & Scope
- You may ONLY create/edit `src/test_ext.zig`.
- Do NOT touch any other file.
- Import ONLY `std`, `@import("glob.zig")`, and `@import("test_expr.zig")`. Uses raw `std.os.linux` syscalls — zero libc dependency.

## Environment & Build Command
Zig 0.16.0 on Ubuntu 24.04. Test your file with:
```sh
zig test src/test_ext.zig -j1
```

## Requirements
Implement Bash/Zsh-grade `[[ ... ]]` conditional evaluation (with glob matching, safe ReDoS-free regex matching, and `-v`/`-nt`/`-ot`/`-ef`) plus safe non-word-splitting `$@`/`$*` expansion in `src/test_ext.zig`:

1. **Safe Bounded Regex Engine (`regexMatch`)**:
   - Pure Zig, **linear-time / bounded-step Thompson NFA or step-capped matcher** (NEVER vulnerable to catastrophic backtracking / ReDoS — e.g. `(a+)+b` against `"aaaaaaaaaaaaaaaaaaaaaaaaac"` MUST finish in < 1ms!).
   - `pub const RegexResult = struct { matched: bool, groups: [][]u8, pub fn deinit(self: *RegexResult, allocator: std.mem.Allocator) void };`
   - `pub fn regexMatch(allocator: std.mem.Allocator, pattern: []const u8, text: []const u8) !RegexResult`
   - Supports:
     - Anchors: `^`, `$`
     - Wildcard: `.`
     - Quantifiers: `*`, `+`, `?`
     - Alternation & grouping with capture groups (`groups[0]` = full match, `groups[1..]` = parenthesized captures, up to 16 groups)
     - Character classes: `[abc]`, `[a-z0-9_]`, `[^0-9]`
     - Escapes: `\d`, `\w`, `\s`, `\D`, `\W`, `\S`, plus literal escapes (`\.`, `\\`, `\[`, `\(`, `\+`, etc.)
     - Unanchored substring search by default (standard `[[ $s =~ pat ]]` semantics!).
2. **Extended `[[ ... ]]` Conditional Evaluator (`evaluateExtended`)**:
   - `pub const EvalContext = struct { var_exists: ?*const fn (ctx: ?*anyopaque, name: []const u8) bool = null, ctx: ?*anyopaque = null };`
   - `pub const EvalResult = struct { matched: bool, rematch: [][]u8, pub fn deinit(self: *EvalResult, allocator: std.mem.Allocator) void };`
   - `pub const Token = struct { value: [:0]const u8, quoted: bool = false };`
   - `pub fn evaluateExtended(allocator: std.mem.Allocator, tokens: []const Token, eval_ctx: EvalContext) !EvalResult`
   - Expects tokens inside `[[ ... ]]` (accepts with or without trailing `]]`, rejecting missing closing `]]` if caller passes `expect_closing` or handling cleanly — document clearly: let's take `tokens: []const Token` where `[[` is already stripped and trailing `]]` MUST be present and stripped, returning `error.MissingClosingDoubleBracket` if absent!).
   - Precedence: `( ... )` > `! expr` > `expr && expr` > `expr || expr` (with short-circuit evaluation!).
   - Unary operators: `-z`, `-n`, `-e`, `-f`, `-d`, `-L`, `-h`, `-s`, `-r`, `-w`, `-x`, and `-v VAR` (checks `eval_ctx.var_exists`).
   - Binary operators:
     - `==` and `=`: if RHS `quoted == true`, literal equality; if RHS `quoted == false`, glob pattern match via `glob.atomsFromRaw` + `glob.matchPattern`!
     - `!=`: negation of `==` (respecting RHS `quoted`!).
     - `=~`: regex match via `regexMatch`, populating `EvalResult.rematch` with capture groups (`BASH_REMATCH[0..]`) on match!
     - `<` and `>`: lexicographic byte comparison.
     - `-eq`, `-ne`, `-lt`, `-le`, `-gt`, `-ge`: signed 64-bit integer comparison.
     - `-nt`, `-ot`, `-ef`: file mtime newer/older and same-dev+ino via `std.os.linux.statx`.
   - Single non-operator token evaluates true iff `token.value.len > 0`.
3. **Safe Non-Word-Splitting `$@` / `$*` Vector Expansion (`expandPositionalVector`)**:
   - `pub const ExpandedArg = struct { value: []u8, quoted: bool };`
   - `pub fn freeExpandedArgs(allocator: std.mem.Allocator, args: []ExpandedArg) void`
   - `pub fn expandPositionalVector(allocator: std.mem.Allocator, raw_word: []const u8, positional: []const []const u8, ifs: []const u8) !?[]ExpandedArg`:
     - Returns `null` if `raw_word` is not a `$@`/`"$@"`/`$*`/`"$*"` vector form (caller falls back to normal single-word expansion).
     - For `"$@"` or `$@` (and `"prefix$@suffix"`): preserves EXACT argument boundaries with **ZERO word-splitting**! Empty `positional` produces 0 args for bare `"$@"`/`$@`. Each element keeps `quoted = true` when inside quotes (and IZhyll NEVER splits on spaces even when unquoted!).
     - For `"$*"`: joins `positional` with the first byte of `ifs` (or `' '` if empty) into a SINGLE `ExpandedArg{ .quoted = true }`!
     - For bare `$*`: preserves elements without unsafe word-splitting inside elements!

## Required Unit Tests (all must pass with `std.testing.allocator`, 0 memory leaks)
1. `evaluateExtended`: `&&`, `||`, `!`, `( ... )` precedence and short-circuiting.
2. Glob matching in `[[ ... ]]`: `[[ foo.zig == *.zig ]]` → true, `[[ foo.zig == "*.zig" ]]` (quoted RHS) → false, `[[ bar.txt != *.zig ]]` → true.
3. Regex matching in `[[ ... ]]`: `[[ "v2.14.0" =~ ^v([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]` → true with `rematch = ["v2.14.0", "2", "14", "0"]`; character classes, alternation `(foo|bar)`, `\d+`, and ReDoS guard `(a+)+b` against 30 `'a'`s finishes instantaneously.
4. `-v VAR`, `-lt`/`-ge`, `<`/`>`, and file tests (`-f`, `-d`, `-ef`, `-nt`/`-ot` on temp files).
5. `expandPositionalVector`: `"$@"` over `["ISyCo Git", "my file.txt"]` yields 2 intact args (never split into 4!), bare `"$@"` over empty positional yields 0 args, `"$*"` with `IFS=":"` joins into 1 arg `"ISyCo Git:my file.txt"`, and `"prefix-$@-suffix"` attaches prefix to first and suffix to last.

## Definition of Done
- `zig fmt src/test_ext.zig`
- `zig test src/test_ext.zig -j1` passes 100% with 0 leaks.
- Commit ONLY `src/test_ext.zig` with a clear commit message.
