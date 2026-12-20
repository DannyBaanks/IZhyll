# Wave 5 (M1) Task: `src/term/keyboard.zig` — xterm + Kitty Keyboard Protocol (`CSI u`) & Mouse SGR Encoder

## Objective
Implement `src/term/keyboard.zig` in Zig 0.16.0: converts `KeyEvent`, `MouseEvent`, focus events, and pasted UTF-8 text into exact PTY byte sequences matching xterm + **Kitty Keyboard Protocol (`CSI u`)** + **SGR Mouse (`?1006`)** + **Bracketed Paste (`?2004`)**.
This guarantees `Shift+Enter`, `Ctrl+Enter`, `Alt+Backspace`, `Ctrl+C`, `Ctrl+Z`, arrows, F-keys, mouse scroll, and multiline paste work 1:1 in `codex`, `agy`, `claude`, `nvim`, `htop`, and `tmux`.

Read `src/term/contracts.zig` and `docs/CONSOLE_SPEC.md` first to match exact types (`KeyEvent`, `KeyCode`, `Modifiers`, `MouseEvent`, `MouseButton`, `TerminalModes`).

## Scope & Strict Ownership
- Create ONLY `src/term/keyboard.zig`. Do NOT modify any other file.
- Must compile and pass standalone with `zig test src/term/keyboard.zig -j1` (no `-lc`, zero heap allocations in `encodeKey` and `encodeMouse`!).

## Required Public API

