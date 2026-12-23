//! Terminal cell grid, scrollback, and primary/alternate screen handling.
const std = @import("std");
const contracts = @import("contracts.zig");
const unicode = @import("unicode.zig");

/// A character made of several codepoints. Unused slots stay 0 so equal clusters compare equal.
const Cluster = [unicode.max_cluster]u21;
/// Bounds the memory a program can take by printing distinct clusters. Past it, only the
/// first codepoint of a new one is kept.
const max_clusters = 16 * 1024;

pub const Line = struct {
    cells: []contracts.Cell,
    wrapped: bool = false,
};

pub const Point = struct {
    abs_row: usize,
    col: u16,
};

pub const SearchMatch = struct {
    abs_row: usize,
    col_start: u16,
    col_end: u16,
};

pub const Grid = struct {
    allocator: std.mem.Allocator,
    cols: u16,
    rows: u16,
    cursor: contracts.CursorState = .{},
    saved_cursor: contracts.CursorState = .{},
    style: contracts.Style = .{},
    scroll_top: u16 = 0,
    scroll_bottom: u16,
    alt_active: bool = false,
    max_scrollback: u32,
    dirty: bool = true,

    primary_lines: []Line,
    alternate_lines: []Line,
    scrollback: []Line,
    ring_start: usize = 0,
    ring_len: usize = 0,
    /// Lines the user scrolled back from the live screen; see `viewOffset`.
    view_offset: usize = 0,
    alt_saved_cursor: contracts.CursorState = .{},
    /// Distinct clusters seen by this grid; `Cell.cluster` is an index plus one.
    clusters: std.AutoArrayHashMapUnmanaged(Cluster, void) = .empty,

    pub fn init(allocator: std.mem.Allocator, cols: u16, rows: u16, max_scrollback: u32) !Grid {
        const actual_cols = @max(cols, 1);
        const actual_rows = @max(rows, 1);
        const primary = try allocLines(allocator, actual_rows, actual_cols);
        errdefer freeLines(allocator, primary);
        const alternate = try allocLines(allocator, actual_rows, actual_cols);
        errdefer freeLines(allocator, alternate);
        const ring = try allocLines(allocator, max_scrollback, actual_cols);
        return .{
            .allocator = allocator,
            .cols = actual_cols,
            .rows = actual_rows,
            .scroll_bottom = actual_rows - 1,
            .max_scrollback = max_scrollback,
            .primary_lines = primary,
            .alternate_lines = alternate,
            .scrollback = ring,
        };
    }

    pub fn deinit(self: *Grid) void {
        freeLines(self.allocator, self.primary_lines);
        freeLines(self.allocator, self.alternate_lines);
        freeLines(self.allocator, self.scrollback);
        self.clusters.deinit(self.allocator);
        self.primary_lines = &.{};
        self.alternate_lines = &.{};
        self.scrollback = &.{};
    }

    fn allocLines(allocator: std.mem.Allocator, count: usize, cols: u16) ![]Line {
        const lines = try allocator.alloc(Line, count);
        var made: usize = 0;
        errdefer {
            for (lines[0..made]) |line| allocator.free(line.cells);
            allocator.free(lines);
        }
        while (made < count) : (made += 1) {
            const cells = try allocator.alloc(contracts.Cell, cols);
            @memset(cells, contracts.Cell.blank);
            lines[made] = .{ .cells = cells };
        }
        return lines;
    }

    fn freeLines(allocator: std.mem.Allocator, lines: []Line) void {
        for (lines) |line| allocator.free(line.cells);
        if (lines.len != 0) allocator.free(lines);
    }

    fn activeLines(self: *Grid) []Line {
        return if (self.alt_active) self.alternate_lines else self.primary_lines;
    }

    fn activeLinesConst(self: *const Grid) []const Line {
        return if (self.alt_active) self.alternate_lines else self.primary_lines;
    }

    fn blankCell(self: *const Grid) contracts.Cell {
        return .{ .style = self.style };
    }

    fn clearLine(self: *Grid, line: *Line) void {
        @memset(line.cells, self.blankCell());
        line.wrapped = false;
    }

    pub fn scrollbackLen(self: *const Grid) usize {
        return if (self.alt_active) 0 else self.ring_len;
    }

    pub fn totalLines(self: *const Grid) usize {
        return self.scrollbackLen() + self.rows;
    }

    /// The alternate screen has no history, so it always shows live content.
    pub fn viewOffset(self: *const Grid) usize {
        return @min(self.view_offset, self.scrollbackLen());
    }

    /// Absolute row shown at the top of the pane.
    pub fn viewTopAbs(self: *const Grid) usize {
        return self.scrollbackLen() - self.viewOffset();
    }

    /// Positive `delta` moves towards older lines.
    pub fn scrollView(self: *Grid, delta: isize) void {
        const current = self.viewOffset();
        self.view_offset = if (delta >= 0)
            @min(current +| @abs(delta), self.scrollbackLen())
        else
            current -| @abs(delta);
    }

    pub fn cellAt(self: *const Grid, row: u16, col: u16) contracts.Cell {
        if (row >= self.rows or col >= self.cols) return contracts.Cell.blank;
        return self.activeLinesConst()[row].cells[col];
    }

    pub fn lineAtAbs(self: *const Grid, abs_row: usize) ?[]const contracts.Cell {
        const ring_len = self.scrollbackLen();
        if (abs_row < ring_len) {
            const slot = (self.ring_start + abs_row) % self.scrollback.len;
            return self.scrollback[slot].cells;
        }
        const row = abs_row - ring_len;
        if (row >= self.rows) return null;
        return self.activeLinesConst()[row].cells;
    }

    fn lineAtAbsMut(self: *Grid, abs_row: usize) ?*Line {
        const ring_len = self.scrollbackLen();
        if (abs_row < ring_len) {
            const slot = (self.ring_start + abs_row) % self.scrollback.len;
            return &self.scrollback[slot];
        }
        const row = abs_row - ring_len;
        if (row >= self.rows) return null;
        return &self.activeLines()[row];
    }

    fn clearWideAt(self: *Grid, line: *Line, col: usize) void {
        if (col >= line.cells.len) return;
        const flags = line.cells[col].style.flags;
        if (flags.wide_trail and col > 0) {
            line.cells[col - 1] = self.blankCell();
            line.cells[col] = self.blankCell();
        } else if (flags.wide_lead) {
            line.cells[col] = self.blankCell();
            if (col + 1 < line.cells.len) line.cells[col + 1] = self.blankCell();
        } else {
            line.cells[col] = self.blankCell();
        }
    }

    fn printableWrap(self: *Grid) !void {
        const lines = self.activeLines();
        lines[self.cursor.row].wrapped = true;
        self.cursor.col = 0;
        self.cursor.pending_wrap = false;
        try self.lineFeed();
    }

    pub fn putChar(self: *Grid, cp: u21, width: u8, auto_wrap: bool) !void {
        if (width == 0) return;
        const lines = self.activeLines();
        if (self.cursor.pending_wrap and auto_wrap) try self.printableWrap();
        var w: usize = if (width >= 2) 2 else 1;
        if (w == 2 and self.cols == 1) w = 1;
        if (w == 2 and self.cursor.col == self.cols - 1) {
            if (auto_wrap) {
                self.clearWideAt(&lines[self.cursor.row], self.cursor.col);
                try self.printableWrap();
            } else {
                w = 1;
            }
        }
        const row = self.cursor.row;
        const col: usize = self.cursor.col;
        const line = &self.activeLines()[row];
        self.clearWideAt(line, col);
        if (w == 2) self.clearWideAt(line, col + 1);
        var cell = self.blankCell();
        cell.codepoint = cp;
        if (w == 2) cell.style.flags.wide_lead = true;
        line.cells[col] = cell;
        if (w == 2) {
            var trail = self.blankCell();
            trail.codepoint = 0;
            trail.style.flags.wide_trail = true;
            line.cells[col + 1] = trail;
        }
        self.cursor.pending_wrap = false;
        if (col + w >= self.cols) {
            self.cursor.col = self.cols - 1;
            self.cursor.pending_wrap = auto_wrap;
        } else {
            self.cursor.col = @intCast(col + w);
        }
        self.dirty = true;
    }

    /// Every codepoint of a cell. `cell` must outlive the result.
    pub fn cellCodepoints(self: *const Grid, cell: *const contracts.Cell) []const u21 {
        if (cell.cluster == 0) return (&cell.codepoint)[0..1];
        const cluster = &self.clusters.keys()[cell.cluster - 1];
        return cluster[0 .. std.mem.indexOfScalar(u21, cluster, 0) orelse cluster.len];
    }

    /// Adds `cp` to the character before the cursor when both form a single one (accents,
    /// skin tones, joined emoji, flags). Returns false when `cp` stands on its own.
    pub fn joinPrevious(self: *Grid, cp: u21, auto_wrap: bool) !bool {
        if (cp < 0x300) return false;
        var col: usize = self.cursor.col;
        if (!self.cursor.pending_wrap) {
            if (col == 0) return false;
            col -= 1;
        }
        var line = &self.activeLines()[self.cursor.row];
        if (line.cells[col].style.flags.wide_trail and col > 0) col -= 1;
        var cell = line.cells[col];
        if (cell.codepoint == ' ' or cell.codepoint == 0) return false;

        const known = self.cellCodepoints(&cell);
        const join = unicode.joinCluster(known, if (cell.style.flags.wide_lead) 2 else 1, cp);
        if (join == .none) return false;
        if (known.len < unicode.max_cluster) {
            var cluster: Cluster = @splat(0);
            @memcpy(cluster[0..known.len], known);
            cluster[known.len] = cp;
            if (self.clusters.getIndex(cluster)) |index| {
                cell.cluster = @intCast(index + 1);
            } else if (self.clusters.count() < max_clusters) {
                try self.clusters.put(self.allocator, cluster, {});
                cell.cluster = @intCast(self.clusters.count());
            }
        }
        self.dirty = true;
        if (join == .widen and self.cols > 1) {
            if (self.cursor.pending_wrap) {
                // No room for the second column: the whole character moves to the next line.
                line.cells[col] = self.blankCell();
                try self.printableWrap();
                line = &self.activeLines()[self.cursor.row];
                col = 0;
                self.clearWideAt(line, 0);
            }
            if (col + 1 < self.cols) {
                self.clearWideAt(line, col + 1);
                cell.style.flags.wide_lead = true;
                var trail = cell;
                trail.codepoint = 0;
                trail.cluster = 0;
                trail.style.flags.wide_lead = false;
                trail.style.flags.wide_trail = true;
                line.cells[col + 1] = trail;
                self.cursor.pending_wrap = col + 2 >= self.cols and auto_wrap;
                self.cursor.col = @intCast(@min(col + 2, self.cols - 1));
            }
        }
        line.cells[col] = cell;
        return true;
    }

    pub fn carriageReturn(self: *Grid) void {
        self.cursor.col = 0;
        self.cursor.pending_wrap = false;
        self.dirty = true;
    }

    pub fn lineFeed(self: *Grid) !void {
        self.cursor.pending_wrap = false;
        if (self.cursor.row == self.scroll_bottom and self.cursor.row >= self.scroll_top) {
            try self.scrollUp(1);
        } else if (self.cursor.row + 1 < self.rows) {
            self.cursor.row += 1;
        }
        self.dirty = true;
    }

    pub fn reverseIndex(self: *Grid) void {
        self.cursor.pending_wrap = false;
        if (self.cursor.row == self.scroll_top) {
            self.scrollDown(1);
        } else if (self.cursor.row > 0) {
            self.cursor.row -= 1;
        }
        self.dirty = true;
    }

    pub fn backspace(self: *Grid) void {
        self.cursor.pending_wrap = false;
        if (self.cursor.col > 0) self.cursor.col -= 1;
        self.dirty = true;
    }

    pub fn tab(self: *Grid) void {
        const next: u32 = (@as(u32, self.cursor.col) / 8 + 1) * 8;
        self.cursor.col = @intCast(@min(next, self.cols - 1));
        self.cursor.pending_wrap = false;
        self.dirty = true;
    }

    pub fn setCursor(self: *Grid, row: u16, col: u16) void {
        self.cursor.row = @min(row, self.rows - 1);
        self.cursor.col = @min(col, self.cols - 1);
        self.cursor.pending_wrap = false;
        self.dirty = true;
    }

    pub fn moveCursorRel(self: *Grid, drow: i32, dcol: i32) void {
        const nr = @as(i64, self.cursor.row) + drow;
        const nc = @as(i64, self.cursor.col) + dcol;
        self.cursor.row = @intCast(@max(0, @min(nr, self.rows - 1)));
        self.cursor.col = @intCast(@max(0, @min(nc, self.cols - 1)));
        self.cursor.pending_wrap = false;
        self.dirty = true;
    }

    pub fn saveCursor(self: *Grid) void {
        self.saved_cursor = self.cursor;
    }

    pub fn restoreCursor(self: *Grid) void {
        self.cursor = self.saved_cursor;
        self.cursor.row = @min(self.cursor.row, self.rows - 1);
        self.cursor.col = @min(self.cursor.col, self.cols - 1);
        self.dirty = true;
    }

    pub fn eraseInDisplay(self: *Grid, mode: u16) void {
        const lines = self.activeLines();
        switch (mode) {
            0 => {
                self.eraseCells(lines[self.cursor.row].cells[self.cursor.col..]);
                lines[self.cursor.row].wrapped = false;
                for (lines[self.cursor.row + 1 ..]) |*line| self.clearLine(line);
            },
            1 => {
                for (lines[0..self.cursor.row]) |*line| self.clearLine(line);
                self.eraseCells(lines[self.cursor.row].cells[0 .. @as(usize, self.cursor.col) + 1]);
            },
            2 => for (lines) |*line| self.clearLine(line),
            3 => self.clearScrollback(),
            else => {},
        }
        self.dirty = true;
    }

    fn eraseCells(self: *Grid, cells: []contracts.Cell) void {
        @memset(cells, self.blankCell());
    }

    fn clearScrollback(self: *Grid) void {
        self.ring_start = 0;
        self.ring_len = 0;
        self.view_offset = 0;
        for (self.scrollback) |*line| self.clearLine(line);
    }

    pub fn eraseInLine(self: *Grid, mode: u16) void {
        const line = &self.activeLines()[self.cursor.row];
        switch (mode) {
            0 => self.eraseCells(line.cells[self.cursor.col..]),
            1 => self.eraseCells(line.cells[0 .. @as(usize, self.cursor.col) + 1]),
            2 => self.eraseCells(line.cells),
            else => {},
        }
        line.wrapped = false;
        self.dirty = true;
    }

    fn resetWideLine(self: *Grid, line: *Line) void {
        var i: usize = 0;
        while (i < line.cells.len) : (i += 1) {
            const flags = line.cells[i].style.flags;
            if (flags.wide_lead) {
                if (i + 1 >= line.cells.len or !line.cells[i + 1].style.flags.wide_trail) {
                    line.cells[i] = self.blankCell();
                } else {
                    i += 1;
                }
            } else if (flags.wide_trail) {
                line.cells[i] = self.blankCell();
            }
        }
    }

    fn scrollRegionUp(self: *Grid, top: u16, bottom: u16, count: u16, to_scrollback: bool) void {
        const lines = self.activeLines();
        const amount = @min(count, bottom - top + 1);
        var n: u16 = 0;
        while (n < amount) : (n += 1) {
            var first = lines[top];
            if (to_scrollback and !self.alt_active and self.max_scrollback != 0) {
                var slot: usize = 0;
                if (self.ring_len < self.scrollback.len) {
                    slot = (self.ring_start + self.ring_len) % self.scrollback.len;
                    self.ring_len += 1;
                } else {
                    slot = self.ring_start;
                    self.ring_start = (self.ring_start + 1) % self.scrollback.len;
                }
                std.mem.swap(Line, &first, &self.scrollback[slot]);
                // Keep the lines being read in place while output continues.
                if (self.view_offset > 0) self.view_offset = @min(self.view_offset + 1, self.ring_len);
            }
            var row = top;
            while (row < bottom) : (row += 1) lines[row] = lines[row + 1];
            self.clearLine(&first);
            lines[bottom] = first;
        }
    }

    fn scrollRegionDown(self: *Grid, top: u16, bottom: u16, count: u16) void {
        const lines = self.activeLines();
        const amount = @min(count, bottom - top + 1);
        var n: u16 = 0;
        while (n < amount) : (n += 1) {
            var last = lines[bottom];
            var row = bottom;
            while (row > top) : (row -= 1) lines[row] = lines[row - 1];
            self.clearLine(&last);
            lines[top] = last;
        }
    }

    pub fn insertLines(self: *Grid, count: u16) void {
        if (self.cursor.row < self.scroll_top or self.cursor.row > self.scroll_bottom) return;
        self.scrollRegionDown(self.cursor.row, self.scroll_bottom, count);
        self.dirty = true;
    }

    pub fn deleteLines(self: *Grid, count: u16) void {
        if (self.cursor.row < self.scroll_top or self.cursor.row > self.scroll_bottom) return;
        self.scrollRegionUp(self.cursor.row, self.scroll_bottom, count, false);
        self.dirty = true;
    }

    pub fn insertChars(self: *Grid, count: u16) void {
        const line = &self.activeLines()[self.cursor.row];
        const at: usize = self.cursor.col;
        const amount = @min(@as(usize, count), self.cols - at);
        var i: usize = self.cols;
        while (i > at + amount) {
            i -= 1;
            line.cells[i] = line.cells[i - amount];
        }
        for (line.cells[at .. at + amount]) |*cell| cell.* = self.blankCell();
        self.resetWideLine(line);
        self.dirty = true;
    }

    pub fn deleteChars(self: *Grid, count: u16) void {
        const line = &self.activeLines()[self.cursor.row];
        const at: usize = self.cursor.col;
        const amount = @min(@as(usize, count), self.cols - at);
        var i = at;
        while (i + amount < self.cols) : (i += 1) line.cells[i] = line.cells[i + amount];
        for (line.cells[self.cols - amount ..]) |*cell| cell.* = self.blankCell();
        self.resetWideLine(line);
        self.dirty = true;
    }

    pub fn setScrollRegion(self: *Grid, top_1based: u16, bottom_1based: u16) void {
        if (top_1based == 0 or bottom_1based > self.rows or top_1based >= bottom_1based) {
            self.scroll_top = 0;
            self.scroll_bottom = self.rows - 1;
        } else {
            self.scroll_top = top_1based - 1;
            self.scroll_bottom = bottom_1based - 1;
        }
        self.setCursor(0, 0);
    }

    fn scrollDownInternal(self: *Grid, count: u16) void {
        self.scrollRegionDown(self.scroll_top, self.scroll_bottom, count);
    }

    pub fn scrollUp(self: *Grid, count: u16) !void {
        self.scrollRegionUp(self.scroll_top, self.scroll_bottom, count, self.scroll_top == 0 and self.scroll_bottom == self.rows - 1);
        self.dirty = true;
    }

    pub fn scrollDown(self: *Grid, count: u16) void {
        self.scrollDownInternal(count);
        self.dirty = true;
    }

    pub fn enterAltScreen(self: *Grid) !void {
        if (self.alt_active) return;
        self.alt_saved_cursor = self.cursor;
        self.alt_active = true;
        for (self.alternate_lines) |*line| self.clearLine(line);
        self.cursor = .{};
        self.scroll_top = 0;
        self.scroll_bottom = self.rows - 1;
        self.dirty = true;
    }

    pub fn leaveAltScreen(self: *Grid) void {
        if (!self.alt_active) return;
        self.alt_active = false;
        self.cursor = self.alt_saved_cursor;
        self.cursor.row = @min(self.cursor.row, self.rows - 1);
        self.cursor.col = @min(self.cursor.col, self.cols - 1);
        self.scroll_top = 0;
        self.scroll_bottom = self.rows - 1;
        self.dirty = true;
    }

    fn utf8Append(list: *std.ArrayList(u8), allocator: std.mem.Allocator, cp: u21) !void {
        var buf: [4]u8 = undefined;
        const n: usize = if (cp <= 0x7f) blk: {
            buf[0] = @intCast(cp);
            break :blk 1;
        } else if (cp <= 0x7ff) blk: {
            buf[0] = @intCast(0xc0 | (cp >> 6));
            buf[1] = @intCast(0x80 | (cp & 0x3f));
            break :blk 2;
        } else if (cp <= 0xffff) blk: {
            buf[0] = @intCast(0xe0 | (cp >> 12));
            buf[1] = @intCast(0x80 | ((cp >> 6) & 0x3f));
            buf[2] = @intCast(0x80 | (cp & 0x3f));
            break :blk 3;
        } else blk: {
            buf[0] = @intCast(0xf0 | (cp >> 18));
            buf[1] = @intCast(0x80 | ((cp >> 12) & 0x3f));
            buf[2] = @intCast(0x80 | ((cp >> 6) & 0x3f));
            buf[3] = @intCast(0x80 | (cp & 0x3f));
            break :blk 4;
        };
        try list.appendSlice(allocator, buf[0..n]);
    }

    fn appendCell(self: *const Grid, list: *std.ArrayList(u8), allocator: std.mem.Allocator, cell: *const contracts.Cell) !void {
        if (cell.style.flags.wide_trail) return;
        for (self.cellCodepoints(cell)) |cp| try utf8Append(list, allocator, cp);
    }

    fn rowCells(self: *const Grid, abs_row: usize) ?[]const contracts.Cell {
        return self.lineAtAbs(abs_row);
    }

    pub fn dumpViewportUtf8(self: *const Grid, allocator: std.mem.Allocator) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        const first = self.scrollbackLen();
        for (0..self.rows) |r| {
            const cells = self.rowCells(first + r).?;
            var end = cells.len;
            while (end > 0 and cells[end - 1].codepoint == ' ' and !cells[end - 1].style.flags.wide_trail) end -= 1;
            for (cells[0..end]) |*cell| try self.appendCell(&out, allocator, cell);
            if (r + 1 < self.rows) try out.append(allocator, '\n');
        }
        return out.toOwnedSlice(allocator);
    }

    fn pointLess(a: Point, b: Point) bool {
        return a.abs_row < b.abs_row or (a.abs_row == b.abs_row and a.col <= b.col);
    }

    pub fn extractSelectionUtf8(self: *const Grid, allocator: std.mem.Allocator, a: Point, b: Point) ![]u8 {
        const start = if (pointLess(a, b)) a else b;
        const end = if (pointLess(a, b)) b else a;
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        if (start.abs_row >= self.totalLines()) return out.toOwnedSlice(allocator);
        const last_row = @min(end.abs_row, self.totalLines() - 1);
        var row = start.abs_row;
        while (row <= last_row) : (row += 1) {
            const cells = self.lineAtAbs(row).?;
            const lo: usize = if (row == start.abs_row) @min(start.col, self.cols - 1) else 0;
            const hi: usize = if (row == end.abs_row) @min(end.col, self.cols - 1) else self.cols - 1;
            const line = self.lineAtAbsMutConst(row).?;
            if (hi >= lo) {
                var slice_end = hi + 1;
                if (row < last_row and !line.wrapped) {
                    while (slice_end > lo and cells[slice_end - 1].codepoint == ' ' and !cells[slice_end - 1].style.flags.wide_trail) {
                        slice_end -= 1;
                    }
                }
                for (cells[lo..slice_end]) |*cell| try self.appendCell(&out, allocator, cell);
            }
            if (row < last_row) {
                if (!line.wrapped) try out.append(allocator, '\n');
            }
        }
        return out.toOwnedSlice(allocator);
    }

    fn lineAtAbsMutConst(self: *const Grid, abs_row: usize) ?*const Line {
        const ring_len = self.scrollbackLen();
        if (abs_row < ring_len) {
            const slot = (self.ring_start + abs_row) % self.scrollback.len;
            return &self.scrollback[slot];
        }
        const row = abs_row - ring_len;
        if (row >= self.rows) return null;
        return &self.activeLinesConst()[row];
    }

    fn primaryLineAtAbs(self: *const Grid, abs_row: usize) ?*const Line {
        if (abs_row < self.ring_len) {
            const slot = (self.ring_start + abs_row) % self.scrollback.len;
            return &self.scrollback[slot];
        }
        const row = abs_row - self.ring_len;
        if (row >= self.rows) return null;
        return &self.primary_lines[row];
    }

    pub fn searchUtf8(self: *const Grid, allocator: std.mem.Allocator, needle: []const u8, max_results: usize) ![]SearchMatch {
        var matches: std.ArrayList(SearchMatch) = .empty;
        errdefer matches.deinit(allocator);
        if (needle.len == 0 or max_results == 0) return matches.toOwnedSlice(allocator);
        var row: usize = 0;
        while (row < self.totalLines() and matches.items.len < max_results) : (row += 1) {
            const cells = self.lineAtAbs(row).?;
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(allocator);
            // Column of each byte of `text`, plus the end of the line.
            var columns: std.ArrayList(u16) = .empty;
            defer columns.deinit(allocator);
            for (cells, 0..) |*cell, col| {
                try self.appendCell(&text, allocator, cell);
                try columns.appendNTimes(allocator, @intCast(col), text.items.len - columns.items.len);
            }
            try columns.append(allocator, @intCast(cells.len));
            var pos: usize = 0;
            while (pos + needle.len <= text.items.len and matches.items.len < max_results) {
                const found = std.mem.indexOfPos(u8, text.items, pos, needle) orelse break;
                const start_col = columns.items[found];
                const end_col = columns.items[found + needle.len];
                try matches.append(allocator, .{
                    .abs_row = row,
                    .col_start = @intCast(start_col),
                    .col_end = @intCast(@max(start_col + 1, end_col)),
                });
                pos = found + needle.len;
            }
        }
        return matches.toOwnedSlice(allocator);
    }

    pub fn resize(self: *Grid, new_cols: u16, new_rows: u16) !void {
        const nc = @max(new_cols, 1);
        const nr = @max(new_rows, 1);
        if (nc == self.cols and nr == self.rows) return;
        const new_alt = try allocLines(self.allocator, nr, nc);
        errdefer freeLines(self.allocator, new_alt);
        const old_cursor = self.cursor;
        const old_cols = self.cols;
        const old_rows = self.rows;
        var new_primary: []Line = undefined;
        var new_ring: []Line = undefined;
        var new_ring_start: usize = 0;
        var new_ring_len: usize = 0;
        var new_cursor = old_cursor;

        if (nc != old_cols) {
            const result = try self.reflowPrimary(nc, nr, old_cursor);
            new_primary = result.lines;
            new_ring = result.ring;
            new_ring_start = result.ring_start;
            new_ring_len = result.ring_len;
            new_cursor = result.cursor;
        } else {
            new_primary = try allocLines(self.allocator, nr, nc);
            errdefer freeLines(self.allocator, new_primary);
            const copy_rows = @min(old_rows, nr);
            const source_start: usize = if (old_rows > nr) old_rows - nr else 0;
            for (0..copy_rows) |i| {
                @memcpy(new_primary[i].cells, self.primary_lines[source_start + i].cells);
                new_primary[i].wrapped = self.primary_lines[source_start + i].wrapped;
            }
            new_ring = try allocLines(self.allocator, self.max_scrollback, nc);
            errdefer freeLines(self.allocator, new_ring);
            const all_scrollback = self.ring_len + source_start;
            const keep = @min(all_scrollback, @as(usize, self.max_scrollback));
            const begin = all_scrollback - keep;
            for (0..keep) |i| {
                const cells = self.primaryLineAtAbs(begin + i).?.cells;
                @memcpy(new_ring[i].cells, cells);
            }
            new_ring_len = keep;
            if (old_cursor.row >= source_start) new_cursor.row = @intCast(@min(@as(usize, old_cursor.row - @as(u16, @intCast(source_start))), nr - 1)) else new_cursor.row = 0;
            new_cursor.col = @min(old_cursor.col, nc - 1);
        }

        // Rebuild alternate rows at the new size.
        const old_alt = self.alternate_lines;
        for (0..@min(old_alt.len, new_alt.len)) |i| {
            const ncopy = @min(old_alt[i].cells.len, new_alt[i].cells.len);
            @memcpy(new_alt[i].cells[0..ncopy], old_alt[i].cells[0..ncopy]);
            new_alt[i].wrapped = old_alt[i].wrapped;
        }
        freeLines(self.allocator, self.primary_lines);
        freeLines(self.allocator, self.alternate_lines);
        freeLines(self.allocator, self.scrollback);
        self.primary_lines = new_primary;
        self.alternate_lines = new_alt;
        self.scrollback = new_ring;
        self.ring_start = new_ring_start;
        self.ring_len = new_ring_len;
        self.view_offset = @min(self.view_offset, new_ring_len);
        self.cols = nc;
        self.rows = nr;
        self.cursor = new_cursor;
        if (self.alt_active) {
            self.cursor.row = @min(old_cursor.row, nr - 1);
            self.cursor.col = @min(old_cursor.col, nc - 1);
        }
        self.scroll_top = 0;
        self.scroll_bottom = nr - 1;
        self.dirty = true;
    }

    const ReflowResult = struct {
        lines: []Line,
        ring: []Line,
        ring_start: usize,
        ring_len: usize,
        cursor: contracts.CursorState,
    };

    fn reflowPrimary(self: *Grid, nc: u16, nr: u16, cursor: contracts.CursorState) !ReflowResult {
        var out: std.ArrayList(Line) = .empty;
        errdefer {
            for (out.items) |line| self.allocator.free(line.cells);
            out.deinit(self.allocator);
        }
        const total = self.ring_len + self.rows;
        var logical: std.ArrayList(contracts.Cell) = .empty;
        defer logical.deinit(self.allocator);
        var cursor_target_row: ?usize = null;
        var cursor_target_col: usize = 0;
        var row: usize = 0;
        while (row < total) {
            logical.clearRetainingCapacity();
            var cur_row_in_group: ?usize = null;
            while (row < total) {
                const line = self.primaryLineAtAbs(row).?;
                if (row == self.ring_len + cursor.row) cur_row_in_group = logical.items.len + cursor.col;
                const used: usize = if (line.wrapped) line.cells.len else blk: {
                    var n = line.cells.len;
                    while (n > 0 and line.cells[n - 1].codepoint == ' ' and !line.cells[n - 1].style.flags.wide_trail) n -= 1;
                    if (cur_row_in_group != null) n = @max(n, cursor.col + 1);
                    break :blk n;
                };
                try logical.appendSlice(self.allocator, line.cells[0..used]);
                row += 1;
                if (!line.wrapped) break;
            }
            const output_base = out.items.len;
            if (logical.items.len == 0) try logical.append(self.allocator, contracts.Cell.blank);
            if (cur_row_in_group) |cpos| {
                cursor_target_row = output_base + cpos / nc;
                cursor_target_col = @min(cpos % nc, nc - 1);
            }
            var offset: usize = 0;
            while (offset < logical.items.len) {
                const count = @min(@as(usize, nc), logical.items.len - offset);
                const cells = try self.allocator.alloc(contracts.Cell, nc);
                @memset(cells, contracts.Cell.blank);
                @memcpy(cells[0..count], logical.items[offset .. offset + count]);
                try out.append(self.allocator, .{ .cells = cells, .wrapped = offset + count < logical.items.len });
                offset += count;
            }
        }
        if (out.items.len == 0) {
            const cells = try self.allocator.alloc(contracts.Cell, nc);
            @memset(cells, contracts.Cell.blank);
            try out.append(self.allocator, .{ .cells = cells });
        }

        const visible_start = if (out.items.len > nr) out.items.len - nr else 0;
        const scroll_start = if (visible_start > self.max_scrollback) visible_start - self.max_scrollback else 0;
        const keep_scrollback = visible_start - scroll_start;
        const screen = try allocLines(self.allocator, nr, nc);
        errdefer freeLines(self.allocator, screen);
        const ring = try allocLines(self.allocator, self.max_scrollback, nc);
        errdefer freeLines(self.allocator, ring);
        for (0..keep_scrollback) |i| {
            const line = out.items[scroll_start + i];
            @memcpy(ring[i].cells, line.cells);
            ring[i].wrapped = line.wrapped;
        }
        const visible_count = out.items.len - visible_start;
        for (0..visible_count) |i| {
            const line = out.items[visible_start + i];
            @memcpy(screen[i].cells, line.cells);
            screen[i].wrapped = line.wrapped;
        }
        var new_cursor = cursor;
        if (cursor_target_row) |target_row| {
            new_cursor.row = @intCast(if (target_row < visible_start) 0 else @min(nr - 1, target_row - visible_start));
            new_cursor.col = @intCast(cursor_target_col);
            new_cursor.pending_wrap = false;
        }
        for (out.items) |line| self.allocator.free(line.cells);
        out.deinit(self.allocator);
        return .{ .lines = screen, .ring = ring, .ring_start = 0, .ring_len = keep_scrollback, .cursor = new_cursor };
    }
};

