# Task: Console M6 — Ubuntu/GNOME Desktop Integration & OSC 9/777 Notification Bridge (`ops/desktop_integration.py`)

## Ownership & Scope
- You may ONLY create/edit `ops/desktop_integration.py`.
- Do NOT touch any other file.
- Pure Python 3 stdlib (zero pip dependencies). NEVER hardcode personal usernames or paths (always derive from `Path.home()` or `--prefix`).

## Environment & Test Command
Test your file with:
```sh
python3 -I ops/desktop_integration.py --self-test
```

## Requirements
Implement a clean, production-grade Ubuntu/GNOME Linux desktop integration tool and library in `ops/desktop_integration.py`:

1. **SVG Application Icon Generator (`render_svg_icon`)**:
   - Returns a crisp, original vector SVG icon (`128x128` viewBox) for IZhyll Console: dark rounded terminal bezel (`#052B42`), lime prompt chevron (`#E0FF4F`), periwinkle shield emblem (`#614EFA`), and subtle left sidebar rail motif (reflecting the Zero-Top-Tabs identity!).
2. **XDG Desktop Entry Generator (`render_desktop_entry`)**:
   - Generates a valid Freedesktop `.desktop` file (`Type=Application`, `Name=IZhyll Console`, `GenericName=Terminal`, `Categories=System;TerminalEmulator;Development;`, `StartupNotify=true`, `StartupWMClass=izhyll-console`, `Terminal=false`, `Keywords=shell;prompt;command;commandline;cmd;agent;landlock;`).
   - Includes **Desktop Actions** (`Actions=NewReadonly;NewNebiusHud;NewBottomRail;`) so right-clicking the dock icon in GNOME offers instant launches:
     - `New Read-Only Cage` (`--readonly`)
     - `Nebius Theme + Agent HUD` (`--theme nebius --hud`)
     - `Bottom Rail Layout` (`--sidebar bottom`)
   - Properly quotes executable paths if they contain spaces (`Exec=...`).
3. **Safe Install / Uninstall (`install_desktop_files`, `uninstall_desktop_files`)**:
   - Installs into user XDG data dir by default (`~/.local/share/applications/izhyll-console.desktop` and `~/.local/share/icons/hicolor/scalable/apps/izhyll-console.svg`) OR any custom `--xdg-data-dir DIR` (making testing 100% isolated in `/tmp` without touching the user's real `~/.local/share`!).
   - Updates desktop database (`update-desktop-database`) best-effort if available (never fails if absent).
   - Never registers `x-terminal-emulator` without explicit `--register-default-terminal` flag (and prints the exact `sudo update-alternatives` command + rollback command instead of running `sudo` unattended!).
4. **OSC 9 / OSC 777 Desktop Notification Helper (`send_desktop_notification`)**:
   - `send_desktop_notification(title: str, body: str, urgency: str = "normal", dry_run: bool = False) -> dict`
   - Sanitizes control characters, caps title (120 chars) and body (400 chars), validates urgency in `{"low", "normal", "critical"}`.
   - When `dry_run=False` and `notify-send` is on `PATH`, invokes `["notify-send", "--app-name=IZhyll Console", f"--urgency={urgency}", "--", clean_title, clean_body]` via `subprocess.run(..., shell=False, timeout=3)` (never `shell=True`!).
5. **CLI & Built-in `--self-test`**:
   - Subcommands/flags:
     - `--install [--bin PATH] [--xdg-data-dir DIR]`
     - `--uninstall [--xdg-data-dir DIR]`
     - `--print-desktop [--bin PATH]`
     - `--notify TITLE BODY [--urgency low|normal|critical] [--dry-run]`
     - `--self-test` (runs full isolated unit tests in `tempfile.TemporaryDirectory()`: SVG validity, `.desktop` key/action validation, install + verify + uninstall round-trip, notification sanitization & dry-run, path quoting with spaces, prints JSON summary and exits 0!).

## Definition of Done
- `python3 -I ops/desktop_integration.py --self-test` exits 0 with all assertions passing.
- `python3 -m py_compile ops/desktop_integration.py` exits 0.
- Commit ONLY `ops/desktop_integration.py` with a clear commit message.