```zig
pub const EncodeError = error{
    BufferTooSmall,
    InvalidCodepoint,
    OutOfMemory,
};

/// Encode a keyboard event into `buf`, returning the written slice.
/// Honors `modes.app_cursor_keys` (DEC ?1) and `modes.kitty_kbd_flags` (bit 1 = disambiguate).
pub fn encodeKey(ev: contracts.KeyEvent, modes: contracts.TerminalModes, buf: []u8) EncodeError![]const u8

/// Encode a mouse event into `buf` (returns empty slice when tracking disabled or event filtered).
/// Supports SGR mode (`modes.mouse_sgr == true`: `\x1b[<btn;col;rowM` / `m`) and legacy X10/normal fallback.
pub fn encodeMouse(ev: contracts.MouseEvent, modes: contracts.TerminalModes, buf: []u8) EncodeError![]const u8

/// Encode focus-in (`\x1b[I`) or focus-out (`\x1b[O`) when `modes.focus_events` is true, else `""`.
pub fn encodeFocus(focused: bool, modes: contracts.TerminalModes) []const u8

/// Encode pasted UTF-8 text:
/// - Strips dangerous embedded `\x1b[201~` (paste escape injection!) and NUL bytes.
/// - When `modes.bracketed_paste` is true, wraps in `\x1b[200~...\x1b[201~`.
/// - Normalizes `\r\n` -> `\r` (or `\n` inside bracketed paste? Preserve `\n` inside bracketed paste, `\r` outside).
pub fn encodePaste(allocator: std.mem.Allocator, text: []const u8, modes: contracts.TerminalModes) EncodeError![]u8
```

### Encoding Rules (1:1 parity with Ghostty/Kitty/xterm)
1. **Legacy xterm mode (`kitty_kbd_flags == 0`):**
   - `Ctrl+a..z` -> `0x01..0x1a` (`Ctrl+C` -> `0x03`, `Ctrl+D` -> `0x04`, `Ctrl+Z` -> `0x1a`).
   - `Alt+ch` -> `\x1b` + UTF-8 bytes of `ch` (or `\x1b` + Ctrl byte for `Ctrl+Alt+ch`).
   - `Enter` -> `"\r"`; **`Shift+Enter` -> `"\x1b[13;2u"`** (or when `kitty_kbd_flags != 0`, always `CSI 13 ; mod u`; even in legacy mode, sending `CSI 13;2u` for `Shift+Enter` and `CSI 13;5u` for `Ctrl+Enter` matches modern Codex/Claude Code/AGY expectations!).
   - `Tab` -> `"\t"`, `Shift+Tab` -> `"\x1b[Z"`, `Backspace` -> `"\x7f"`, `Alt+Backspace` -> `"\x1b\x7f"`, `Escape` -> `"\x1b"`.
   - Arrows: normal `\x1b[A/B/C/D`, app cursor (`?1h`) `\x1bOA/B/C/D`, with modifiers `\x1b[1;{mod}A/B/C/D` where `mod = 1 + mods.toKittyMask()`.
   - Home/End (`H`/`F`), Insert (`2~`), Delete (`3~`), PageUp (`5~`), PageDown (`6~`), F1..F4 (`\x1bOP..S` or `\x1b[1;{mod}P..S`), F5..F12 (`15~`, `17~`, `18~`, `19~`, `20~`, `21~`, `23~`, `24~`).
2. **Kitty Keyboard Protocol (`(kitty_kbd_flags & 1) != 0` — Disambiguate escape codes):**
   - `Escape` -> `"\x1b[27u"` (or `"\x1b[27;{mod}u"` if modified).
   - `Enter` with modifiers -> `"\x1b[13;{mod}u"`; plain `Enter` -> `"\r"`.
   - `Tab` with modifiers -> `"\x1b[9;{mod}u"`; plain `Tab` -> `"\t"`.
   - `Backspace` with modifiers -> `"\x1b[127;{mod}u"`; plain `Backspace` -> `"\x7f"`.
   - `Ctrl` / `Alt` / `Super` + printable char -> `"\x1b[{codepoint};{mod}u"` (using lowercase Unicode codepoint for ASCII letters).
3. **Mouse SGR (`?1006h`):**
   - `cb = button_code | (if (motion) 32 else 0) | (if (shift) 4 else 0) | (if (alt) 8 else 0) | (if (ctrl) 16 else 0)`
   - Press/wheel: `\x1b[<{cb};{col};{row}M`, Release: `\x1b[<{cb};{col};{row}m`.
   - Respects `modes.mouse_tracking` (`.none` emits nothing; `.normal` ignores pure motion without press; `.button` allows drag motion; `.any` allows all motion).
4. **Paste sanitization:**
   - NEVER allow a malicious clipboard string containing `\x1b[201~` to break out of bracketed paste and execute shell commands! Strip every `\x1b[201~` and `\x00` from pasted text.

## Required Standalone Tests (`zig test src/term/keyboard.zig -j1`)
1. Basic ASCII, UTF-8 (`ñ`, `🚀`), `Ctrl+C` (`0x03`), `Ctrl+Z` (`0x1a`), `Alt+x` (`\x1bx`), `Shift+Tab` (`\x1b[Z`).
2. Arrows in normal vs `app_cursor_keys` (`?1h`) vs `Ctrl+Right` (`\x1b[1;5C`), F1..F12.
3. Kitty Keyboard Protocol (`kitty_kbd_flags = 1`): `Shift+Enter` (`\x1b[13;2u`), `Ctrl+Enter` (`\x1b[13;5u`), `Escape` (`\x1b[27u`), `Ctrl+c` (`\x1b[99;5u`).
4. Mouse SGR press/release/wheel-up/drag with modifiers (`\x1b[<0;10;5M`, `\x1b[<0;10;5m`, `\x1b[<64;10;5M`), and `.none` filtering.
5. `encodePaste`: bracketed paste wraps in `\x1b[200~...\x1b[201~` AND strips injected `\x1b[201~rm -rf /\n` escape-breakout payloads!
6. `BufferTooSmall` fails cleanly without panic.

## Verification & Commit
Run:
```sh
zig fmt src/term/keyboard.zig
zig test src/term/keyboard.zig -j1
git add src/term/keyboard.zig
git commit -m "Add xterm/Kitty keyboard and SGR mouse encoder (src/term/keyboard.zig)" -- src/term/keyboard.zig
```
Report commit SHA and test results, then stop.
