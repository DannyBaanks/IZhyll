#!/usr/bin/env python3
"""Zero-dependency client for IZhyll's persistent JSONL v1 agent protocol."""

from __future__ import annotations

import argparse
from dataclasses import asdict, dataclass
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import threading
import unittest
from typing import Any, Mapping, Sequence


@dataclass(frozen=True)
class AgentResponse:
    v: int
    id: str
    ok: bool
    action: str
    decision: str
    reason: str
    exit_code: int
    timed_out: bool
    truncated: bool
    stdout: str
    stderr: str
    receipt_hash: str | None

    @classmethod
    def from_dict(cls, d: dict) -> "AgentResponse":
        if not isinstance(d, dict):
            raise IzhyllProtocolError("agent response must be a JSON object")
        required = {
            "v": int,
            "id": str,
            "ok": bool,
            "action": str,
            "decision": str,
            "reason": str,
            "exit_code": int,
            "timed_out": bool,
            "truncated": bool,
            "stdout": str,
            "stderr": str,
        }
        for name, expected in required.items():
            value = d.get(name)
            if expected is int:
                valid = type(value) is int
            else:
                valid = isinstance(value, expected)
            if not valid:
                raise IzhyllProtocolError(f"agent response has invalid {name!r}")
        if d["v"] != 1:
            raise IzhyllProtocolError(f"unsupported agent protocol version {d['v']!r}")
        receipt_hash = d.get("receipt_hash")
        if receipt_hash is not None and not isinstance(receipt_hash, str):
            raise IzhyllProtocolError("agent response has invalid 'receipt_hash'")
        return cls(
            v=d["v"],
            id=d["id"],
            ok=d["ok"],
            action=d["action"],
            decision=d["decision"],
            reason=d["reason"],
            exit_code=d["exit_code"],
            timed_out=d["timed_out"],
            truncated=d["truncated"],
            stdout=d["stdout"],
            stderr=d["stderr"],
            receipt_hash=receipt_hash,
        )


class IzhyllError(Exception):
    """Base exception for client, process, and agent errors."""


class IzhyllProtocolError(IzhyllError):
    """The agent process returned data outside JSONL v1's contract."""


class IzhyllPolicyDenied(IzhyllError):
    """The policy denied a request made with ``check=True``."""

    def __init__(self, response: AgentResponse):
        self.response = response
        super().__init__(f"IZhyll policy denied {response.action}: {response.reason}")


