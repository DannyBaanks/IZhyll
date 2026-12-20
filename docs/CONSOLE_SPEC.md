# IZhyll Console Specification (M0 Baseline)

**Goal:** Native Linux 1:1 terminal emulator (`izhyll-console`) in Zig 0.16 built on top of `IZhyll` (`Landlock ABI 3+`, provenance policy, bounded safe-trash, SHA-256 receipts, native `df` dataflow) with a customizable, zero-top-tabs UI designed for running `codex`, `agy`, `claude`, `nvim`, `htop`, and `tmux` side-by-side.

## 1. Graphics & Platform Stack
- **Windowing / Input / Clipboard:** SDL2 (`2.30+`) over X11 and Wayland (no `libvte`, no GNOME top-tab notebook chrome).
- **Rendering:** OpenGL 3.3 Core / 4.5 instanced cell & glyph shaders, frame-paced to DEC private mode `?2026` (Synchronized Output) for zero tearing in LLM TUIs.
- **Typography:** Fontconfig + FreeType2 + HarfBuzz (monospace primary font, optional ligatures, box-drawing pixel-perfect fallback, emoji & Nerd Font glyph fallback).
- **CLI separation:** The standalone `izhyll` CLI/shell binary stays 100% free of GUI library links; `izhyll-console` is a separate build artifact in `build.zig`.

## 2. Terminal Emulation Parity Matrix (M1)
Required to run `codex`, `agy`, `claude`, `nvim`, `htop`, and `tmux` 1:1:
- **VT500/xterm parser (`src/term/vt_parser.zig`):** Paul Williams state machine — printable UTF-8, C0 controls (`\r`, `\n`, `\t`, `\b`, `\x07`), ESC sequences, CSI parameters & intermediates, OSC (`0`/`2` title, `7` CWD, `8` hyperlinks, `9`/`777` notifications, `10`/`11` colors, `52` clipboard), DCS passthrough/ignore, APC/PM/SOS safe ignore.
- **SGR attributes:** 16 ANSI colors, 256-color palette (`38;5;n` / `48;5;n`), 24-bit TrueColor (`38;2;r;g;b` / `48;2;r;g;b`, both `;` and `:` subparam forms!), bold, dim, italic, underline, curly/colored underline (`4:3`, `58;2;...`), blink, inverse, hidden, strikethrough.
- **DEC Private Modes:** `?1` DECCKM (application cursor keys), `?7` DECAWM (auto-wrap), `?25` DECTCEM (cursor visibility), `?1000`/`?1002`/`?1003`/`?1006` (mouse tracking + SGR coordinates), `?1004` (focus events), `?1049` (alternate screen buffer), `?2004` (bracketed paste), `?2026` (**Synchronized Output** — buffer screen updates until `?2026l`).
- **Grid & Scrollback (`src/term/grid.zig`):** Primary + alternate screen buffers, bounded ring-buffer scrollback (default 10,000 lines, OOM-safe), scroll regions (`DECSTBM`), tab stops, line reflow on resize, cell/word/line selection, incremental scrollback search.
- **Unicode (`src/term/unicode.zig`):** Accurate WCWidth (0/1/2 columns), CJK wide characters, box-drawing, combining marks, zero-width joiners, emoji width handling so TUI right borders never drift.
- **Keyboard (`src/term/keyboard.zig`):** Full xterm encoding + **Kitty Keyboard Protocol (`CSI u`)** supporting `Shift+Enter`, `Ctrl+Enter`, `Alt+Enter`, `Ctrl+Shift+C/V`, modifier bitmasks, and bracketed paste wrapping (`\x1b[200~...\x1b[201~`).

## 3. UI Layout ("Zero-Top-Tabs") & Agent HUD (M4)
- Configured live via `~/.config/izhyll/ui.json`.
- `tab_position`: `.sidebar_left` (default), `.sidebar_right`, `.bottom`, or `.hidden` (zen mode). Top tabs are deliberately omitted by default.
- Per-pane security badge: `RO` (`readonly`), `SAFE` (`workspace_safe`), `DEV` (`workspace_dev`), plus `SAFE-DEL` indicator and live `.izhyll-trash` count with 1-click `undo`.
- Per-pane live status from `agent_watcher`: `working`, `waiting`, `policy_denied`, RSS memory, and SHA-256 receipt stream drawer.
