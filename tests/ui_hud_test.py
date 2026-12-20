#!/usr/bin/env python3
"""M4 Zero-Top-Tabs UI, Hot-Reload Config, Command Palette, and Agent HUD E2E tests."""

import json
import os
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONSOLE_BIN = ROOT / "zig-out" / "bin" / "izhyll-console"
SHELL_BIN = ROOT / "zig-out" / "bin" / "izhyll"


class ConsoleHudAndConfigM4(unittest.TestCase):
    def _run_under_xvfb(self, args: list[str], extra_env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        xvfb = shutil.which("Xvfb")
        if not xvfb:
            self.skipTest("Xvfb not installed")
        display = f":{110 + (os.getpid() % 80)}"
        xvfb_proc = subprocess.Popen(
            [xvfb, display, "-screen", "0", "1280x760x24", "-nolisten", "tcp"],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        try:
            time.sleep(0.35)
            env = os.environ.copy()
            env["DISPLAY"] = display
            env["LIBGL_ALWAYS_SOFTWARE"] = "1"
            env["SDL_VIDEODRIVER"] = "x11"
            env["SDL_AUDIODRIVER"] = "dummy"
            if extra_env:
                env.update(extra_env)
            return subprocess.run(
                args,
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                timeout=30,
            )
        finally:
            xvfb_proc.terminate()
            try:
                xvfb_proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                xvfb_proc.kill()
                xvfb_proc.wait()

    def test_hud_palette_and_nebius_theme_render_live_denial_receipts(self) -> None:
        self.assertTrue(CONSOLE_BIN.exists(), f"missing {CONSOLE_BIN}")
        self.assertTrue(SHELL_BIN.exists(), f"missing {SHELL_BIN}")
        with tempfile.TemporaryDirectory(prefix="izhyll_m4_hud_") as td:
            td_path = Path(td)
            receipts = td_path / "receipts.jsonl"
            cfg_file = td_path / "ui.json"
            cfg_file.write_text(
                json.dumps(
                    {
                        "tab_position": "sidebar_left",
                        "theme_name": "nebius",
                        "agent_hud_open": True,
                        "sidebar_width_px": 220,
                    }
                ),
                encoding="utf-8",
            )
            proc = self._run_under_xvfb(
                [
                    str(CONSOLE_BIN),
                    "--config",
                    str(cfg_file),
                    "--readonly",
                    "--receipts",
                    str(receipts),
                    "--shell",
                    str(SHELL_BIN),
                    "--palette",
                    "-c",
                    "echo HUD_OK; rm -rf /tmp/izhyll_m4_denied",
                    "--smoke-frames",
                    "6",
                ]
            )
            self.assertEqual(proc.returncode, 0, f"stderr={proc.stderr!r}")
            self.assertTrue(receipts.exists())
            text = receipts.read_text(encoding="utf-8")
            self.assertIn('"decision":"deny"', text)

    def test_bottom_rail_and_zen_mode_render_cleanly(self) -> None:
        with tempfile.TemporaryDirectory(prefix="izhyll_m4_layouts_") as td:
            cfg_file = Path(td) / "ui.json"
            for mode in ("bottom", "hidden"):
                cfg_file.write_text(
                    json.dumps({"tab_position": mode, "theme_name": "gruvbox"}),
                    encoding="utf-8",
                )
                proc = self._run_under_xvfb(
                    [
                        str(CONSOLE_BIN),
                        "--config",
                        str(cfg_file),
                        "--readonly",
                        "--shell",
                        str(SHELL_BIN),
                        "-c",
                        f"echo LAYOUT_{mode}",
                        "--smoke-frames",
                        "4",
                    ]
                )
                self.assertEqual(proc.returncode, 0, f"mode={mode} stderr={proc.stderr!r}")


if __name__ == "__main__":
    unittest.main()
