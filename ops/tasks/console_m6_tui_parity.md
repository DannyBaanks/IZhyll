# Task: Console M6 — Real Linux PTY + VT TUI Parity Certification Suite (`tests/tui_parity.py`)

## Ownership & Scope
- You may ONLY create/edit `tests/tui_parity.py`.
- Do NOT touch any other file.
- Pure Python 3 stdlib `unittest` (zero pip dependencies). NEVER hardcode personal paths or usernames.

## Environment & Test Command
Test your file with:
```sh
python3 -I tests/tui_parity.py -v
```
Note: `zig-out/bin/izhyll` is built in the repo root (and can be overridden via `IZHYLL_BIN`). Remember `izhyll --vt-dump COLS ROWS` reads raw VT byte streams on stdin and emits JSON with `{cols, rows, title, cwd_uri, alt_screen, sync_output, bracketed_paste, mouse_sgr, kitty_kbd_flags, cursor_row, cursor_col, cursor_visible, replies, viewport}`!

## Requirements
Build a thorough, deterministic, fast (< 10s total) real-PTY + VT certification test suite in `tests/tui_parity.py` proving 1:1 Linux terminal behavior for real interactive tools and AI coding agent TUIs:

1. **Real Interactive `izhyll` in Linux PTY (`test_izhyll_pty_interactive_ctrl_c_resize_and_prompt`)**:
   - Spawns `zig-out/bin/izhyll --readonly` inside a real Linux PTY (`pty.openpty()`), sets initial `TIOCSWINSZ` (30×100), verifies prompt appears, sends `printf 'PARITY_OK\\n'`, verifies output.
   - Resizes the PTY (`TIOCSWINSZ` → 42×132) + sends `SIGWINCH`, runs `stty size` inside `izhyll`, verifies `42 132`.
   - Runs a sleeping subcommand, sends `Ctrl+C` (`\x03`), verifies prompt recovers cleanly (`!130 >`) without killing the shell.
   - Feeds the raw captured PTY transcript into `izhyll --vt-dump 132 42` and verifies zero crashes and clean viewport text.
2. **Real `tmux` Inside Linux PTY (`test_tmux_real_pty_status_bar_and_vt_parity`)**:
   - Skips gracefully only if `shutil.which("tmux")` is `None`.
   - Uses an isolated private socket (`tmux -L izhyll-parity-<pid> -f /dev/null new-session -d -x 100 -y 30 ...`) and attaches inside a real PTY, sends `echo TMUX_PARITY_OK`, detaches cleanly (`Ctrl+B d`), kills the private tmux server in `finally:`, and feeds the captured VT output into `izhyll --vt-dump 100 30` verifying alt-screen/status-bar/pane text renders cleanly with zero corruption!
3. **Real `htop` Alt-Screen & Resize Capture (`test_htop_real_pty_alt_screen_and_quit`)**:
   - Skips gracefully only if `shutil.which("htop")` is `None`.
   - Launches `htop` in a real PTY (`TERM=xterm-256color`, `80x24`), waits for initial TUI draw (`~0.5s`), sends `TIOCSWINSZ` resize to `100x30`, waits briefly, sends `q` to quit cleanly, verifies exit code 0, feeds the captured raw byte stream into `izhyll --vt-dump 100 30` (both mid-stream before final exit to assert `alt_screen == True` AND full stream to assert clean exit back to `alt_screen == False`!).
4. **AI Agent TUI Protocol Parity (`codex` / `agy` / `claude` realistic frame certification)**:
   - Tests the EXACT modern TUI escape contract used by Codex, AGY, and Claude Code against `izhyll --vt-dump 120 36`:
     - DEC `?2026` Synchronized Output (`\x1b[?2026h` ... `\x1b[?2026l`)
     - Kitty Keyboard Protocol (`\x1b[>1u` / `\x1b[?u` query reply)
     - Bracketed Paste (`\x1b[?2004h`)
     - SGR Mouse (`\x1b[?1000h\x1b[?1006h`)
     - TrueColor 24-bit SGR (`38;2;r;g;b` and colon `38:2::r:g:b`) + curly underlines (`4:3`) + OSC 8 hyperlinks + OSC 0/2 title + OSC 7 CWD URI + box-drawing borders (`╭─╮│╰─╯`) + Braille spinners (`⠋⠙⠹⠸`) + wide CJK/emoji alignment!
   - Also checks if `codex`, `agy`, or `claude` binaries are present on PATH and verifies launching `<tool> --version` inside `izhyll --readonly` over a real PTY succeeds (without making any network/API calls!).
5. **Real `izhyll-console` Dual-Layout + Agent Preset Smoke (`test_izhyll_console_binary_present_and_cli_help_safe`)**:
   - If `zig-out/bin/izhyll-console` and `Xvfb` exist, runs a fast 3-frame `Xvfb` check with `--theme midnight --sidebar right --smoke-frames 3` confirming exit code 0 (skips cleanly if `izhyll-console` wasn't built).

## Definition of Done
- `python3 -I tests/tui_parity.py -v` passes 100% cleanly on this machine with ZERO leftover background processes (`tmux`, `htop`, `Xvfb` all cleaned up in `finally:`).
- `python3 -m py_compile tests/tui_parity.py` exits 0.
- Commit ONLY `tests/tui_parity.py` with a clear commit message.
