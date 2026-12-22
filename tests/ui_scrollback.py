#!/usr/bin/env python3
"""Drives izhyll-console under Xvfb with real key and wheel events: the view must
move into the scrollback, stay put during output, and return on input."""

import hashlib
import os
import select
import shutil
import subprocess
import tempfile
import time
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
CONSOLE_BIN = ROOT / "zig-out" / "bin" / "izhyll-console"
SHELL_BIN = ROOT / "zig-out" / "bin" / "izhyll"
SHOT_DIR = os.environ.get("IZHYLL_SHOT_DIR")


class ConsoleScrollback(unittest.TestCase):
    def setUp(self) -> None:
        for tool in ("Xvfb", "xdotool", "import"):
            if not shutil.which(tool):
                self.skipTest(f"{tool} not installed")
        td = tempfile.TemporaryDirectory(prefix="izhyll_scroll_")
        self.addCleanup(td.cleanup)
        self.home = Path(td.name)
        read_fd, write_fd = os.pipe()
        xvfb = subprocess.Popen(
            ["Xvfb", "-displayfd", str(write_fd), "-screen", "0", "1280x760x24", "-nolisten", "tcp"],
            pass_fds=(write_fd,), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        self.addCleanup(self.stop, xvfb)
        os.close(write_fd)
        ready = select.select([read_fd], [], [], 10)[0]
        number = os.read(read_fd, 16).decode().strip() if ready else ""
        os.close(read_fd)
        self.assertTrue(number, "Xvfb did not start")
        # Own $HOME: no user config, and test commands stay out of the user's history.
        self.env = {
            "PATH": os.environ["PATH"], "HOME": str(self.home), "LC_ALL": "C.UTF-8", "TERM": "xterm-256color",
            "DISPLAY": f":{number}", "LIBGL_ALWAYS_SOFTWARE": "1", "SDL_VIDEODRIVER": "x11",
            "SDL_AUDIODRIVER": "dummy", "INPUTRC": "/dev/null",
        }
        self.console = subprocess.Popen(
            [str(CONSOLE_BIN), "--readonly", "--sidebar", "hidden", "--shell", str(SHELL_BIN)],
            cwd=self.home, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        self.addCleanup(self.stop, self.console)
        self.x("search", "--sync", "--onlyvisible", "--name", "IZhyll Console", "windowfocus", "--sync")
        self.x("mousemove", "600", "300")

    @staticmethod
    def stop(proc: subprocess.Popen) -> None:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()

    def x(self, *args: str) -> None:
        subprocess.run(["xdotool", *args], env=self.env, check=True, timeout=15, stdout=subprocess.DEVNULL)

    def shot(self, name: str) -> str:
        """Hash of the terminal area once two frames agree."""
        previous = None
        for _ in range(40):
            time.sleep(0.12)
            data = subprocess.run(
                ["import", "-window", "root", "-crop", "1280x700+0+0", "+repage", "rgb:-"],
                env=self.env, check=True, capture_output=True, timeout=15,
            ).stdout
            digest = hashlib.sha256(data).hexdigest()
            if digest == previous:
                if SHOT_DIR:
                    subprocess.run(["import", "-window", "root", f"{SHOT_DIR}/{name}.png"], env=self.env, check=True)
                return digest
            previous = digest
        self.fail(f"{name}: screen never settled")

    def run_line(self, text: str) -> None:
        self.x("type", "--delay", "8", text)
        self.x("key", "Return")

    def test_keys_wheel_output_and_input(self) -> None:
        self.shot("0-prompt")
        self.run_line("seq 1 300")
        live = self.shot("1-live")

        self.x("key", "shift+Prior")
        paged = self.shot("2-page-up")
        self.assertNotEqual(paged, live)
        self.x("key", "shift+Next")
        self.assertEqual(self.shot("3-page-down"), live)

        self.x("click", "4")
        wheel = self.shot("4-wheel-up")
        self.assertNotIn(wheel, (live, paged))
        self.x("click", "5")
        self.assertEqual(self.shot("5-wheel-down"), live)

        self.x("key", "ctrl+shift+Home")
        self.assertNotIn(self.shot("6-top"), (live, paged, wheel))
        self.x("type", "x")
        self.x("key", "BackSpace")
        self.assertEqual(self.shot("7-typing-returns"), live)


if __name__ == "__main__":
    unittest.main()
