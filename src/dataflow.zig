const std = @import("std");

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

const Value = std.json.Value;
const Row = struct { value: Value, line: []const u8 };
const Group = struct { key: []const u8, count: usize };

const Output = struct {
    allocator: std.mem.Allocator,
    bytes: std.ArrayList(u8) = .empty,

    fn append(self: *Output, bytes: []const u8) Error!void {
        try self.bytes.appendSlice(self.allocator, bytes);
    }

    fn byte(self: *Output, value: u8) Error!void {
        try self.bytes.append(self.allocator, value);
    }

    fn ownedCopy(self: *Output, allocator: std.mem.Allocator) Error![]u8 {
        return allocator.dupe(u8, self.bytes.items) catch error.OutOfMemory;
    }
};

fn jsonText(allocator: std.mem.Allocator, value: anytype) Error![]const u8 {
    var writer: std.Io.Writer.Allocating = .init(allocator);
    defer writer.deinit();
    std.json.Stringify.value(value, .{}, &writer.writer) catch return error.OutOfMemory;
    return allocator.dupe(u8, writer.written()) catch error.OutOfMemory;
}

fn appendJson(out: *Output, allocator: std.mem.Allocator, value: anytype) Error!void {
    try out.append(try jsonText(allocator, value));
}

fn scalarText(allocator: std.mem.Allocator, value: Value) Error![]const u8 {
    return switch (value) {
        .string => |s| s,
        else => try jsonText(allocator, value),
    };
}

fn field(row: Value, name: []const u8) ?Value {
    if (row != .object) return null;
    return row.object.get(name);
}

fn parseRows(allocator: std.mem.Allocator, input: []const u8) Error!std.ArrayList(Row) {
    var rows: std.ArrayList(Row) = .empty;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0) continue;
        if (rows.items.len == max_rows) return error.TooManyRows;
        const parsed = std.json.parseFromSlice(Value, allocator, line, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJsonLine,
        };
        if (parsed.value != .object) return error.InvalidJsonLine;
        try rows.append(allocator, .{ .value = parsed.value, .line = line });
    }
    return rows;
}

fn appendCanonicalRow(out: *Output, allocator: std.mem.Allocator, row: Value) Error!void {
    try appendJson(out, allocator, row);
    try out.byte('\n');
}

fn csvCell(out: *Output, value: []const u8) Error!void {
    const quote = std.mem.indexOfAny(u8, value, ",\"\r\n") != null;
    if (quote) try out.byte('"');
    for (value) |c| {
        if (c == '"') try out.byte('"');
        try out.byte(c);
    }
    if (quote) try out.byte('"');
}

fn csvRecord(out: *Output, values: []const []const u8) Error!void {
    for (values, 0..) |value, i| {
        if (i != 0) try out.byte(',');
        try csvCell(out, value);
    }
    try out.append("\r\n");
}

fn toCsv(allocator: std.mem.Allocator, rows: []const Row, out: *Output) Error!void {
    if (rows.len == 0) return;
    var columns: std.ArrayList([]const u8) = .empty;
    for (rows) |row| {
        for (row.value.object.keys()) |key| {
            var found = false;
            for (columns.items) |old| if (std.mem.eql(u8, old, key)) {
                found = true;
                break;
            };
            if (!found) try columns.append(allocator, key);
        }
    }
    try csvRecord(out, columns.items);
    const cells = try allocator.alloc([]const u8, columns.items.len);
    for (rows) |row| {
        for (columns.items, 0..) |key, i| {
            cells[i] = if (row.value.object.get(key)) |v| try scalarText(allocator, v) else "";
        }
        try csvRecord(out, cells);
    }
}

fn processCsvRecord(
    allocator: std.mem.Allocator,
    out: *Output,
    cells: []const []const u8,
    headers: *?[]const []const u8,
    row_count: *usize,
    blank_line: bool,
) Error!void {
    if (blank_line) return;
    if (headers.* == null) {
        headers.* = try allocator.dupe([]const u8, cells);
        return;
    }
    const names = headers.*.?;
    if (cells.len != names.len) return error.InvalidCsv;
    if (row_count.* == max_rows) return error.TooManyRows;
    row_count.* += 1;
    try out.byte('{');
    for (names, 0..) |name, i| {
        if (i != 0) try out.byte(',');
        try appendJson(out, allocator, name);
        try out.byte(':');
        try appendJson(out, allocator, cells[i]);
    }
    try out.append("}\n");
}

