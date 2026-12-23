#!/usr/bin/env python3
"""Drives the sidebar of izhyll-console under Xvfb with a real mouse: sessions must start in
the folder shown, with the folder as their only writable place, and follow the GNOME dialog."""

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
SHOT_DIR = os.environ.get("IZHYLL_SHOT_DIR")
PLUS = (252, 28)
MENU_CLAUDE = (350, 166)
MENU_AGY = (350, 254)
MENU_TERMINAL = (350, 298)
MENU_PANEL = (350, 351)
FOLDER_CHIP = (385, 27)
# The permission, with and without the Agent HUD (320 px) open.
PERMISSION = (1140, 27)
PERMISSION_HUD = (820, 27)
# With one terminal open, the hibernated session of each dash.
ASLEEP_CLAUDE = (150, 212)
ASLEEP_AGY = (150, 268)
SLEEPER = "d0472c0e-0002"
# Folders of $HOME in the dialog, in order: bin, My project, other.
PROJECT_ROW = (300, 131)
OTHER_ROW = (300, 168)


class ConsoleSidebar(unittest.TestCase):
    def setUp(self) -> None:
        for tool in ("Xvfb", "xdotool", "import"):
            if not shutil.which(tool):
                self.skipTest(f"{tool} not installed")
        td = tempfile.TemporaryDirectory(prefix="izhyll_side_")
        self.addCleanup(td.cleanup)
        self.home = Path(td.name)
        self.project = self.home / "My project"
        self.other = self.home / "other"
        for folder in (self.project, self.other, self.home / "bin"):
            folder.mkdir()
        # A stand-in agent: the kernel names a script after its file.
        for name in ("claude", "agy"):
            agent = self.home / "bin" / name
            agent.write_text('#!/bin/sh\necho "$*" > args\npwd > started\necho "${0##*/}" > agent\necho $$ > "${0##*/}-dash.pid"\necho no > ../outside\nstty -icanon -echo\nread -r line\n')
            agent.chmod(0o755)
        # Stand-in dashes: they know the agent by its process, as the real ones do.
        for name in ("claude-dash", "agy-dash"):
            dash = self.home / "bin" / name
            dash.write_text(f"""#!/bin/sh
if [ "$1" = run ]; then
    echo "$*" >> "$HOME/My project/{name}.run"
    echo yes > "$HOME/{name}.outside"
    [ {name} = agy-dash ] && exec agy --conversation "$3"
    izhyll=$3; cd "$5"; shift 6
    "$izhyll" --claude -c 'exec "$0" "$@"' claude "$@"
    exit
fi
if [ $# = 0 ]; then
    echo "[$TMUX]" >> "$HOME/{name}.panel"
    stty -icanon -echo
    exec dd of="$HOME/{name}.keys" bs=1 status=none
fi
[ "$*" = "status --json" ] || exit 9
echo asked >> "$HOME/{name}.asked"
pid=$(cat "$HOME/My project/{name}.pid" 2>/dev/null || echo null)
cat <<END
{{"sessions": [
 {{"session_id": "s1", "state": "IDLE", "title": "Named by {name}", "cwd": "/p", "pid": $pid, "ctx_pct": 84.6}},
 {{"session_id": "{SLEEPER}", "state": "HIBERNATED", "title": "Slept in {name}", "cwd": "$HOME/My project", "pid": null, "ctx_pct": 12.0}},
 {{"session_id": "s3", "state": "SAVED", "title": "Old", "cwd": "/p", "pid": null}}]$(cat "$HOME/features" 2>/dev/null)}}
END
""")
            dash.chmod(0o755)
        read_fd, write_fd = os.pipe()
        xvfb = subprocess.Popen(
            ["Xvfb", "-displayfd", str(write_fd), "-screen", "0", "1280x760x24", "-nolisten", "tcp"],
            pass_fds=(write_fd,), stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        self.addCleanup(self.stop, xvfb)
        os.close(write_fd)
        number = os.read(read_fd, 16).decode().strip()
        os.close(read_fd)
        self.env = {
            "PATH": f"{self.home}/bin:{os.environ['PATH']}", "HOME": str(self.home), "LC_ALL": "C.UTF-8",
            "TERM": "xterm-256color", "DISPLAY": f":{number}", "LIBGL_ALWAYS_SOFTWARE": "1",
            "SDL_VIDEODRIVER": "x11", "SDL_AUDIODRIVER": "dummy", "INPUTRC": "/dev/null",
            "GDK_BACKEND": "x11", "GSETTINGS_BACKEND": "memory",
        }

    @staticmethod
    def stop(proc: subprocess.Popen) -> None:
        proc.terminate()
        try:
            proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait()

    def x(self, *args: object) -> str:
        return subprocess.run(["xdotool", *map(str, args)], env=self.env, check=True, timeout=15,
                              capture_output=True, text=True).stdout

    def start(self, *args: object, cwd: Path) -> None:
        console = subprocess.Popen(
            [str(CONSOLE_BIN), "--shell", str(SHELL_BIN), *map(str, args)],
            cwd=cwd, env=self.env, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )
        self.addCleanup(self.stop, console)
        self.x("search", "--sync", "--onlyvisible", "--name", "IZhyll Console", "windowfocus", "--sync")
        time.sleep(0.8)

    def click(self, at: tuple[int, int]) -> None:
        self.x("mousemove", *at)
        time.sleep(0.15)
        self.x("click", 1)
        time.sleep(0.4)

    def shot(self, name: str) -> None:
        if SHOT_DIR:
            subprocess.run(["import", "-window", "root", f"{SHOT_DIR}/{name}.png"], env=self.env, check=True)

    def wait_text(self, path: Path) -> str:
        for _ in range(60):
            if path.exists() and path.read_text().endswith("\n"):
                return path.read_text().strip()
            time.sleep(0.1)
        self.fail(f"{path} was never written")

    def pick(self, row: tuple[int, int], title: str = "Which folder") -> None:
        """Chooses a row of the GNOME dialog, which opens in the top left corner."""
        window = self.x("search", "--sync", "--onlyvisible", "--name", title).split()[0]
        time.sleep(1)
        self.x("windowfocus", "--sync", window)
        self.click(row)
        self.shot("dialog")
        self.x("key", "alt+o")
        time.sleep(0.8)

    def test_menu_starts_sessions_in_the_shown_folder(self) -> None:
        self.start(self.project, cwd=self.home)
        self.click(PLUS)
        self.shot("menu")
        self.click(MENU_CLAUDE)
        self.assertEqual(self.wait_text(self.project / "started"), str(self.project))
        self.assertFalse((self.home / "outside").exists(), "the session wrote outside its folder")
        asked = self.home / "claude-dash.asked"
        for _ in range(60):
            if asked.exists() and len(asked.read_text().splitlines()) >= 2:
                break
            time.sleep(0.1)
        else:
            self.fail("the console did not ask claude-dash about the new agent")
        time.sleep(0.6)
        self.shot("claude-waiting")
        # From the agent's session, the menu offers the agent's folder. A plain terminal is read only.
        self.click(PLUS)
        self.click(MENU_TERMINAL)
        time.sleep(0.6)
        self.x("type", "--delay", 8, "echo no > readonly")
        self.x("key", "Return")
        time.sleep(0.6)
        self.shot("terminal")
        self.assertFalse((self.project / "readonly").exists())

    def new_dash(self) -> None:
        (self.home / "features").write_text(', "features": ["izhyll"]')

    def wait_dashes(self) -> None:
        for name in ("claude-dash", "agy-dash"):
            self.wait_text(self.home / f"{name}.asked")
        time.sleep(0.6)

    def test_claude_starts_under_a_dash_that_stays_outside(self) -> None:
        self.new_dash()
        self.start(self.project, cwd=self.home)
        self.wait_dashes()
        self.click(PLUS)
        self.click(MENU_CLAUDE)
        self.assertEqual(self.wait_text(self.project / "started"), str(self.project))
        self.assertEqual((self.project / "claude-dash.run").read_text(), f"run --izhyll {SHELL_BIN} --cwd {self.project} --\n")
        self.assertTrue((self.home / "claude-dash.outside").exists(), "the supervisor was locked in")
        self.assertFalse((self.home / "outside").exists(), "the session wrote outside its folder")

    def test_a_click_wakes_a_sleeping_claude_once(self) -> None:
        self.new_dash()
        self.start(cwd=self.home)
        self.wait_dashes()
        self.shot("asleep")
        self.click(ASLEEP_CLAUDE)
        self.assertEqual(self.wait_text(self.project / "started"), str(self.project))
        self.assertEqual((self.project / "args").read_text().strip(), f"--resume {SLEEPER}")
        self.assertFalse((self.home / "outside").exists(), "the session wrote outside its folder")
        self.shot("awake")
        self.click(ASLEEP_CLAUDE)
        time.sleep(0.6)
        self.assertEqual(len((self.project / "claude-dash.run").read_text().splitlines()), 1)

    def test_a_click_wakes_a_sleeping_agy_inside(self) -> None:
        self.start(cwd=self.home)
        self.wait_dashes()
        # This claude-dash cannot do it yet, so its row does nothing.
        self.click(ASLEEP_CLAUDE)
        self.click(ASLEEP_AGY)
        self.assertEqual(self.wait_text(self.project / "started"), str(self.project))
        self.assertEqual((self.project / "args").read_text().strip(), f"--conversation {SLEEPER}")
        self.assertFalse((self.home / "agy-dash.outside").exists(), "agy-dash ran outside izhyll")
        self.assertFalse((self.project / "claude-dash.run").exists())

    def test_the_panel_opens_once_unprotected_and_gets_no_stray_keys(self) -> None:
        self.env["TMUX"] = "/tmp/outer,1,0"
        self.start(self.project, cwd=self.home)
        self.wait_dashes()
        self.click(PLUS)
        self.shot("menu-panel")
        self.click(MENU_PANEL)
        panel = self.home / "claude-dash.panel"
        self.assertEqual(self.wait_text(panel), "[]", "the panel was locked in or took the outer tmux")
        time.sleep(0.8)
        self.shot("panel")
        # Neither the permission nor the undo command may type into it.
        self.click(PERMISSION)
        self.x("key", "ctrl+shift+u")
        time.sleep(0.4)
        self.x("type", "q")
        time.sleep(0.4)
        self.assertEqual((self.home / "claude-dash.keys").read_text(), "q")
        # A session opened from the panel is protected as ever, and the panel opens only once.
        self.click(PLUS)
        self.click(MENU_TERMINAL)
        time.sleep(0.6)
        self.run_line("echo no > ../outside")
        self.assertFalse((self.home / "outside").exists())
        self.click(PLUS)
        self.click(MENU_PANEL)
        time.sleep(0.6)
        self.x("type", "z")
        time.sleep(0.4)
        self.assertEqual((self.home / "claude-dash.keys").read_text(), "qz")
        self.assertEqual(panel.read_text(), "[]\n")

    def test_menu_starts_agy(self) -> None:
        self.start(self.project, cwd=self.home)
        self.click(PLUS)
        self.click(MENU_AGY)
        self.assertEqual(self.wait_text(self.project / "agent"), "agy")
        self.assertFalse((self.home / "outside").exists(), "the session wrote outside its folder")
        time.sleep(2)
        self.shot("agy-waiting")

    def run_line(self, text: str) -> None:
        self.x("type", "--delay", 8, text)
        self.x("key", "Return")
        time.sleep(0.5)

    def test_the_permission_button_switches_a_terminal_both_ways(self) -> None:
        self.start(self.project, cwd=self.home)
        self.run_line("echo no > first")
        self.assertFalse((self.project / "first").exists())
        self.x("type", "half written")
        self.click(PERMISSION)
        time.sleep(0.6)
        # The history came along: the command that was denied works now.
        self.x("key", "Up", "Return")
        time.sleep(0.5)
        self.assertEqual((self.project / "first").read_text(), "no\n")
        self.run_line("echo yes > second")
        self.run_line("echo no > ../outside")
        self.shot("can-edit")
        self.assertEqual((self.project / "second").read_text(), "yes\n")
        self.assertFalse((self.home / "outside").exists(), "it wrote outside its folder")
        self.click(PERMISSION)
        time.sleep(0.6)
        self.run_line("echo no > third")
        self.shot("read-only-again")
        self.assertFalse((self.project / "third").exists())

    def test_the_permission_button_never_stops_what_is_running(self) -> None:
        self.start("--workspace-dev", self.project, self.project, cwd=self.home)
        self.run_line("sh -c 'sleep 4; echo done > finished'")
        self.click(PERMISSION)
        self.assertEqual(self.wait_text(self.project / "finished"), "done")
        self.run_line("echo yes > after")
        self.assertTrue((self.project / "after").exists())

    @unittest.skipUnless(os.path.exists("/usr/bin/zenity"), "zenity not installed")
    def test_writing_from_home_asks_for_a_project(self) -> None:
        self.start("--hud", cwd=self.home)
        self.shot("hud")
        self.click(PERMISSION_HUD)
        self.pick(PROJECT_ROW)
        self.x("search", "--onlyvisible", "--name", "IZhyll Console", "windowfocus")
        time.sleep(0.4)
        self.run_line("echo yes > written")
        self.shot("hud-can-edit")
        self.assertTrue((self.project / "written").exists())

    def test_folder_that_does_not_exist_is_an_error(self) -> None:
        bad = subprocess.run([str(CONSOLE_BIN), str(self.home / "missing")], env=self.env, cwd=self.home,
                             capture_output=True, text=True, timeout=15)
        self.assertEqual(bad.returncode, 2)
        self.assertIn("missing", bad.stderr)

    @unittest.skipUnless(os.path.exists("/usr/bin/zenity"), "zenity not installed")
    def test_an_agent_in_home_asks_for_a_folder_first(self) -> None:
        self.start(cwd=self.home)
        self.click(PLUS)
        self.click(MENU_CLAUDE)
        self.pick(PROJECT_ROW)
        self.assertEqual(self.wait_text(self.project / "started"), str(self.project))
        self.assertFalse((self.home / "started").exists())

    @unittest.skipUnless(os.path.exists("/usr/bin/zenity"), "zenity not installed")
    def test_the_folder_button_and_ruta_move_the_terminal(self) -> None:
        log = self.home / "receipts.jsonl"
        self.start("--receipts", log, cwd=self.home)
        self.x("type", "half written")
        self.click(FOLDER_CHIP)
        self.pick(PROJECT_ROW)
        self.shot("moved")
        self.x("search", "--onlyvisible", "--name", "IZhyll Console", "windowfocus")
        self.x("type", "--delay", 8, "true first")
        self.x("key", "Return")
        time.sleep(0.4)
        self.x("type", "--delay", 8, "ruta ..")
        self.x("key", "Return")
        self.pick(OTHER_ROW, "carpeta")
        self.x("search", "--onlyvisible", "--name", "IZhyll Console", "windowfocus")
        self.x("type", "--delay", 8, "true second")
        self.x("key", "Return")
        time.sleep(0.6)
        self.shot("ruta")
        text = log.read_text()
        for word, folder in (("first", self.project), ("second", self.other)):
            line = next((line for line in text.splitlines() if f'"{word}"' in line), "")
            self.assertIn(f'"cwd":"{folder}"', line)


if __name__ == "__main__":
    unittest.main()