// ---------------------------------------------------------------------------
// Standalone Tests
// ---------------------------------------------------------------------------

const testing = std.testing;

fn writeAscii(g: *Grid, text: []const u8) !void {
    for (text) |ch| {
        if (ch == '\r') {
            g.carriageReturn();
        } else if (ch == '\n') {
            try g.lineFeed();
        } else {
            try g.putChar(ch, 1, true);
        }
    }
}

test "basic writing, pending wrap (xenl), and viewport dump" {
    var g = try Grid.init(testing.allocator, 5, 3, 10);
    defer g.deinit();
    try writeAscii(&g, "hello");
    try testing.expect(g.cursor.pending_wrap);
    try testing.expectEqual(@as(u16, 0), g.cursor.row);
    try writeAscii(&g, "!");
    try testing.expectEqual(@as(u16, 1), g.cursor.row);
    const dump = try g.dumpViewportUtf8(testing.allocator);
    defer testing.allocator.free(dump);
    try testing.expectEqualStrings("hello\n!\n", dump);
}

test "wide character placement, right-margin wrap, and partner clear" {
    var g = try Grid.init(testing.allocator, 5, 2, 10);
    defer g.deinit();
    try writeAscii(&g, "abcd");
    try g.putChar('漢', 2, true);
    try testing.expectEqual(@as(u16, 1), g.cursor.row);
    try testing.expectEqual(@as(u21, '漢'), g.cellAt(1, 0).codepoint);
    try testing.expect(g.cellAt(1, 0).style.flags.wide_lead);
    try testing.expect(g.cellAt(1, 1).style.flags.wide_trail);
    // Overwrite trail cell clears lead cell to blank.
    g.setCursor(1, 1);
    try g.putChar('x', 1, true);
    try testing.expectEqual(@as(u21, ' '), g.cellAt(1, 0).codepoint);
    try testing.expectEqual(@as(u21, 'x'), g.cellAt(1, 1).codepoint);
}

