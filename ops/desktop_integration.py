#!/usr/bin/env python3
"""Ubuntu/GNOME desktop integration and OSC 9/777 notification bridge for IZhyll Console.

Pure Python 3 standard library module and CLI tool:
- Generates the IZhyll Console SVG application icon (`128x128` viewBox).
- Generates a Freedesktop `.desktop` entry with GNOME dock Quicklist Desktop Actions.
- Safely installs/uninstalls desktop files into XDG data directories (atomic writes).
- Never modifies `x-terminal-emulator` unattended; prints exact `sudo update-alternatives`
  and rollback commands only when `--register-default-terminal` is requested.
- Sanitizes and dispatches OSC 9 / OSC 777 notifications via `notify-send` (`shell=False`).
"""

from __future__ import annotations

import argparse
import configparser
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import unicodedata
import xml.etree.ElementTree as ET

APP_ID = "izhyll-console"
APP_NAME = "IZhyll Console"
ICON_NAME = "izhyll-console"
DESKTOP_FILENAME = f"{APP_ID}.desktop"
ICON_FILENAME = f"{ICON_NAME}.svg"

VALID_URGENCIES = frozenset({"low", "normal", "critical"})
MAX_TITLE_LEN = 120
MAX_BODY_LEN = 400
DEFAULT_ALTERNATIVES_PRIORITY = 40

_DESKTOP_EXEC_NEEDS_QUOTE = set(' \t\n"\'\\><~|&;$*?#()`')
_DESKTOP_EXEC_ESCAPE_IN_QUOTES = set('\\"`$')

# Matches OSC sequences (terminated by BEL or ST), CSI sequences, and stray 2-char ESC sequences.
_OSC_SEQ_RE = re.compile(r"\x1b\][^\x07\x1b]*(?:\x07|\x1b\\)")
_CSI_SEQ_RE = re.compile(r"\x1b\[[0-?]*[ -/]*[@-~]")
_STR_ESC_RE = re.compile(r"\x1b.")
_WHITESPACE_RUN_RE = re.compile(r"\s+")
_OSC_PAYLOAD_RE = re.compile(r"^\x1b\](\d+);(.*?)(?:\x07|\x1b\\)$", re.DOTALL)


def default_binary_path(prefix: str | Path | None = None) -> Path:
    """Return the default IZhyll Console binary path derived from prefix or Path.home()."""
    base = Path(prefix).expanduser().absolute() if prefix is not None else Path.home() / ".local"
    return base / "bin" / APP_ID


def default_xdg_data_dir(prefix: str | Path | None = None) -> Path:
    """Return the default user XDG data directory without hardcoding personal paths."""
    if prefix is not None:
        return Path(prefix).expanduser().absolute() / "share"
    env_xdg = os.environ.get("XDG_DATA_HOME")
    if env_xdg:
        candidate = Path(env_xdg).expanduser()
        if candidate.is_absolute():
            return candidate
    return Path.home() / ".local" / "share"


def _resolve_bin_path(bin_path: str | Path | None, prefix: str | Path | None = None) -> Path:
    if bin_path is None:
        return default_binary_path(prefix)
    raw = str(bin_path)
    if not raw or any(ch in raw for ch in ("\x00", "\r", "\n")):
        raise ValueError("Executable path must be non-empty and contain no NUL/newline characters")
    expanded = Path(raw).expanduser()
    if not expanded.is_absolute():
        return Path(os.path.abspath(str(expanded)))
    return expanded


def _resolve_xdg_dir(xdg_data_dir: str | Path | None, prefix: str | Path | None = None) -> Path:
    if xdg_data_dir is None:
        return default_xdg_data_dir(prefix)
    raw = str(xdg_data_dir)
    if not raw or any(ch in raw for ch in ("\x00", "\r", "\n")):
        raise ValueError("XDG data dir must be non-empty and contain no NUL/newline characters")
    expanded = Path(raw).expanduser()
    if not expanded.is_absolute():
        return Path(os.path.abspath(str(expanded)))
    return expanded


