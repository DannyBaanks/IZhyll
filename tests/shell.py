"""End-to-end checks using pipes and a controlling pseudoterminal. No real deletion."""
import json
import os
from pathlib import Path
import pty
import select
import signal
import subprocess
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
BIN = Path(os.getenv("IZHYLL_BIN", ROOT / "zig-out/bin/izhyll")).resolve()
ENV = dict(PATH="/usr/bin:/bin", HOME=str(ROOT), LC_ALL="C.UTF-8",
           TERM="dumb", INPUTRC="/dev/null", IZHYLL_PROMPT="lab")


def invoke(*args, data=b"", code=0):
    result = subprocess.run([BIN, *args], cwd=ROOT, env=ENV, input=data,
                            capture_output=True, timeout=5)
    if result.returncode != code:
        raise AssertionError((args, result.returncode, result.stdout, result.stderr))
    return result


class Execution(unittest.TestCase):
    def test_real_program_and_pipeline(self):
        out = invoke("-c", "printf '%s\\n' 'hola mundo' | tr a-z A-Z | cat")
        self.assertEqual(out.stdout, b"HOLA MUNDO\n")
        self.assertEqual(invoke("-c", "yes x | head -n 1").stdout, b"x\n")

    def test_no_fallback(self):
        invoke("-c", "./src", code=126)
        invoke("-c", "missing-izhyll-executable", code=127)
        invoke("-c", "exit 17; echo bad", code=17)

    def test_script_and_stdin(self):
        expected = b"hello world\n1\n"
        path = ROOT / "tests" / "hello.izh"
        self.assertEqual(invoke(str(path)).stdout, expected)
        self.assertEqual(invoke(data=path.read_bytes()).stdout, expected)
        self.assertEqual(invoke("-c", "cat", data=b"abc").stdout, b"abc")

    def test_state(self):
        result = invoke("-c", "cd src && pwd; cd -; cd ~; pwd; cd tests | cat; pwd")
        self.assertEqual(result.stdout.decode().splitlines(),
                         [str(ROOT / "src"), str(ROOT), str(ROOT), str(ROOT)])
        result = invoke("-c", "export K='a b'; printenv K; unset K; printenv K || echo unset")
        self.assertEqual(result.stdout, b"a b\nunset\n")

    def test_failed_cd(self):
        result = invoke("-c", "cd ./no-such-subdirectory && echo bad || pwd")
        self.assertEqual(result.stdout.decode().strip(), str(ROOT))
        self.assertIn(b"cd", result.stderr)

    def test_incident_as_inert_data(self):
        h = json.loads((ROOT / "tests/incident.json").read_bytes())["H"]
        cmd = "export H='" + h + "'; printf '<%s>\\n' $H \"$H\" '$H' ''"
        self.assertEqual(invoke("-c", cmd).stdout.decode(), f"<{h}>\n<{h}>\n<$H>\n<>\n")
        invoke("-c", "echo $UNSET", code=2)
        self.assertEqual(invoke("-c", "export H=''; printf '<%s>\\n' $H").stdout, b"<>\n")

    def test_preflight(self):
        for bad in ["|", "||", "&&", ">", "&", "'broken", "$(pwd)", "*", "a; ;b"]:
            with self.subTest(bad=bad):
                self.assertEqual(invoke("-c", "echo bad; echo " + bad, code=2).stdout, b"")
        self.assertEqual(invoke(data=b"echo bad\n\x00", code=2).stdout, b"")
        self.assertEqual(invoke(data=b"echo bad\n" + b"x"*262144, code=2).stdout, b"")

    def test_policy_before_pipeline(self):
        # No operands or deletion flags. Verify evaluation stops before any stage.
        for cmd in ["'r'm", "export C=rm; $C", "echo bad | /usr/bin/unlink"]:
            result = invoke("-c", cmd, code=126)
            self.assertIn(b"RemovalOrTruncationDenied", result.stderr)
            self.assertEqual(result.stdout, b"")

    def test_landlock_descendant(self):
        # Control opens an existing file without truncating it or writing bytes.
        path = "tests/hello.izh"
        fd = os.open(ROOT / path, os.O_WRONLY)
        os.close(fd)
        child = ("import os,errno\n"
                 "try: fd=os.open('tests/hello.izh',os.O_WRONLY)\n"
                 "except PermissionError as e: assert e.errno == errno.EACCES\n"
                 "else: os.close(fd); raise AssertionError('unrestricted open')\n"
                 "print('denied')")
        result = invoke("-c", 'env python3 -I -B -c "' + child + '"')
        self.assertEqual(result.stdout, b"denied\n")

    def test_conditions(self):
        cmd = "false && echo bad || echo ok; true || echo bad && echo yes; false; echo $?"
        self.assertEqual(invoke("-c", cmd).stdout, b"ok\nyes\n1\n")
        invoke("-c", "echo a | false", code=1)


class Terminal(unittest.TestCase):
    def setUp(self):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(ROOT)
            os.execve(BIN, [str(BIN)], ENV)
        self.addCleanup(self.finish)
        self.read_until(b"] > ")

    def finish(self):
        os.close(self.fd)
        if self.pid:
            os.kill(self.pid, signal.SIGKILL)
            os.waitpid(self.pid, 0)

    def read_until(self, marker):
        output = b""
        deadline = time.monotonic() + 5
        while marker not in output:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.fd], [], [], remaining)[0]:
                self.fail((marker, output))
            output += os.read(self.fd, 8192)
        return output

    def test_history_completion_and_eof(self):
        os.write(self.fd, b"echo prueba\n")
        self.assertIn(b"\r\nprueba\r\n", self.read_until(b"] > "))
        os.write(self.fd, b"\x1b[A\n")
        self.assertIn(b"\r\nprueba\r\n", self.read_until(b"] > "))
        os.write(self.fd, b"cd sr\t\n")
        self.assertIn(b"/src] > ", self.read_until(b"] > "))
        os.write(self.fd, b"\x04")
        self.assertTrue(select.select([self.fd], [], [], 3)[0])
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            pid, status = os.waitpid(self.pid, os.WNOHANG)
            if pid:
                self.pid = None
                self.assertEqual(os.waitstatus_to_exitcode(status), 0)
                return
            time.sleep(0.02)
        self.fail("Ctrl-D timed out")

    def test_session_settings(self):
        os.write(self.fd, "export IZHYLL_PROMPT='Dany'\n".encode())
        self.read_until(b"Dany [~] > ")
        os.write(self.fd, " echo piñata\n".encode())
        self.assertIn("piñata".encode(), self.read_until(b"] > "))
        os.write(self.fd,b"history\n")
        out = self.read_until(b"] > ")
        self.assertIn(b"export IZHYLL_PROMPT",out)
        self.assertNotIn(b"echo",out)

    def test_ctrl_c_and_recovery(self):
        os.write(self.fd, b"echo discarded")
        self.read_until(b"discarded")
        os.write(self.fd, b"\x03")
        self.assertNotIn(b"discarded", self.read_until(b"!130 > "))
        os.write(self.fd, b"python3 -I -B -c 'import time;print(314*2,flush=True);time.sleep(15)'\n")
        self.read_until(b"628\r\n")
        os.write(self.fd, b"\x03")
        self.read_until(b"!130 > ")
        os.write(self.fd, b"echo $?\n")
        self.assertIn(b"\r\n130\r\n", self.read_until(b"] > "))


if __name__ == "__main__":
    unittest.main()