fn fromCsv(allocator: std.mem.Allocator, input: []const u8, out: *Output) Error!void {
    var cells: std.ArrayList([]const u8) = .empty;
    var current: std.ArrayList(u8) = .empty;
    var headers: ?[]const []const u8 = null;
    var row_count: usize = 0;
    var quoted = false;
    var after_quote = false;
    var field_started = false;
    var i: usize = 0;

    while (i < input.len) {
        const c = input[i];
        if (quoted) {
            if (c == '"') {
                if (i + 1 < input.len and input[i + 1] == '"') {
                    try current.append(allocator, '"');
                    i += 2;
                } else {
                    quoted = false;
                    after_quote = true;
                    i += 1;
                }
            } else {
                try current.append(allocator, c);
                i += 1;
            }
            continue;
        }

        if (after_quote and c != ',' and c != '\n' and c != '\r') return error.InvalidCsv;
        if (c == '"') {
            if (field_started or current.items.len != 0) return error.InvalidCsv;
            quoted = true;
            field_started = true;
            i += 1;
        } else if (c == ',') {
            try cells.append(allocator, try allocator.dupe(u8, current.items));
            current.clearRetainingCapacity();
            field_started = false;
            after_quote = false;
            i += 1;
        } else if (c == '\n' or c == '\r') {
            if (c == '\r' and (i + 1 == input.len or input[i + 1] != '\n')) return error.InvalidCsv;
            const blank_line = !field_started and cells.items.len == 0 and current.items.len == 0;
            try cells.append(allocator, try allocator.dupe(u8, current.items));
            try processCsvRecord(allocator, out, cells.items, &headers, &row_count, blank_line);
            cells.clearRetainingCapacity();
            current.clearRetainingCapacity();
            field_started = false;
            after_quote = false;
            i += if (c == '\r') 2 else 1;
        } else {
            try current.append(allocator, c);
            field_started = true;
            i += 1;
        }
    }
    if (quoted) return error.InvalidCsv;
    if (field_started or after_quote or cells.items.len != 0 or current.items.len != 0) {
        try cells.append(allocator, try allocator.dupe(u8, current.items));
        try processCsvRecord(allocator, out, cells.items, &headers, &row_count, false);
    }
}

fn matchesWhere(allocator: std.mem.Allocator, item: ?Value, op: []const u8, wanted: []const u8) Error!bool {
    if (item == null) return std.mem.eql(u8, op, "!=");
    const actual = try scalarText(allocator, item.?);
    if (std.mem.eql(u8, op, "==")) return std.mem.eql(u8, actual, wanted);
    if (std.mem.eql(u8, op, "!=")) return !std.mem.eql(u8, actual, wanted);
    if (std.mem.eql(u8, op, "~")) return std.mem.indexOf(u8, actual, wanted) != null;
    if (std.mem.eql(u8, op, "!~")) return std.mem.indexOf(u8, actual, wanted) == null;
    const actual_num = std.fmt.parseFloat(f64, actual) catch null;
    const wanted_num = std.fmt.parseFloat(f64, wanted) catch null;
    const cmp: std.math.Order = if (actual_num != null and wanted_num != null)
        std.math.order(actual_num.?, wanted_num.?)
    else
        std.mem.order(u8, actual, wanted);
    if (std.mem.eql(u8, op, ">")) return cmp == .gt;
    if (std.mem.eql(u8, op, ">=")) return cmp != .lt;
    if (std.mem.eql(u8, op, "<")) return cmp == .lt;
    if (std.mem.eql(u8, op, "<=")) return cmp != .gt;
    return error.UnsupportedOperator;
}

fn isNumber(value: Value) bool {
    return value == .integer or value == .float or value == .number_string;
}