def quote_desktop_exec_arg(value: str) -> str:
    """Quote and escape a single argument per the Freedesktop Desktop Entry Exec spec."""
    if any(ch in value for ch in ("\x00", "\r", "\n")):
        raise ValueError("Desktop Exec argument must not contain NUL or newline characters")
    # Escape literal '%' so it is not parsed as a Freedesktop field code (%f, %u, etc.).
    escaped_percent = value.replace("%", "%%")
    if any(ch in _DESKTOP_EXEC_NEEDS_QUOTE for ch in escaped_percent):
        quoted_chars = [
            f"\\{ch}" if ch in _DESKTOP_EXEC_ESCAPE_IN_QUOTES else ch
            for ch in escaped_percent
        ]
        return f'"{"".join(quoted_chars)}"'
    return escaped_percent


def render_svg_icon() -> str:
    """Render an original 128x128 SVG application icon for IZhyll Console.

    Design motifs:
    - Dark rounded terminal bezel (`#052B42`)
    - Zero-Top-Tabs vertical left sidebar rail with workspace pills
    - Lime prompt chevron and cursor (`#E0FF4F`)
    - Periwinkle Landlock shield emblem (`#614EFA`)
    """
    return """<?xml version="1.0" encoding="UTF-8"?>
<svg xmlns="http://www.w3.org/2000/svg" width="128" height="128" viewBox="0 0 128 128" role="img" aria-label="IZhyll Console">
  <title>IZhyll Console</title>
  <desc>Dark rounded terminal bezel with left sidebar rail motif, lime prompt chevron, and periwinkle Landlock shield emblem.</desc>
  <!-- Rounded terminal bezel -->
  <rect x="8" y="8" width="112" height="112" rx="22" ry="22" fill="#052B42" stroke="#165070" stroke-width="2"/>
  <!-- Zero-Top-Tabs vertical left sidebar rail -->
  <rect x="14" y="14" width="24" height="100" rx="14" ry="14" fill="#083854"/>
  <rect x="28" y="14" width="10" height="100" fill="#083854"/>
  <line x1="38" y1="14" x2="38" y2="114" stroke="#184F6E" stroke-width="1.5"/>
  <!-- Sidebar workspace rail indicators -->
  <rect x="18" y="28" width="3" height="14" rx="1.5" fill="#E0FF4F"/>
  <rect x="23" y="30" width="10" height="10" rx="3" fill="#1C5B7A"/>
  <rect x="23" y="48" width="10" height="10" rx="3" fill="#12445F"/>
  <rect x="23" y="66" width="10" height="10" rx="3" fill="#12445F"/>
  <circle cx="28" cy="100" r="3.5" fill="#614EFA"/>
  <!-- Lime prompt chevron and cursor -->
  <path d="M52 46 L72 64 L52 82" fill="none" stroke="#E0FF4F" stroke-width="8" stroke-linecap="round" stroke-linejoin="round"/>
  <rect x="76" y="76" width="18" height="6" rx="3" fill="#E0FF4F"/>
  <!-- Periwinkle Landlock shield emblem -->
  <path d="M98 22 L110 26.5 V37.5 C110 45.2 104.8 51.6 98 54.5 C91.2 51.6 86 45.2 86 37.5 V26.5 Z" fill="#614EFA" stroke="#052B42" stroke-width="2" stroke-linejoin="round"/>
  <path d="M93.5 38 L96.8 41.3 L103 34.5" fill="none" stroke="#E0FF4F" stroke-width="2.6" stroke-linecap="round" stroke-linejoin="round"/>
</svg>
"""


