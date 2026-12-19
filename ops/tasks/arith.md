IZhyll Linux shell in Zig 0.16.0. Your isolated clone is /work. Do NOT explore other files or /opt/zig. Immediately create ONLY src/arith.zig (~180-240 lines total, pure Zig, zero allocations, no `@cImport`).

Export in src/arith.zig:
- `pub const Error = error{ InvalidSyntax, UnexpectedToken, UnclosedParen, DivisionByZero, Overflow, InvalidShift, UnsetVariable, InvalidNumber, NestingTooDeep };`
- `pub const LookupFn = *const fn (ctx: *const anyopaque, name: []const u8) ?[]const u8;`
- `pub const Context = struct { ctx: *const anyopaque = @ptrFromInt(1), lookup: ?LookupFn = null };`
- `pub fn eval(expr: []const u8, context: Context) Error!i64`

Semantics for `eval`:
- Skips ASCII whitespace (` `, `\t`, `\n`, `\r`). Empty expression -> `InvalidSyntax`. Trailing tokens -> `UnexpectedToken`.
- Integer literals: decimal (`0`, `42`), hex (`0x1f`, `0XFF`), octal (`0755`, `010`), parsed with overflow checking (`Overflow`).
- Variable references: valid shell identifier (`[A-Za-z_][A-Za-z0-9_]*`), with optional leading `$` (e.g. `x` or `$x`). Look up via `context.lookup`; if `lookup == null` or returns `null` -> `UnsetVariable`. Trim ASCII whitespace from returned value; if empty -> `InvalidNumber`; parse optional leading `+`/`-` + decimal/hex/octal integer (`InvalidNumber` or `Overflow`).
- Full C/POSIX operator precedence (recursive descent, max nesting depth 64 -> `NestingTooDeep`):
  1. Primary: integer literal, variable, `( expr )` (`UnclosedParen` if missing `)`)
  2. Unary: `+`, `-` (checked negate: `-minInt(i64)` -> `Overflow`), `!` (logical not: `0 -> 1`, else `0`), `~` (bitwise not)
  3. Multiplicative: `*`, `/`, `%` (`DivisionByZero` on rhs == 0; `minInt(i64) / -1` and `minInt(i64) % -1` -> `Overflow`; `std.math.mul` for `*`)
  4. Additive: `+`, `-` (`std.math.add`/`std.math.sub` -> `Overflow`)
  5. Shifts: `<<`, `>>` (reject rhs `< 0` or `>= 64` -> `InvalidShift`; cast to `u6` after range check)
  6. Relational: `<`, `<=`, `>`, `>=` (yield `1` or `0`)
  7. Equality: `==`, `!=` (yield `1` or `0`)
  8. Bitwise: `&`, then `^`, then `|`
  9. Logical `&&` (yields `1` or `0`; MUST short-circuit! When LHS is `0`, parse RHS syntactically without evaluating division/variable/overflow errors, e.g. `0 && (1 / 0)` returns `0`)
  10. Logical `||` (yields `1` or `0`; MUST short-circuit! `1 || (1 / 0)` returns `1`)
  11. Ternary `cond ? a : b` (right-associative; MUST short-circuit! Only evaluate the chosen branch; parse the unchosen branch syntactically)

Include concise unit tests for:
- Precedence (`1 + 2 * 3 == 7`, `(1 + 2) * 3 == 9`, shifts, bitwise, comparisons, unary `-!~+`)
- Hex (`0x10 + 0X0a == 26`) and octal (`010 == 8`, `0755 == 493`)
- Variables (`x + $y * 2`), unset variable (`UnsetVariable`), non-numeric variable (`InvalidNumber`)
- Short-circuiting (`0 && (1 / 0) == 0`, `1 || (1 / 0) == 1`, `1 ? 42 : (1 / 0) == 42`, `0 ? (1 / 0) : 7 == 7`, nested right-assoc ternary)
- Safety errors: `1 / 0` (`DivisionByZero`), `1 % 0` (`DivisionByZero`), `9223372036854775807 + 1` (`Overflow`), `(-9223372036854775807 - 1) / -1` (`Overflow`), `1 << 64` (`InvalidShift`), `1 << -1` (`InvalidShift`), deep `((((...` (`NestingTooDeep`), `""` (`InvalidSyntax`), `1 2` (`UnexpectedToken`), `(1 + 2` (`UnclosedParen`).
Run `zig fmt src/arith.zig` and `zig test src/arith.zig -j1`. Commit ONLY src/arith.zig via `git add src/arith.zig && git commit -m "Add checked integer arithmetic evaluator" -- src/arith.zig`. Report SHA and test output.
