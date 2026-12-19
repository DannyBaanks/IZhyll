IZhyll Linux shell in Zig 0.16.0. Your isolated clone is `/work`.
Write ONLY `src/vars.zig` (do not edit any other file).
Read `src/contracts.zig` and `src/parse.zig` first.

## Goal
Implement the shell variable table and rich safe parameter expander with per-field provenance in `src/vars.zig`.
Remember IZhyll's core safety rule: **one word produces one field — NEVER word-split parameter values on spaces**.

## Zig 0.16.0 reminders
- Use `std.ArrayList(T) = .empty` and pass `allocator` to `append`/`appendSlice`/`deinit`/`toOwnedSlice`.
- Use `std.StringHashMapUnmanaged(T) = .empty` and pass `allocator` to `put`/`get`/`fetchRemove`/`deinit`.
- Do NOT use removed APIs (`std.fs.cwd`, `fixedBufferStream`, `ArrayList.init`, `std.os.environ`).

## Required public API
1. `pub fn isValidName(name: []const u8) bool`
   - Non-empty, starts with ASCII alpha or `_`, remaining bytes ASCII alphanumeric or `_`.
2. `pub fn splitAssignment(raw_word: []const u8) ?struct { name: []const u8, value: []const u8 }`
   - Recognizes `NAME=VALUE` at the start of an unquoted command word (where `NAME` passes `isValidName`).
   - Returns `null` if there is no `=`, if `NAME` is invalid, or if any quote appears before `=`.
3. `pub const Store = struct { ... }`:
   - Holds shell-local variables (not necessarily exported to child processes) and tracks which names are exported.
   - `pub fn init(allocator: std.mem.Allocator) Store`
   - `pub fn deinit(self: *Store) void`
   - `pub fn setLocal(self: *Store, name: []const u8, value: []const u8) !void` (dupes key/value cleanly, frees old value on overwrite; keeps exported flag if already exported)
   - `pub fn setExport(self: *Store, name: []const u8, value: []const u8) !void` (sets value and marks exported)
   - `pub fn markExport(self: *Store, name: []const u8) !void` (marks existing local var as exported, or creates empty exported var)
   - `pub fn unset(self: *Store, name: []const u8) void` (removes from store)
   - `pub fn get(self: *const Store, name: []const u8) ?[]const u8` (returns value if in store, null otherwise)
   - `pub fn isExported(self: *const Store, name: []const u8) bool`
4. `pub const LookupContext = struct {`
   - `store: *const Store,`
   - `env_fallback: ?*const fn (name: []const u8) ?[]const u8 = null,` (checks `store.get(name)` first, then `env_fallback` if non-null)
   - `last_status: u8 = 0,`
   - `pid: i32 = 0,`
   - `positional: []const []const u8 = &.{},` (for `$1`..`$9`, `$#`)
   - `script_name: []const u8 = "izhyll",` (for `$0`)
   `};`
5. `pub const ExpandedWord = struct {`
   - `bytes: [:0]u8,`
   - `provenance: contracts.FieldProvenance,`
   `};`
6. `pub const ExpandError = error{ UnsetParameter, UnclosedQuote, DanglingEscape, ExpectedParameter, ExpectedClosingBrace, ParameterErrorMessage, ArgumentTooLong, NoCommandSubstitution, QuoteSpecialCharacter, OutOfMemory };`
7. `pub fn expandWord(allocator: std.mem.Allocator, raw_word: []const u8, ctx: LookupContext) ExpandError!ExpandedWord`
   - Parses and expands a single raw lexed word (keeping quotes/escapes semantics from `src/parse.zig`):
     - Leading `~` or `~/...` expands `HOME` (if unquoted).
     - Single quotes `'...'`: literal bytes, no expansion, marks origin `.quoted` if no parameter.
     - Double quotes `"..."`: expands `$...`, backslash escapes `\"`, `\\`, `\$`, `` \` ``, `\<newline>`. Tracks `in_quotes = true`.
     - Unquoted `$...`: marks `provenance.has_unquoted_param = true`!
     - If ANY expanded parameter evaluates to an empty string (`""`), marks `provenance.has_empty_param = true`!
     - Supported parameter forms (both quoted and unquoted):
       - `$?` -> decimal `ctx.last_status`
       - `$$` -> decimal `ctx.pid`
       - `$#` -> decimal `ctx.positional.len`
       - `$0` -> `ctx.script_name`
       - `$1`..`$9` -> positional arg (or `error.UnsetParameter` if out of bounds)
       - `$NAME` and `${NAME}` -> lookup (or `error.UnsetParameter` if unset)
       - `${NAME:-default}` -> value if set and non-empty, else `default`
       - `${NAME-default}` -> value if set (even if empty), else `default`
       - `${NAME:+alt}` -> `alt` if set and non-empty, else `""`
       - `${NAME:?msg}` -> value if set and non-empty, else `error.ParameterErrorMessage`
       - `${#NAME}` -> decimal byte length of value (or `error.UnsetParameter` if unset)
       - `${NAME#prefix}` -> strip literal prefix if matching at start
       - `${NAME%suffix}` -> strip literal suffix if matching at end
     - Enforce max argument length `131071` bytes (`error.ArgumentTooLong`).
     - Still reject unquoted backticks `` ` `` (`NoCommandSubstitution`) and unquoted `()*?[` (`QuoteSpecialCharacter`) so existing parser invariants hold cleanly until glob/subst milestones.
     - Never word-split! `"ISyCo Git"` inside `$H` produces ONE `ExpandedWord` with `bytes = "ISyCo Git"`, `provenance.origin = .parameter`, `provenance.has_unquoted_param = true`.

## Required unit tests (in `src/vars.zig`)
- `Store` lifecycle with `std.testing.allocator` (zero memory leaks!): setLocal, overwrite, setExport, markExport, unset.
- `splitAssignment`: `FOO=bar`, `A=`, `X="a b"` (valid), `"FOO"=bar` (null), `1A=2` (null), `echo` (null).
- Provenance tests:
  - Unquoted `$H` with `"ISyCo Git"` -> single field `"ISyCo Git"`, `has_unquoted_param == true`, `has_empty_param == false`.
  - Quoted `"$H"` -> single field `"ISyCo Git"`, `has_unquoted_param == false`.
  - Empty variable `"$EMPTY/foo"` -> `has_empty_param == true`.
  - Literal `"hello"` vs `'hello'` -> `origin` literal vs quoted, `has_unquoted_param == false`.
- All `${...}` parameter forms: `:-`, `-`, `:+`, `:?`, `#` length, `#prefix`, `%suffix`, `$?`, `$$`, `$0`, `$1`, `$#`, `~/docs`.
- Negative tests: unset `$NOPE`, unclosed `${FOO`, unclosed quote, dangling escape, backtick, unquoted `*`.

## Verification & commit
Run:
  `zig fmt src/vars.zig`
  `zig test src/vars.zig -j1`
Commit ONLY `src/vars.zig` with `git add src/vars.zig && git commit -- src/vars.zig -m "Add shell variable store and provenance-aware parameter expansion"`.
Report the commit SHA, test results, and any edge cases. No deletion, no push, no edits to other files.
