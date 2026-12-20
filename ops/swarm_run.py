"""Isolated Bubblewrap + Adaption API-relay runner for IZhyll ISyCode swarm workers.

Each worker gets:
  - A fresh `--no-local` git clone with `origin` removed (cannot push or touch main).
  - Bubblewrap `--unshare-all` sandbox where `$HOME` is hidden behind an empty tmpfs and
    `/usr/bin/{rm,rmdir,unlink}` are bind-mounted to `/usr/bin/false`.
  - A local Unix-socket HTTP relay that injects the Adaption API key outside the sandbox,
    enforces the selected model and request ceiling, retries transient 429s gently,
    and records token usage receipts in `.runs/`.
"""

import argparse
import http.client
import http.server
import json
import os
import shutil
import socketserver
import sqlite3
import subprocess
import sys
import threading
import time
from pathlib import Path

PROVIDER_CONFIG = {
    "adaption": {
        "host": "api.prod.adaptionlabs.ai",
        "path": "/api/v1/chat/completions",
        "key_env": "ADAPTION_API_KEY",
        "models": {"deepseek-v4.1-flash-1017", "qwen4-35b-a3b", "glm-5.3-flash"},
    },
    "spur": {
        "host": "ai.spuric.com",
        "path": "/v1/chat/completions",
        "key_env": "SPUR_API_KEY",
        "models": {"spur-glm-5-3"},
    },
}


def load_provider_key(provider: str, root: Path) -> str:
    if provider == "adaption":
        db_uri = f"file:{Path.home()}/.local/share/opencode/opencode-local.db?mode=ro"
        with sqlite3.connect(db_uri, uri=True) as db:
            row = db.execute(
                "select json_extract(value,'$.key') from credential "
                "where integration_id='adaption' and active=1"
            ).fetchone()
        if not row or not row[0]:
            raise RuntimeError("No active Adaption credential found in opencode-local.db")
        return row[0]
    if provider == "spur":
        isycode_py = root.parent / "ISyCode/.venv/bin/python"
        isycode_src = root.parent / "ISyCode/src"
        key = subprocess.check_output(
            [
                str(isycode_py),
                "-c",
                f"import sys; sys.path.insert(0, {str(isycode_src)!r}); "
                "from isycode.config import load_api_key; "
                "print(load_api_key('spur') or '', end='')",
            ],
            text=True,
        ).strip()
        if not key:
            raise RuntimeError("No active Spur credential found in ISyCode config")
        return key
    raise RuntimeError(f"Unsupported provider: {provider}")