class IzhyllSession:
    """A persistent, serialized request/response session with ``izhyll --agent``."""

    _VALID_MODES = ("readonly", "workspace_safe", "workspace_dev")

    def __init__(
        self,
        workspace: str | os.PathLike[str] | None = None,
        *,
        mode: str = "readonly",
        allow_write: Sequence[str | os.PathLike[str]] = (),
        receipts: str | os.PathLike[str] | None = None,
        binary: str | os.PathLike[str] | None = None,
        cwd: str | os.PathLike[str] | None = None,
        env: Mapping[str, str] | None = None,
    ):
        if mode not in self._VALID_MODES:
            raise ValueError(f"mode must be one of {', '.join(self._VALID_MODES)}")
        self.workspace = os.fspath(workspace) if workspace is not None else None
        self.mode = mode
        self.allow_write = tuple(os.fspath(path) for path in allow_write)
        self.receipts = os.fspath(receipts) if receipts is not None else None
        self.cwd = os.fspath(cwd) if cwd is not None else None
        self.env = dict(env) if env is not None else None
        self.binary = self._resolve_binary(binary)
        self._process: subprocess.Popen[bytes] | None = None
        self._stderr_bytes = bytearray()
        self._stderr_lock = threading.Lock()
        self._stderr_thread: threading.Thread | None = None
        self._request_lock = threading.RLock()
        self._next_id = 1

    def _resolve_binary(self, binary: str | os.PathLike[str] | None) -> str:
        configured = None
        if self.env is not None:
            configured = self.env.get("IZHYLL_BIN")
        if not configured:
            configured = os.environ.get("IZHYLL_BIN")
        candidate = binary if binary is not None else configured
        if candidate is not None:
            resolved = os.path.abspath(os.fspath(candidate))
            if not os.path.isfile(resolved) or not os.access(resolved, os.X_OK):
                raise IzhyllError(f"IZhyll binary is not executable: {resolved}")
            return resolved

        repo_binary = Path(__file__).resolve().parent.parent / "zig-out" / "bin" / "izhyll"
        if repo_binary.is_file() and os.access(repo_binary, os.X_OK):
            return str(repo_binary)
        found = shutil.which("izhyll")
        if found:
            return os.path.abspath(found)
        raise IzhyllError(
            "could not find izhyll; pass binary=, set IZHYLL_BIN, or add it to PATH"
        )

    def _command(self) -> list[str]:
        command = [self.binary]
        if self.mode == "readonly":
            command.append("--readonly")
        elif self.mode == "workspace_safe":
            if self.workspace is not None:
                command.extend(("--workspace", self.workspace))
        else:
            if self.workspace is not None:
                command.extend(("--workspace-dev", self.workspace))
        for path in self.allow_write:
            command.extend(("--allow-write", path))
        if self.receipts is not None:
            command.extend(("--receipts", self.receipts))
        command.append("--agent")
        return command

    def start(self) -> "IzhyllSession":
        with self._request_lock:
            if self._process is not None:
                if self._process.poll() is None:
                    return self
                raise IzhyllError(
                    f"IZhyll agent exited with status {self._process.returncode}: "
                    f"{self._stderr_text()}"
                )
            try:
                self._process = subprocess.Popen(
                    self._command(),
                    cwd=self.cwd,
                    env=self.env,
                    stdin=subprocess.PIPE,
                    stdout=subprocess.PIPE,
                    stderr=subprocess.PIPE,
                    bufsize=0,
                )
            except OSError as exc:
                raise IzhyllError(f"could not start IZhyll agent: {exc}") from exc
            assert self._process.stderr is not None
            self._stderr_thread = threading.Thread(
                target=self._drain_stderr,
                args=(self._process.stderr,),
                name="izhyll-stderr",
                daemon=True,
            )
            self._stderr_thread.start()
            return self

    def _drain_stderr(self, stream: Any) -> None:
        while True:
            try:
                chunk = stream.read(4096)
            except OSError:
                return
            if not chunk:
                return
            with self._stderr_lock:
                remaining = 65536 - len(self._stderr_bytes)
                if remaining > 0:
                    self._stderr_bytes.extend(chunk[:remaining])

    def _stderr_text(self) -> str:
        with self._stderr_lock:
            return self._stderr_bytes.decode("utf-8", errors="replace").strip()

    def close(self) -> None:
        with self._request_lock:
            process = self._process
            if process is None:
                return
            if process.stdin is not None:
                try:
                    process.stdin.close()
                except OSError:
                    pass
            try:
                process.wait(timeout=2.0)
            except subprocess.TimeoutExpired:
                process.terminate()
                try:
                    process.wait(timeout=1.0)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait()
            for stream in (process.stdout, process.stderr):
                if stream is not None:
                    try:
                        stream.close()
                    except OSError:
                        pass
            if self._stderr_thread is not None:
                self._stderr_thread.join(timeout=0.2)
            self._process = None

    def __enter__(self) -> "IzhyllSession":
        return self.start()

    def __exit__(self, exc_type: Any, exc: Any, traceback: Any) -> None:
        self.close()

    def _request(self, action: str, *, check: bool = False, **values: Any) -> AgentResponse:
        with self._request_lock:
            self.start()
            assert self._process is not None
            process = self._process
            assert process.stdin is not None and process.stdout is not None
            request_id = f"req-{self._next_id}"
            self._next_id += 1
            request = {"v": 1, "id": request_id, "action": action, **values}
            try:
                line = json.dumps(request, ensure_ascii=False, separators=(",", ":"))
                process.stdin.write(line.encode("utf-8") + b"\n")
                process.stdin.flush()
                response_line = process.stdout.readline()
            except (BrokenPipeError, OSError, UnicodeError, ValueError) as exc:
                raise IzhyllProtocolError(
                    f"failed to exchange JSONL with IZhyll: {exc}; {self._stderr_text()}"
                ) from exc
            if not response_line:
                raise IzhyllProtocolError(
                    "IZhyll agent closed stdout before replying; " + self._stderr_text()
                )
            if len(response_line) > 8 * 1024 * 1024:
                raise IzhyllProtocolError("IZhyll response line exceeded 8 MiB")
            try:
                decoded = json.loads(response_line)
            except (json.JSONDecodeError, UnicodeDecodeError) as exc:
                raise IzhyllProtocolError(f"IZhyll returned invalid JSON: {exc}") from exc
            response = AgentResponse.from_dict(decoded)
            if response.id != request_id:
                raise IzhyllProtocolError(
                    f"response id mismatch: expected {request_id!r}, got {response.id!r}"
                )
            if response.action != action:
                raise IzhyllProtocolError(
                    f"response action mismatch: expected {action!r}, got {response.action!r}"
                )
            if check and response.decision == "deny":
                raise IzhyllPolicyDenied(response)
            if check and not response.ok:
                raise IzhyllError(
                    f"IZhyll {response.action} failed ({response.exit_code}): {response.reason}"
                )
            return response

    @staticmethod
    def _argv_values(argv: Sequence[str]) -> list[str]:
        if isinstance(argv, (str, bytes)):
            raise TypeError("argv must be a sequence of strings, not a string")
        result = list(argv)
        if not result:
            raise ValueError("argv must contain at least the executable")
        if any(not isinstance(arg, str) for arg in result):
            raise TypeError("argv entries must all be strings")
        return result

    def ping(self) -> AgentResponse:
        return self._request("ping")

    def workspace_info(self) -> dict:
        response = self._request("workspace")
        try:
            info = json.loads(response.stdout)
        except json.JSONDecodeError as exc:
            raise IzhyllProtocolError(f"workspace response is not valid JSON: {exc}") from exc
        if not isinstance(info, dict):
            raise IzhyllProtocolError("workspace response must contain a JSON object")
        return info

    def preview(self, argv: Sequence[str], *, cwd: str | None = None) -> AgentResponse:
        values: dict[str, Any] = {"argv": self._argv_values(argv)}
        if cwd is not None:
            values["cwd"] = cwd
        return self._request("preview", **values)

    def exec_argv(
        self,
        argv: Sequence[str],
        *,
        cwd: str | None = None,
        timeout_ms: int | None = None,
        max_output_bytes: int | None = None,
        check: bool = False,
    ) -> AgentResponse:
        values: dict[str, Any] = {"argv": self._argv_values(argv)}
        if cwd is not None:
            values["cwd"] = cwd
        if timeout_ms is not None:
            values["timeout_ms"] = timeout_ms
        if max_output_bytes is not None:
            values["max_output_bytes"] = max_output_bytes
        return self._request("exec_argv", check=check, **values)

    def exec_shell(
        self,
        command: str,
        *,
        cwd: str | None = None,
        timeout_ms: int | None = None,
        max_output_bytes: int | None = None,
        check: bool = False,
    ) -> AgentResponse:
        if not isinstance(command, str):
            raise TypeError("command must be a string")
        values: dict[str, Any] = {"command": command}
        if cwd is not None:
            values["cwd"] = cwd
        if timeout_ms is not None:
            values["timeout_ms"] = timeout_ms
        if max_output_bytes is not None:
            values["max_output_bytes"] = max_output_bytes
        return self._request("exec_shell", check=check, **values)

    def verify_receipts(self) -> dict:
        if self.receipts is None:
            raise IzhyllError("verify_receipts requires a receipts path")
        try:
            result = subprocess.run(
                [self.binary, "--verify-receipts", self.receipts],
                cwd=self.cwd,
                env=self.env,
                check=False,
                capture_output=True,
                text=True,
                encoding="utf-8",
                errors="replace",
            )
        except OSError as exc:
            raise IzhyllError(f"could not verify IZhyll receipts: {exc}") from exc
        if result.returncode != 0:
            detail = result.stderr.strip() or result.stdout.strip()
            raise IzhyllError(f"IZhyll receipt verification failed: {detail}")
        try:
            report = json.loads(result.stdout)
        except json.JSONDecodeError as exc:
            raise IzhyllProtocolError(f"receipt verifier returned invalid JSON: {exc}") from exc
        if (
            not isinstance(report, dict)
            or type(report.get("count")) is not int
            or not isinstance(report.get("head_hash"), str)
        ):
            raise IzhyllProtocolError("receipt verifier returned an invalid report")
        return {"count": report["count"], "head_hash": report["head_hash"]}


