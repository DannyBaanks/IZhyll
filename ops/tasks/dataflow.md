# Wave 4 Task: `src/dataflow.zig` — Typed Structured Dataflow Pipelines (`df`)

## Objective
Implement `src/dataflow.zig` in Zig 0.16.0 for IZhyll's native structured dataflow builtin (`df`).
Read `src/contracts.zig` and `src/receipt.zig` first to match exact Zig 0.16.0 APIs (`std.ArrayList(T).empty`, `std.json`, `std.Io.Writer.Allocating`, NO `@cImport`).

## Scope & Strict Ownership
- Create ONLY `src/dataflow.zig`. Do NOT modify any other file.
- Must compile and pass standalone with `zig test src/dataflow.zig -j1` (no `-lc`).
- Zero filesystem I/O: operates strictly on in-memory `stdin_bytes: []const u8` and returns newly-allocated `[]u8` output, so it works at full native speed in **ZERO-WRITE `readonly` Landlock**!

## Required Public API

```zig
pub const max_input_bytes: usize = 8 * 1024 * 1024;
pub const max_rows: usize = 50_000;

pub const Error = error{
    UnknownSubcommand,
    InvalidArguments,
    InvalidJsonLine,
    InvalidCsv,
    InputTooLarge,
    TooManyRows,
    UnsupportedOperator,
    OutOfMemory,
};

/// Execute a `df <subcmd> [args...]` transform over `stdin_bytes`.
/// `args` is the slice AFTER `"df"` (e.g. `&.{ "where", "decision", "==", "deny" }`).
pub fn run(allocator: std.mem.Allocator, args: []const []const u8, stdin_bytes: []const u8) Error![]u8
```

### Required Subcommands
All JSONL inputs accept one JSON object per non-empty line (skipping blank lines; non-object or malformed JSON fails closed with `Error.InvalidJsonLine`).

1. **`from-csv`**:
   - RFC-4180 CSV parser (handles quoted fields with commas, doubled `""` quotes, `\r\n` and `\n`).
   - First non-empty row = column headers; each subsequent row emits a JSONL object mapping header -> string value (or auto-typed? Keep strings exact, or preserve exact CSV text as JSON strings so IDs/leading zeros are never mangled!).
2. **`to-csv`**:
   - Converts JSONL object stream to RFC-4180 CSV. Union of keys in first-seen column order forms the header row; escapes fields containing `,`, `"`, `\n`, `\r`.
3. **`to-table`**:
   - Renders JSONL object stream as a clean, aligned ASCII table with header row, separator (`---+---`), and padded columns (truncating values > 60 chars with `...` so wide fields stay readable). Empty input returns `"(empty)\n"`.
4. **`where <field> <op> <value>`**:
   - Filters JSONL rows by field value (missing field does not match except `!=`).
   - Supported ops:
     - `==`, `!=`: string/number/bool equality (compares rendered scalar value, e.g. `42 == "42"`, `true == "true"`, `"deny" == "deny"`).
     - `~`, `!~`: case-sensitive substring match (contains / does not contain).
     - `>`, `>=`, `<`, `<=`: numeric comparison (`f64`/`i64`) if both field value and `<value>` parse as numbers, else lexicographic string comparison.
   - Emits matching original JSONL lines (canonicalized JSON + `\n`).
5. **`select <field1> [field2 ...]`**:
   - Projects only the requested fields (in exact argument order) from each JSONL object; missing fields omitted (or `null`? Omit missing fields or emit `null` — let's emit only present fields if present, or `null` if missing so CSV/table columns align cleanly! Pick `null` for missing fields and document it in a doc comment).
6. **`sort-by [--desc] <field>`**:
   - Deterministic stable sort of JSONL rows by `<field>`: numbers compare numerically (`2 < 10`), strings compare lexicographically, missing/null sort last.
7. **`group-count <field>`**:
   - Groups JSONL rows by stringified value of `<field>` (missing -> `"(missing)"`), outputs JSONL rows `{"key":..., "count":N}` sorted by `count` descending, then `key` ascending.
8. **`stats <field>`**:
   - Parses numeric values of `<field>` (skipping non-numeric/missing), outputs one JSONL summary line: `{"field":..., "count":N, "min":..., "max":..., "sum":..., "avg":...}` (if `count == 0`, `min/max/avg` are `null`, `sum` is `0`).
9. **`help`**:
   - Returns concise usage listing all subcommands.

## Required Standalone Tests (`zig test src/dataflow.zig -j1`)
1. `from-csv` -> `where` -> `select` -> `to-csv` round-trip including commas, spaces (`"ISyCo Git"`), and escaped quotes `""`.
2. `where` on IZhyll receipt-like JSONL (`decision == deny`, `exit_code >= 126`, `reason ~ outside`).
3. `sort-by` numeric order (`2` before `10`) and `--desc` reverse order.
4. `group-count` produces deterministic descending count + alphabetical tie-break.
5. `stats` computes exact `count`, `min`, `max`, `sum`, `avg` (plus `count == 0` case).
6. `to-table` renders aligned columns cleanly and handles empty input.
7. Fail-closed errors: malformed JSON line (`InvalidJsonLine`), unknown subcommand (`UnknownSubcommand`), bad operator (`UnsupportedOperator`), missing args (`InvalidArguments`).

## Verification & Commit
Run:
```sh
zig fmt src/dataflow.zig
zig test src/dataflow.zig -j1
git add src/dataflow.zig
git commit -m "Add typed structured dataflow engine (src/dataflow.zig)" -- src/dataflow.zig
```
Report commit SHA and test results, then stop.
