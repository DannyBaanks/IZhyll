//! Line icons of the interface, computed as coverage masks at any pixel size.
//! Coordinates are in a 20 x 20 box. These are our own shapes, not brand logos.

const std = @import("std");

pub const Kind = enum(u8) { claude, codex, agy, terminal, plus, sidebar, panel, search, folder, lock, unlock, pencil, close, spinner };

pub const spinner_phases = 12;
const box: f32 = 20;

const Shape = union(enum) {
    line: [4]f32,
    circle: [3]f32,
    /// Center, radius and turns covered, starting at the current phase.
    arc: [4]f32,
    /// x, y, w, h, corner radius.
    frame: [5]f32,
};

const Icon = struct { stroke: f32, shapes: []const Shape };

fn icon(kind: Kind) Icon {
    return switch (kind) {
        .claude => .{ .stroke = 2.2, .shapes = &.{ .{ .line = .{ 10, 3, 10, 17 } }, .{ .line = .{ 3.9, 6.5, 16.1, 13.5 } }, .{ .line = .{ 16.1, 6.5, 3.9, 13.5 } } } },
        .codex => .{ .stroke = 2, .shapes = &.{
            .{ .line = .{ 10, 2.8, 16.2, 6.4 } },  .{ .line = .{ 16.2, 6.4, 16.2, 13.6 } }, .{ .line = .{ 16.2, 13.6, 10, 17.2 } },
            .{ .line = .{ 10, 17.2, 3.8, 13.6 } }, .{ .line = .{ 3.8, 13.6, 3.8, 6.4 } },   .{ .line = .{ 3.8, 6.4, 10, 2.8 } },
            .{ .circle = .{ 10, 10, 2.4 } },
        } },
        .agy => .{ .stroke = 2.2, .shapes = &.{ .{ .line = .{ 3.5, 16, 10, 4 } }, .{ .line = .{ 10, 4, 16.5, 16 } } } },
        .terminal => .{ .stroke = 2, .shapes = &.{ .{ .line = .{ 4, 6, 8, 10 } }, .{ .line = .{ 8, 10, 4, 14 } }, .{ .line = .{ 10.5, 14.5, 16, 14.5 } } } },
        .plus => .{ .stroke = 1.8, .shapes = &.{ .{ .line = .{ 10, 4, 10, 16 } }, .{ .line = .{ 4, 10, 16, 10 } } } },
        .sidebar => .{ .stroke = 1.6, .shapes = &.{ .{ .frame = .{ 2.5, 3.5, 15, 13, 3 } }, .{ .line = .{ 7.5, 3.5, 7.5, 16.5 } } } },
        .panel => .{ .stroke = 1.6, .shapes = &.{ .{ .frame = .{ 2.5, 3.5, 15, 13, 3 } }, .{ .line = .{ 12.5, 3.5, 12.5, 16.5 } } } },
        .search => .{ .stroke = 1.8, .shapes = &.{ .{ .circle = .{ 8.8, 8.8, 5.3 } }, .{ .line = .{ 12.7, 12.7, 16.8, 16.8 } } } },
        .folder => .{ .stroke = 1.6, .shapes = &.{
            .{ .line = .{ 2.8, 5, 2.8, 15.5 } }, .{ .line = .{ 2.8, 15.5, 17.2, 15.5 } }, .{ .line = .{ 17.2, 15.5, 17.2, 7 } },
            .{ .line = .{ 17.2, 7, 10, 7 } },    .{ .line = .{ 10, 7, 8, 4.5 } },         .{ .line = .{ 8, 4.5, 2.8, 4.5 } },
        } },
        .lock => .{ .stroke = 2, .shapes = &.{
            .{ .frame = .{ 4, 9, 12, 8.5, 2.2 } }, .{ .line = .{ 6.5, 9, 6.5, 6.5 } }, .{ .line = .{ 13.5, 9, 13.5, 6.5 } },
            .{ .line = .{ 6.5, 6.5, 7.6, 4 } },    .{ .line = .{ 7.6, 4, 10, 3 } },    .{ .line = .{ 10, 3, 12.4, 4 } },
            .{ .line = .{ 12.4, 4, 13.5, 6.5 } },
        } },
        .unlock => .{ .stroke = 2, .shapes = &.{
            .{ .frame = .{ 4, 9, 12, 8.5, 2.2 } }, .{ .line = .{ 6.5, 9, 6.5, 5.5 } }, .{ .line = .{ 6.5, 5.5, 7.6, 3 } },
            .{ .line = .{ 7.6, 3, 10, 2 } },       .{ .line = .{ 10, 2, 12.4, 3 } },   .{ .line = .{ 12.4, 3, 13.5, 4.5 } },
        } },
        .pencil => .{ .stroke = 1.8, .shapes = &.{
            .{ .line = .{ 3.5, 16.5, 4.5, 12.5 } }, .{ .line = .{ 4.5, 12.5, 13, 4 } },     .{ .line = .{ 13, 4, 16, 7 } },
            .{ .line = .{ 16, 7, 7.5, 15.5 } },     .{ .line = .{ 7.5, 15.5, 3.5, 16.5 } },
        } },
        .close => .{ .stroke = 1.8, .shapes = &.{ .{ .line = .{ 5, 5, 15, 15 } }, .{ .line = .{ 15, 5, 5, 15 } } } },
        .spinner => .{ .stroke = 4, .shapes = &.{.{ .arc = .{ 10, 10, 7.5, 0.7 } }} },
    };
}

