#!/usr/bin/env python3
"""Console M6: Real Linux PTY + VT TUI Parity Certification Suite.

Certifies 1:1 Linux terminal behavior for interactive `izhyll`, real `tmux`,
real `htop` (alt-screen + resize + clean exit), modern AI coding agent TUI
protocols (Codex / AGY / Claude Code), and optional `izhyll-console` GPU smoke
under Xvfb.

Pure Python 3 stdlib `unittest` — zero external dependencies.
"""

from __future__ import annotations

import errno
import fcntl
import json
import os
from pathlib import Path
import pty
import re
import select
import shutil
import signal
import struct
import subprocess
import tempfile
import termios
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
IZHYLL_BIN = Path(os.getenv("IZHYLL_BIN", ROOT / "zig-out" / "bin" / "izhyll")).resolve()
CONSOLE_BIN = Path(
    os.getenv("IZHYLL_CONSOLE_BIN", ROOT / "zig-out" / "bin" / "izhyll-console")
).resolve()


def _set_winsize(fd: int, rows: int, cols: int) -> None:
    winsize = struct.pack("HHHH", rows, cols, 0, 0)
    fcntl.ioctl(fd, termios.TIOCSWINSZ, winsize)


def _vt_dump(stream: bytes, cols: int, rows: int) -> dict:
    proc = subprocess.run(
        [str(IZHYLL_BIN), "--vt-dump", str(cols), str(rows)],
        input=stream,
        capture_output=True,
        check=True,
        timeout=5,
    )
    return json.loads(proc.stdout)


def _make_ctty() -> None:
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)