class IzhyllClientTests(unittest.TestCase):
    """Integration tests use only disposable roots created under TemporaryDirectory."""

    def setUp(self) -> None:
        import tempfile

        self._temp = tempfile.TemporaryDirectory()
        self.addCleanup(self._temp.cleanup)
        self.base = Path(self._temp.name)
        self.binary = IzhyllSession().binary

    def test_persistent_jsonl_receipts_timeout_and_bounds(self) -> None:
        workspace = self.base / "workspace"
        workspace.mkdir()
        receipts = self.base / "receipts.jsonl"
        session = IzhyllSession(
            workspace,
            mode="workspace_dev",
            receipts=receipts,
            binary=self.binary,
            cwd=workspace,
        )
        with session as sh:
            self.assertEqual(sh.ping().stdout, "pong")
            self.assertEqual(sh.workspace_info()["mode"], "workspace_dev")
            preview = sh.preview(["/usr/bin/printf", "%s", "preview"])
            self.assertEqual(preview.action, "preview")
            self.assertEqual(preview.decision, "allow")
            self.assertEqual(
                sh.exec_argv(["/usr/bin/printf", "<%s>\\n", "ISyCo Git"], check=True).stdout,
                "<ISyCo Git>\n",
            )
            self.assertEqual(sh.exec_shell("echo shell-ok", check=True).stdout, "shell-ok\n")

            for index in range(24):
                result = sh.exec_argv(
                    ["/usr/bin/printf", "turn-%02d\\n", str(index)], check=True
                )
                self.assertEqual(result.stdout, f"turn-{index:02d}\n")
                self.assertEqual(result.id, f"req-{index + 6}")

            timed = sh.exec_argv(["/bin/sleep", "10"], timeout_ms=120)
            self.assertTrue(timed.timed_out)
            self.assertEqual(timed.exit_code, 124)
            self.assertEqual(sh.ping().stdout, "pong")

            truncated = sh.exec_argv(
                ["/usr/bin/printf", "%s", "0123456789abcdefghijklmnopqrstuvwxyz"],
                max_output_bytes=16,
            )
            self.assertTrue(truncated.truncated)
            self.assertEqual(truncated.stdout, "0123456789abcdef")

            secret = "OPENAI_API_KEY=sk-secret-123"
            secret_result = sh.exec_argv(["/usr/bin/printf", "%s", secret], check=True)
            self.assertEqual(secret_result.stdout, secret)

        journal = receipts.read_text(encoding="utf-8")
        self.assertNotIn("sk-secret-123", journal)
        report = session.verify_receipts()
        self.assertGreaterEqual(report["count"], 29)
        self.assertEqual(len(report["head_hash"]), 64)

    def test_incident_defenses_in_disposable_isyco_topology(self) -> None:
        """Cover CLAUDE-INCIDENT-20261217-001 and CLAUDE-INCIDENT-20261219-002."""
        sibling = self.base / "ISyCo"
        workspace = self.base / "ISyCo Git" / "ZiGit-u2-pack"
        scratch = workspace / ".scratch" / "r9"
        sibling.mkdir()
        scratch.mkdir(parents=True)
        precious = sibling / "precious.txt"
        precious.write_text("do not delete", encoding="utf-8")
        (scratch / "scratch.txt").write_text("scratch", encoding="utf-8")

        with IzhyllSession(
            workspace,
            mode="workspace_dev",
            binary=self.binary,
            cwd=workspace,
        ) as sh:
            with self.assertRaises(IzhyllPolicyDenied) as denied_argv:
                sh.exec_argv(["rm", "-rf", str(sibling)], check=True)
            self.assertEqual(denied_argv.exception.response.decision, "deny")
            self.assertTrue(precious.exists())

            with self.assertRaises(IzhyllPolicyDenied) as denied_shell:
                sh.exec_shell(
                    "R=$PWD/.scratch/r9; rm -rf $R", cwd=str(workspace), check=True
                )
            self.assertEqual(denied_shell.exception.response.decision, "deny")
            self.assertTrue((scratch / "scratch.txt").exists())

            child = (
                "import errno,os\n"
                f"try: os.unlink({str(precious)!r})\n"
                "except PermissionError as e:\n"
                " assert e.errno == errno.EACCES\n"
                " print('EACCES')\n"
                "else: raise SystemExit('kernel allowed sibling delete')\n"
            )
            kernel = sh.exec_argv(
                ["python3", "-I", "-B", "-c", child], check=True
            )
            self.assertEqual(kernel.stdout.strip(), "EACCES")
            self.assertTrue(precious.exists())

    def test_cli_and_concurrent_requests_keep_response_order(self) -> None:
        import concurrent.futures

        workspace = self.base / "parallel"
        workspace.mkdir()
        with IzhyllSession(workspace, mode="workspace_dev", binary=self.binary, cwd=workspace) as sh:
            with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
                results = list(
                    pool.map(
                        lambda number: sh.exec_argv(
                            ["/usr/bin/printf", "%s", str(number)], check=True
                        ),
                        range(24),
                    )
                )
            self.assertEqual({response.stdout for response in results}, {str(i) for i in range(24)})
            self.assertEqual(len({response.id for response in results}), 24)

        cli = subprocess.run(
            [
                sys.executable,
                "-I",
                str(Path(__file__).resolve()),
                "--binary",
                self.binary,
                "--mode",
                "workspace_dev",
                "--workspace",
                str(workspace),
                "--cwd",
                str(workspace),
                "--exec-argv",
                "--",
                "/usr/bin/printf",
                "<%s>\\n",
                "ISyCo Git",
            ],
            cwd=workspace,
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(cli.returncode, 0, cli.stderr)
        self.assertEqual(json.loads(cli.stdout)["stdout"], "<ISyCo Git>\n")


def _self_test() -> int:
    import unittest

    suite = unittest.defaultTestLoader.loadTestsFromTestCase(IzhyllClientTests)
    result = unittest.TextTestRunner(verbosity=2).run(suite)
    return 0 if result.wasSuccessful() else 1


def main(argv: Sequence[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--self-test", action="store_true")
    parser.add_argument("--mode", choices=IzhyllSession._VALID_MODES, default="readonly")
    parser.add_argument("--workspace")
    parser.add_argument("--allow-write", action="append", default=[])
    parser.add_argument("--receipts")
    parser.add_argument("--binary")
    parser.add_argument("--cwd")
    parser.add_argument("--timeout-ms", type=int)
    parser.add_argument("--max-output-bytes", type=int)
    parser.add_argument("--check", action="store_true")
    parser.add_argument("--exec-argv", action="store_true")
    parser.add_argument("--exec-shell")
    parser.add_argument("--preview-argv", action="store_true")
    parser.add_argument("--workspace-info", action="store_true")
    parser.add_argument("--verify-receipts", action="store_true")
    parser.add_argument("argv", nargs=argparse.REMAINDER)
    args = parser.parse_args(argv)
    if args.self_test:
        return _self_test()

    choices = sum(
        bool(value)
        for value in (args.exec_argv, args.exec_shell is not None, args.preview_argv,
                      args.workspace_info, args.verify_receipts)
    )
    if choices > 1:
        parser.error("choose only one request action")
    command_argv = args.argv[1:] if args.argv[:1] == ["--"] else args.argv
    try:
        session = IzhyllSession(
            args.workspace,
            mode=args.mode,
            allow_write=args.allow_write,
            receipts=args.receipts,
            binary=args.binary,
            cwd=args.cwd,
        )
        with session as sh:
            if args.verify_receipts:
                result: Any = sh.verify_receipts()
            elif args.workspace_info:
                result = sh.workspace_info()
            elif args.exec_shell is not None:
                result = asdict(
                    sh.exec_shell(
                        args.exec_shell,
                        timeout_ms=args.timeout_ms,
                        max_output_bytes=args.max_output_bytes,
                        check=args.check,
                    )
                )
            elif args.exec_argv:
                if not command_argv:
                    parser.error("--exec-argv requires an argv after --")
                result = asdict(
                    sh.exec_argv(
                        command_argv,
                        timeout_ms=args.timeout_ms,
                        max_output_bytes=args.max_output_bytes,
                        check=args.check,
                    )
                )
            elif args.preview_argv:
                if not command_argv:
                    parser.error("--preview-argv requires an argv after --")
                result = asdict(sh.preview(command_argv))
            else:
                result = asdict(sh.ping())
        print(json.dumps(result, ensure_ascii=False))
        return 0
    except IzhyllPolicyDenied as exc:
        print(json.dumps(asdict(exc.response), ensure_ascii=False), file=sys.stderr)
        return 126
    except (IzhyllError, TypeError, ValueError) as exc:
        print(f"izhyll_client: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(main())