fn distance(shape: Shape, phase: u8, x: f32, y: f32) f32 {
    switch (shape) {
        .line => |l| {
            const dx = l[2] - l[0];
            const dy = l[3] - l[1];
            const t = std.math.clamp(((x - l[0]) * dx + (y - l[1]) * dy) / (dx * dx + dy * dy), 0, 1);
            return std.math.hypot(x - l[0] - t * dx, y - l[1] - t * dy);
        },
        .circle => |o| return @abs(std.math.hypot(x - o[0], y - o[1]) - o[2]),
        .arc => |a| {
            const start = @as(f32, @floatFromInt(phase)) / spinner_phases;
            const turn = @mod(std.math.atan2(y - a[1], x - a[0]) / std.math.tau - start, 1);
            if (turn <= a[3]) return @abs(std.math.hypot(x - a[0], y - a[1]) - a[2]);
            var nearest: f32 = std.math.inf(f32);
            for ([_]f32{ start, start + a[3] }) |end| {
                const angle = end * std.math.tau;
                nearest = @min(nearest, std.math.hypot(x - a[0] - a[2] * @cos(angle), y - a[1] - a[2] * @sin(angle)));
            }
            return nearest;
        },
        .frame => |f| {
            const qx = @abs(x - f[0] - f[2] / 2) - f[2] / 2 + f[4];
            const qy = @abs(y - f[1] - f[3] / 2) - f[3] / 2 + f[4];
            return @abs(std.math.hypot(@max(qx, 0), @max(qy, 0)) + @min(@max(qx, qy), 0) - f[4]);
        },
    }
}

/// Opacity of pixel (`col`, `row`) in an icon `size` pixels wide.
pub fn coverage(kind: Kind, phase: u8, size: u16, col: u16, row: u16) u8 {
    const unit = box / @as(f32, @floatFromInt(size));
    const x = (@as(f32, @floatFromInt(col)) + 0.5) * unit;
    const y = (@as(f32, @floatFromInt(row)) + 0.5) * unit;
    const drawn = icon(kind);
    var nearest: f32 = std.math.inf(f32);
    for (drawn.shapes) |shape| nearest = @min(nearest, distance(shape, phase, x, y));
    return @intFromFloat(255 * std.math.clamp(0.5 + (drawn.stroke / 2 - nearest) / unit, 0, 1));
}

test "every icon has ink, stays inside its box and the spinner turns" {
    const size = 20;
    for (std.enums.values(Kind)) |kind| {
        var ink: usize = 0;
        for (0..size) |row| for (0..size) |col| {
            const alpha = coverage(kind, 0, size, @intCast(col), @intCast(row));
            if (alpha > 0) ink += 1;
            const corner = (row == 0 or row == size - 1) and (col == 0 or col == size - 1);
            if (corner) try std.testing.expectEqual(@as(u8, 0), alpha);
        };
        try std.testing.expect(ink > 20);
    }
    var differs = false;
    for (0..size) |row| for (0..size) |col| {
        const at = .{ size, @as(u16, @intCast(col)), @as(u16, @intCast(row)) };
        differs = differs or coverage(.spinner, 0, at[0], at[1], at[2]) != coverage(.spinner, 6, at[0], at[1], at[2]);
    };
    try std.testing.expect(differs);
}
