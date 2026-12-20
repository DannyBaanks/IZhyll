const std = @import("std");
const types = @import("types.zig");

const c = @cImport({
    @cInclude("fontconfig/fontconfig.h");
    @cInclude("ft2build.h");
    // These are the concrete headers selected by FT_FREETYPE_H and
    // FT_SYNTHESIS_H from ft2build.h on the supported FreeType install.
    @cInclude("freetype/freetype.h");
    @cInclude("freetype/ftsynth.h");
    @cInclude("hb.h");
    @cInclude("hb-ft.h");
    @cInclude("unistd.h");
});

pub fn discoverFontPath(allocator: std.mem.Allocator, family: []const u8, bold: bool, italic: bool) ![]u8 {
    const config = c.FcInitLoadConfigAndFonts() orelse return error.FontconfigUnavailable;
    defer c.FcConfigDestroy(config);

    if (try matchFontPath(allocator, config, family, bold, italic)) |path| return path;
    if (std.mem.eql(u8, family, "monospace")) return error.FontNotFound;
    return (try matchFontPath(allocator, config, "monospace", bold, italic)) orelse error.FontNotFound;
}

fn matchFontPath(
    allocator: std.mem.Allocator,
    config: ?*c.FcConfig,
    family: []const u8,
    bold: bool,
    italic: bool,
) !?[]u8 {
    const pattern = c.FcPatternCreate() orelse return error.FontconfigUnavailable;
    defer c.FcPatternDestroy(pattern);

    const family_z = try allocator.dupeZ(u8, family);
    defer allocator.free(family_z);
    if (c.FcPatternAddString(pattern, c.FC_FAMILY, family_z.ptr) == 0) return error.FontconfigUnavailable;
    if (c.FcPatternAddInteger(pattern, c.FC_WEIGHT, if (bold) c.FC_WEIGHT_BOLD else c.FC_WEIGHT_REGULAR) == 0) return error.FontconfigUnavailable;
    if (c.FcPatternAddInteger(pattern, c.FC_SLANT, if (italic) c.FC_SLANT_ITALIC else c.FC_SLANT_ROMAN) == 0) return error.FontconfigUnavailable;
    _ = c.FcConfigSubstitute(config, pattern, c.FcMatchPattern);
    c.FcDefaultSubstitute(pattern);

    var result: c.FcResult = c.FcResultMatch;
    const matched = c.FcFontMatch(config, pattern, &result) orelse return null;
    defer c.FcPatternDestroy(matched);
    if (result != c.FcResultMatch) return null;

    // FcFontMatch returns a fallback even for unknown names. Accept it only
    // when the requested family is present in the resolved family list.
    var family_index: c_int = 0;
    var matched_family: [*c]c.FcChar8 = null;
    var family_found = false;
    while (c.FcPatternGetString(matched, c.FC_FAMILY, family_index, &matched_family) == c.FcResultMatch) : (family_index += 1) {
        if (std.ascii.eqlIgnoreCase(std.mem.span(matched_family), family) or std.mem.eql(u8, family, "monospace")) {
            family_found = true;
            break;
        }
    }
    if (!family_found) return null;

    var file_path: [*c]c.FcChar8 = null;
    if (c.FcPatternGetString(matched, c.FC_FILE, 0, &file_path) != c.FcResultMatch or file_path == null) return null;
    return try allocator.dupe(u8, std.mem.span(file_path));
}

pub const ShelfPacker = struct {
    width: u32,
    height: u32,
    x: u32 = 0,
    y: u32 = 0,
    row_height: u32 = 0,
    atlas_dirty: bool = false,
    atlas_generation: u64 = 0,

    pub fn init(width: u32, height: u32) ShelfPacker {
        return .{ .width = width, .height = height };
    }

    pub fn allocRect(self: *ShelfPacker, w: u16, h: u16) ?struct { x: u16, y: u16 } {
        if (self.x > std.math.maxInt(u16) or self.y > std.math.maxInt(u16)) return null;
        if (w == 0 or h == 0) return .{ .x = @intCast(self.x), .y = @intCast(self.y) };
        const padded_w = @as(u32, w) + 1;
        const padded_h = @as(u32, h) + 1;
        if (padded_w > self.width or padded_h > self.height) return null;

        if (self.x > self.width or padded_w > self.width - self.x) {
            self.x = 0;
            if (self.row_height > std.math.maxInt(u32) - self.y) return null;
            self.y += self.row_height;
            self.row_height = 0;
        }
        if (self.y > self.height or padded_h > self.height - self.y) return null;
        if (self.x > std.math.maxInt(u16) or self.y > std.math.maxInt(u16)) return null;

        const pos = .{ .x = @as(u16, @intCast(self.x)), .y = @as(u16, @intCast(self.y)) };
        self.x += padded_w;
        self.row_height = @max(self.row_height, padded_h);
        return .{ .x = pos.x, .y = pos.y };
    }

    fn grow(self: *ShelfPacker) bool {
        if (self.width >= 4096 or self.height >= 4096) return false;
        self.width = @min(self.width * 2, 4096);
        self.height = @min(self.height * 2, 4096);
        self.atlas_dirty = true;
        self.atlas_generation +%= 1;
        return true;
    }
};

