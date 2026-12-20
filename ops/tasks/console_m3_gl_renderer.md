# Task: Console M3 — Instanced OpenGL 3.3 Core Renderer (`src/ui/gl_renderer.zig`)

## Ownership & Scope
- You may ONLY create/edit `src/ui/gl_renderer.zig`.
- Do NOT touch any other file.
- Import `@import("types.zig")` for `Rgba`, `RectPx`, `CellMetrics`, `AtlasGlyph`, `SolidQuad`, `GlyphQuad`, `CursorShape`, `UnderlineKind`, `ThemeColors` (do NOT `@import("../...")` so standalone `zig test` works cleanly).

## Environment & Build Command
Zig 0.16.0 on Ubuntu 24.04. Must compile and pass unit tests headlessly with NO OpenGL context required:
```sh
zig test src/ui/gl_renderer.zig -j1
```
(OpenGL function pointers are loaded dynamically via a `LoaderFn` callback so `gl_renderer.zig` does NOT even require linking `-lGL` at test time!)

## Requirements
Implement a crisp, 120-FPS-capable instanced OpenGL 3.3 Core terminal renderer in `src/ui/gl_renderer.zig`:

1. **Dynamic OpenGL 3.3 Core Function Table (`GlApi`)**:
   - `pub const LoaderFn = *const fn ([*:0]const u8) callconv(.c) ?*const anyopaque;`
   - Loads required GL 3.3 Core entry points (`glViewport`, `glClearColor`, `glClear`, `glEnable`, `glBlendFunc`, `glCreateShader`, `glShaderSource`, `glCompileShader`, `glGetShaderiv`, `glGetShaderInfoLog`, `glCreateProgram`, `glAttachShader`, `glLinkProgram`, `glGetProgramiv`, `glGetProgramInfoLog`, `glDeleteShader`, `glDeleteProgram`, `glUseProgram`, `glGetUniformLocation`, `glUniform2f`, `glUniform1i`, `glGenVertexArrays`, `glDeleteVertexArrays`, `glBindVertexArray`, `glGenBuffers`, `glDeleteBuffers`, `glBindBuffer`, `glBufferData`, `glEnableVertexAttribArray`, `glVertexAttribPointer`, `glVertexAttribDivisor`, `glDrawArraysInstanced`, `glGenTextures`, `glDeleteTextures`, `glBindTexture`, `glActiveTexture`, `glTexParameteri`, `glPixelStorei`, `glTexImage2D`, `glGetError`).
   - Returns clean `error.MissingGlSymbol` if any required function pointer is `null`.
2. **Embedded GLSL 330 Core Shaders** (validated `pub const` strings):
   - Solid quad instanced vertex + fragment shader (transforms pixel coords `(x, y, w, h)` to NDC using `u_viewport` uniform, outputs `v_color`).
   - Glyph quad instanced vertex + fragment shader (samples `u_atlas` R8 alpha texture with `tex.r * v_color.a`, or full RGBA when `v_kind > 0.5`, with premultiplied/standard alpha blending so antialiased glyphs look razor sharp on dark backgrounds).
   - Both shaders use `gl_VertexID` (4-vertex triangle strip or 6-vertex two-triangle quad) + instanced attributes matching `types.SolidQuad` and `types.GlyphQuad` byte offsets exactly!