test "bounded ring-buffer scrollback caps cleanly without leaks" {
    var g = try Grid.init(testing.allocator, 10, 3, 5);
    defer g.deinit();
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        var buf: [16]u8 = undefined;
        const line = std.fmt.bufPrint(&buf, "L{d}\r\n", .{i}) catch unreachable;
        try writeAscii(&g, line);
    }
    try testing.expectEqual(@as(usize, 5), g.scrollbackLen());
    try testing.expectEqual(@as(usize, 8), g.totalLines());
}

test "DECSTBM scroll region preserves header and footer rows" {
    var g = try Grid.init(testing.allocator, 10, 5, 10);
    defer g.deinit();
    try writeAscii(&g, "HDR\r\nR1\r\nR2\r\nR3\r\nFTR");
    g.setScrollRegion(2, 4);
    g.setCursor(3, 0);
    try g.lineFeed();
    try writeAscii(&g, "R4");
    const dump = try g.dumpViewportUtf8(testing.allocator);
    defer testing.allocator.free(dump);
    try testing.expectEqualStrings("HDR\nR2\nR3\nR4\nFTR", dump);
}

fn testLine(g: *Grid, text: []const u8) !void {
    for (text) |ch| try g.putChar(ch, 1, true);
    g.carriageReturn();
    try g.lineFeed();
}