pub const ShapedGlyph = struct {
    glyph_index: u32,
    cluster: u32,
    x_advance_px: i16,
    x_offset_px: i16,
    y_offset_px: i16,
};

pub const FontConfig = struct {
    family: []const u8 = "DejaVu Sans Mono",
    size_pt: u16 = 12,
    dpi: u16 = 96,
    initial_atlas_size: u16 = 512,
};

const GlyphMap = std.AutoHashMap(u64, types.AtlasGlyph);

pub const FontAtlas = struct {
    allocator: std.mem.Allocator,
    library: c.FT_Library,
    face: c.FT_Face,
    hb_font: *c.hb_font_t,
    packer: ShelfPacker,
    pixels: []u8,
    atlas_width: u16,
    atlas_height: u16,
    dirty: bool = true,
    generation: u64 = 0,
    glyphs: GlyphMap,

    pub fn init(allocator: std.mem.Allocator, cfg: FontConfig) !FontAtlas {
        const size = @min(@max(cfg.initial_atlas_size, 1), 4096);
        const pixel_count = try std.math.mul(usize, size, size);
        const pixels = try allocator.alloc(u8, pixel_count);
        @memset(pixels, 0);
        errdefer allocator.free(pixels);

        const font_path = try discoverFontPath(allocator, cfg.family, false, false);
        defer allocator.free(font_path);
        const path_z = try allocator.dupeZ(u8, font_path);
        defer allocator.free(path_z);

        var library: c.FT_Library = undefined;
        if (c.FT_Init_FreeType(&library) != 0) return error.FreeTypeInitFailed;
        errdefer _ = c.FT_Done_FreeType(library);

        var face: c.FT_Face = undefined;
        if (c.FT_New_Face(library, path_z.ptr, 0, &face) != 0) return error.FontFaceLoadFailed;
        errdefer _ = c.FT_Done_Face(face);

        if (c.FT_Set_Char_Size(face, 0, @as(c_long, cfg.size_pt) * 64, cfg.dpi, cfg.dpi) != 0) return error.FontSizeFailed;
        const hb_font = c.hb_ft_font_create_referenced(face) orelse return error.HarfBuzzFontFailed;
        errdefer c.hb_font_destroy(hb_font);

        return .{
            .allocator = allocator,
            .library = library,
            .face = face,
            .hb_font = hb_font,
            .packer = ShelfPacker.init(size, size),
            .pixels = pixels,
            .atlas_width = size,
            .atlas_height = size,
            .glyphs = GlyphMap.init(allocator),
        };
    }

    pub fn deinit(self: *FontAtlas) void {
        self.glyphs.deinit();
        c.hb_font_destroy(self.hb_font);
        _ = c.FT_Done_Face(self.face);
        _ = c.FT_Done_FreeType(self.library);
        self.allocator.free(self.pixels);
        self.* = undefined;
    }

    pub fn cellMetrics(self: *const FontAtlas) types.CellMetrics {
        const face = self.face;
        const glyph_index = c.FT_Get_Char_Index(face, 'M');
        var width: u16 = 1;
        if (c.FT_Load_Glyph(face, glyph_index, c.FT_LOAD_DEFAULT) == 0) {
            width = @max(1, clampU16(@divTrunc(face.*.glyph.*.advance.x + 32, 64)));
        }
        const metrics = face.*.size.*.metrics;
        const height = @max(1, clampU16(@divTrunc(metrics.height + 32, 64)));
        const ascender: i16 = clampI16(@divTrunc(metrics.ascender + 32, 64));
        const descender: i16 = clampI16(@divTrunc(metrics.descender - 32, 64));
        // FreeType y_scale maps font units to 26.6 fixed-point pixels (16.16 * fu / 64).
        // Negate underline_position so positive values move downward from the baseline.
        const raw_ul_pos = @divTrunc(-@as(i64, face.*.underline_position) * @as(i64, metrics.y_scale), 65536 * 64);
        const underline_pos = clampI16(@max(1, raw_ul_pos));
        const raw_ul_thick = @divTrunc(@as(i64, face.*.underline_thickness) * @as(i64, metrics.y_scale), 65536 * 64);
        const underline_thickness = @max(1, clampU16(raw_ul_thick));
        return .{
            .width_px = width,
            .height_px = height,
            .ascender_px = ascender,
            .descender_px = descender,
            .underline_pos_px = underline_pos,
            .underline_thickness_px = underline_thickness,
        };
    }

    pub fn getOrRasterizeCodepoint(self: *FontAtlas, cp: u21, bold: bool) !types.AtlasGlyph {
        var glyph_index = c.FT_Get_Char_Index(self.face, cp);
        if (glyph_index == 0) glyph_index = fallbackGlyphIndex(self.face);
        return self.rasterize(@intCast(glyph_index), bold);
    }

    pub fn getOrRasterizeGlyphIndex(self: *FontAtlas, glyph_index: u32) !types.AtlasGlyph {
        const resolved = if (glyph_index == 0) fallbackGlyphIndex(self.face) else glyph_index;
        return self.rasterize(resolved, false);
    }

    fn rasterize(self: *FontAtlas, glyph_index: u32, bold: bool) !types.AtlasGlyph {
        const key = (@as(u64, glyph_index) << 1) | @intFromBool(bold);
        if (self.glyphs.get(key)) |glyph| return glyph;
        if (c.FT_Load_Glyph(self.face, glyph_index, c.FT_LOAD_DEFAULT) != 0) return error.GlyphLoadFailed;
        if (bold) c.FT_GlyphSlot_Embolden(self.face.*.glyph);
        if (c.FT_Render_Glyph(self.face.*.glyph, c.FT_RENDER_MODE_NORMAL) != 0) return error.GlyphRenderFailed;

        const slot = self.face.*.glyph.*;
        const bitmap = slot.bitmap;
        const width: u16 = @intCast(@min(bitmap.width, std.math.maxInt(u16)));
        const height: u16 = @intCast(@min(bitmap.rows, std.math.maxInt(u16)));
        const advance: u16 = clampU16(@divTrunc(slot.advance.x + 32, 64));
        const empty = types.AtlasGlyph{
            .atlas_x = 0,
            .atlas_y = 0,
            .width = 0,
            .height = 0,
            .bearing_x = clampI16(slot.bitmap_left),
            .bearing_y = clampI16(slot.bitmap_top),
            .advance_px = advance,
        };
        if (width == 0 or height == 0) {
            try self.glyphs.put(key, empty);
            return empty;
        }
        if (bitmap.pixel_mode != c.FT_PIXEL_MODE_GRAY and bitmap.pixel_mode != c.FT_PIXEL_MODE_MONO) return error.UnsupportedBitmapMode;

        const rect = try self.allocGlyphRect(width, height);
        const pitch: usize = @intCast(@abs(bitmap.pitch));
        const buf = bitmap.buffer orelse return error.MissingGlyphBitmap;
        for (0..height) |row| {
            const source_row = if (bitmap.pitch < 0) @as(usize, height - 1 - @as(u16, @intCast(row))) else row;
            const source = buf + source_row * pitch;
            const dest_start = (@as(usize, rect.y) + row) * self.atlas_width + rect.x;
            if (bitmap.pixel_mode == c.FT_PIXEL_MODE_GRAY) {
                for (0..width) |col| self.pixels[dest_start + col] = source[col];
            } else {
                for (0..width) |col| self.pixels[dest_start + col] = if ((source[col / 8] & (@as(u8, 0x80) >> @as(u3, @intCast(col % 8)))) != 0) 255 else 0;
            }
        }

        const glyph = types.AtlasGlyph{
            .atlas_x = rect.x,
            .atlas_y = rect.y,
            .width = width,
            .height = height,
            .bearing_x = clampI16(slot.bitmap_left),
            .bearing_y = clampI16(slot.bitmap_top),
            .advance_px = advance,
        };
        self.dirty = true;
        try self.glyphs.put(key, glyph);
        return glyph;
    }

    fn allocGlyphRect(self: *FontAtlas, width: u16, height: u16) !struct { x: u16, y: u16 } {
        while (true) {
            if (self.packer.allocRect(width, height)) |rect| return .{ .x = rect.x, .y = rect.y };
            if (self.atlas_width >= 4096) return error.AtlasFull;
            const new_width: u16 = @intCast(@min(@as(u32, self.atlas_width) * 2, 4096));
            const new_height: u16 = @intCast(@min(@as(u32, self.atlas_height) * 2, 4096));
            const new_count = try std.math.mul(usize, new_width, new_height);
            const new_pixels = try self.allocator.alloc(u8, new_count);
            @memset(new_pixels, 0);
            for (0..self.atlas_height) |row| {
                const old_start = row * self.atlas_width;
                const new_start = row * new_width;
                @memcpy(new_pixels[new_start .. new_start + self.atlas_width], self.pixels[old_start .. old_start + self.atlas_width]);
            }
            self.allocator.free(self.pixels);
            self.pixels = new_pixels;
            self.atlas_width = new_width;
            self.atlas_height = new_height;
            _ = self.packer.grow();
            self.generation +%= 1;
            self.dirty = true;
        }
    }

    pub fn shapeRun(self: *FontAtlas, allocator: std.mem.Allocator, utf8_text: []const u8) ![]ShapedGlyph {
        const buffer = c.hb_buffer_create() orelse return error.HarfBuzzBufferFailed;
        defer c.hb_buffer_destroy(buffer);
        c.hb_buffer_add_utf8(buffer, utf8_text.ptr, @intCast(utf8_text.len), 0, @intCast(utf8_text.len));
        c.hb_buffer_guess_segment_properties(buffer);
        c.hb_shape(self.hb_font, buffer, null, 0);
        var count: c_uint = 0;
        const infos = c.hb_buffer_get_glyph_infos(buffer, &count);
        const positions = c.hb_buffer_get_glyph_positions(buffer, &count);
        if (count == 0) return try allocator.alloc(ShapedGlyph, 0);
        const result = try allocator.alloc(ShapedGlyph, count);
        errdefer allocator.free(result);
        for (0..count) |index| {
            result[index] = .{
                .glyph_index = infos[index].codepoint,
                .cluster = infos[index].cluster,
                .x_advance_px = clampI16(@divTrunc(positions[index].x_advance + 32, 64)),
                .x_offset_px = clampI16(@divTrunc(positions[index].x_offset + 32, 64)),
                .y_offset_px = clampI16(@divTrunc(positions[index].y_offset + 32, 64)),
            };
        }
        return result;
    }

    pub fn clearDirty(self: *FontAtlas) void {
        self.dirty = false;
        self.packer.atlas_dirty = false;
    }
};