def run_worker(
    root: Path,
    task_name: str,
    task_file: Path,
    provider: str,
    model: str,
    max_calls: int,
    timeout_s: int,
) -> int:
    if provider not in PROVIDER_CONFIG:
        raise SystemExit(f"Unsupported provider: {provider}")
    pcfg = PROVIDER_CONFIG[provider]
    if model not in pcfg["models"]:
        raise SystemExit(f"Unsupported model for {provider}: {model} (allowed: {sorted(pcfg['models'])})")
    if not task_file.is_file():
        raise SystemExit(f"Task file not found: {task_file}")

    runs_dir = root / ".runs"
    runs_dir.mkdir(exist_ok=True)
    run_id = f"swarm-{task_name}-{time.time_ns()}"
    folder = runs_dir / run_id
    folder.mkdir(mode=0o700)

    clone = folder / "clone"
    base_sha = subprocess.check_output(
        ["git", "-C", str(root), "rev-parse", "HEAD"], text=True
    ).strip()
    subprocess.run(["git", "clone", "--no-local", "-q", str(root), str(clone)], check=True)
    subprocess.run(["git", "-C", str(clone), "remote", "remove", "origin"], check=True)
    (folder / "state").mkdir()

    address = str(folder / "api.sock")
    api_key = load_provider_key(provider, root)
    usage_totals = {"prompt_tokens": 0, "completion_tokens": 0, "total_tokens": 0}
    usage_lock = threading.Lock()

    class RelayHandler(http.server.BaseHTTPRequestHandler):
        def log_message(self, *args):
            pass

        def do_POST(self):
            n = int(self.headers.get("Content-Length", 0))
            if self.path != "/v1/chat/completions" or not (0 < n < 4_000_000):
                print(f"[{task_name}] refused {self.path[:60]} len={n}", flush=True)
                return self.send_error(403)
            raw_body = self.rfile.read(n)
            data = json.loads(raw_body)
            if data.get("model") != model:
                print(f"[{task_name}] wrong model {data.get('model')} != {model}", flush=True)
                return self.send_error(403)
            with usage_lock:
                if self.server.calls >= max_calls:
                    print(f"[{task_name}] call budget {max_calls} reached", flush=True)
                    return self.send_error(429)
                self.server.calls += 1
                call_num = self.server.calls

            print(f"[{task_name}] req #{call_num} {provider}/{model} bytes={n}", flush=True)

            # Retry up to 3 times on 429 or transient 5xx before returning to client.
            attempt = 0
            while True:
                attempt += 1
                conn = http.client.HTTPSConnection(pcfg["host"], timeout=120)
                try:
                    conn.request(
                        "POST",
                        pcfg["path"],
                        raw_body,
                        {
                            "Authorization": "Bearer " + api_key,
                            "Content-Type": "application/json",
                            "Accept": self.headers.get("Accept", "*/*"),
                        },
                    )
                    resp = conn.getresponse()
                    if resp.status in (429, 502, 503, 504) and attempt <= 3:
                        retry_after = resp.getheader("Retry-After")
                        resp.read()
                        conn.close()
                        wait_s = min(30, int(retry_after)) if (retry_after and retry_after.isdigit()) else (5 * attempt)
                        print(f"[{task_name}] HTTP {resp.status}, backoff {wait_s}s (attempt {attempt})", flush=True)
                        time.sleep(wait_s)
                        continue

                    print(f"[{task_name}] resp #{call_num} HTTP {resp.status}", flush=True)
                    self.send_response(resp.status)
                    self.send_header("Content-Type", resp.getheader("Content-Type", "application/json"))
                    if resp.getheader("Retry-After"):
                        self.send_header("Retry-After", resp.getheader("Retry-After"))
                    self.end_headers()
                    dropped_reasoning = 0
                    skip_blank = False
                    while True:
                        line = resp.readline()
                        if not line:
                            break
                        if skip_blank and line in (b"\n", b"\r\n"):
                            skip_blank = False
                            continue
                        skip_blank = False
                        if line.startswith(b"data: {"):
                            try:
                                ev = json.loads(line[6:])
                                u = ev.get("usage")
                                if isinstance(u, dict):
                                    with usage_lock:
                                        for k in ("prompt_tokens", "completion_tokens", "total_tokens"):
                                            if isinstance(u.get(k), int):
                                                usage_totals[k] += u[k]
                                choices = ev.get("choices")
                                if (
                                    isinstance(choices, list)
                                    and len(choices) == 1
                                    and isinstance(choices[0], dict)
                                    and choices[0].get("finish_reason") is None
                                    and not u
                                ):
                                    delta = choices[0].get("delta")
                                    if (
                                        isinstance(delta, dict)
                                        and not delta.get("content")
                                        and not delta.get("tool_calls")
                                        and (
                                            "reasoning_content" in delta
                                            or "reasoning" in delta
                                            or not delta
                                        )
                                    ):
                                        dropped_reasoning += 1
                                        skip_blank = True
                                        if dropped_reasoning % 128 == 0:
                                            self.wfile.write(b": keepalive\n\n")
                                            self.wfile.flush()
                                        continue
                            except ValueError:
                                pass
                        self.wfile.write(line)
                    if dropped_reasoning:
                        print(f"[{task_name}] filtered {dropped_reasoning} reasoning SSE frames", flush=True)
                    conn.close()
                    break
                except (BrokenPipeError, ConnectionResetError):
                    conn.close()
                    print(f"[{task_name}] client disconnected mid-stream", flush=True)
                    return
                except Exception as exc:
                    conn.close()
                    if attempt <= 2:
                        print(f"[{task_name}] relay error {exc!r}, retry {attempt}", flush=True)
                        time.sleep(3 * attempt)
                        continue
                    print(f"[{task_name}] relay fatal {exc!r}", flush=True)
                    try:
                        return self.send_error(502)
                    except (BrokenPipeError, ConnectionResetError):
                        return

    class UnixRelayServer(socketserver.ThreadingUnixStreamServer):
        calls = 0

        def finish_request(self, request, client_address):
            self.RequestHandlerClass(request, ("127.0.0.1", 0), self)

    server = UnixRelayServer(address, RelayHandler)
    threading.Thread(target=server.serve_forever, daemon=True).start()

    client = root.parent / "ISyCode"
    zig_dir = Path(shutil.which("zig")).resolve().parent
    ziggrep_bin = Path(shutil.which("ziggrep")).resolve()

    cmd = [
        "bwrap",
        "--unshare-all",
        "--die-with-parent",
        "--new-session",
        "--clearenv",
        "--ro-bind", "/usr", "/usr",
        "--symlink", "usr/bin", "/bin",
        "--symlink", "usr/lib", "/lib",
        "--symlink", "usr/lib64", "/lib64",
        "--proc", "/proc",
        "--dev", "/dev",
        "--tmpfs", "/tmp",
        "--tmpfs", "/home",
        "--dir", "/home/worker",
        "--dir", "/run",
        "--dir", "/etc",
    ]
    for src, dest in [
        ("/etc/passwd", "/etc/passwd"),
        ("/etc/group", "/etc/group"),
        (client / "src", "/opt/client/src"),
        (client / "scripts/isycode", "/opt/client/scripts/isycode"),
        (client / ".venv", "/opt/client/.venv"),
        (zig_dir, "/opt/zig"),
        (ziggrep_bin, "/tools/ziggrep"),
        (address, "/run/api.sock"),
        (task_file.resolve(), "/task.md"),
    ]:
        cmd += ["--ro-bind", str(src), dest]

    cmd += [
        "--bind", str(clone), "/work",
        "--bind", str(folder / "state"), "/state",
        "--chdir", "/work",
        "--symlink", "/opt/client/scripts/isycode", "/tools/isycode",
    ]
    for blocked in ("rm", "rmdir", "unlink"):
        cmd += ["--ro-bind", "/usr/bin/false", "/usr/bin/" + blocked]

    env_vars = {
        "PATH": "/tools:/opt/zig:/usr/bin",
        "HOME": "/home/worker",
        "XDG_STATE_HOME": "/state",
        "USER": "worker",
        "LANG": "C.UTF-8",
        "SHELL": "/bin/bash",
        "ISYCODE_BASE_URL": "http://127.0.0.1:18983/v1",
        pcfg["key_env"]: "isolated-relay",
        "GIT_AUTHOR_NAME": f"IZhyll Worker ({task_name})",
        "GIT_COMMITTER_NAME": f"IZhyll Worker ({task_name})",
        "GIT_AUTHOR_EMAIL": f"{task_name}@izhyll.invalid",
        "GIT_COMMITTER_EMAIL": f"{task_name}@izhyll.invalid",
        "PYTHONDONTWRITEBYTECODE": "1",
    }
    for k, v in env_vars.items():
        cmd += ["--setenv", k, v]

    pre = """set -eu
test ! -e "$HOME" || [ "$(ls -A "$HOME" | wc -l)" -eq 0 ]
test ! -e /run/user
cmp /usr/bin/rm /usr/bin/false
socat TCP-LISTEN:18983,bind=127.0.0.1,reuseaddr,fork UNIX-CONNECT:/run/api.sock &
exec isycode -p - --json --mode flow --provider "$1" --model "$2" < /task.md
"""
    cmd += ["--remount-ro", "/", "--", "/bin/bash", "-c", pre, "worker", provider, model]

    t0 = time.monotonic()
    stdout_log = folder / "stdout.json"
    stderr_log = folder / "stderr.log"
    print(f"[{task_name}] starting run={run_id} base={base_sha[:8]} model={model}", flush=True)
    try:
        with stdout_log.open("wb") as out_f, stderr_log.open("wb") as err_f:
            res = subprocess.run(
                cmd,
                timeout=timeout_s,
                stdin=subprocess.DEVNULL,
                stdout=out_f,
                stderr=err_f,
            )
            rc = res.returncode
    except subprocess.TimeoutExpired:
        rc = 124
        print(f"[{task_name}] TIMEOUT after {timeout_s}s", flush=True)
    finally:
        server.shutdown()
        server.server_close()

    elapsed_s = round(time.monotonic() - t0, 2)
    head_sha = subprocess.check_output(
        ["git", "-C", str(clone), "rev-parse", "HEAD"], text=True
    ).strip()
    commits_ahead = int(
        subprocess.check_output(
            ["git", "-C", str(clone), "rev-list", "--count", f"{base_sha}..{head_sha}"],
            text=True,
        ).strip()
    )
    dirty = subprocess.check_output(
        ["git", "-C", str(clone), "status", "--short"], text=True
    ).strip()

    receipt = {
        "run_id": run_id,
        "task": task_name,
        "model": model,
        "base_sha": base_sha,
        "head_sha": head_sha,
        "commits_ahead": commits_ahead,
        "dirty": dirty,
        "exit_code": rc,
        "calls": server.calls,
        "elapsed_s": elapsed_s,
        "usage": usage_totals,
        "clone": str(clone),
    }
    (folder / "receipt.json").write_text(json.dumps(receipt, indent=2) + "\n")
    print(json.dumps(receipt), flush=True)
    return rc


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--task", required=True)
    p.add_argument("--task-file", required=True)
    p.add_argument("--provider", default="adaption", choices=sorted(PROVIDER_CONFIG))
    p.add_argument("--model", required=True)
    p.add_argument("--max-calls", type=int, default=32)
    p.add_argument("--timeout", type=int, default=480)
    args = p.parse_args()
    root = Path(__file__).resolve().parents[1]
    rc = run_worker(
        root=root,
        task_name=args.task,
        task_file=Path(args.task_file),
        provider=args.provider,
        model=args.model,
        max_calls=args.max_calls,
        timeout_s=args.timeout,
    )
    sys.exit(rc)


if __name__ == "__main__":
    main()