test "scrolled view stays on its lines during output and is clamped" {
    var g = try Grid.init(testing.allocator, 4, 2, 5);
    defer g.deinit();
    for ([_][]const u8{ "a", "b", "c", "d" }) |t| try testLine(&g, t);
    try testing.expectEqual(@as(usize, 3), g.scrollbackLen());
    g.scrollView(2);
    try testing.expectEqual(@as(u21, 'b'), g.lineAtAbs(g.viewTopAbs()).?[0].codepoint);
    try testLine(&g, "e");
    try testLine(&g, "f");
    try testing.expectEqual(@as(u21, 'b'), g.lineAtAbs(g.viewTopAbs()).?[0].codepoint);
    g.scrollView(100);
    try testing.expectEqual(@as(usize, 0), g.viewTopAbs());
    g.scrollView(-100);
    try testing.expectEqual(@as(usize, 0), g.viewOffset());
}

test "alternate screen with history can be dumped and selected" {
    var g = try Grid.init(testing.allocator, 4, 2, 5);
    defer g.deinit();
    for ([_][]const u8{ "a", "b", "c", "d" }) |t| try testLine(&g, t);
    g.scrollView(2);
    try g.enterAltScreen();
    g.eraseInDisplay(2);
    g.setCursor(0, 0);
    try g.putChar('X', 1, true);
    try testing.expectEqual(@as(usize, 0), g.viewOffset());
    const dump = try g.dumpViewportUtf8(testing.allocator);
    defer testing.allocator.free(dump);
    try testing.expectEqualStrings("X\n", dump);
    const top = g.viewTopAbs();
    const sel = try g.extractSelectionUtf8(testing.allocator, .{ .abs_row = top, .col = 0 }, .{ .abs_row = top, .col = 0 });
    defer testing.allocator.free(sel);
    try testing.expectEqualStrings("X", sel);
}