def render_desktop_entry(
    bin_path: str | Path | None = None,
    icon_name: str = ICON_NAME,
    prefix: str | Path | None = None,
) -> str:
    """Render a valid Freedesktop `.desktop` entry with GNOME Desktop Actions."""
    resolved_bin = _resolve_bin_path(bin_path, prefix)
    if not icon_name or any(ch in icon_name for ch in ("\x00", "\r", "\n")):
        raise ValueError("Icon name must be non-empty and contain no NUL/newline characters")
    exec_bin = quote_desktop_exec_arg(str(resolved_bin))
    lines = [
        "[Desktop Entry]",
        "Version=1.0",
        "Type=Application",
        f"Name={APP_NAME}",
        "GenericName=Terminal",
        "Comment=Native Linux GPU terminal with Zero-Top-Tabs UI and Landlock isolation",
        f"Exec={exec_bin}",
        f"Icon={icon_name}",
        "Terminal=false",
        "Categories=System;TerminalEmulator;Development;",
        "Keywords=shell;prompt;command;commandline;cmd;agent;landlock;",
        "StartupNotify=true",
        f"StartupWMClass={APP_ID}",
        "Actions=NewReadonly;NewNebiusHud;NewBottomRail;",
        "",
        "[Desktop Action NewReadonly]",
        "Name=New Read-Only Cage",
        f"Exec={exec_bin} --readonly",
        "",
        "[Desktop Action NewNebiusHud]",
        "Name=Nebius Theme + Agent HUD",
        f"Exec={exec_bin} --theme nebius --hud",
        "",
        "[Desktop Action NewBottomRail]",
        "Name=Bottom Rail Layout",
        f"Exec={exec_bin} --sidebar bottom",
        "",
    ]
    return "\n".join(lines)


def build_default_terminal_commands(
    bin_path: str | Path,
    priority: int = DEFAULT_ALTERNATIVES_PRIORITY,
) -> dict[str, str]:
    """Build exact manual `sudo update-alternatives` commands and rollback commands."""
    quoted = shlex.quote(str(bin_path))
    return {
        "install": f"sudo update-alternatives --install /usr/bin/x-terminal-emulator x-terminal-emulator {quoted} {int(priority)}",
        "select": f"sudo update-alternatives --set x-terminal-emulator {quoted}",
        "rollback": f"sudo update-alternatives --remove x-terminal-emulator {quoted}",
        "rollback_auto": "sudo update-alternatives --auto x-terminal-emulator",
    }