class _PtySession:
    """Real Linux PTY session with non-blocking reads and deterministic cleanup."""

    def __init__(
        self,
        argv: list[str],
        *,
        rows: int,
        cols: int,
        env: dict[str, str] | None = None,
        cwd: Path | None = None,
    ) -> None:
        self.argv = argv
        self.master_fd, slave_fd = pty.openpty()
        self.proc: subprocess.Popen[bytes] | None = None
        self.captured = bytearray()
        try:
            _set_winsize(slave_fd, rows, cols)
            _set_winsize(self.master_fd, rows, cols)
            os.set_blocking(self.master_fd, False)
            self.proc = subprocess.Popen(
                argv,
                stdin=slave_fd,
                stdout=slave_fd,
                stderr=slave_fd,
                cwd=str(cwd) if cwd else None,
                env=env,
                start_new_session=True,
                preexec_fn=_make_ctty,
                close_fds=True,
            )
        except Exception:
            os.close(self.master_fd)
            self.master_fd = -1
            raise
        finally:
            os.close(slave_fd)

    def send(self, data: bytes) -> None:
        view = memoryview(data)
        sent = 0
        deadline = time.monotonic() + 3.0
        while sent < len(view):
            try:
                n = os.write(self.master_fd, view[sent:])
                if n > 0:
                    sent += n
                    continue
            except BlockingIOError:
                pass
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"timed out writing {len(data)} bytes to PTY")
            select.select([], [self.master_fd], [], min(remaining, 0.05))

    def resize(self, rows: int, cols: int) -> None:
        _set_winsize(self.master_fd, rows, cols)
        if self.proc is not None and self.proc.poll() is None:
            try:
                os.killpg(self.proc.pid, signal.SIGWINCH)
            except ProcessLookupError:
                pass

    def drain(self, timeout: float = 0.1) -> bytes:
        """Read available PTY output for up to `timeout` seconds."""
        chunk = bytearray()
        deadline = time.monotonic() + timeout
        while True:
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                break
            readable, _, _ = select.select([self.master_fd], [], [], min(remaining, 0.02))
            if not readable:
                continue
            try:
                data = os.read(self.master_fd, 65536)
            except BlockingIOError:
                continue
            except OSError as exc:
                if exc.errno == errno.EIO:
                    break
                raise
            if not data:
                break
            self.captured.extend(data)
            chunk.extend(data)
        return bytes(chunk)

    def wait_for(self, marker: bytes, *, start: int = 0, timeout: float = 3.0) -> bytes:
        return self.wait_for_pattern(re.compile(re.escape(marker)), start=start, timeout=timeout)

    def wait_for_pattern(
        self, pattern: re.Pattern[bytes], *, start: int = 0, timeout: float = 3.0
    ) -> bytes:
        deadline = time.monotonic() + timeout
        while True:
            match = pattern.search(self.captured, start)
            if match is not None:
                return bytes(self.captured[start:])
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                tail = bytes(self.captured[start:]).decode("utf-8", errors="replace")
                raise AssertionError(
                    f"timed out waiting for {pattern.pattern!r} (after {timeout:.1f}s); captured={tail[-600:]!r}"
                )
            readable, _, _ = select.select([self.master_fd], [], [], min(remaining, 0.05))
            if readable:
                try:
                    data = os.read(self.master_fd, 65536)
                except BlockingIOError:
                    continue
                except OSError as exc:
                    if exc.errno == errno.EIO:
                        tail = bytes(self.captured[start:]).decode("utf-8", errors="replace")
                        raise AssertionError(
                            f"PTY closed before seeing {pattern.pattern!r}; captured={tail[-600:]!r}"
                        ) from exc
                    raise
                if not data:
                    break
                self.captured.extend(data)
            elif self.proc is not None and self.proc.poll() is not None:
                # Drain any trailing bytes before failing.
                self.drain(0.05)
                if pattern.search(self.captured, start) is not None:
                    return bytes(self.captured[start:])
                tail = bytes(self.captured[start:]).decode("utf-8", errors="replace")
                raise AssertionError(
                    f"process exited (rc={self.proc.returncode}) before seeing {pattern.pattern!r}; "
                    f"captured={tail[-600:]!r}"
                )
        tail = bytes(self.captured[start:]).decode("utf-8", errors="replace")
        raise AssertionError(f"PTY EOF before seeing {pattern.pattern!r}; captured={tail[-600:]!r}")

    def wait_exit(self, timeout: float = 3.0) -> int:
        assert self.proc is not None
        deadline = time.monotonic() + timeout
        while True:
            rc = self.proc.poll()
            if rc is not None:
                self.drain(0.05)
                return rc
            remaining = deadline - time.monotonic()
            if remaining <= 0:
                raise TimeoutError(f"process {self.argv!r} did not exit within {timeout:.1f}s")
            self.drain(min(remaining, 0.05))

    def close(self) -> None:
        if self.proc is not None:
            if self.proc.poll() is None:
                try:
                    os.killpg(self.proc.pid, signal.SIGTERM)
                except ProcessLookupError:
                    pass
                try:
                    self.proc.wait(timeout=1.5)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(self.proc.pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
                    self.proc.wait(timeout=1.5)
            else:
                try:
                    os.killpg(self.proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            self.proc = None
        if self.master_fd >= 0:
            try:
                os.close(self.master_fd)
            except OSError:
                pass
            self.master_fd = -1

    def __enter__(self) -> _PtySession:
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()


# Interactive shells save history: keep test commands out of the user's file.
_TEST_HOME = tempfile.TemporaryDirectory(prefix="izhyll_parity_home_")


def _base_env(**overrides: str) -> dict[str, str]:
    env = os.environ.copy()
    env["HOME"] = _TEST_HOME.name
    env["TERM"] = "xterm-256color"
    env.setdefault("LANG", "C.UTF-8")
    env.update(overrides)
    return env


def _kill_tmux_server(
    tmux: str,
    sock_args: list[str],
    env: dict[str, str],
    cwd: Path,
) -> None:
    subprocess.run(
        [tmux, *sock_args, "kill-server"],
        env=env,
        cwd=str(cwd),
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
        check=False,
        timeout=3,
    )


def _start_xvfb(xvfb: str, display: str, timeout: float = 3.0) -> tuple[subprocess.Popen[str], str | None]:
    """Start Xvfb using -displayfd so readiness is exact instead of sleep-based."""
    rfd, wfd = os.pipe()
    proc = subprocess.Popen(
        [
            xvfb,
            display,
            "-screen",
            "0",
            "1280x760x24",
            "-nolisten",
            "tcp",
            "-displayfd",
            str(wfd),
        ],
        pass_fds=(wfd,),
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    os.close(wfd)
    try:
        ready, _, _ = select.select([rfd], [], [], timeout)
        if ready:
            data = os.read(rfd, 64).decode("ascii", errors="ignore").strip()
            if data.isdigit():
                return proc, f":{data}"
        return proc, None
    finally:
        os.close(rfd)


class TuiParityM6(unittest.TestCase):
    def setUp(self) -> None:
        self.assertTrue(
            IZHYLL_BIN.exists(),
            f"missing {IZHYLL_BIN}; run `zig build` or set IZHYLL_BIN",
        )

    def test_izhyll_pty_interactive_ctrl_c_resize_and_prompt(self) -> None:
        env = _base_env()
        with _PtySession(
            [str(IZHYLL_BIN), "--readonly"],
            rows=30,
            cols=100,
            env=env,
            cwd=ROOT,
        ) as pty_sess:
            # 1. Verify initial interactive prompt renders.
            pty_sess.wait_for(b"> ", timeout=3.0)

            # 2. Run printf and verify output on its own line (readline toggles
            # bracketed paste with `\x1b[?2004l\r` before output).
            mark = len(pty_sess.captured)
            pty_sess.send(b"printf 'PARITY_OK\\n'\r")
            seg = pty_sess.wait_for_pattern(re.compile(rb"[\r\n]PARITY_OK\r\n"), start=mark, timeout=3.0)
            pty_sess.wait_for(b"> ", start=mark + seg.find(b"PARITY_OK") + len(b"PARITY_OK"), timeout=3.0)

            # 3. Resize PTY (30x100 -> 42x132) + SIGWINCH and verify via `stty size`.
            pty_sess.resize(42, 132)
            mark = len(pty_sess.captured)
            pty_sess.send(b"stty size\r")
            seg = pty_sess.wait_for_pattern(re.compile(rb"[\r\n]42 132\r\n"), start=mark, timeout=3.0)
            pty_sess.wait_for(b"> ", start=mark + seg.find(b"42 132") + len(b"42 132"), timeout=3.0)

            # 4. Run sleeping subcommand, send Ctrl+C, confirm `!130 >` recovery.
            mark = len(pty_sess.captured)
            pty_sess.send(b"sleep 30\r")
            pty_sess.drain(0.15)
            pty_sess.send(b"\x03")
            pty_sess.wait_for_pattern(re.compile(rb"!130(?:\x1b\[0m)? > "), start=mark, timeout=3.0)
            self.assertIsNone(pty_sess.proc.poll(), "Ctrl+C must not kill interactive izhyll")

            # 5. Clean exit and full VT replay check at resized 132x42 geometry.
            pty_sess.send(b"exit\r")
            rc = pty_sess.wait_exit(timeout=3.0)
            self.assertEqual(rc, 130)
            transcript = bytes(pty_sess.captured)

        rep = _vt_dump(transcript, cols=132, rows=42)
        self.assertEqual(rep["cols"], 132)
        self.assertEqual(rep["rows"], 42)
        viewport = rep["viewport"]
        self.assertIn("PARITY_OK", viewport)
        self.assertIn("42 132", viewport)
        self.assertIn("!130 >", viewport)
        self.assertFalse(rep["alt_screen"])

    def test_tmux_real_pty_status_bar_and_vt_parity(self) -> None:
        tmux = shutil.which("tmux")
        if not tmux:
            self.skipTest("tmux not installed")

        socket_name = f"izhyll-parity-{os.getpid()}"
        with tempfile.TemporaryDirectory(prefix="tx_") as td:
            td_path = Path(td)
            env = _base_env(TMUX_TMPDIR=td)
            # Linux sun_path is capped at 108 bytes; fall back to a relative
            # socket inside `cwd=td` when TMPDIR is deeply nested (e.g. sandbox).
            abs_sock = td_path / f"tmux-{os.getuid()}" / socket_name
            if len(str(abs_sock).encode("utf-8")) <= 104:
                sock_args = ["-L", socket_name]
                tmux_cwd = ROOT
            else:
                sock_args = ["-S", "t.sock"]
                tmux_cwd = td_path
            try:
                created = subprocess.run(
                    [
                        tmux,
                        *sock_args,
                        "-f",
                        "/dev/null",
                        "new-session",
                        "-d",
                        "-x",
                        "100",
                        "-y",
                        "30",
                        "-c",
                        str(ROOT),
                        str(IZHYLL_BIN),
                        "--readonly",
                    ],
                    env=env,
                    cwd=str(tmux_cwd),
                    capture_output=True,
                    text=True,
                    timeout=5,
                )
                self.assertEqual(
                    created.returncode,
                    0,
                    f"tmux new-session failed: stderr={created.stderr!r}",
                )

                with _PtySession(
                    [tmux, *sock_args, "-f", "/dev/null", "attach-session"],
                    rows=30,
                    cols=100,
                    env=env,
                    cwd=tmux_cwd,
                ) as pty_sess:
                    # Wait for tmux to enter alt-screen and draw the inner izhyll prompt.
                    pty_sess.wait_for(b"\x1b[?1049h", timeout=3.0)
                    pty_sess.wait_for(b"> ", timeout=3.0)
                    mid_mark = len(pty_sess.captured)

                    pty_sess.send(b"echo TMUX_PARITY_OK\r")
                    # Wait for the output drawn by tmux into the pane.
                    pty_sess.wait_for(b"TMUX_PARITY_OK", start=mid_mark, timeout=3.0)
                    # Allow tmux to finish flushing its status line and pane redraw.
                    pty_sess.drain(0.25)
                    active_stream = bytes(pty_sess.captured)

                    # Detach cleanly via Ctrl+B d.
                    pty_sess.send(b"\x02d")
                    rc = pty_sess.wait_exit(timeout=3.0)
                    self.assertEqual(rc, 0)
                    full_stream = bytes(pty_sess.captured)
            finally:
                _kill_tmux_server(tmux, sock_args, env, tmux_cwd)

        # Mid-session frame: alt-screen active, status bar + pane text intact.
        active_rep = _vt_dump(active_stream, cols=100, rows=30)
        self.assertTrue(active_rep["alt_screen"])
        active_lines = active_rep["viewport"].splitlines()
        self.assertEqual(len(active_lines), 30)
        self.assertIn("TMUX_PARITY_OK", active_rep["viewport"])
        # Default tmux status bar sits on the bottom row (row 29).
        status_row = active_lines[-1]
        self.assertTrue(status_row.strip(), "expected non-empty tmux status bar on bottom row")
        self.assertIn("[0]", status_row)
        self.assertNotIn("\ufffd", active_rep["viewport"])

        # After Ctrl+B d: tmux exits alt-screen cleanly.
        full_rep = _vt_dump(full_stream, cols=100, rows=30)
        self.assertFalse(full_rep["alt_screen"])
        self.assertIn("[detached", full_rep["viewport"])

    def test_htop_real_pty_alt_screen_and_quit(self) -> None:
        htop = shutil.which("htop")
        if not htop:
            self.skipTest("htop not installed")

        with tempfile.TemporaryDirectory(prefix="izhyll_htop_") as td:
            env = _base_env(XDG_CONFIG_HOME=td)
            with _PtySession(
                [htop],
                rows=24,
                cols=80,
                env=env,
                cwd=ROOT,
            ) as pty_sess:
                # Wait for initial TUI draw (~0.5s while actively draining PTY).
                pty_sess.drain(0.5)
                # Resize 80x24 -> 100x30 and let htop redraw.
                pty_sess.resize(30, 100)
                pty_sess.drain(0.35)
                mid_len = len(pty_sess.captured)

                # Quit cleanly with 'q'.
                pty_sess.send(b"q")
                rc = pty_sess.wait_exit(timeout=3.0)
                self.assertEqual(rc, 0)
                full_stream = bytes(pty_sess.captured)

        mid_stream = full_stream[:mid_len]
        self.assertGreater(len(mid_stream), 0, "expected htop to emit VT frames before quit")

        mid_rep = _vt_dump(mid_stream, cols=100, rows=30)
        self.assertTrue(mid_rep["alt_screen"], "expected htop mid-stream to be in alt-screen")
        self.assertTrue(mid_rep["viewport"].strip(), "expected non-empty htop viewport")
        self.assertNotIn("\ufffd", mid_rep["viewport"])

        full_rep = _vt_dump(full_stream, cols=100, rows=30)
        self.assertFalse(full_rep["alt_screen"], "expected htop quit to leave alt-screen")

    def test_ai_agent_tui_protocol_parity(self) -> None:
        # 1. Realistic Codex / AGY / Claude Code frame header & body.
        prefix = (
            b"prompt> launching agent\r\n"
            b"\x1b[?1049h"
            b"\x1b[?2026h"
            b"\x1b[?2004h"
            b"\x1b[?1000h\x1b[?1006h"
            b"\x1b[>1u"
            b"\x1b]0;Initial Title\x07"
            b"\x1b]2;IZhyll Agent Parity\x07"
            b"\x1b]7;file:///workspace/IZhyll\x1b\\"
            b"\x1b[1;1H\x1b[38;2;34;227;164m"
            + "╭──────────────────────────────────────────╮".encode()
            + b"\x1b[0m"
            + b"\x1b[2;1H\x1b[38:2::120:190:255;4:3m"
            + "│ ● Codex/AGY/Claude ⠋⠙⠹⠸ 🚀               │".encode()
            + b"\x1b[0m"
            + b"\x1b[3;1H"
            + "│   ".encode()
            + b"\x1b]8;id=doc1;https://example.invalid/izhyll\x07"
            + "IZhyll Docs".encode()
            + b"\x1b]8;;\x07"
            + " · 漢字テスト · OK          │".encode()
            + b"\x1b[4;1H"
            + "╰──────────────────────────────────────────╯".encode()
            + b"\x1b[6n\x1b[?u\x1b[c"
        )

        # Mid-frame before DEC ?2026l must report sync_output == True.
        mid_rep = _vt_dump(prefix, cols=120, rows=36)
        self.assertTrue(mid_rep["alt_screen"])
        self.assertTrue(mid_rep["sync_output"])
        self.assertTrue(mid_rep["bracketed_paste"])
        self.assertTrue(mid_rep["mouse_sgr"])
        self.assertEqual(mid_rep["kitty_kbd_flags"], 1)
        self.assertEqual(mid_rep["title"], "IZhyll Agent Parity")
        self.assertEqual(mid_rep["cwd_uri"], "file:///workspace/IZhyll")
        self.assertEqual(mid_rep["replies"], "\x1b[4;45R\x1b[?1u\x1b[?62;22c")

        # Complete frame ends synchronized output and verifies wide/box alignment.
        full_rep = _vt_dump(prefix + b"\x1b[?2026l", cols=120, rows=36)
        self.assertTrue(full_rep["alt_screen"])
        self.assertFalse(full_rep["sync_output"])
        lines = full_rep["viewport"].splitlines()
        self.assertEqual(lines[0], "╭──────────────────────────────────────────╮")
        self.assertEqual(lines[1], "│ ● Codex/AGY/Claude ⠋⠙⠹⠸ 🚀               │")
        self.assertEqual(lines[2], "│   IZhyll Docs · 漢字テスト · OK          │")
        self.assertEqual(lines[3], "╰──────────────────────────────────────────╯")
        self.assertNotIn("example.invalid", full_rep["viewport"])

        # Kitty keyboard stack pop restores flags to 0, and OSC 0 updates title.
        pop_rep = _vt_dump(
            prefix + b"\x1b[?2026l\x1b[<1u\x1b]0;After Pop\x07\x1b[?1049l",
            cols=120,
            rows=36,
        )
        self.assertEqual(pop_rep["kitty_kbd_flags"], 0)
        self.assertEqual(pop_rep["title"], "After Pop")
        self.assertFalse(pop_rep["alt_screen"])
        self.assertIn("prompt> launching agent", pop_rep["viewport"])

    def test_ai_agent_cli_versions_in_izhyll_pty(self) -> None:
        tools = [name for name in ("codex", "agy", "claude") if shutil.which(name)]
        if not tools:
            self.skipTest("none of codex, agy, or claude installed on PATH")

        env = _base_env()
        for tool in tools:
            with self.subTest(tool=tool):
                with _PtySession(
                    [str(IZHYLL_BIN), "--readonly"],
                    rows=30,
                    cols=100,
                    env=env,
                    cwd=ROOT,
                ) as pty_sess:
                    pty_sess.wait_for(b"> ", timeout=3.0)
                    mark = len(pty_sess.captured)
                    pty_sess.send(f"{tool} --version\r".encode("utf-8"))
                    # Wait for prompt to return after `<tool> --version`.
                    pty_sess.wait_for(b"IZhyll [", start=mark, timeout=6.0)
                    pty_sess.wait_for(b"> ", start=mark, timeout=3.0)
                    out = bytes(pty_sess.captured[mark:]).decode("utf-8", errors="replace")
                    pty_sess.send(b"exit\r")
                    rc = pty_sess.wait_exit(timeout=3.0)
                self.assertEqual(rc, 0, f"{tool} --version failed inside izhyll --readonly: {out!r}")
                self.assertTrue(
                    any(ch.isdigit() for ch in out),
                    f"expected version output from {tool} --version, got {out!r}",
                )

    def test_izhyll_console_binary_present_and_cli_help_safe(self) -> None:
        if not CONSOLE_BIN.exists():
            self.skipTest(f"{CONSOLE_BIN} not built")
        xvfb = shutil.which("Xvfb")
        if not xvfb:
            self.skipTest("Xvfb not installed")

        display = f":{150 + (os.getpid() % 45)}"
        xvfb_proc, ready_display = _start_xvfb(xvfb, display, timeout=3.0)
        try:
            if ready_display is None:
                xvfb_proc.terminate()
                try:
                    _, xvfb_err = xvfb_proc.communicate(timeout=3)
                except subprocess.TimeoutExpired:
                    xvfb_proc.kill()
                    _, xvfb_err = xvfb_proc.communicate()
                if (
                    "failed to create listener for unix" in xvfb_err
                    or 'Cannot open "/tmp/server-' in xvfb_err
                ):
                    self.skipTest("Xvfb cannot bind /tmp/.X11-unix in read-only sandbox")
                self.fail(f"Xvfb failed to start on {display}: stderr={xvfb_err!r}")

            env = _base_env(
                DISPLAY=ready_display,
                LIBGL_ALWAYS_SOFTWARE="1",
                SDL_VIDEODRIVER="x11",
                SDL_AUDIODRIVER="dummy",
            )
            cmd = [
                str(CONSOLE_BIN),
                "--readonly",
                "--shell",
                str(IZHYLL_BIN),
                "--theme",
                "midnight",
                "--sidebar",
                "right",
                "--smoke-frames",
                "3",
            ]
            proc = subprocess.run(
                cmd,
                cwd=str(ROOT),
                env=env,
                capture_output=True,
                text=True,
                timeout=20,
            )
            self.assertEqual(
                proc.returncode,
                0,
                f"izhyll-console failed (rc={proc.returncode}): "
                f"stdout={proc.stdout!r} stderr={proc.stderr!r}",
            )
        finally:
            if xvfb_proc.poll() is None:
                xvfb_proc.terminate()
                try:
                    xvfb_proc.communicate(timeout=3)
                except subprocess.TimeoutExpired:
                    xvfb_proc.kill()
                    xvfb_proc.communicate()
            elif xvfb_proc.stderr is not None:
                xvfb_proc.stderr.close()


if __name__ == "__main__":
    unittest.main()