test "alternate screen isolates scrollback and restores primary" {
    var g = try Grid.init(testing.allocator, 10, 3, 10);
    defer g.deinit();
    try writeAscii(&g, "primary");
    try g.enterAltScreen();
    try testing.expect(g.alt_active);
    try writeAscii(&g, "alt1\r\nalt2\r\nalt3\r\nalt4");
    try testing.expectEqual(@as(usize, 0), g.scrollbackLen());
    g.leaveAltScreen();
    try testing.expect(!g.alt_active);
    const dump = try g.dumpViewportUtf8(testing.allocator);
    defer testing.allocator.free(dump);
    try testing.expectEqualStrings("primary\n\n", dump);
}

test "resize reflows soft-wrapped lines cleanly" {
    var g = try Grid.init(testing.allocator, 5, 3, 10);
    defer g.deinit();
    try writeAscii(&g, "abcdefghi");
    try g.resize(10, 3);
    const dump = try g.dumpViewportUtf8(testing.allocator);
    defer testing.allocator.free(dump);
    try testing.expectEqualStrings("abcdefghi\n\n", dump);
}

test "selection extraction and scrollback search" {
    var g = try Grid.init(testing.allocator, 12, 3, 10);
    defer g.deinit();
    try writeAscii(&g, "ISyCo Git\r\nIZhyll\r\nLandlock");
    const sel = try g.extractSelectionUtf8(testing.allocator, .{ .abs_row = 0, .col = 0 }, .{ .abs_row = 1, .col = 5 });
    defer testing.allocator.free(sel);
    try testing.expectEqualStrings("ISyCo Git\nIZhyll", sel);
    const hits = try g.searchUtf8(testing.allocator, "IZhyll", 8);
    defer testing.allocator.free(hits);
    try testing.expectEqual(@as(usize, 1), hits.len);
    try testing.expectEqual(@as(usize, 1), hits[0].abs_row);
}

