"""End-to-end diagnostics on the freshly built local binary."""
import json
import os
import subprocess
import tempfile
import unittest
from pathlib import Path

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
        self.assertEqual(
            [t["kind"] for t in tokens],
            ["word", "word", "newline", "word", "word", "pipe", "word"],
        )
        self.assertEqual(
            [text[t["start"]:t["end"]] for t in tokens],
            ["echo", '"$H"', "\n", "printf", "x", "|", "wc"],
        )

    def test_lex_redirections(self):
        text = "cat <in >out >>app 2>err 2>>err2 2>&1"
        tokens = invoke("--lex", text)
        self.assertEqual(
            [t["kind"] for t in tokens],
            [
                "word",
                "redir_in",
                "word",
                "redir_out",
                "word",
                "redir_append",
                "word",
                "redir_err",
                "word",
                "redir_err_append",
                "word",
                "redir_err_to_out",
            ],
        )

    def test_verify_receipts(self):
        with tempfile.TemporaryDirectory() as td:
            rpath = Path(td) / "receipts.jsonl"
            subprocess.run(
                [BINARY, "--receipts", str(rpath), "-c", "echo ok"],
                capture_output=True,
                check=True,
                timeout=3,
            )
            report = invoke("--verify-receipts", str(rpath))
            self.assertEqual(report["count"], 1)
            self.assertEqual(len(report["head_hash"]), 64)

            # Tampering 1 byte must fail verification with exit 2.
            raw = bytearray(rpath.read_bytes())
            idx = raw.index(b"ok")
            raw[idx] = ord("O")
            rpath.write_bytes(bytes(raw))
            bad = subprocess.run([BINARY, "--verify-receipts", str(rpath)], capture_output=True, timeout=3)
            self.assertEqual(bad.returncode, 2)

    def test_lex_bloque_c(self):
        text = "sleep 1 & cat <<EOF <<-END <<<hi"
        tokens = invoke("--lex", text)
        self.assertEqual(
            [t["kind"] for t in tokens],
            [
                "word",
                "word",
                "amp",
                "word",
                "redir_heredoc",
                "word",
                "redir_heredoc_strip",
                "word",
                "redir_herestring",
                "word",
            ],
        )

    def test_rejections(self):
        for args in [
            ("--lex", 'echo "unterminated'),
            ("--lex", "echo x <&2"),
            ("--lex", "echo x &>out"),
            ("--preview-argv", ""),
            ("--preview-argv",),
            ("-c",),
            ("--preview-argv", b"\xff"),
        ]:
            with self.subTest(args=args):
                result = subprocess.run([BINARY, *args], capture_output=True, timeout=3)
                self.assertEqual(result.returncode, 2)
                self.assertEqual(result.stdout, b"")
                self.assertTrue(result.stderr)


if __name__ == "__main__":
    unittest.main()
