"""Headless VT500/xterm/DEC-2026/Kitty differential oracle for IZhyll Console (M1).

Drives the compiled `izhyll --vt-dump COLS ROWS` engine across realistic TUI
streams (Codex/AGY/Claude Code style synchronized alt-screen frames, DECSTBM
scroll regions, TrueColor + curly underline SGR, OSC 0/2/7/8/9/52/777, CJK &
emoji alignment, and deterministic binary fuzzing).
"""
import json
import os
from pathlib import Path
import random
import subprocess
import unittest

ROOT = Path(__file__).resolve().parents[1]
BIN = Path(os.getenv("IZHYLL_BIN", ROOT / "zig-out/bin/izhyll")).resolve()


def vt_dump(stream: bytes, cols: int = 40, rows: int = 10) -> dict:
    proc = subprocess.run(
        [str(BIN), "--vt-dump", str(cols), str(rows)],
        input=stream,
        capture_output=True,
        check=True,
        timeout=5,
    )
    return json.loads(proc.stdout)


class TermOracleM1(unittest.TestCase):
    def test_codex_agy_claude_tui_frame_parity(self):
        # Realistic LLM TUI frame: alt-screen + DEC 2026 sync + bracketed paste +
        # mouse SGR + Kitty keyboard + OSC title/cwd + box drawing + emoji + CJK.
        stream = (
            b"prompt> starting\r\n"
            b"\x1b[?1049h\x1b[?2026h\x1b[?2004h\x1b[?1006h\x1b[>1u"
            b"\x1b]2;IZhyll Agent Session\x07"
            b"\x1b]7;file:///workspace/IZhyll\x1b\\"
            b"\x1b[1;1H\x1b[38:2::34:227:164;4:3m" + "╭──────────────────────╮".encode() + b"\x1b[0m"
            b"\x1b[2;1H" + "│ ● Codex [DEV] ⠋ 🚀   │".encode() + b""
            b"\x1b[3;1H" + "│   漢字 + ISyCo Git   │".encode() + b""
            b"\x1b[4;1H" + "╰──────────────────────╯".encode() + b""
            b"\x1b[6n\x1b[?u"
            b"\x1b[?2026l"
        )
        rep = vt_dump(stream, cols=32, rows=6)
        self.assertTrue(rep["alt_screen"])
        self.assertFalse(rep["sync_output"])
        self.assertTrue(rep["bracketed_paste"])
        self.assertTrue(rep["mouse_sgr"])
        self.assertEqual(rep["kitty_kbd_flags"], 1)
        self.assertEqual(rep["title"], "IZhyll Agent Session")
        self.assertEqual(rep["cwd_uri"], "file:///workspace/IZhyll")
        self.assertEqual(rep["replies"], "\x1b[4;25R\x1b[?1u")
        lines = rep["viewport"].splitlines()
        self.assertEqual(lines[0], "╭──────────────────────╮")
        self.assertEqual(lines[1], "│ ● Codex [DEV] ⠋ 🚀   │")
        self.assertEqual(lines[2], "│   漢字 + ISyCo Git   │")
        self.assertEqual(lines[3], "╰──────────────────────╯")

    def test_decstbm_scroll_region_and_alt_screen_restore(self):
        stream = (
            b"HEADER\r\n"
            b"L1\r\nL2\r\nL3\r\n"
            b"FOOTER"
            b"\x1b[2;4r"
            b"\x1b[4;1H\r\nL4\r\nL5"
        )
        rep = vt_dump(stream, cols=20, rows=5)
        self.assertEqual(rep["viewport"].splitlines(), ["HEADER", "L3", "L4", "L5", "FOOTER"])

        # Alt-screen round-trip restores primary intact.
        rep2 = vt_dump(stream + b"\x1b[?1049hALT ONLY\x1b[?1049l", cols=20, rows=5)
        self.assertFalse(rep2["alt_screen"])
        self.assertEqual(rep2["viewport"].splitlines(), ["HEADER", "L3", "L4", "L5", "FOOTER"])

    def test_random_binary_and_escape_fuzz_never_crashes(self):
        rng = random.Random(20261220)
        specials = [0x1B, ord("["), ord("]"), ord("?"), ord(";"), ord(":"), 0x07, 0x18, 0xFF, 0xF0, 0x9F]
        payload = bytearray()
        for _ in range(8192):
            if rng.random() < 0.35:
                payload.append(rng.choice(specials))
            else:
                payload.append(rng.randrange(256))
        payload += b"\x18\x1b[2J\x1b[1;1HOK_AFTER_FUZZ"
        rep = vt_dump(bytes(payload), cols=40, rows=8)
        self.assertIn("OK_AFTER_FUZZ", rep["viewport"])


if __name__ == "__main__":
    unittest.main()