fn fallbackGlyphIndex(face: c.FT_Face) u32 {
    const question = c.FT_Get_Char_Index(face, '?');
    if (question != 0) return @intCast(question);
    return @intCast(c.FT_Get_Char_Index(face, ' '));
}

fn clampU16(value: anytype) u16 {
    return @intCast(@max(0, @min(value, std.math.maxInt(u16))));
}

fn clampI16(value: anytype) i16 {
    return @intCast(@max(std.math.minInt(i16), @min(value, std.math.maxInt(i16))));
}

test "ShelfPacker keeps one pixel between glyphs and reports full" {
    var packer = ShelfPacker.init(8, 8);
    const a = packer.allocRect(3, 3).?;
    const b = packer.allocRect(3, 3).?;
    const third = packer.allocRect(3, 3).?;
    const fourth = packer.allocRect(3, 3).?;
    try std.testing.expect(a.x + 3 < b.x or a.y + 3 < b.y or b.x + 3 < a.x or b.y + 3 < a.y);
    try std.testing.expect(a.x + 3 < third.x or a.y + 3 < third.y or third.x + 3 < a.x or third.y + 3 < a.y);
    try std.testing.expect(third.x + 3 < fourth.x or third.y + 3 < fourth.y or fourth.x + 3 < third.x or fourth.y + 3 < third.y);
    try std.testing.expect(packer.allocRect(3, 3) == null);
}

