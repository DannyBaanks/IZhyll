#!/usr/bin/env python3
"""Headless OpenGL + SDL2 + FreeType + Landlock PTY smoke test for izhyll-console (M3)."""

import os
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONSOLE_BIN = ROOT / "zig-out" / "bin" / "izhyll-console"
SHELL_BIN = ROOT / "zig-out" / "bin" / "izhyll"


class ConsoleUiSmokeM3(unittest.TestCase):
    def test_console_renders_real_gl_frames_under_xvfb_with_landlock_izhyll(self) -> None:
        self.assertTrue(CONSOLE_BIN.exists(), f"missing {CONSOLE_BIN}; run `zig build console`")
        self.assertTrue(SHELL_BIN.exists(), f"missing {SHELL_BIN}; run `zig build`")
        xvfb = shutil.which("Xvfb")
        if not xvfb:
            self.skipTest("Xvfb not installed")

        display = f":{90 + (os.getpid() % 100)}"
        xvfb_proc = subprocess.Popen(
            [xvfb, display, "-screen", "0", "1280x760x24", "-nolisten", "tcp"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            # Wait briefly for Xvfb socket
            time.sleep(0.35)
            with tempfile.TemporaryDirectory(prefix="izhyll_m3_") as td:
                receipts = Path(td) / "receipts.jsonl"
                env = os.environ.copy()
                env["DISPLAY"] = display
                env["LIBGL_ALWAYS_SOFTWARE"] = "1"
                env["SDL_VIDEODRIVER"] = "x11"
                env["SDL_AUDIODRIVER"] = "dummy"

                cmd = [
                    str(CONSOLE_BIN),
                    "--readonly",
                    "--receipts",
                    str(receipts),
                    "--shell",
                    str(SHELL_BIN),
                    "-c",
                    "echo IZHYLL_M3_RENDER_OK; rm -rf /tmp/should-be-denied-m3",
                    "--smoke-frames",
                    "5",
                ]
                proc = subprocess.run(
                    cmd,
                    cwd=str(ROOT),
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=30,
                )
                self.assertEqual(
                    proc.returncode,
                    0,
                    f"izhyll-console failed (rc={proc.returncode}): stdout={proc.stdout!r} stderr={proc.stderr!r}",
                )
                # Verify real izhyll ran inside the console's PTY and wrote a Landlock receipt!
                self.assertTrue(receipts.exists(), "expected live receipt file from console PTY")
                receipt_text = receipts.read_text(encoding="utf-8")
                self.assertIn('"decision":"deny"', receipt_text)
                # A flooding pane must not starve rendering.
                flood = subprocess.run(
                    [str(CONSOLE_BIN), "--readonly", "--shell", str(SHELL_BIN), "-c", "yes", "--smoke-frames", "10"],
                    cwd=str(ROOT), env=env, capture_output=True, text=True, timeout=20,
                )
                self.assertEqual(flood.returncode, 0, flood.stderr)
        finally:
            xvfb_proc.terminate()
            try:
                xvfb_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                xvfb_proc.kill()
                xvfb_proc.wait()


if __name__ == "__main__":
    unittest.main()