fn compareRows(allocator: std.mem.Allocator, a: Value, b: Value, key: []const u8) Error!std.math.Order {
    const av = field(a, key);
    const bv = field(b, key);
    const a_missing = av == null or av.? == .null;
    const b_missing = bv == null or bv.? == .null;
    if (a_missing or b_missing) {
        if (a_missing and b_missing) return .eq;
        return if (a_missing) .gt else .lt;
    }
    if (isNumber(av.?) and isNumber(bv.?)) {
        const an = std.fmt.parseFloat(f64, try scalarText(allocator, av.?)) catch 0;
        const bn = std.fmt.parseFloat(f64, try scalarText(allocator, bv.?)) catch 0;
        return std.math.order(an, bn);
    }
    return std.mem.order(u8, try scalarText(allocator, av.?), try scalarText(allocator, bv.?));
}

fn sortRows(allocator: std.mem.Allocator, rows: []Row, key: []const u8, descending: bool) Error!void {
    if (rows.len < 2) return;
    const scratch = allocator.alloc(Row, rows.len) catch return error.OutOfMemory;
    var width: usize = 1;
    while (width < rows.len) {
        var start: usize = 0;
        while (start < rows.len) {
            const mid = @min(start + width, rows.len);
            const end = @min(mid + width, rows.len);
            var left = start;
            var right = mid;
            var dest = start;
            while (left < mid and right < end) {
                var order = try compareRows(allocator, rows[left].value, rows[right].value, key);
                const left_value = field(rows[left].value, key);
                const right_value = field(rows[right].value, key);
                const left_missing = left_value == null or left_value.? == .null;
                const right_missing = right_value == null or right_value.? == .null;
                if (descending and !left_missing and !right_missing) order = switch (order) {
                    .lt => .gt,
                    .gt => .lt,
                    .eq => .eq,
                };
                if (order != .gt) {
                    scratch[dest] = rows[left];
                    left += 1;
                } else {
                    scratch[dest] = rows[right];
                    right += 1;
                }
                dest += 1;
            }
            while (left < mid) : (left += 1) {
                scratch[dest] = rows[left];
                dest += 1;
            }
            while (right < end) : (right += 1) {
                scratch[dest] = rows[right];
                dest += 1;
            }
            @memcpy(rows[start..end], scratch[start..end]);
            start = end;
        }
        if (width > rows.len / 2) break;
        width *= 2;
    }
}

fn groupLessThan(_: void, a: Group, b: Group) bool {
    if (a.count != b.count) return a.count > b.count;
    return std.mem.order(u8, a.key, b.key) == .lt;
}

const StatsLine = struct {
    field: []const u8,
    count: usize,
    min: ?f64,
    max: ?f64,
    sum: f64,
    avg: ?f64,
};

