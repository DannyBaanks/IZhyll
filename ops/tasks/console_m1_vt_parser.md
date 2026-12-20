# Wave 5 (M1) Task: `src/term/vt_parser.zig` — Paul Williams VT500/xterm/DEC-2026/OSC Parser

## Objective
Implement `src/term/vt_parser.zig` in Zig 0.16.0: a zero-allocation streaming byte-by-byte VT500/xterm parser + SGR style decoder for IZhyll Console.
Read `src/term/contracts.zig` and `docs/CONSOLE_SPEC.md` first to match exact types (`Color`, `Style`, `StyleFlags`, `UnderlineStyle`, `CsiSequence`, `OscEvent`, `VtAction`, `max_csi_params`, `max_osc_bytes`).

## Scope & Strict Ownership
- Create ONLY `src/term/vt_parser.zig`. Do NOT modify any other file.
- Must compile and pass standalone with `zig test src/term/vt_parser.zig -j1` (no `-lc`, zero heap allocations in `feed`!).

## Required Public API

```zig
pub const Parser = struct {
    // Internal state machine (Paul Williams VT500 states + UTF-8 incremental decoder
    // + fixed buffers for CSI params/raw SGR and OSC payloads up to max_osc_bytes).
    pub fn init() Parser
    /// Feed arbitrary chunk of bytes (may split UTF-8 or escape sequences across calls!).
    /// Calls `handler.onAction(action: contracts.VtAction) void` for every decoded event.
    pub fn feed(self: *Parser, bytes: []const u8, handler: anytype) void
    pub fn reset(self: *Parser) void
};

/// Apply an SGR parameter payload (e.g. "1;38;2;255;128;0;4:3;58:2::0;255;128")
/// onto `style`, supporting BOTH semicolon (`38;2;r;g;b`, `38;5;n`) and colon
/// subparameter (`38:2::r:g:b`, `38:2:r:g:b`, `4:3`, `58:2::r:g:b`) forms!
pub fn applySgr(style: *contracts.Style, raw_params: []const u8) void
```

### Protocol Requirements (1:1 for `codex`, `agy`, `claude`, `nvim`, `htop`, `tmux`)
1. **Streaming UTF-8:** Incrementally decodes 1..4-byte UTF-8 sequences split across `feed()` calls; invalid/overlong/surrogate bytes emit U+FFFD replacement without hanging or panicking.
2. **C0 controls:** `0x00..0x1f` (BEL `0x07`, BS `0x08`, HT `0x09`, LF `0x0a`, VT `0x0b`, FF `0x0c`, CR `0x0d`, CAN `0x18`, SUB `0x1a`) execute immediately even mid-CSI (CAN/SUB abort the escape sequence per VT500!).
3. **CSI sequences (`ESC [`):**
   - Captures private prefix byte (`?`, `>`, `<`, `=`) in `CsiSequence.private_prefix`, intermediate byte (` `, `!`, `"`, `$`, etc.) in `CsiSequence.intermediate`, up to 16 `u16` parameters (clamping overflow cleanly to `65535`, never wrapping/panicking!).
   - When `final == 'm'` and `private_prefix == 0` and `intermediate == 0`: emits `.sgr_raw` with the exact raw parameter slice so colon subparams (`4:3`, `38:2::r:g:b`) are preserved losslessly!
   - All other CSI sequences (cursor motion `A/B/C/D/H/f`, erase `J/K`, scroll `S/T`, `DECSTBM r`, DEC private modes `?1049h`, `?2004h`, `?2026h`, `?1006h`, Kitty keyboard `>1u` / `<u`, cursor style ` q`) emit `.csi_dispatch`.
4. **OSC sequences (`ESC ] ... BEL` or `ESC ] ... ESC \`):**
   - Parses numeric OSC code and payload safely (truncating/ignoring cleanly beyond `max_osc_bytes`, never OOM or buffer overflow!).
   - Decodes:
     - `0` / `2` -> `.set_title`
     - `7` -> `.set_cwd`
     - `8;params;uri` -> `.hyperlink` (extracting optional `id=...` from params and `uri`)
     - `9;body` and `777;notify;title;body` -> `.notify`
     - `52;<sel>;<b64>` -> `.clipboard_set`
     - Everything else -> `.unknown`
5. **ESC sequences:** `ESC 7` / `ESC 8` (save/restore cursor), `ESC M` (reverse index), `ESC D` (index), `ESC E` (next line), `ESC c` (RIS), `ESC ( B` (charset) -> `.esc_dispatch`.
6. **DCS / APC / PM / SOS (`ESC P`, `ESC _`, `ESC ^`, `ESC X`):** Safely consumed until ST (`ESC \`) without leaking bytes as printable text!

## Required Standalone Tests (`zig test src/term/vt_parser.zig -j1`)
1. Printable ASCII + multi-byte UTF-8 (emoji, CJK, box-drawing) split **1 byte at a time** across `feed()` calls.
2. Malformed UTF-8 + truncated escapes + CAN/SUB mid-CSI abort cleanly without panic.
3. DEC private modes (`\x1b[?2026h`, `\x1b[?2026l`, `\x1b[?1049h`, `\x1b[?2004h`, `\x1b[?1006h`) and Kitty keyboard (`\x1b[>1u`, `\x1b[<u`).
4. `applySgr`: reset `0`, bold/italic/strikethrough, 16-color, 256-color `38;5;208`, 24-bit TrueColor semicolon `38;2;34;227;164` AND colon `38:2::34:227:164`, curly underline `4:3` + underline color `58;2;255;92;114`.
5. OSC 0/2 title (BEL & ST terminators), OSC 7 CWD, OSC 8 hyperlink with `id=abc`, OSC 9 & OSC 777 notification, OSC 52 clipboard.
6. DCS/APC payload ignored cleanly until ST, followed by normal printable text.
7. Deterministic fuzz test inside Zig test: feed 4096 pseudo-random bytes (including `0x1b`, `[`, `]`, `?`, `;`, `:`, `0xff`) and assert 0 panics and clean recovery.

## Verification & Commit
Run:
```sh
zig fmt src/term/vt_parser.zig
zig test src/term/vt_parser.zig -j1
git add src/term/vt_parser.zig
git commit -m "Add VT500/xterm/DEC-2026/OSC streaming parser (src/term/vt_parser.zig)" -- src/term/vt_parser.zig
```
Report commit SHA and test results, then stop.
