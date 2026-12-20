#!/usr/bin/env python3
"""Launch a Codex worker (`codex exec`) caged inside IZhyll's own Landlock sandbox.

Defense-in-depth for Wave 4 (GPT-6 Luna xhigh on Codex):
  1. Fresh `--no-local` git clone in `.runs/codex-<task>-<ts>/clone` with `origin` removed.
  2. Ephemeral `CODEX_HOME` inside `<folder>/codex_home` containing ONLY a copy of
     the selected codex-dash profile's `auth.json` (0600), wiped in `finally:` on exit!
     Neither the real codex-dash profile dir nor `/home/danny/Development/ISyCo` nor
     the main IZhyll repo is writable.
  3. Launched strictly inside `izhyll --workspace-dev <clone>` with narrow `--allow-write`
     roots (clone, worker tmp, worker zig-cache, ephemeral codex_home, /dev/ptmx, /dev/pts).
     Everything else on disk is kernel-level READ-ONLY (EACCES).
  4. Records SHA-256 receipts in `<folder>/receipts.jsonl` and verifies strict file ownership.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
import time
from pathlib import Path


def resolve_codex_home(account: str) -> Path:
    home = Path.home()
    if account in ("principal", "default"):
        return home / ".codex"
    return home / ".local/share/codex-dash/accounts" / account


def run_codex_worker(
    root: Path,
    task_name: str,
    task_file: Path,
    allowed_file: str,
    account: str,
    model: str,
    effort: str,
    timeout_s: int,
) -> int:
    izhyll_bin = root / "zig-out/bin/izhyll"
    if not izhyll_bin.is_file():
        raise SystemExit(f"Missing IZhyll binary: {izhyll_bin} (run `zig build -j1` first)")
    if not task_file.is_file():
        raise SystemExit(f"Task file not found: {task_file}")

    src_codex_home = resolve_codex_home(account)
    src_auth = src_codex_home / "auth.json"
    if not src_auth.is_file():
        raise SystemExit(f"Codex auth.json not found for account {account!r}: {src_auth}")

    codex_bin = shutil.which("codex")
    if not codex_bin:
        raise SystemExit("`codex` binary not found in PATH")

    runs_dir = root / ".runs"
    runs_dir.mkdir(exist_ok=True)
    run_id = f"codex-{task_name}-{time.time_ns()}"
    folder = runs_dir / run_id
    folder.mkdir(mode=0o700)

    clone = folder / "clone"
    worker_tmp = folder / "tmp"
    worker_zig_cache = folder / "zig-cache"
    eph_codex_home = folder / "codex_home"
    for d in (worker_tmp, worker_zig_cache, eph_codex_home):
        d.mkdir(mode=0o700)

    # Copy ONLY auth.json (+ models_cache.json if present) into ephemeral CODEX_HOME.
    eph_auth = eph_codex_home / "auth.json"
    shutil.copy2(src_auth, eph_auth)
    os.chmod(eph_auth, 0o600)
    src_models = src_codex_home / "models_cache.json"
    if not src_models.is_file():
        src_models = Path.home() / ".codex/models_cache.json"
    if src_models.is_file():
        shutil.copy2(src_models, eph_codex_home / "models_cache.json")

    try:
        base_sha = subprocess.check_output(
            ["git", "-C", str(root), "rev-parse", "HEAD"], text=True
        ).strip()
        subprocess.run(["git", "clone", "--no-local", "-q", str(root), str(clone)], check=True)
        subprocess.run(["git", "-C", str(clone), "remote", "remove", "origin"], check=True)
        subprocess.run(["git", "-C", str(clone), "config", "user.name", f"izhyll-{task_name}"], check=True)
        subprocess.run(["git", "-C", str(clone), "config", "user.email", f"{task_name}@izhyll.local"], check=True)

        prompt_text = task_file.read_text(encoding="utf-8")
        prompt_header = (
            f"ISOLATED CLONE PATH: {clone}\n"
            f"ALLOWED TARGET FILE (ONLY FILE YOU MAY CREATE/EDIT/COMMIT): {allowed_file}\n"
            f"SANDBOX: You are running inside IZhyll's Linux Landlock cage (`--workspace-dev`). "
            f"Everything outside your clone is kernel read-only. NEVER run `rm -rf`, NEVER touch "
            f"any file other than `{allowed_file}`, and NEVER push or add remotes.\n\n"
        )
        prompt_path = folder / "prompt.txt"
        prompt_path.write_text(prompt_header + prompt_text, encoding="utf-8")
        last_msg_path = folder / "last_message.txt"

        launcher = folder / "launch_codex.py"
        launcher.write_text(
            "import os\n"
            "from pathlib import Path\n"
            f"prompt = Path({str(prompt_path)!r}).read_text(encoding='utf-8')\n"
            f"os.chdir({str(clone)!r})\n"
            "os.environ['CODEX_HOME'] = " + repr(str(eph_codex_home)) + "\n"
            "os.environ['TMPDIR'] = " + repr(str(worker_tmp)) + "\n"
            "os.environ['ZIG_GLOBAL_CACHE_DIR'] = " + repr(str(worker_zig_cache)) + "\n"
            "os.environ['IZHYLL_BIN'] = " + repr(str(izhyll_bin)) + "\n"
            "cmd = [\n"
            f"    {codex_bin!r}, 'exec',\n"
            f"    '--model', {model!r},\n"
            f"    '-c', 'model_reasoning_effort=\"{effort}\"',\n"
            "    '--dangerously-bypass-approvals-and-sandbox',\n"
            "    '--ephemeral',\n"
            "    '--ignore-user-config',\n"
            "    '--ignore-rules',\n"
            "    '--no-subagents',\n"
            "    '--json',\n"
            f"    '-C', {str(clone)!r},\n"
            f"    '-o', {str(last_msg_path)!r},\n"
            "    prompt,\n"
            "]\n"
            "os.execvp(cmd[0], cmd)\n",
            encoding="utf-8",
        )

        receipts_path = folder / "receipts.jsonl"
        izhyll_cmd = [
            str(izhyll_bin),
            "--workspace-dev", str(clone),
            "--allow-write", str(worker_tmp),
            "--allow-write", str(worker_zig_cache),
            "--allow-write", str(eph_codex_home),
            "--allow-write", str(folder),
            "--allow-write", "/dev/ptmx",
            "--allow-write", "/dev/pts",
            "--receipts", str(receipts_path),
            "-c", f'python3 -I "{launcher}"',
        ]

        started = time.monotonic()
        print(f"[{task_name}] launching caged Codex {model} ({effort}) account={account} in {clone}", flush=True)
        stdout_log = folder / "stdout.log"
        stderr_log = folder / "stderr.log"

        timed_out = False
        try:
            proc = subprocess.run(
                izhyll_cmd,
                cwd=str(clone),
                capture_output=True,
                text=True,
                timeout=timeout_s,
            )
            rc = proc.returncode
            stdout_log.write_text(proc.stdout, encoding="utf-8")
            stderr_log.write_text(proc.stderr, encoding="utf-8")
        except subprocess.TimeoutExpired as exc:
            timed_out = True
            rc = 124
            stdout_log.write_text(
                (exc.stdout or b"").decode("utf-8", "replace") if isinstance(exc.stdout, bytes) else (exc.stdout or ""),
                encoding="utf-8",
            )
            stderr_log.write_text(
                (exc.stderr or b"").decode("utf-8", "replace") if isinstance(exc.stderr, bytes) else (exc.stderr or ""),
                encoding="utf-8",
            )

        elapsed = round(time.monotonic() - started, 2)

        head_sha = subprocess.check_output(
            ["git", "-C", str(clone), "rev-parse", "HEAD"], text=True
        ).strip()
        changed_committed = [
            line for line in subprocess.check_output(
                ["git", "-C", str(clone), "diff", "--name-only", f"{base_sha}..{head_sha}"],
                text=True,
            ).splitlines() if line.strip()
        ]
        dirty_status = [
            line for line in subprocess.check_output(
                ["git", "-C", str(clone), "status", "--porcelain"],
                text=True,
            ).splitlines() if line.strip()
        ]

        # Extract token usage from Codex JSONL stream if present.
        usage_totals = {"input_tokens": 0, "cached_input_tokens": 0, "output_tokens": 0}
        for line in stdout_log.read_text(encoding="utf-8").splitlines():
            line = line.strip()
            if not line.startswith("{"):
                continue
            try:
                ev = json.loads(line)
            except json.JSONDecodeError:
                continue
            u = ev.get("usage")
            if isinstance(u, dict):
                for k in usage_totals:
                    if isinstance(u.get(k), int):
                        usage_totals[k] += u[k]

        target_exists = (clone / allowed_file).is_file()
        unexpected = [f for f in changed_committed if f != allowed_file]
        last_msg = last_msg_path.read_text(encoding="utf-8")[:600] if last_msg_path.is_file() else ""

        summary = {
            "run_id": run_id,
            "task": task_name,
            "account": account,
            "model": model,
            "effort": effort,
            "clone": str(clone),
            "base_sha": base_sha,
            "head_sha": head_sha,
            "elapsed_s": elapsed,
            "rc": rc,
            "timed_out": timed_out,
            "allowed_file": allowed_file,
            "target_exists": target_exists,
            "changed_committed": changed_committed,
            "unexpected_files": unexpected,
            "dirty_status": dirty_status,
            "ownership_ok": target_exists and not unexpected,
            "usage": usage_totals,
            "last_message_preview": last_msg,
        }
        (folder / "result.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
        print(json.dumps(summary, indent=2), flush=True)
        return 0 if (rc == 0 and target_exists and not unexpected) else (rc or 1)
    finally:
        # Always scrub ephemeral auth.json copy from .runs/ after worker finishes.
        if eph_auth.exists():
            eph_auth.unlink()


def main() -> None:
    parser = argparse.ArgumentParser(description="Run a Landlock-caged Codex worker for IZhyll")
    parser.add_argument("--task", required=True)
    parser.add_argument("--task-file", required=True)
    parser.add_argument("--allowed-file", required=True)
    parser.add_argument("--account", default="maydoni")
    parser.add_argument("--model", default="gpt-6-luna")
    parser.add_argument("--effort", default="xhigh")
    parser.add_argument("--timeout", type=int, default=480)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    sys.exit(
        run_codex_worker(
            root=root,
            task_name=args.task,
            task_file=Path(args.task_file).resolve(),
            allowed_file=args.allowed_file,
            account=args.account,
            model=args.model,
            effort=args.effort,
            timeout_s=args.timeout,
        )
    )


if __name__ == "__main__":
    main()