def _atomic_write_text(path: Path, content: str, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", suffix=".tmp", dir=str(path.parent))
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(content)
            fh.flush()
        os.chmod(tmp_name, mode)
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def _update_desktop_database(applications_dir: Path) -> dict[str, object]:
    tool = shutil.which("update-desktop-database")
    if not tool:
        return {"available": False, "updated": False, "returncode": None}
    if not applications_dir.is_dir():
        return {"available": True, "updated": False, "returncode": None}
    try:
        proc = subprocess.run(
            ["update-desktop-database", str(applications_dir)],
            shell=False,
            check=False,
            capture_output=True,
            text=True,
            timeout=5,
        )
        return {
            "available": True,
            "updated": proc.returncode == 0,
            "returncode": proc.returncode,
        }
    except (OSError, subprocess.TimeoutExpired) as exc:
        return {"available": True, "updated": False, "returncode": None, "error": str(exc)}


def install_desktop_files(
    bin_path: str | Path | None = None,
    xdg_data_dir: str | Path | None = None,
    prefix: str | Path | None = None,
    register_default_terminal: bool = False,
    update_db: bool = True,
) -> dict[str, object]:
    """Install `.desktop` entry and SVG icon into an XDG data directory safely."""
    resolved_bin = _resolve_bin_path(bin_path, prefix)
    data_dir = _resolve_xdg_dir(xdg_data_dir, prefix)
    applications_dir = data_dir / "applications"
    icons_dir = data_dir / "icons" / "hicolor" / "scalable" / "apps"
    desktop_path = applications_dir / DESKTOP_FILENAME
    icon_path = icons_dir / ICON_FILENAME

    desktop_content = render_desktop_entry(resolved_bin, icon_name=str(icon_path))
    icon_content = render_svg_icon()

    _atomic_write_text(desktop_path, desktop_content, mode=0o644)
    _atomic_write_text(icon_path, icon_content, mode=0o644)

    db_status = (
        _update_desktop_database(applications_dir)
        if update_db
        else {"available": False, "updated": False, "returncode": None, "skipped": True}
    )

    result: dict[str, object] = {
        "installed": True,
        "bin_path": str(resolved_bin),
        "xdg_data_dir": str(data_dir),
        "desktop_path": str(desktop_path),
        "icon_path": str(icon_path),
        "desktop_database": db_status,
        "default_terminal_registered": False,
        "default_terminal_commands": None,
    }
    if register_default_terminal:
        result["default_terminal_commands"] = build_default_terminal_commands(resolved_bin)
    return result


def uninstall_desktop_files(
    xdg_data_dir: str | Path | None = None,
    prefix: str | Path | None = None,
    update_db: bool = True,
) -> dict[str, object]:
    """Remove installed `.desktop` entry and SVG icon without touching shared directories."""
    data_dir = _resolve_xdg_dir(xdg_data_dir, prefix)
    applications_dir = data_dir / "applications"
    desktop_path = applications_dir / DESKTOP_FILENAME
    icon_path = data_dir / "icons" / "hicolor" / "scalable" / "apps" / ICON_FILENAME

    removed: list[str] = []
    missing: list[str] = []
    for target in (desktop_path, icon_path):
        if target.exists() or target.is_symlink():
            target.unlink()
            removed.append(str(target))
        else:
            missing.append(str(target))

    db_status = (
        _update_desktop_database(applications_dir)
        if update_db
        else {"available": False, "updated": False, "returncode": None, "skipped": True}
    )

    return {
        "uninstalled": True,
        "xdg_data_dir": str(data_dir),
        "desktop_path": str(desktop_path),
        "icon_path": str(icon_path),
        "removed": removed,
        "missing": missing,
        "desktop_database": db_status,
    }


def sanitize_notification_text(text: str, max_len: int) -> str:
    """Strip ANSI/OSC escapes and control characters, normalize whitespace, and cap length."""
    if max_len < 0:
        raise ValueError("max_len must be non-negative")
    cleaned = _OSC_SEQ_RE.sub("", text)
    cleaned = _CSI_SEQ_RE.sub("", cleaned)
    cleaned = _STR_ESC_RE.sub("", cleaned)
    chars: list[str] = []
    for ch in cleaned:
        if ch in ("\t", "\n", "\r"):
            chars.append(" ")
            continue
        code = ord(ch)
        if code < 0x20 or code == 0x7F or (0x80 <= code <= 0x9F):
            continue
        if unicodedata.category(ch) == "Cc":
            continue
        chars.append(ch)
    normalized = _WHITESPACE_RUN_RE.sub(" ", "".join(chars)).strip()
    return normalized[:max_len]


def parse_osc_notification(sequence: str) -> tuple[str, str] | None:
    """Parse an OSC 9 or OSC 777;notify escape sequence into `(title, body)`."""
    match = _OSC_PAYLOAD_RE.match(sequence)
    if not match:
        return None
    code, payload = match.group(1), match.group(2)
    if code == "9":
        return ("", payload)
    if code == "777":
        parts = payload.split(";", 2)
        if parts[0] != "notify":
            return None
        title = parts[1] if len(parts) > 1 else ""
        body = parts[2] if len(parts) > 2 else ""
        return (title, body)
    return None


def send_desktop_notification(
    title: str,
    body: str,
    urgency: str = "normal",
    dry_run: bool = False,
) -> dict[str, object]:
    """Sanitize and send a desktop notification via `notify-send` (never `shell=True`)."""
    if urgency not in VALID_URGENCIES:
        allowed = ", ".join(sorted(VALID_URGENCIES))
        raise ValueError(f"Invalid urgency {urgency!r}; expected one of: {allowed}")

    clean_title = sanitize_notification_text(str(title), MAX_TITLE_LEN) or APP_NAME
    clean_body = sanitize_notification_text(str(body), MAX_BODY_LEN)

    argv = [
        "notify-send",
        f"--app-name={APP_NAME}",
        f"--urgency={urgency}",
        "--",
        clean_title,
        clean_body,
    ]
    notify_bin = shutil.which("notify-send")

    result: dict[str, object] = {
        "title": clean_title,
        "body": clean_body,
        "urgency": urgency,
        "dry_run": bool(dry_run),
        "notify_send_available": notify_bin is not None,
        "argv": argv,
        "sent": False,
        "returncode": None,
    }

    if dry_run or notify_bin is None:
        return result

    try:
        proc = subprocess.run(
            argv,
            shell=False,
            check=False,
            capture_output=True,
            text=True,
            timeout=3,
        )
        result["returncode"] = proc.returncode
        result["sent"] = proc.returncode == 0
        if proc.returncode != 0 and proc.stderr:
            result["error"] = sanitize_notification_text(proc.stderr, 200)
    except (OSError, subprocess.TimeoutExpired) as exc:
        result["error"] = str(exc)

    return result


def _parse_desktop_text(text: str) -> configparser.ConfigParser:
    parser = configparser.ConfigParser(interpolation=None)
    parser.optionxform = str  # Preserve Freedesktop key casing.
    parser.read_string(text)
    return parser


def run_self_test() -> dict[str, object]:
    """Execute isolated self-tests inside a temporary directory and return a JSON summary."""
    checks: list[str] = []

    # 1. SVG validity and design tokens
    svg = render_svg_icon()
    root = ET.fromstring(svg)
    assert root.tag.endswith("svg"), "Root element must be <svg>"
    assert root.attrib.get("viewBox") == "0 0 128 128", "SVG viewBox must be 0 0 128 128"
    for hex_color in ("#052B42", "#E0FF4F", "#614EFA"):
        assert hex_color in svg, f"Missing required SVG color {hex_color}"
    assert "sidebar" in svg.lower(), "SVG must include left sidebar rail motif"
    checks.append("svg_valid_and_branded")

    # 2. Desktop entry keys and Desktop Actions
    desktop_default = render_desktop_entry("/usr/local/bin/izhyll-console")
    parsed = _parse_desktop_text(desktop_default)
    entry = parsed["Desktop Entry"]
    expected_entry = {
        "Type": "Application",
        "Name": "IZhyll Console",
        "GenericName": "Terminal",
        "Categories": "System;TerminalEmulator;Development;",
        "StartupNotify": "true",
        "StartupWMClass": "izhyll-console",
        "Terminal": "false",
        "Keywords": "shell;prompt;command;commandline;cmd;agent;landlock;",
        "Actions": "NewReadonly;NewNebiusHud;NewBottomRail;",
        "Icon": "izhyll-console",
        "Exec": "/usr/local/bin/izhyll-console",
    }
    for key, expected in expected_entry.items():
        assert entry.get(key) == expected, f"Expected {key}={expected!r}, got {entry.get(key)!r}"

    expected_actions = {
        "Desktop Action NewReadonly": ("New Read-Only Cage", "--readonly"),
        "Desktop Action NewNebiusHud": ("Nebius Theme + Agent HUD", "--theme nebius --hud"),
        "Desktop Action NewBottomRail": ("Bottom Rail Layout", "--sidebar bottom"),
    }
    for section, (name, flags) in expected_actions.items():
        assert section in parsed, f"Missing section [{section}]"
        assert parsed[section].get("Name") == name
        assert parsed[section].get("Exec") == f"/usr/local/bin/izhyll-console {flags}"
    checks.append("desktop_entry_keys_and_actions")

    # 3. Path quoting with spaces and special characters
    spaced_bin = '/opt/My Apps/bin "alpha"/izhyll-console'
    quoted_desktop = render_desktop_entry(spaced_bin)
    parsed_spaced = _parse_desktop_text(quoted_desktop)
    expected_quoted = '"/opt/My Apps/bin \\"alpha\\"/izhyll-console"'
    assert parsed_spaced["Desktop Entry"]["Exec"] == expected_quoted
    assert parsed_spaced["Desktop Action NewReadonly"]["Exec"] == f"{expected_quoted} --readonly"
    assert quote_desktop_exec_arg("/tmp/100% safe/bin") == '"/tmp/100%% safe/bin"'
    for bad in ("/tmp/bad\nbin", "/tmp/bad\rbin", "/tmp/bad\x00bin"):
        try:
            quote_desktop_exec_arg(bad)
            raise AssertionError(f"Expected ValueError for {bad!r}")
        except ValueError:
            pass
    checks.append("desktop_exec_quoting_and_rejection")

    # 4. Isolated install -> verify -> uninstall round-trip
    with tempfile.TemporaryDirectory(prefix="izhyll-desktop-test-") as tmp:
        xdg_dir = Path(tmp) / "xdg-data"
        fake_bin = Path(tmp) / "bin with spaces" / "izhyll-console"

        install_res = install_desktop_files(
            bin_path=fake_bin,
            xdg_data_dir=xdg_dir,
            register_default_terminal=False,
            update_db=False,
        )
        desktop_path = Path(str(install_res["desktop_path"]))
        icon_path = Path(str(install_res["icon_path"]))
        assert desktop_path == xdg_dir / "applications" / DESKTOP_FILENAME
        assert icon_path == xdg_dir / "icons" / "hicolor" / "scalable" / "apps" / ICON_FILENAME
        assert desktop_path.is_file()
        assert icon_path.is_file()
        assert install_res["default_terminal_registered"] is False
        assert install_res["default_terminal_commands"] is None

        installed_parsed = _parse_desktop_text(desktop_path.read_text(encoding="utf-8"))
        assert installed_parsed["Desktop Entry"]["Exec"] == f'"{fake_bin}"'
        ET.fromstring(icon_path.read_text(encoding="utf-8"))

        # Verify register_default_terminal prints commands instead of running sudo.
        alt_res = install_desktop_files(
            bin_path=fake_bin,
            xdg_data_dir=xdg_dir,
            register_default_terminal=True,
            update_db=False,
        )
        cmds = alt_res["default_terminal_commands"]
        assert isinstance(cmds, dict)
        assert alt_res["default_terminal_registered"] is False
        assert "sudo update-alternatives --install" in cmds["install"]
        assert "sudo update-alternatives --remove" in cmds["rollback"]

        uninstall_res = uninstall_desktop_files(xdg_data_dir=xdg_dir, update_db=False)
        assert str(desktop_path) in uninstall_res["removed"]
        assert str(icon_path) in uninstall_res["removed"]
        assert not desktop_path.exists()
        assert not icon_path.exists()

        # Idempotent second uninstall
        uninstall_again = uninstall_desktop_files(xdg_data_dir=xdg_dir, update_db=False)
        assert uninstall_again["removed"] == []
        assert len(uninstall_again["missing"]) == 2
    checks.append("install_verify_uninstall_round_trip")

    # 5. Notification sanitization, caps, urgency validation, dry-run, and OSC parsing
    assert parse_osc_notification("\x1b]9;Build complete\x07") == ("", "Build complete")
    assert parse_osc_notification("\x1b]777;notify;Agent Alert;Denied rm -rf\x1b\\") == (
        "Agent Alert",
        "Denied rm -rf",
    )
    assert parse_osc_notification("\x1b]777;other;x;y\x07") is None

    dirty_title = "Alert\x00\x07\x1b[31m\n\t" + ("T" * 200)
    dirty_body = "Line1\r\nLine2\x1b]0;spoof\x07\x7f\x85" + ("B" * 500)
    notif = send_desktop_notification(dirty_title, dirty_body, urgency="critical", dry_run=True)
    assert notif["sent"] is False
    assert notif["dry_run"] is True
    assert notif["urgency"] == "critical"
    assert len(str(notif["title"])) == MAX_TITLE_LEN
    assert len(str(notif["body"])) == MAX_BODY_LEN
    assert "\x1b" not in str(notif["title"]) and "\x00" not in str(notif["title"])
    assert "\x1b" not in str(notif["body"]) and "\r" not in str(notif["body"])
    assert "\x85" not in str(notif["body"]) and "\x7f" not in str(notif["body"])
    assert notif["argv"] == [
        "notify-send",
        "--app-name=IZhyll Console",
        "--urgency=critical",
        "--",
        notif["title"],
        notif["body"],
    ]

    osc9_notif = send_desktop_notification("", "Job finished", urgency="low", dry_run=True)
    assert osc9_notif["title"] == APP_NAME
    assert osc9_notif["body"] == "Job finished"

    try:
        send_desktop_notification("t", "b", urgency="urgent", dry_run=True)
        raise AssertionError("Expected ValueError for invalid urgency")
    except ValueError:
        pass
    checks.append("notification_sanitization_and_dry_run")

    return {
        "ok": True,
        "checks_passed": len(checks),
        "checks": checks,
    }


def _build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Ubuntu/GNOME desktop integration and OSC 9/777 notification bridge for IZhyll Console."
    )
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--install", action="store_true", help="Install .desktop entry and SVG icon.")
    mode.add_argument("--uninstall", action="store_true", help="Remove installed .desktop entry and SVG icon.")
    mode.add_argument("--print-desktop", action="store_true", help="Print generated .desktop entry to stdout.")
    mode.add_argument(
        "--notify",
        nargs=2,
        metavar=("TITLE", "BODY"),
        help="Sanitize and send a desktop notification via notify-send.",
    )
    mode.add_argument("--self-test", action="store_true", help="Run isolated built-in self-tests.")

    parser.add_argument("--bin", dest="bin_path", help="Path to izhyll-console executable.")
    parser.add_argument("--prefix", help="Base prefix directory (defaults to ~/.local).")
    parser.add_argument("--xdg-data-dir", help="Custom XDG data directory (defaults to XDG_DATA_HOME or ~/.local/share).")
    parser.add_argument(
        "--register-default-terminal",
        action="store_true",
        help="Print exact manual sudo update-alternatives commands (never runs sudo).",
    )
    parser.add_argument(
        "--urgency",
        choices=sorted(VALID_URGENCIES),
        default="normal",
        help="Notification urgency level for --notify.",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Do not invoke notify-send; return sanitized command payload.",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = _build_parser()
    args = parser.parse_args(argv)

    try:
        if args.self_test:
            summary = run_self_test()
            print(json.dumps(summary, indent=2))
            return 0

        if args.print_desktop:
            sys.stdout.write(render_desktop_entry(bin_path=args.bin_path, prefix=args.prefix))
            return 0

        if args.install:
            result = install_desktop_files(
                bin_path=args.bin_path,
                xdg_data_dir=args.xdg_data_dir,
                prefix=args.prefix,
                register_default_terminal=args.register_default_terminal,
            )
            print(json.dumps(result, indent=2))
            cmds = result.get("default_terminal_commands")
            if isinstance(cmds, dict):
                print(
                    "\n# Default x-terminal-emulator NOT modified automatically. Run manually if desired:\n"
                    f"{cmds['install']}\n"
                    f"{cmds['select']}\n"
                    "# Rollback:\n"
                    f"{cmds['rollback']}\n"
                    f"{cmds['rollback_auto']}",
                    file=sys.stderr,
                )
            return 0

        if args.uninstall:
            result = uninstall_desktop_files(
                xdg_data_dir=args.xdg_data_dir,
                prefix=args.prefix,
            )
            print(json.dumps(result, indent=2))
            return 0

        if args.notify is not None:
            title, body = args.notify
            result = send_desktop_notification(
                title=title,
                body=body,
                urgency=args.urgency,
                dry_run=args.dry_run,
            )
            print(json.dumps(result, indent=2))
            if not args.dry_run and result.get("notify_send_available") and not result.get("sent"):
                return 1
            return 0
    except ValueError as exc:
        print(json.dumps({"ok": False, "error": str(exc)}, indent=2), file=sys.stderr)
        return 2

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