fn runInner(allocator: std.mem.Allocator, args: []const []const u8, input: []const u8) Error![]u8 {
    if (args.len == 0) return error.InvalidArguments;
    var out: Output = .{ .allocator = allocator };
    const cmd = args[0];

    if (std.mem.eql(u8, cmd, "help")) {
        if (args.len != 1) return error.InvalidArguments;
        try out.append("df from-csv | to-csv | to-table | where <field> <op> <value> | select <field...> | sort-by [--desc] <field> | group-count <field> | stats <field> | help\n");
    } else if (std.mem.eql(u8, cmd, "from-csv")) {
        if (args.len != 1) return error.InvalidArguments;
        try fromCsv(allocator, input, &out);
    } else if (std.mem.eql(u8, cmd, "to-csv") or std.mem.eql(u8, cmd, "to-table") or
        std.mem.eql(u8, cmd, "where") or std.mem.eql(u8, cmd, "select") or
        std.mem.eql(u8, cmd, "sort-by") or std.mem.eql(u8, cmd, "group-count") or
        std.mem.eql(u8, cmd, "stats"))
    {
        const rows_list = try parseRows(allocator, input);
        const rows = rows_list.items;
        if (std.mem.eql(u8, cmd, "to-csv")) {
            if (args.len != 1) return error.InvalidArguments;
            try toCsv(allocator, rows, &out);
        } else if (std.mem.eql(u8, cmd, "to-table")) {
            if (args.len != 1) return error.InvalidArguments;
            try toTable(allocator, rows, &out);
        } else if (std.mem.eql(u8, cmd, "where")) {
            if (args.len != 4) return error.InvalidArguments;
            const valid = [_][]const u8{ "==", "!=", "~", "!~", ">", ">=", "<", "<=" };
            var supported = false;
            for (valid) |op| if (std.mem.eql(u8, op, args[2])) {
                supported = true;
                break;
            };
            if (!supported) return error.UnsupportedOperator;
            for (rows) |row| if (try matchesWhere(allocator, field(row.value, args[1]), args[2], args[3])) {
                try appendCanonicalRow(&out, allocator, row.value);
            };
        } else if (std.mem.eql(u8, cmd, "select")) {
            if (args.len < 2) return error.InvalidArguments;
            for (rows) |row| {
                try out.byte('{');
                for (args[1..], 0..) |name, i| {
                    if (i != 0) try out.byte(',');
                    try appendJson(&out, allocator, name);
                    try out.byte(':');
                    if (field(row.value, name)) |v| try appendJson(&out, allocator, v) else try out.append("null");
                }
                try out.append("}\n");
            }
        } else if (std.mem.eql(u8, cmd, "sort-by")) {
            const has_desc_flag = args.len > 1 and std.mem.eql(u8, args[1], "--desc");
            if ((has_desc_flag and args.len != 3) or (!has_desc_flag and args.len != 2)) return error.InvalidArguments;
            try sortRows(allocator, rows, args[if (has_desc_flag) 2 else 1], has_desc_flag);
            for (rows) |row| try appendCanonicalRow(&out, allocator, row.value);
        } else if (std.mem.eql(u8, cmd, "group-count")) {
            if (args.len != 2) return error.InvalidArguments;
            var groups: std.ArrayList(Group) = .empty;
            var indexes = std.StringHashMap(usize).init(allocator);
            for (rows) |row| {
                const key = if (field(row.value, args[1])) |v| try scalarText(allocator, v) else "(missing)";
                if (indexes.get(key)) |index| {
                    groups.items[index].count += 1;
                } else {
                    const index = groups.items.len;
                    try groups.append(allocator, .{ .key = key, .count = 1 });
                    try indexes.put(key, index);
                }
            }
            std.mem.sort(Group, groups.items, {}, groupLessThan);
            for (groups.items) |group| {
                try out.append("{\"key\":");
                try appendJson(&out, allocator, group.key);
                try out.append(",\"count\":");
                try appendJson(&out, allocator, group.count);
                try out.append("}\n");
            }
        } else {
            if (args.len != 2) return error.InvalidArguments;
            var count: usize = 0;
            var min: ?f64 = null;
            var max: ?f64 = null;
            var sum: f64 = 0;
            for (rows) |row| {
                const v = field(row.value, args[1]) orelse continue;
                const text_value = try scalarText(allocator, v);
                const number = std.fmt.parseFloat(f64, text_value) catch continue;
                if (!std.math.isFinite(number)) continue;
                count += 1;
                sum += number;
                min = if (min) |old| @min(old, number) else number;
                max = if (max) |old| @max(old, number) else number;
            }
            const result = StatsLine{
                .field = args[1],
                .count = count,
                .min = min,
                .max = max,
                .sum = sum,
                .avg = if (count == 0) null else sum / @as(f64, @floatFromInt(count)),
            };
            try appendJson(&out, allocator, result);
            try out.byte('\n');
        }
    } else {
        return error.UnknownSubcommand;
    }
    return out.ownedCopy(allocator);
}

/// Executes an in-memory transform. `select` writes JSON `null` for a requested field missing from a row.
pub fn run(allocator: std.mem.Allocator, args: []const []const u8, stdin_bytes: []const u8) Error![]u8 {
    if (stdin_bytes.len > max_input_bytes) return error.InputTooLarge;
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const temporary = try runInner(arena.allocator(), args, stdin_bytes);
    return allocator.dupe(u8, temporary) catch error.OutOfMemory;
}

fn clipped(allocator: std.mem.Allocator, value: []const u8) Error![]const u8 {
    if (value.len <= 60) return value;
    return std.fmt.allocPrint(allocator, "{s}...", .{value[0..57]}) catch error.OutOfMemory;
}