fn writeText(g: *Grid, text: []const u8) !void {
    var it = (try std.unicode.Utf8View.init(text)).iterator();
    while (it.nextCodepoint()) |cp| {
        if (try g.joinPrevious(cp, true)) continue;
        const w = unicode.charWidth(cp);
        if (w > 0) try g.putChar(cp, w, true);
    }
}

test "characters of several codepoints take one cell and copy whole" {
    var g = try Grid.init(testing.allocator, 20, 2, 10);
    defer g.deinit();
    const text = "👨‍👩‍👧👍🏽⚠️🇲🇽1️⃣e\u{0301}x";
    try writeText(&g, text);
    try testing.expectEqual(@as(u16, 12), g.cursor.col);
    try testing.expectEqual(@as(u21, 'e'), g.cellAt(0, 10).codepoint);
    const copied = try g.extractSelectionUtf8(testing.allocator, .{ .abs_row = 0, .col = 0 }, .{ .abs_row = 0, .col = 11 });
    defer testing.allocator.free(copied);
    try testing.expectEqualStrings(text, copied);
    const hits = try g.searchUtf8(testing.allocator, "x", 8);
    defer testing.allocator.free(hits);
    try testing.expectEqual(@as(u16, 11), hits[0].col_start);

    // Overwriting drops the whole character, and resizing keeps the others.
    g.setCursor(0, 1);
    try writeText(&g, "z");
    try testing.expectEqual(@as(u21, ' '), g.cellAt(0, 0).codepoint);
    try testing.expectEqual(@as(u16, 0), g.cellAt(0, 0).cluster);
    try g.resize(24, 2);
    const dump = try g.dumpViewportUtf8(testing.allocator);
    defer testing.allocator.free(dump);
    try testing.expectEqualStrings(" z👍🏽⚠️🇲🇽1️⃣e\u{0301}x\n", dump);
}

