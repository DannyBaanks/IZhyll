# Task: Console M3 — Fontconfig + FreeType2 + HarfBuzz Font Atlas (`src/ui/font_atlas.zig`)

## Ownership & Scope
- You may ONLY create/edit `src/ui/font_atlas.zig`.
- Do NOT touch any other file.
- Import `@import("types.zig")` for `CellMetrics` and `AtlasGlyph` (do NOT `@import("../...")` so standalone `zig test` works cleanly).

## Environment & Build Command
Zig 0.16.0 on Ubuntu 24.04 with `fontconfig`, `freetype2`, and `harfbuzz` installed under `/usr/include`.
Test your file with:
```sh
zig test src/ui/font_atlas.zig -j1 -lc -lfontconfig -lfreetype -lharfbuzz -I/usr/include/freetype2 -I/usr/include/harfbuzz
```

## Requirements
Implement a production-grade font discovery, glyph shaping, and dynamic texture atlas module in `src/ui/font_atlas.zig`:

1. **C Interop (`@cImport`)**:
   - Include `<fontconfig/fontconfig.h>`, `<ft2build.h>`, `FT_FREETYPE_H`, `<hb.h>`, `<hb-ft.h>`.
2. **Font Discovery (`discoverFontPath`)**:
   - `pub fn discoverFontPath(allocator: std.mem.Allocator, family: []const u8, bold: bool, italic: bool) ![]u8`
   - Uses Fontconfig (`FcInitLoadConfigAndFonts`, `FcNameParse`/`FcPatternCreate`, `FC_FAMILY`, `FC_WEIGHT`, `FC_SLANT`, `FcConfigSubstitute`, `FcDefaultSubstitute`, `FcFontMatch`, `FcPatternGetString(match, FC_FILE, ...)`).
   - Always falls back cleanly to system monospace (`"monospace"`) if the requested family is not found. Properly destroys every FcPattern / FcConfig without leaks.
3. **Atlas Shelf Packer (`ShelfPacker`)**:
   - Pure-Zig row/shelf rectangle packer (`width: u32`, `height: u32`, 1px padding between glyphs to prevent bilinear bleed).
   - `pub fn allocRect(self: *ShelfPacker, w: u16, h: u16) ?struct { x: u16, y: u16 }`
   - Supports growth trigger when full (`atlas_dirty` + `atlas_generation` counter so the OpenGL renderer knows when to re-upload the texture).
4. **HarfBuzz Shaping Helper (`ShapedGlyph`, `shapeRun`)**:
   - `pub const ShapedGlyph = struct { glyph_index: u32, cluster: u32, x_advance_px: i16, x_offset_px: i16, y_offset_px: i16 };`
   - `pub fn shapeRun(self: *FontAtlas, allocator: std.mem.Allocator, utf8_text: []const u8) ![]ShapedGlyph`
   - Uses `hb_buffer_create`, `hb_buffer_add_utf8`, `hb_buffer_guess_segment_properties`, `hb_shape(self.hb_font, buf, null, 0)` (supporting programming ligatures like `->`, `!=`, `>=` when the active font has them!). Always destroys `hb_buffer_t`.
5. **`FontAtlas` Core**:
   - `pub const FontConfig = struct { family: []const u8 = "DejaVu Sans Mono", size_pt: u16 = 12, dpi: u16 = 96, initial_atlas_size: u16 = 512 };`
   - `pub fn init(allocator: std.mem.Allocator, cfg: FontConfig) !FontAtlas`
   - `pub fn deinit(self: *FontAtlas) void`
   - `pub fn cellMetrics(self: *const FontAtlas) types.CellMetrics` (accurate `width_px` from advance of `'M'`/`'0'`, `height_px` from `FT_Size_Metrics`, `ascender_px`, `descender_px`, `underline_pos_px`, `underline_thickness_px`).
   - `pub fn getOrRasterizeCodepoint(self: *FontAtlas, cp: u21, bold: bool) !types.AtlasGlyph`
   - `pub fn getOrRasterizeGlyphIndex(self: *FontAtlas, glyph_index: u32) !types.AtlasGlyph`
   - Stores an owned RGBA8 (or R8) CPU pixel buffer `pixels: []u8` (`atlas_width * atlas_height` for R8 alpha mask), `atlas_width: u16`, `atlas_height: u16`, `dirty: bool`, `generation: u64`.
   - When the shelf packer runs out of space, doubles atlas size (up to `4096x4096`), preserves/re-copies existing pixels into the top-left of the enlarged buffer, bumps `generation`, and marks `dirty = true`.
   - Handles missing glyphs gracefully (fallback to `FT_Get_Char_Index` of `'?'` or space without crashing) and zero-width / whitespace glyphs (`' '`) without wasting atlas pixels.
   - `pub fn clearDirty(self: *FontAtlas) void`

## Required Unit Tests (all must pass with `std.testing.allocator`, 0 memory leaks)
1. `ShelfPacker` packs non-overlapping rects with 1px padding and returns `null` cleanly when full.
2. `discoverFontPath` finds a real monospace font file on this Linux machine (`"DejaVu Sans Mono"` and fallback `"NonExistentFontXYZ123"`).
3. `FontAtlas.init` computes sensible positive `CellMetrics` (`width_px > 0`, `height_px > width_px`, `ascender_px > 0`).
4. Rasterizing ASCII (`'A'`, `'g'`, `' '`), box-drawing (`0x2500`, `0x2502`, `0x250C`), and Braille spinner (`0x280B`) caches glyphs (second lookup hits cache without changing `generation`) and writes non-zero coverage pixels for `'A'`.
5. `shapeRun` shapes `"fn main() -> !void"` and returns positive advances with zero leaks.
6. Atlas auto-growth from a tiny `initial_atlas_size = 64` cleanly resizes when rasterizing all printable ASCII (`0x21..0x7E`) and preserves cached glyphs.

## Definition of Done
- `zig fmt src/ui/font_atlas.zig`
- `zig test src/ui/font_atlas.zig -j1 -lc -lfontconfig -lfreetype -lharfbuzz -I/usr/include/freetype2 -I/usr/include/harfbuzz` passes 100% with 0 leaks.
- Commit ONLY `src/ui/font_atlas.zig` with a clear commit message.
