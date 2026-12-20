# Task: Console M3 — SDL2 Linux Window, Input, Clipboard, OSC 52, Drag-Drop & URL Click (`src/ui/window.zig`)

## Ownership & Scope
- You may ONLY create/edit `src/ui/window.zig`.
- Do NOT touch any other file.
- Import `@import("types.zig")` for `Modifiers`, `KeyCode`, `KeyInput`, `MouseButton`, `MouseInput`, `WindowEvent` (do NOT `@import("../...")` so standalone `zig test` works cleanly).

## Environment & Build Command
Zig 0.16.0 on Ubuntu 24.04 with SDL2 (`2.30.0`) installed under `/usr/include/SDL2`.
Test your file with:
```sh
zig test src/ui/window.zig -j1 -lc -lSDL2 -I/usr/include/SDL2
```
Note: Unit tests MUST run headlessly (without requiring an active X11/Wayland display unless `DISPLAY` is set, and never failing if headless!).

## Requirements
Implement the native Linux window, event translation, clipboard, drag-and-drop quoting, and URL detection module in `src/ui/window.zig`:

1. **SDL2 C Interop (`@cImport`)**:
   - Include `<SDL2/SDL.h>`.
2. **Window Lifecycle (`Window`, `WindowConfig`)**:
   - `pub const WindowConfig = struct { title: [:0]const u8 = "IZhyll Console", width: u32 = 1280, height: u32 = 760, vsync: bool = true };`
   - `pub fn init(cfg: WindowConfig) !Window`:
     - Calls `SDL_Init(SDL_INIT_VIDEO | SDL_INIT_EVENTS)`.
     - Requests OpenGL 3.3 Core (`SDL_GL_CONTEXT_MAJOR_VERSION=3`, `SDL_GL_CONTEXT_MINOR_VERSION=3`, `SDL_GL_CONTEXT_PROFILE_MASK=SDL_GL_CONTEXT_PROFILE_CORE`, `SDL_GL_DOUBLEBUFFER=1`).
     - Creates resizable HiDPI window (`SDL_WINDOW_OPENGL | SDL_WINDOW_RESIZABLE | SDL_WINDOW_ALLOW_HIGHDPI`).
     - Creates GL context, sets `SDL_GL_SetSwapInterval(1)` if `cfg.vsync` (best-effort), enables `SDL_StartTextInput()` and `SDL_EventState(SDL_DROPFILE, SDL_ENABLE)`.
   - `pub fn deinit(self: *Window) void`
   - `pub fn glGetProcAddress(name: [*:0]const u8) callconv(.c) ?*const anyopaque` (direct wrapper around `SDL_GL_GetProcAddress`, directly passable as `LoaderFn` to `gl_renderer.zig`!).
   - `pub fn drawableSize(self: *const Window) struct { width_px: u32, height_px: u32, dpi_scale: f32 }`
   - `pub fn setTitle(self: *Window, title: [:0]const u8) void`
   - `pub fn swapBuffers(self: *Window) void`
   - `pub fn pollEvent(self: *Window, allocator: std.mem.Allocator) !?OwnedWindowEvent` (translates SDL2 events into `types.WindowEvent`, owning any dynamic `text_input` / `file_drop` slice with `OwnedWindowEvent.deinit(allocator)` so callers never leak SDL strings!).
   - `pub fn getClipboardText(allocator: std.mem.Allocator) !?[]u8` (`SDL_GetClipboardText` + `SDL_free`)
   - `pub fn setClipboardText(allocator: std.mem.Allocator, text: []const u8) !void` (`SDL_SetClipboardText`)
   - `pub fn getPrimarySelectionText(allocator: std.mem.Allocator) !?[]u8` (`SDL_GetPrimarySelectionText` + `SDL_free` — critical on Linux!)
   - `pub fn setPrimarySelectionText(allocator: std.mem.Allocator, text: []const u8) !void` (`SDL_SetPrimarySelectionText`)
3. **Pure-Zig Input Translation & Terminal UX Helpers (100% Headless Testable)**:
   - `pub fn translateSdlModifiers(sdl_mod: u16) types.Modifiers`
   - `pub fn translateSdlKeysym(sym: i32, sdl_mod: u16, repeat: bool) ?types.KeyInput`:
     - Maps Enter, Tab, Backspace, Escape, Arrow keys, Home/End/Insert/Delete/PageUp/PageDown, F1..F12, and printable ASCII/Ctrl+letter (`Ctrl+C`, `Ctrl+D`, `Ctrl+Shift+P`, `Shift+Enter`, etc.) accurately into `types.KeyInput`.
     - Ignores pure modifier presses (`LSHIFT`, `RCTRL`, etc.) by returning `null`.
   - `pub fn shellQuotePath(allocator: std.mem.Allocator, path: []const u8) ![]u8`:
     - Safely quotes a dropped file path for pasting into a shell (single-quoted with `'\"'\"'` escaping when containing spaces/shell metacharacters, e.g. `/home/user/ISyCo Git/a'b.txt` → `'/home/user/ISyCo Git/a'\''b.txt'`, plain safe paths unchanged or cleanly single-quoted). NEVER emits raw unquoted spaces or control characters (strips/replaces `\n`, `\r`, `\x1b`).
   - `pub fn decodeOsc52Payload(allocator: std.mem.Allocator, base64_data: []const u8) !?[]u8`:
     - Decodes OSC 52 base64 clipboard payloads cleanly with a hard 1 MiB safety limit (returns `null` for query `"?"`, returns error on invalid base64 or oversized payload).
   - `pub const UrlSpan = struct { start: usize, end: usize };`
   - `pub fn detectUrlAtColumn(line: []const u8, byte_col: usize) ?UrlSpan`:
     - Detects `http://`, `https://`, or `file://` URLs spanning `byte_col` in a terminal line, trimming trailing sentence punctuation (`.`, `,`, `;`, `)`, `]`, `>`, `'`, `"` while balancing parentheses like Wikipedia URLs).
   - `pub fn openUrlExternal(allocator: std.mem.Allocator, url: []const u8) !void`:
     - Validates URL starts strictly with `http://`, `https://`, or `file://` and contains no NUL/control bytes, then spawns `/usr/bin/xdg-open` detached (via `std.os.linux.fork`/`execve`, never invoking `/bin/sh`!).

## Required Unit Tests (all must pass headlessly with `std.testing.allocator`, 0 leaks)
1. `translateSdlKeysym` maps `Shift+Enter`, `Ctrl+C`, `Ctrl+Shift+P`, `F5`, arrows, Backspace, and ignores bare modifier keys.
2. `shellQuotePath` safely quotes paths with spaces (`ISyCo Git`), single quotes (`it's.txt`), dollar signs (`$HOME`), and strips escape/newline control characters.
3. `decodeOsc52Payload` decodes valid UTF-8 base64, returns `null` for `"?"`, and rejects malformed or oversized payloads.
4. `detectUrlAtColumn` finds URLs at cursor column, trims trailing punctuation (`See (https://example.com/a(b)).`), and returns `null` outside URLs.
5. `openUrlExternal` rejects non-http/https/file schemes (e.g. `javascript:alert(1)`, `cmd://evil`, control chars) without spawning anything.

## Definition of Done
- `zig fmt src/ui/window.zig`
- `zig test src/ui/window.zig -j1 -lc -lSDL2 -I/usr/include/SDL2` passes 100% with 0 leaks.
- Commit ONLY `src/ui/window.zig` with a clear commit message.
