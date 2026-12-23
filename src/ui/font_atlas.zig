const std = @import("std");
const types = @import("types.zig");
const unicode = @import("../term/unicode.zig");
const icons = @import("icons.zig");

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

/// Proportional text of the interface. The terminal itself stays monospaced.
pub const UiFont = enum { body, strong, small };

pub const UiLine = struct { height: i32, ascent: i32 };

/// A line of interface text; glyph positions are relative to its left end and baseline.
pub const UiRun = struct {
    glyphs: []PlacedGlyph,
    width: i32,

    pub fn deinit(self: UiRun, allocator: std.mem.Allocator) void {
        allocator.free(self.glyphs);
    }
};

const UiFace = struct { face: c.FT_Face, hb_font: *c.hb_font_t };

/// First installed one wins; the last is whatever the system calls sans-serif.
const ui_families = [_][:0]const u8{ "Ubuntu Sans", "Ubuntu", "Adwaita Sans", "Cantarell", "Inter", "sans-serif" };

pub const FontConfig = struct {
    family: []const u8 = "DejaVu Sans Mono",
    size_pt: u16 = 12,
    dpi: u16 = 96,
    initial_atlas_size: u16 = 512,
};

/// A glyph of a cluster and its offset from the cell origin (y grows downward).
pub const PlacedGlyph = struct { glyph: types.AtlasGlyph, dx: i32 = 0, dy: i32 = 0 };
const ClusterKey = struct { codepoints: [unicode.max_cluster]u21, bold: bool, cells: u8 };
const ClusterGlyphs = struct { items: [max_cluster_glyphs]PlacedGlyph, len: usize };
const max_cluster_glyphs = 4;
const max_cached_clusters = 4096;

const GlyphMap = std.AutoHashMap(u64, types.AtlasGlyph);

/// The atlas is RGBA: masks repeat their coverage in every channel, emoji keep their colors.
pub const bytes_per_pixel = 4;
/// Slot of the configured font; fallback fonts use their index in `Fallback.faces`.
const main_slot: u16 = std.math.maxInt(u16);
const max_fallback_faces = 64;
const icon_slot: u16 = main_slot - 1;
const ui_slots = main_slot - 8;
/// From this slot on, glyphs keep the size their font gives them.
const natural_size_slots = ui_slots;

const FallbackKey = struct { cp: u21, emoji: bool };

/// System fonts for codepoints the configured font lacks. Loaded on first need.
const Fallback = struct {
    loaded: bool = false,
    config: ?*c.FcConfig = null,
    text_fonts: ?*c.FcFontSet = null,
    emoji_fonts: ?*c.FcFontSet = null,
    faces: std.ArrayList(struct { pattern: ?*c.FcPattern, face: ?c.FT_Face, hb_font: ?*c.hb_font_t = null }) = .empty,
    by_codepoint: std.AutoHashMap(FallbackKey, u16),
};

fn sortedFonts(config: ?*c.FcConfig, family: [:0]const u8) ?*c.FcFontSet {
    const pattern = c.FcPatternCreate() orelse return null;
    defer c.FcPatternDestroy(pattern);
    if (c.FcPatternAddString(pattern, c.FC_FAMILY, family.ptr) == 0) return null;
    _ = c.FcConfigSubstitute(config, pattern, c.FcMatchPattern);
    c.FcDefaultSubstitute(pattern);
    var result: c.FcResult = c.FcResultMatch;
    return c.FcFontSort(config, pattern, c.FcTrue, null, &result);
}

/// Blocks whose two-column characters are drawn as color emoji.
fn isEmojiBlock(cp: u21) bool {
    return (cp >= 0x1F000 and cp <= 0x1FAFF) or (cp >= 0x2300 and cp <= 0x2BFF);
}