fn toTable(allocator: std.mem.Allocator, rows: []const Row, out: *Output) Error!void {
    if (rows.len == 0) return out.append("(empty)\n");
    var columns: std.ArrayList([]const u8) = .empty;
    for (rows) |row| for (row.value.object.keys()) |key| {
        var found = false;
        for (columns.items) |old| if (std.mem.eql(u8, old, key)) {
            found = true;
            break;
        };
        if (!found) try columns.append(allocator, key);
    };
    const widths = try allocator.alloc(usize, columns.items.len);
    for (columns.items, 0..) |key, i| widths[i] = @min(key.len, 60);
    const values = try allocator.alloc([]const u8, columns.items.len);
    for (rows) |row| {
        for (columns.items, 0..) |key, i| {
            values[i] = if (row.value.object.get(key)) |v| try clipped(allocator, try scalarText(allocator, v)) else "";
            widths[i] = @max(widths[i], values[i].len);
        }
    }
    try tableLine(out, columns.items, widths, true);
    for (widths, 0..) |width, i| {
        if (i != 0) try out.byte('+');
        try repeat(out, '-', width);
    }
    try out.byte('\n');
    for (rows) |row| {
        for (columns.items, 0..) |key, i| {
            if (i != 0) try out.append(" | ");
            const value = if (row.value.object.get(key)) |v| try clipped(allocator, try scalarText(allocator, v)) else "";
            try out.append(value);
            try repeat(out, ' ', widths[i] - value.len);
        }
        try out.byte('\n');
    }
}

fn repeat(out: *Output, c: u8, count: usize) Error!void {
    for (0..count) |_| try out.byte(c);
}

fn tableLine(out: *Output, columns: []const []const u8, widths: []const usize, clip: bool) Error!void {
    for (columns, 0..) |column, i| {
        if (i != 0) try out.append(" | ");
        const value = if (clip and column.len > 60) try clipped(out.allocator, column) else column;
        try out.append(value);
        try repeat(out, ' ', widths[i] - value.len);
    }
    try out.byte('\n');
}

fn testNumber(value: Value) f64 {
    return switch (value) {
        .integer => |n| @floatFromInt(n),
        .float => |n| n,
        else => unreachable,
    };
}

test "CSV to where select and CSV round trip preserves quoted content" {
    const csv = "id,name,decision,note\r\n001,\"ISyCo Git\",deny,\"said \"\"no, thanks\"\"\"\r\n002,Other,allow,ok\r\n";
    const jsonl = try run(std.testing.allocator, &.{"from-csv"}, csv);
    defer std.testing.allocator.free(jsonl);
    const filtered = try run(std.testing.allocator, &.{ "where", "decision", "==", "deny" }, jsonl);
    defer std.testing.allocator.free(filtered);
    const projected = try run(std.testing.allocator, &.{ "select", "id", "name", "note" }, filtered);
    defer std.testing.allocator.free(projected);
    const output = try run(std.testing.allocator, &.{"to-csv"}, projected);
    defer std.testing.allocator.free(output);
    try std.testing.expectEqualStrings("id,name,note\r\n001,ISyCo Git,\"said \"\"no, thanks\"\"\"\r\n", output);
}

test "where supports receipt style equality numeric and substring filters" {
    const input = "{\"decision\":\"deny\",\"exit_code\":126,\"reason\":\"target outside scope\"}\n{\"decision\":\"allow\",\"exit_code\":0,\"reason\":\"allowed\"}\n";
    const a = try run(std.testing.allocator, &.{ "where", "decision", "==", "deny" }, input);
    defer std.testing.allocator.free(a);
    const b = try run(std.testing.allocator, &.{ "where", "exit_code", ">=", "126" }, a);
    defer std.testing.allocator.free(b);
    const c = try run(std.testing.allocator, &.{ "where", "reason", "~", "outside" }, b);
    defer std.testing.allocator.free(c);
    try std.testing.expect(std.mem.startsWith(u8, c, "{\"decision\":\"deny\""));
}