test "an emoji that widens at the right margin moves to the next line" {
    var g = try Grid.init(testing.allocator, 4, 2, 10);
    defer g.deinit();
    try writeText(&g, "abc⚠️d");
    try testing.expectEqual(@as(u21, ' '), g.cellAt(0, 3).codepoint);
    try testing.expectEqual(@as(u21, '⚠'), g.cellAt(1, 0).codepoint);
    try testing.expect(g.cellAt(1, 1).style.flags.wide_trail);
    try testing.expectEqual(@as(u21, 'd'), g.cellAt(1, 2).codepoint);

    var narrow = try Grid.init(testing.allocator, 1, 1, 0);
    defer narrow.deinit();
    try writeText(&narrow, "⚠️🇲🇽");
}

test "endless marks and distinct clusters stay bounded" {
    var g = try Grid.init(testing.allocator, 8, 1, 0);
    defer g.deinit();
    try g.putChar('a', 1, true);
    for (0..100) |_| try testing.expect(try g.joinPrevious(0x301, true));
    try testing.expectEqual(@as(usize, unicode.max_cluster), g.cellCodepoints(&g.primary_lines[0].cells[0]).len);
    for (0x4E00..0x4E00 + max_clusters + 50) |cp| {
        g.setCursor(0, 0);
        try g.putChar(@intCast(cp), 2, true);
        _ = try g.joinPrevious(0x301, true);
    }
    try testing.expectEqual(@as(usize, max_clusters), g.clusters.count());
}