test "Fontconfig finds requested and fallback monospace files" {
    const allocator = std.testing.allocator;
    const requested = try discoverFontPath(allocator, "DejaVu Sans Mono", false, false);
    defer allocator.free(requested);
    const fallback = try discoverFontPath(allocator, "NonExistentFontXYZ123", false, false);
    defer allocator.free(fallback);
    const requested_z = try allocator.dupeZ(u8, requested);
    defer allocator.free(requested_z);
    const fallback_z = try allocator.dupeZ(u8, fallback);
    defer allocator.free(fallback_z);
    try std.testing.expect(c.access(requested_z.ptr, c.F_OK) == 0);
    try std.testing.expect(c.access(fallback_z.ptr, c.F_OK) == 0);
}

test "FontAtlas metrics and glyph raster cache" {
    var atlas = try FontAtlas.init(std.testing.allocator, .{});
    defer atlas.deinit();
    const metrics = atlas.cellMetrics();
    try std.testing.expect(metrics.width_px > 0);
    try std.testing.expect(metrics.height_px > metrics.width_px);
    try std.testing.expect(metrics.ascender_px > 0);

    const a = try atlas.getOrRasterizeCodepoint('A', false);
    const generation = atlas.generation;
    try std.testing.expectEqual(a, try atlas.getOrRasterizeCodepoint('A', false));
    try std.testing.expectEqual(generation, atlas.generation);
    _ = try atlas.getOrRasterizeCodepoint('g', false);
    _ = try atlas.getOrRasterizeCodepoint(' ', false);
    _ = try atlas.getOrRasterizeCodepoint(0x2500, false);
    _ = try atlas.getOrRasterizeCodepoint(0x2502, false);
    _ = try atlas.getOrRasterizeCodepoint(0x250C, false);
    _ = try atlas.getOrRasterizeCodepoint(0x280B, false);
    try std.testing.expect(a.width > 0 and a.height > 0);
    var coverage = false;
    for (0..a.height) |row| {
        const start = (@as(usize, a.atlas_y) + row) * atlas.atlas_width + a.atlas_x;
        for (atlas.pixels[start .. start + a.width]) |pixel| coverage = coverage or pixel != 0;
    }
    try std.testing.expect(coverage);
}