const SourceBitmap = struct {
    bytes: [*]const u8,
    pitch: usize,
    bottom_up: bool,
    height: usize,
    mode: u8,

    /// Mean of a source block as straight-alpha RGBA (FreeType's BGRA is premultiplied).
    fn average(self: SourceBitmap, x0: usize, x1: usize, y0: usize, y1: usize) [bytes_per_pixel]u8 {
        const count: u32 = @intCast((x1 - x0) * (y1 - y0));
        var sum = [_]u32{0} ** 4;
        for (y0..y1) |y| {
            const row = self.bytes + (if (self.bottom_up) self.height - 1 - y else y) * self.pitch;
            for (x0..x1) |x| {
                if (self.mode == c.FT_PIXEL_MODE_BGRA) {
                    for (&sum, [_]usize{ 2, 1, 0, 3 }) |*total, channel| total.* += row[x * 4 + channel];
                } else if (self.mode == c.FT_PIXEL_MODE_GRAY) {
                    sum[3] += row[x];
                } else if (row[x / 8] & (@as(u8, 0x80) >> @as(u3, @intCast(x % 8))) != 0) {
                    sum[3] += 255;
                }
            }
        }
        const alpha: u8 = @intCast(sum[3] / count);
        if (self.mode != c.FT_PIXEL_MODE_BGRA) return .{alpha} ** 4;
        if (sum[3] == 0) return .{ 0, 0, 0, 0 };
        var out: [4]u8 = undefined;
        for (out[0..3], sum[0..3]) |*channel, total| channel.* = @intCast(@min(255, total * 255 / sum[3]));
        out[3] = alpha;
        return out;
    }
};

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
    clusters: std.AutoHashMapUnmanaged(ClusterKey, ClusterGlyphs) = .empty,
    fallback: Fallback,
    ui_faces: [std.enums.values(UiFont).len]UiFace,
    char_size: c_long,
    dpi: u16,

    pub fn init(allocator: std.mem.Allocator, cfg: FontConfig) !FontAtlas {
        const size = @min(@max(cfg.initial_atlas_size, 1), 4096);
        const pixel_count = try std.math.mul(usize, @as(usize, size) * size, bytes_per_pixel);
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

        var ui_faces: [std.enums.values(UiFont).len]UiFace = undefined;
        var opened: usize = 0;
        errdefer for (ui_faces[0..opened]) |ui| closeUiFace(ui);
        for (&ui_faces, std.enums.values(UiFont)) |*ui, font| {
            ui.* = try openUiFace(library, path_z, font, cfg);
            opened += 1;
        }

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
            .fallback = .{ .by_codepoint = .init(allocator) },
            .ui_faces = ui_faces,
            .char_size = @as(c_long, cfg.size_pt) * 64,
            .dpi = cfg.dpi,
        };
    }

    pub fn deinit(self: *FontAtlas) void {
        self.glyphs.deinit();
        self.clusters.deinit(self.allocator);
        for (self.fallback.faces.items) |entry| {
            if (entry.hb_font) |font| c.hb_font_destroy(font);
            if (entry.face) |face| _ = c.FT_Done_Face(face);
        }
        self.fallback.faces.deinit(self.allocator);
        self.fallback.by_codepoint.deinit();
        if (self.fallback.text_fonts) |set| c.FcFontSetDestroy(set);
        if (self.fallback.emoji_fonts) |set| c.FcFontSetDestroy(set);
        if (self.fallback.config) |config| c.FcConfigDestroy(config);
        for (self.ui_faces) |ui| closeUiFace(ui);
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
        return self.getOrRasterizeCell(cp, bold, 1);
    }

    /// Glyph for a codepoint that owns `cells` columns. Codepoints the main font lacks
    /// (CJK, emoji, symbols) come from the system fonts, fitted into those columns.
    pub fn getOrRasterizeCell(self: *FontAtlas, cp: u21, bold: bool, cells: u8) !types.AtlasGlyph {
        const emoji = cells == 2 and isEmojiBlock(cp);
        const own_index = c.FT_Get_Char_Index(self.face, cp);
        if (own_index != 0 and !emoji) return self.rasterize(main_slot, self.face, @intCast(own_index), bold, cells);
        if (self.fallbackSlot(cp, emoji)) |slot| {
            const face = self.fallback.faces.items[slot].face.?;
            const index = c.FT_Get_Char_Index(face, cp);
            if (self.rasterize(slot, face, @intCast(index), bold, cells)) |glyph| return glyph else |err| switch (err) {
                error.OutOfMemory, error.AtlasFull => return err,
                else => {},
            }
        }
        const index = if (own_index != 0) own_index else fallbackGlyphIndex(self.face);
        return self.rasterize(main_slot, self.face, @intCast(index), bold, cells);
    }

    pub fn getOrRasterizeGlyphIndex(self: *FontAtlas, glyph_index: u32) !types.AtlasGlyph {
        const resolved = if (glyph_index == 0) fallbackGlyphIndex(self.face) else glyph_index;
        return self.rasterize(main_slot, self.face, resolved, false, 1);
    }

    /// Glyphs for a character of one or more codepoints that owns `cells` columns.
    /// The result is valid until the next call.
    pub fn getOrRasterizeCluster(self: *FontAtlas, codepoints: []const u21, bold: bool, cells: u8) ![]const PlacedGlyph {
        var key = ClusterKey{ .codepoints = @splat(0), .bold = bold, .cells = cells };
        const count = @min(codepoints.len, unicode.max_cluster);
        @memcpy(key.codepoints[0..count], codepoints[0..count]);
        if (self.clusters.getPtr(key)) |known| return known.items[0..known.len];

        var made = ClusterGlyphs{ .items = undefined, .len = 0 };
        self.shapeCluster(codepoints[0..count], bold, cells, &made) catch |err| switch (err) {
            error.OutOfMemory, error.AtlasFull => return err,
            else => made.len = 0,
        };
        if (made.len == 0) {
            made.items[0] = .{ .glyph = try self.getOrRasterizeCell(codepoints[0], bold, cells) };
            made.len = 1;
        }
        if (self.clusters.count() >= max_cached_clusters) self.clusters.clearRetainingCapacity();
        const entry = try self.clusters.getOrPut(self.allocator, key);
        entry.value_ptr.* = made;
        return entry.value_ptr.items[0..made.len];
    }

    /// Leaves `out` empty when no font draws the cluster as a unit.
    fn shapeCluster(self: *FontAtlas, codepoints: []const u21, bold: bool, cells: u8, out: *ClusterGlyphs) !void {
        if (codepoints.len < 2) return;
        const base = codepoints[0];
        const has = struct {
            fn has(list: []const u21, cp: u21) bool {
                return std.mem.indexOfScalar(u21, list, cp) != null;
            }
        }.has;
        const emoji = !has(codepoints, 0xFE0E) and (has(codepoints, 0xFE0F) or (cells == 2 and isEmojiBlock(base)));
        var slot = main_slot;
        var face = self.face;
        var hb_font = self.hb_font;
        if (emoji or c.FT_Get_Char_Index(self.face, base) == 0) {
            slot = self.fallbackSlot(base, emoji) orelse return;
            const entry = &self.fallback.faces.items[slot];
            face = entry.face.?;
            if (entry.hb_font == null) entry.hb_font = c.hb_ft_font_create_referenced(face);
            hb_font = entry.hb_font orelse return;
        }

        const buffer = c.hb_buffer_create() orelse return;
        defer c.hb_buffer_destroy(buffer);
        for (codepoints, 0..) |cp, index| c.hb_buffer_add(buffer, cp, @intCast(index));
        c.hb_buffer_set_content_type(buffer, c.HB_BUFFER_CONTENT_TYPE_UNICODE);
        c.hb_buffer_guess_segment_properties(buffer);
        c.hb_shape(hb_font, buffer, null, 0);
        var count: c_uint = 0;
        const infos = c.hb_buffer_get_glyph_infos(buffer, &count);
        const positions = c.hb_buffer_get_glyph_positions(buffer, &count);
        if (count == 0 or infos[0].codepoint == 0) return;
        if (slot != main_slot) {
            // Fallback glyphs are fitted to the cell one by one, so parts cannot be aligned.
            // A joined emoji the font lacks shows its first person or symbol.
            if (count > 1 and !emoji) return;
            out.items[0] = .{ .glyph = try self.rasterize(slot, face, infos[0].codepoint, bold, cells) };
            out.len = 1;
            return;
        }
        if (count > max_cluster_glyphs) return;
        var pen: i32 = 0;
        for (0..count) |index| {
            if (infos[index].codepoint == 0) {
                out.len = 0;
                return;
            }
            out.items[index] = .{
                .glyph = try self.rasterize(slot, face, infos[index].codepoint, bold, cells),
                .dx = @divTrunc(pen + positions[index].x_offset + 32, 64),
                .dy = -@divTrunc(positions[index].y_offset + 32, 64),
            };
            out.len = index + 1;
            pen += positions[index].x_advance;
        }
    }

    /// Index in `fallback.faces` of the best system font for `cp`, or null when none has it.
    fn fallbackSlot(self: *FontAtlas, cp: u21, emoji: bool) ?u16 {
        const fb = &self.fallback;
        if (fb.by_codepoint.get(.{ .cp = cp, .emoji = emoji })) |known| return if (known == main_slot) null else known;
        if (!fb.loaded) {
            fb.loaded = true;
            fb.config = c.FcInitLoadConfigAndFonts();
            if (fb.config) |config| {
                fb.text_fonts = sortedFonts(config, "monospace");
                fb.emoji_fonts = sortedFonts(config, "emoji");
            }
        }
        const order = if (emoji) [2]?*c.FcFontSet{ fb.emoji_fonts, fb.text_fonts } else [2]?*c.FcFontSet{ fb.text_fonts, fb.emoji_fonts };
        var found: u16 = main_slot;
        search: for (order) |maybe_set| {
            const set = maybe_set orelse continue;
            for (0..@intCast(set.nfont)) |n| {
                const pattern = set.fonts[n];
                var charset: ?*c.FcCharSet = null;
                if (c.FcPatternGetCharSet(pattern, c.FC_CHARSET, 0, &charset) != c.FcResultMatch) continue;
                if (c.FcCharSetHasChar(charset, cp) == 0) continue;
                if (self.openFallback(pattern)) |slot| {
                    if (c.FT_Get_Char_Index(fb.faces.items[slot].face.?, cp) == 0) continue;
                    found = slot;
                    break :search;
                }
            }
        }
        fb.by_codepoint.put(.{ .cp = cp, .emoji = emoji }, found) catch {};
        return if (found == main_slot) null else found;
    }

    fn openFallback(self: *FontAtlas, pattern: ?*c.FcPattern) ?u16 {
        const faces = &self.fallback.faces;
        for (faces.items, 0..) |entry, n| {
            if (entry.pattern == pattern) return if (entry.face != null) @intCast(n) else null;
        }
        if (faces.items.len >= max_fallback_faces) return null;
        // A font that fails to open stays listed, so it is not tried for every codepoint.
        faces.append(self.allocator, .{ .pattern = pattern, .face = self.loadFace(pattern) }) catch return null;
        const n = faces.items.len - 1;
        return if (faces.items[n].face != null) @intCast(n) else null;
    }

    fn loadFace(self: *FontAtlas, pattern: ?*c.FcPattern) ?c.FT_Face {
        var path: [*c]c.FcChar8 = null;
        if (c.FcPatternGetString(pattern, c.FC_FILE, 0, &path) != c.FcResultMatch or path == null) return null;
        var index: c_int = 0;
        _ = c.FcPatternGetInteger(pattern, c.FC_INDEX, 0, &index);
        var face: c.FT_Face = undefined;
        if (c.FT_New_Face(self.library, path, index, &face) != 0) return null;
        const sized = if (c.FT_Set_Char_Size(face, 0, self.char_size, self.dpi, self.dpi) == 0)
            true
        else
            // Bitmap-only fonts (color emoji) come in fixed sizes; `rasterize` scales them.
            face.*.num_fixed_sizes > 0 and c.FT_Select_Size(face, face.*.num_fixed_sizes - 1) == 0;
        if (!sized) {
            _ = c.FT_Done_Face(face);
            return null;
        }
        return face;
    }

    fn rasterize(self: *FontAtlas, slot_id: u16, face: c.FT_Face, glyph_index: u32, bold: bool, cells: u8) !types.AtlasGlyph {
        const is_main = slot_id >= natural_size_slots;
        // The main and interface fonts keep their natural size, so its glyphs do not depend on `cells`.
        const span: u64 = if (is_main) 0 else cells;
        const key = (span << 56) | (@as(u64, slot_id) << 34) | (@as(u64, glyph_index) << 1) | @intFromBool(bold);
        if (self.glyphs.get(key)) |glyph| return glyph;
        const flags: i32 = if (is_main) c.FT_LOAD_DEFAULT else c.FT_LOAD_COLOR;
        if (c.FT_Load_Glyph(face, glyph_index, flags) != 0) return error.GlyphLoadFailed;
        if (bold and face.*.glyph.*.format == c.FT_GLYPH_FORMAT_OUTLINE) c.FT_GlyphSlot_Embolden(face.*.glyph);
        if (c.FT_Render_Glyph(face.*.glyph, c.FT_RENDER_MODE_NORMAL) != 0) return error.GlyphRenderFailed;

        const slot = face.*.glyph.*;
        const bitmap = slot.bitmap;
        const src_w: u16 = @intCast(@min(bitmap.width, std.math.maxInt(u16)));
        const src_h: u16 = @intCast(@min(bitmap.rows, std.math.maxInt(u16)));
        var glyph = types.AtlasGlyph{
            .atlas_x = 0,
            .atlas_y = 0,
            .width = 0,
            .height = 0,
            .bearing_x = clampI16(slot.bitmap_left),
            .bearing_y = clampI16(slot.bitmap_top),
            .advance_px = clampU16(@divTrunc(slot.advance.x + 32, 64)),
        };
        if (src_w == 0 or src_h == 0) {
            try self.glyphs.put(key, glyph);
            return glyph;
        }
        switch (bitmap.pixel_mode) {
            c.FT_PIXEL_MODE_GRAY, c.FT_PIXEL_MODE_MONO => {},
            c.FT_PIXEL_MODE_BGRA => glyph.is_color = true,
            else => return error.UnsupportedBitmapMode,
        }
        const source = SourceBitmap{
            .bytes = bitmap.buffer orelse return error.MissingGlyphBitmap,
            .pitch = @intCast(@abs(bitmap.pitch)),
            .bottom_up = bitmap.pitch < 0,
            .height = src_h,
            .mode = bitmap.pixel_mode,
        };

        var width = src_w;
        var height = src_h;
        if (!is_main) {
            const metrics = self.cellMetrics();
            const box_w: u32 = @as(u32, metrics.width_px) * cells;
            const box_h: u32 = metrics.height_px;
            if (glyph.is_color or src_w > box_w or src_h > box_h) {
                // Shrink to the cell box keeping proportions; never enlarge.
                const by_width = @as(u64, box_w) * src_h <= @as(u64, box_h) * src_w;
                const num: u32 = if (by_width) box_w else box_h;
                const den: u32 = if (by_width) src_w else src_h;
                if (num < den) {
                    width = @intCast(@max(1, @as(u32, src_w) * num / den));
                    height = @intCast(@max(1, @as(u32, src_h) * num / den));
                }
                glyph.bearing_x = @intCast(@divTrunc(@as(i32, @intCast(box_w)) - width, 2));
                glyph.bearing_y = clampI16(@as(i32, metrics.ascender_px) - @divTrunc(@as(i32, @intCast(box_h)) - height, 2));
            } else {
                const slack = @divTrunc(@as(i32, @intCast(box_w)) - @as(i32, glyph.advance_px), 2);
                const left = @as(i32, glyph.bearing_x) + @max(0, slack);
                glyph.bearing_x = clampI16(std.math.clamp(left, 0, @as(i32, @intCast(box_w)) - width));
            }
        }

        const rect = try self.allocGlyphRect(width, height);
        for (0..height) |row| {
            const y0 = row * src_h / height;
            const y1 = @max(y0 + 1, (row + 1) * src_h / height);
            for (0..width) |col| {
                const x0 = col * src_w / width;
                const x1 = @max(x0 + 1, (col + 1) * src_w / width);
                const at = ((@as(usize, rect.y) + row) * self.atlas_width + rect.x + col) * bytes_per_pixel;
                self.pixels[at..][0..bytes_per_pixel].* = source.average(x0, x1, y0, y1);
            }
        }
        glyph.atlas_x = rect.x;
        glyph.atlas_y = rect.y;
        glyph.width = width;
        glyph.height = height;
        self.dirty = true;
        try self.glyphs.put(key, glyph);
        return glyph;
    }

    /// Pixel size of an interface font: 15 px next to the default 12 pt terminal text.
    fn uiPixels(font: UiFont, cfg: FontConfig) c_long {
        const terminal_px = @as(c_long, cfg.size_pt) * cfg.dpi;
        return @max(8, @divTrunc(terminal_px * @as(c_long, if (font == .small) 81 else 94) + 3600, 7200));
    }

    fn openUiFace(library: c.FT_Library, terminal_font: [:0]const u8, font: UiFont, cfg: FontConfig) !UiFace {
        var face: c.FT_Face = undefined;
        if (!openSystemSans(library, font == .strong, &face)) {
            if (c.FT_New_Face(library, terminal_font.ptr, 0, &face) != 0) return error.FontFaceLoadFailed;
        }
        errdefer _ = c.FT_Done_Face(face);
        if (c.FT_Set_Char_Size(face, 0, uiPixels(font, cfg) * 64, 72, 72) != 0) return error.FontSizeFailed;
        return .{ .face = face, .hb_font = c.hb_ft_font_create_referenced(face) orelse return error.HarfBuzzFontFailed };
    }

    fn openSystemSans(library: c.FT_Library, strong: bool, face: *c.FT_Face) bool {
        const config = c.FcInitLoadConfigAndFonts() orelse return false;
        defer c.FcConfigDestroy(config);
        for (ui_families) |family| {
            const pattern = c.FcPatternCreate() orelse return false;
            defer c.FcPatternDestroy(pattern);
            _ = c.FcPatternAddString(pattern, c.FC_FAMILY, family.ptr);
            _ = c.FcPatternAddInteger(pattern, c.FC_WEIGHT, if (strong) c.FC_WEIGHT_DEMIBOLD else c.FC_WEIGHT_REGULAR);
            // A named instance of a variable font can be opened by index alone.
            _ = c.FcPatternAddBool(pattern, c.FC_VARIABLE, c.FcFalse);
            _ = c.FcConfigSubstitute(config, pattern, c.FcMatchPattern);
            c.FcDefaultSubstitute(pattern);
            var result: c.FcResult = c.FcResultMatch;
            const matched = c.FcFontMatch(config, pattern, &result) orelse continue;
            defer c.FcPatternDestroy(matched);
            var name: [*c]c.FcChar8 = null;
            var path: [*c]c.FcChar8 = null;
            var index: c_int = 0;
            if (c.FcPatternGetString(matched, c.FC_FAMILY, 0, &name) != c.FcResultMatch) continue;
            if (c.FcPatternGetString(matched, c.FC_FILE, 0, &path) != c.FcResultMatch) continue;
            _ = c.FcPatternGetInteger(matched, c.FC_INDEX, 0, &index);
            const is_last = family.ptr == ui_families[ui_families.len - 1].ptr;
            if (!is_last and !std.ascii.eqlIgnoreCase(std.mem.span(name), family)) continue;
            if (c.FT_New_Face(library, path, index, face) == 0) return true;
        }
        return false;
    }

    fn closeUiFace(ui: UiFace) void {
        c.hb_font_destroy(ui.hb_font);
        _ = c.FT_Done_Face(ui.face);
    }

    pub fn uiLine(self: *const FontAtlas, font: UiFont) UiLine {
        const metrics = self.ui_faces[@intFromEnum(font)].face.*.size.*.metrics;
        return .{ .height = @intCast(@divTrunc(metrics.height + 63, 64)), .ascent = @intCast(@divTrunc(metrics.ascender + 32, 64)) };
    }

    pub fn icon(self: *FontAtlas, kind: icons.Kind, phase: u8, size: u16) !types.AtlasGlyph {
        const id = (@as(u64, size & 0xFFF) << 16) | (@as(u64, phase) << 8) | @intFromEnum(kind);
        const key = (@as(u64, icon_slot) << 34) | (id << 1);
        if (self.glyphs.get(key)) |glyph| return glyph;
        const rect = try self.allocGlyphRect(size, size);
        for (0..size) |row| for (0..size) |col| {
            const at = ((@as(usize, rect.y) + row) * self.atlas_width + rect.x + col) * bytes_per_pixel;
            self.pixels[at..][0..bytes_per_pixel].* = @splat(icons.coverage(kind, phase, size, @intCast(col), @intCast(row)));
        };
        self.dirty = true;
        const glyph = types.AtlasGlyph{ .atlas_x = rect.x, .atlas_y = rect.y, .width = size, .height = size, .bearing_x = 0, .bearing_y = 0, .advance_px = size };
        try self.glyphs.put(key, glyph);
        return glyph;
    }

    /// Lays out `text`, ending it in an ellipsis when it is wider than `max_width`.
    pub fn uiRun(self: *FontAtlas, allocator: std.mem.Allocator, font: UiFont, text: []const u8, max_width: i32) !UiRun {
        var placed: std.ArrayList(PlacedGlyph) = .empty;
        errdefer placed.deinit(allocator);
        const width = try self.appendUi(allocator, font, text, &placed, 0);
        if (width <= max_width) return .{ .glyphs = try placed.toOwnedSlice(allocator), .width = width };

        const full = placed.items.len;
        const dots = try self.appendUi(allocator, font, "…", &placed, 0);
        var keep: usize = 0;
        var end: i32 = 0;
        for (placed.items[0..full]) |item| {
            const right = item.dx + @as(i32, item.glyph.advance_px);
            if (right + dots > max_width) break;
            keep += 1;
            // A space before the ellipsis looks like a missing word.
            if (item.glyph.width > 0) end = right;
        }
        if (dots > max_width) {
            placed.clearRetainingCapacity();
            return .{ .glyphs = try placed.toOwnedSlice(allocator), .width = 0 };
        }
        for (placed.items[full..], keep..) |item, to| {
            placed.items[to] = item;
            placed.items[to].dx += end;
        }
        placed.shrinkRetainingCapacity(keep + placed.items.len - full);
        return .{ .glyphs = try placed.toOwnedSlice(allocator), .width = end + dots };
    }

    fn appendUi(self: *FontAtlas, allocator: std.mem.Allocator, font: UiFont, text: []const u8, out: *std.ArrayList(PlacedGlyph), start: i32) !i32 {
        const ui = self.ui_faces[@intFromEnum(font)];
        const buffer = c.hb_buffer_create() orelse return error.HarfBuzzBufferFailed;
        defer c.hb_buffer_destroy(buffer);
        c.hb_buffer_add_utf8(buffer, text.ptr, @intCast(text.len), 0, @intCast(text.len));
        c.hb_buffer_guess_segment_properties(buffer);
        c.hb_shape(ui.hb_font, buffer, null, 0);
        var count: c_uint = 0;
        const infos = c.hb_buffer_get_glyph_infos(buffer, &count);
        const positions = c.hb_buffer_get_glyph_positions(buffer, &count);
        const slot: u16 = @intCast(ui_slots + @intFromEnum(font));
        var pen: i32 = start * 64;
        for (0..count) |n| {
            if (infos[n].codepoint == 0) {
                // Emoji and scripts this font lacks come from the terminal's fallback fonts.
                const at = infos[n].cluster;
                const len = std.unicode.utf8ByteSequenceLength(text[at]) catch continue;
                if (at + len > text.len) continue;
                const cp = std.unicode.utf8Decode(text[at..][0..len]) catch continue;
                const cells = unicode.charWidth(cp);
                if (cells == 0) continue;
                var glyph = self.getOrRasterizeCell(cp, false, cells) catch |err| switch (err) {
                    error.OutOfMemory, error.AtlasFull => return err,
                    else => continue,
                };
                glyph.advance_px = self.cellMetrics().width_px * @as(u16, cells);
                try out.append(allocator, .{ .glyph = glyph, .dx = @divFloor(pen + 32, 64) });
                pen += @as(i32, glyph.advance_px) * 64;
                continue;
            }
            const glyph = self.rasterize(slot, ui.face, infos[n].codepoint, false, 1) catch |err| switch (err) {
                error.OutOfMemory, error.AtlasFull => return err,
                else => continue,
            };
            try out.append(allocator, .{
                .glyph = glyph,
                .dx = @divFloor(pen + positions[n].x_offset + 32, 64),
                .dy = -@divFloor(positions[n].y_offset + 32, 64),
            });
            pen += positions[n].x_advance;
        }
        return @divFloor(pen + 63, 64);
    }

    fn allocGlyphRect(self: *FontAtlas, width: u16, height: u16) !struct { x: u16, y: u16 } {
        while (true) {
            if (self.packer.allocRect(width, height)) |rect| return .{ .x = rect.x, .y = rect.y };
            if (self.atlas_width >= 4096) return error.AtlasFull;
            const new_width: u16 = @intCast(@min(@as(u32, self.atlas_width) * 2, 4096));
            const new_height: u16 = @intCast(@min(@as(u32, self.atlas_height) * 2, 4096));
            const new_count = try std.math.mul(usize, @as(usize, new_width) * new_height, bytes_per_pixel);
            const new_pixels = try self.allocator.alloc(u8, new_count);
            @memset(new_pixels, 0);
            for (0..self.atlas_height) |row| {
                const row_bytes = @as(usize, self.atlas_width) * bytes_per_pixel;
                const new_start = row * new_width * bytes_per_pixel;
                @memcpy(new_pixels[new_start..][0..row_bytes], self.pixels[row * row_bytes ..][0..row_bytes]);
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
        const start = ((@as(usize, a.atlas_y) + row) * atlas.atlas_width + a.atlas_x) * bytes_per_pixel;
        for (atlas.pixels[start..][0 .. a.width * bytes_per_pixel]) |pixel| coverage = coverage or pixel != 0;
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
    const original = try atlas.allocator.alloc(u8, @as(usize, first.width) * first.height * bytes_per_pixel);
    defer atlas.allocator.free(original);
    for (0..first.height) |row| {
        const row_bytes = @as(usize, first.width) * bytes_per_pixel;
        const start = ((@as(usize, first.atlas_y) + row) * atlas.atlas_width + first.atlas_x) * bytes_per_pixel;
        @memcpy(original[row * row_bytes ..][0..row_bytes], atlas.pixels[start..][0..row_bytes]);
    }
    for (0x21..0x7F) |cp| _ = try atlas.getOrRasterizeCodepoint(@intCast(cp), false);
    try std.testing.expect(atlas.atlas_width > 64);
    try std.testing.expect(atlas.generation > 0);
    const cached = try atlas.getOrRasterizeCodepoint('A', false);
    try std.testing.expectEqual(first, cached);
    var covered = false;
    for (0..first.height) |row| {
        const row_bytes = @as(usize, first.width) * bytes_per_pixel;
        const start = ((@as(usize, first.atlas_y) + row) * atlas.atlas_width + first.atlas_x) * bytes_per_pixel;
        try std.testing.expectEqualSlices(u8, original[row * row_bytes ..][0..row_bytes], atlas.pixels[start..][0..row_bytes]);
        for (atlas.pixels[start..][0..row_bytes]) |pixel| covered = covered or pixel != 0;
    }
    try std.testing.expect(covered);
}

test "fallback glyphs fit their cells and emoji keep color" {
    var atlas = try FontAtlas.init(std.testing.allocator, .{});
    defer atlas.deinit();
    const metrics = atlas.cellMetrics();
    for ([_]u21{ 0x6F22, 0x5B57, 0x1F680, 0x2705 }) |cp| {
        const glyph = try atlas.getOrRasterizeCell(cp, false, 2);
        try std.testing.expectEqual(glyph, try atlas.getOrRasterizeCell(cp, false, 2));
        const known = atlas.fallback.by_codepoint.get(.{ .cp = cp, .emoji = isEmojiBlock(cp) }).?;
        if (known == main_slot) continue; // This machine has no font for it.
        try std.testing.expect(glyph.width > 0 and glyph.bearing_x >= 0);
        try std.testing.expect(@as(i32, glyph.bearing_x) + glyph.width <= 2 * @as(i32, metrics.width_px));
        try std.testing.expect(glyph.height <= metrics.height_px);
        if (!glyph.is_color) continue;
        var colored = false;
        for (0..glyph.height) |row| for (0..glyph.width) |col| {
            const at = ((@as(usize, glyph.atlas_y) + row) * atlas.atlas_width + glyph.atlas_x + col) * bytes_per_pixel;
            const px = atlas.pixels[at..][0..bytes_per_pixel];
            colored = colored or (px[3] > 0 and (px[0] != px[1] or px[1] != px[2]));
        };
        try std.testing.expect(colored);
    }
    // Private use: no font is expected to have it, and the lookup must still end in a glyph.
    _ = try atlas.getOrRasterizeCell(0x10FFFD, false, 1);
}

test "clusters become one color emoji, and accents keep their letter" {
    var atlas = try FontAtlas.init(std.testing.allocator, .{});
    defer atlas.deinit();
    const plain = try atlas.getOrRasterizeCell(0x1F44D, false, 2);
    // Text first, so its cached font cannot leak into the emoji version.
    const heart = try atlas.getOrRasterizeCell(0x2764, false, 1);
    try std.testing.expect(!heart.is_color);
    if (plain.is_color) {
        const samples = [_][]const u21{
            &.{ 0x1F44D, 0x1F3FD },
            &.{ 0x1F468, 0x200D, 0x1F469, 0x200D, 0x1F467 },
            &.{ 0x2764, 0xFE0F },
            &.{ 0x1F1F2, 0x1F1FD },
            &.{ '1', 0xFE0F, 0x20E3 },
        };
        for (samples) |cluster| {
            const placed = try atlas.getOrRasterizeCluster(cluster, false, 2);
            try std.testing.expectEqual(@as(usize, 1), placed.len);
            try std.testing.expect(placed[0].glyph.is_color);
            try std.testing.expect(!std.meta.eql(plain, placed[0].glyph));
        }
        const man = try atlas.getOrRasterizeCell(0x1F468, false, 2);
        const family = (try atlas.getOrRasterizeCluster(samples[1], false, 2))[0].glyph;
        try std.testing.expect(!std.meta.eql(man, family));
    }
    const accented = try atlas.getOrRasterizeCluster(&.{ 'e', 0x301 }, false, 1);
    const letter = try atlas.getOrRasterizeCell('e', false, 1);
    try std.testing.expect(accented.len > 1 or !std.meta.eql(letter, accented[0].glyph));
}

test "interface text is proportional, fits its width and keeps accents" {
    const allocator = std.testing.allocator;
    var atlas = try FontAtlas.init(allocator, .{});
    defer atlas.deinit();
    const narrow = try atlas.uiRun(allocator, .body, "iiii", 500);
    defer narrow.deinit(allocator);
    const wide = try atlas.uiRun(allocator, .body, "MMMM", 500);
    defer wide.deinit(allocator);
    try std.testing.expect(narrow.width < wide.width);

    const text = "Sesión de prueba con un título muy largo 🚀";
    const whole = try atlas.uiRun(allocator, .strong, text, 2000);
    defer whole.deinit(allocator);
    try std.testing.expectEqual(try std.unicode.utf8CountCodepoints(text), whole.glyphs.len);
    for ([_]i32{ 0, 5, 40, 120, whole.width - 1 }) |max| {
        const cut = try atlas.uiRun(allocator, .strong, text, max);
        defer cut.deinit(allocator);
        try std.testing.expect(cut.width <= max);
        try std.testing.expect(cut.glyphs.len <= whole.glyphs.len);
    }
    const spin = try atlas.icon(.spinner, 0, 12);
    try std.testing.expectEqual(spin, try atlas.icon(.spinner, 0, 12));
    try std.testing.expect(!std.meta.eql(spin, try atlas.icon(.spinner, 3, 12)));
}
