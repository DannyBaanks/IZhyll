"""End-to-end diagnostics on the freshly built local binary."""
import json
import os
import subprocess
import unittest

BINARY = os.getenv("IZHYLL_BIN", "./zig-out/bin/izhyll")


def invoke(*args):
    result = subprocess.run([BINARY, *args], capture_output=True, check=True, timeout=3)
    return json.loads(result.stdout)


class Diagnostics(unittest.TestCase):
    def test_typed(self):
        argv = ["printf", "%s\\n", "ISyCo Git", "", "$H", "*", "a\nb"]
        result = invoke("--preview-argv", *argv)
        self.assertEqual(result["decision"], "pending")
        self.assertEqual(result["argv"], [{"bytes": a, "origin": "typed"} for a in argv])

    def test_lex_offsets(self):
        text = 'echo "$H"\nprintf x | wc'
        tokens = invoke("--lex", text)
        self.assertEqual([t["kind"] for t in tokens],
                         ["word", "word", "newline", "word", "word", "pipe", "word"])
        self.assertEqual([text[t["start"]:t["end"]] for t in tokens],
                         ["echo", '"$H"', "\n", "printf", "x", "|", "wc"])

    def test_rejections(self):
        for args in [("--lex", 'echo "unterminated'), ("--lex", "echo x > marker"),
                     ("--preview-argv", ""), ("--preview-argv",), ("-c",),
                     ("--preview-argv", b"\xff")]:
            with self.subTest(args=args):
                result = subprocess.run([BINARY, *args], capture_output=True, timeout=3)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, b"")
                self.assertTrue(result.stderr)


if __name__ == "__main__":
    unittest.main()