3. **Pure-Zig CPU Frame Batcher (`RenderBatch`) — 100% Headless Testable**:
   - `pub const RenderBatch = struct { solids: std.ArrayList(types.SolidQuad), glyphs: std.ArrayList(types.GlyphQuad), ... };`
   - `init`, `deinit`, `clear` (retaining capacity so steady-state frames do ZERO heap allocations!)
   - `pushSolid(allocator, rect: types.RectPx, color: types.Rgba) !void`
   - `pushGlyph(allocator, cell_x: i32, cell_y: i32, metrics: types.CellMetrics, glyph: types.AtlasGlyph, atlas_w: u16, atlas_h: u16, fg: types.Rgba) !void`
     - Computes exact pixel destination from `cell_x + glyph.bearing_x`, `cell_y + metrics.ascender_px - glyph.bearing_y`, and normalized UV coordinates `(u0, v0, u1, v1)`. Skips zero-area glyphs cleanly.
   - `pushCursor(allocator, cell_x: i32, cell_y: i32, metrics: types.CellMetrics, shape: types.CursorShape, color: types.Rgba) !void`
     - `.block` → full cell rect, `.underline` → 2px bar at cell bottom, `.bar` → 2px vertical bar at cell left.
   - `pushUnderline(allocator, cell_x: i32, cell_y: i32, cell_span: u16, metrics: types.CellMetrics, kind: types.UnderlineKind, color: types.Rgba) !void`
     - Supports `.single`, `.double`, `.dotted`, `.dashed`, `.curly` (approximated as crisp segmented wave quads with zero extra shaders) and `.none` (no-op).
   - `pushStrikethrough(allocator, cell_x: i32, cell_y: i32, cell_span: u16, metrics: types.CellMetrics, color: types.Rgba) !void`
   - `pushSplitBorder(allocator, pane_rect: types.RectPx, thickness: i32, color: types.Rgba) !void`
     - Emits 4 edge quads around `pane_rect` for crisp focused/unfocused split framing.
   - `pushBoxDrawing(allocator, cp: u21, cell_x: i32, cell_y: i32, metrics: types.CellMetrics, fg: types.Rgba) !bool`
     - **Gapless pixel-exact procedural geometry** for common TUI box-drawing characters (`─` U+2500, `│` U+2502, `┌` U+250C, `┐` U+2510, `└` U+2514, `┘` U+2518, `├` U+251C, `┤` U+2524, `┬` U+252C, `┴` U+2534, `┼` U+253C, rounded `╭╮╯╰` U+256D..U+2570, heavy `━┃` U+2501/2503, and block elements `█` U+2588, `▀` U+2580, `▄` U+2584, `▌` U+258C, `▐` U+2590)! Returns `true` if rendered procedurally (so the caller skips the font glyph and avoids subpixel seams in `codex`/`agy`/`claude`/`htop`/`tmux`), `false` otherwise!
4. **Live OpenGL Renderer (`GlRenderer`)**:
   - `pub fn init(loader: LoaderFn) !GlRenderer` — loads `GlApi`, compiles + links both shader programs, creates VAOs/VBOs and atlas texture handle.
   - `pub fn deinit(self: *GlRenderer) void`
   - `pub fn uploadAtlasR8(self: *GlRenderer, width: u16, height: u16, pixels: []const u8) void` — sets `GL_UNPACK_ALIGNMENT=1` and uploads `GL_R8`/`GL_RED`.
   - `pub fn render(self: *GlRenderer, viewport_w: u32, viewport_h: u32, clear_color: types.Rgba, batch: *const RenderBatch) void` — clears viewport, draws instanced `solids`, then binds atlas and draws instanced `glyphs` with `GL_SRC_ALPHA, GL_ONE_MINUS_SRC_ALPHA`.

## Required Unit Tests (all must pass headlessly with `std.testing.allocator`, 0 leaks)
1. `GlApi.load` returns `error.MissingGlSymbol` cleanly when a dummy loader returns `null`.
2. Embedded GLSL shaders start with `#version 330 core` and declare expected uniforms (`u_viewport`, `u_atlas`).
3. `RenderBatch` `pushSolid`, `pushGlyph` (verifying exact UV normalization and baseline bearing math, skipping empty glyphs), `pushCursor` (`.block`, `.underline`, `.bar`), `pushUnderline` (`.single`, `.double`, `.curly`, `.none`), and `pushSplitBorder` produce exact quad counts and coordinates.
4. `pushBoxDrawing` emits seamless pixel-aligned geometry for `─`, `│`, `┌`, `┼`, `█`, `▀`, `▄` and returns `false` for ordinary ASCII `'A'`.
5. `RenderBatch.clear` retains capacity so repeated frames reuse memory with zero leaks.

## Definition of Done
- `zig fmt src/ui/gl_renderer.zig`
- `zig test src/ui/gl_renderer.zig -j1` passes 100% with 0 leaks.
- Commit ONLY `src/ui/gl_renderer.zig` with a clear commit message.