test "shapeRun returns positioned HarfBuzz glyphs" {
    var atlas = try FontAtlas.init(std.testing.allocator, .{});
    defer atlas.deinit();
    const shaped = try atlas.shapeRun(std.testing.allocator, "fn main() -> !void");
    defer std.testing.allocator.free(shaped);
    try std.testing.expect(shaped.len > 0);
    for (shaped) |glyph| try std.testing.expect(glyph.x_advance_px > 0);
}

test "small atlas grows and preserves earlier glyphs" {
    var atlas = try FontAtlas.init(std.testing.allocator, .{ .initial_atlas_size = 64 });
    defer atlas.deinit();
    const first = try atlas.getOrRasterizeCodepoint('A', false);
    const original = try atlas.allocator.alloc(u8, @as(usize, first.width) * first.height);
    defer atlas.allocator.free(original);
    for (0..first.height) |row| {
        const start = (@as(usize, first.atlas_y) + row) * atlas.atlas_width + first.atlas_x;
        @memcpy(original[row * first.width .. (row + 1) * first.width], atlas.pixels[start .. start + first.width]);
    }
    for (0x21..0x7F) |cp| _ = try atlas.getOrRasterizeCodepoint(@intCast(cp), false);
    try std.testing.expect(atlas.atlas_width > 64);
    try std.testing.expect(atlas.generation > 0);
    const cached = try atlas.getOrRasterizeCodepoint('A', false);
    try std.testing.expectEqual(first, cached);
    var covered = false;
    for (0..first.height) |row| {
        const start = (@as(usize, first.atlas_y) + row) * atlas.atlas_width + first.atlas_x;
        try std.testing.expectEqualSlices(u8, original[row * first.width .. (row + 1) * first.width], atlas.pixels[start .. start + first.width]);
        for (atlas.pixels[start .. start + first.width]) |pixel| covered = covered or pixel != 0;
    }
    try std.testing.expect(covered);
}