test "stable numeric sorting supports descending order" {
    const input = "{\"n\":10,\"tag\":\"ten\"}\n{\"n\":2,\"tag\":\"two\"}\n{\"n\":2,\"tag\":\"two-b\"}\n";
    const asc = try run(std.testing.allocator, &.{ "sort-by", "n" }, input);
    defer std.testing.allocator.free(asc);
    try std.testing.expect(std.mem.indexOf(u8, asc, "two\"}\n{\"n\":2,\"tag\":\"two-b") != null);
    try std.testing.expect((std.mem.indexOf(u8, asc, "two-b") orelse unreachable) < (std.mem.indexOf(u8, asc, "ten") orelse unreachable));
    const desc = try run(std.testing.allocator, &.{ "sort-by", "--desc", "n" }, input);
    defer std.testing.allocator.free(desc);
    try std.testing.expect((std.mem.indexOf(u8, desc, "ten") orelse unreachable) < (std.mem.indexOf(u8, desc, "two\"}") orelse unreachable));
}

test "group count sorts descending count and alphabetical ties" {
    const input = "{\"k\":\"b\"}\n{\"k\":\"a\"}\n{\"k\":\"c\"}\n{\"k\":\"b\"}\n";
    const result = try run(std.testing.allocator, &.{ "group-count", "k" }, input);
    defer std.testing.allocator.free(result);
    try std.testing.expectEqualStrings("{\"key\":\"b\",\"count\":2}\n{\"key\":\"a\",\"count\":1}\n{\"key\":\"c\",\"count\":1}\n", result);
}

test "stats computes summary and empty numeric case" {
    const result = try run(std.testing.allocator, &.{ "stats", "n" }, "{\"n\":1}\n{\"n\":2.5}\n{\"n\":\"4\"}\n{\"n\":\"x\"}\n");
    defer std.testing.allocator.free(result);
    const parsed = try std.json.parseFromSlice(Value, std.testing.allocator, std.mem.trim(u8, result, "\n"), .{});
    defer parsed.deinit();
    try std.testing.expectEqual(@as(i64, 3), parsed.value.object.get("count").?.integer);
    try std.testing.expectEqual(@as(f64, 1), testNumber(parsed.value.object.get("min").?));
    try std.testing.expectEqual(@as(f64, 4), testNumber(parsed.value.object.get("max").?));
    try std.testing.expectEqual(@as(f64, 7.5), testNumber(parsed.value.object.get("sum").?));
    try std.testing.expectEqual(@as(f64, 2.5), testNumber(parsed.value.object.get("avg").?));
    const empty = try run(std.testing.allocator, &.{ "stats", "n" }, "{\"x\":1}\n");
    defer std.testing.allocator.free(empty);
    try std.testing.expect(std.mem.indexOf(u8, empty, "\"count\":0") != null);
    try std.testing.expect(std.mem.indexOf(u8, empty, "\"min\":null") != null);
}

test "table aligns columns and handles empty input" {
    const table = try run(std.testing.allocator, &.{"to-table"}, "{\"a\":1,\"long\":\"x\"}\n{\"a\":22,\"long\":\"yy\"}\n");
    defer std.testing.allocator.free(table);
    try std.testing.expectEqualStrings("a  | long\n--+----\n1  | x   \n22 | yy  \n", table);
    const empty = try run(std.testing.allocator, &.{"to-table"}, " \n");
    defer std.testing.allocator.free(empty);
    try std.testing.expectEqualStrings("(empty)\n", empty);
}

test "fail closed argument and input errors" {
    try std.testing.expectError(error.InvalidJsonLine, run(std.testing.allocator, &.{"to-table"}, "{oops}\n"));
    try std.testing.expectError(error.UnknownSubcommand, run(std.testing.allocator, &.{"nope"}, ""));
    try std.testing.expectError(error.UnsupportedOperator, run(std.testing.allocator, &.{ "where", "x", "^=", "1" }, "{}\n"));
    try std.testing.expectError(error.InvalidArguments, run(std.testing.allocator, &.{"where"}, ""));
    try std.testing.expectError(error.InvalidArguments, run(std.testing.allocator, &.{"select"}, ""));
    const selected = try run(std.testing.allocator, &.{ "select", "missing" }, "{}\n");
    defer std.testing.allocator.free(selected);
    try std.testing.expectEqualStrings("{\"missing\":null}\n", selected);
}
