IZhyll Linux shell in Zig 0.16.0. Your isolated clone is /work. Read ONLY src/contracts.zig, src/lex.zig, and src/parse.zig, then immediately create ONLY src/script.zig (~260-340 lines total; do NOT explore other files or /opt/zig).
Use Zig 0.16: `std.ArrayList(T) = .empty` (pass allocator to `append`/`deinit`/`toOwnedSlice`), `@import("lex.zig")`, `@import("contracts.zig")`, `@import("vars.zig")`.
All AST nodes are allocated in the caller-provided arena `std.mem.Allocator` (no per-node deinit needed).

Export in src/script.zig:
- `pub const max_stages: usize = 32;`
- `pub const max_nesting: usize = 64;`
- `pub const Error = lex.Error || error{ ExpectedCommand, ExpectedRedirectTarget, ExpectedThen, ExpectedFi, ExpectedDo, ExpectedDone, ExpectedIn, ExpectedEsac, ExpectedBraceClose, ExpectedFuncBody, ExpectedPattern, InvalidForName, InvalidFuncName, UnexpectedToken, PipelineTooLong, NestingTooDeep, OutOfMemory };`
- AST types:
  - `pub const Assignment = struct { name: []const u8, value_word: []const u8 };`
  - `pub const Redirect = struct { kind: contracts.RedirectKind, target_word: ?[]const u8 };`
  - `pub const SimpleCommand = struct { assignments: []const Assignment, words: []const []const u8, redirects: []const Redirect };`
  - `pub const IfBranch = struct { cond: List, body: List };`
  - `pub const IfStmt = struct { branches: []const IfBranch, else_body: ?List, redirects: []const Redirect };`
  - `pub const LoopStmt = struct { until: bool, cond: List, body: List, redirects: []const Redirect };`
  - `pub const ForStmt = struct { var_name: []const u8, words: ?[]const []const u8, body: List, redirects: []const Redirect };`
  - `pub const CaseArm = struct { patterns: []const []const u8, body: List };`
  - `pub const CaseStmt = struct { word: []const u8, arms: []const CaseArm, redirects: []const Redirect };`
  - `pub const BraceGroup = struct { body: List, redirects: []const Redirect };`
  - `pub const FuncDef = struct { name: []const u8, body: *const Node };`
  - `pub const Node = union(enum) { simple: SimpleCommand, if_stmt: IfStmt, while_stmt: LoopStmt, for_stmt: ForStmt, case_stmt: CaseStmt, brace_group: BraceGroup, func_def: FuncDef };`
  - `pub const Pipeline = struct { negated: bool = false, stages: []const Node };`
  - `pub const CondOp = enum { and_if, or_if };`
  - `pub const CondPipeline = struct { op: CondOp, pipeline: Pipeline };`
  - `pub const AndOr = struct { first: Pipeline, rest: []const CondPipeline };`
  - `pub const List = []const AndOr;`
- `pub fn parse(allocator: std.mem.Allocator, input: []const u8) Error!List`:
  - Tokenizes `input` using `lex.Lexer` (skipping `#...` comments at token boundaries just like `src/parse.zig` does!).
  - Parses compound statements, pipelines (`!`, `|`), conditional chains (`&&`, `||`), lists (`;`, `\n`), and trailing redirections on compound statements:
    - `if <list>; then <list> [elif <list>; then <list>]* [else <list>] fi`
    - `while <list>; do <list> done` and `until <list>; do <list> done`
    - `for <name> [in <word>...]; do <list> done` (also `for <name>; do` or `for <name>\ndo` with `words = null`; validate `vars.isValidName(name)` else `InvalidForName`)
    - `case <word> in [ [(] pat [| pat]* ) <list> [;;] ]* esac` (allow newlines between `in`, arms, and `esac`; optional `;;` on the last arm before `esac`; arm body may be empty)
    - `{ <list>; }` brace group (keyword `{` closed by `}`)
    - Function definitions: `NAME ( ) <compound-node>` (e.g. `foo() { echo hi; }`) and `function NAME [()] <compound-node>` (validate `vars.isValidName(name)` else `InvalidFuncName`)
    - Leading `!` on a pipeline sets `pipeline.negated = true`
    - Simple commands: leading `NAME=VAL` assignments (`vars.splitAssignment`), words, and redirections (`<`, `>`, `>>`, `2>`, `2>>`, `2>&1`) in any order.
  - Rejects empty statements like `a; ;b`, trailing `|`, trailing `&&`/`||`, stray `fi`/`done`/`esac`/`}`/`then`/`do`/`else`/`elif`, unclosed blocks, and nesting > `max_nesting`.
  - Keep raw words unexpanded (expansion happens at runtime!).

Include concise unit tests (using `std.heap.ArenaAllocator` over `std.testing.allocator`):
- `if ...; then ...; elif ...; then ...; else ...; fi`
- `while ...; do ...; done` and `until ...; do ...; done`
- `for x in a b *.zig; do echo "$x"; done` and `for x; do echo "$x"; done`
- `case "$x" in a|b) echo 1;; *) echo 2;; esac` (and optional `(` / last arm without `;;`)
- Function defs `greet() { echo "$1"; }` and `function helper { return 0; }`
- Negated pipeline `! cmd1 | cmd2 && echo ok`, compound redirect `if true; then echo hi; fi > out.txt`
- Nested `if` inside `for`
- Negative syntax errors: missing `fi`, missing `then`, missing `done`, missing `esac`, stray `fi`, `for 1bad in a; do echo x; done`, `a; ;b`, `echo ok |`, `echo ok &&`.
Run `zig fmt src/script.zig` and `zig test src/script.zig -j1`. Commit ONLY src/script.zig via `git add src/script.zig && git commit -m "Add Bloque B control-flow AST and parser" -- src/script.zig`. Report SHA and test output.
