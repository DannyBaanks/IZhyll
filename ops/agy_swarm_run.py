#!/usr/bin/env python3
"""Launch an AGY worker (`agy --no-server`) caged inside IZhyll's own Landlock sandbox.

Dogfooding defense-in-depth for Wave 3 (Opus 5.5 on AGY):
  1. Fresh `--no-local` git clone in `.runs/agy-<task>-<ts>/clone` with `origin` removed.
  2. Dedicated `<folder>/tmp` and `<folder>/zig-cache` directories.
  3. Launched strictly inside `izhyll --workspace-dev <clone>` with narrow `--allow-write`
     roots (only clone, worker tmp, worker zig-cache, ~/.gemini/antigravity-cli,
     ~/.gemini/state.json, /dev/ptmx, /dev/pts). Every other path on disk — including
     ~/Development/ISyCo and the main IZhyll repo — is kernel-level READ-ONLY (EACCES).
  4. Records SHA-256 receipts in `<folder>/receipts.jsonl` and verifies file ownership
     after the worker exits.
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


def run_agy_worker(
    root: Path,
    task_name: str,
    task_file: Path,
    allowed_file: str,
    model: str,
    timeout_s: int,
) -> int:
    izhyll_bin = root / "zig-out/bin/izhyll"
    if not izhyll_bin.is_file():
        raise SystemExit(f"Missing IZhyll binary: {izhyll_bin} (run `zig build -j1` first)")
    if not task_file.is_file():
        raise SystemExit(f"Task file not found: {task_file}")

    runs_dir = root / ".runs"
    runs_dir.mkdir(exist_ok=True)
    run_id = f"agy-{task_name}-{time.time_ns()}"
    folder = runs_dir / run_id
    folder.mkdir(mode=0o700)

    clone = folder / "clone"
    worker_tmp = folder / "tmp"
    worker_zig_cache = folder / "zig-cache"
    worker_tmp.mkdir(mode=0o700)
    worker_zig_cache.mkdir(mode=0o700)

    base_sha = subprocess.check_output(
        ["git", "-C", str(root), "rev-parse", "HEAD"], text=True
    ).strip()
    subprocess.run(["git", "clone", "--no-local", "-q", str(root), str(clone)], check=True)
    subprocess.run(["git", "-C", str(clone), "remote", "remove", "origin"], check=True)

    # Pre-seed worker clone with clean local git author identity (never pushes anywhere).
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

    # Small launcher script to avoid shell quoting hazards when passing prompt text to `agy`.
    launcher = folder / "launch_agy.py"
    launcher.write_text(
        "import os, sys\n"
        "from pathlib import Path\n"
        f"prompt = Path({str(prompt_path)!r}).read_text(encoding='utf-8')\n"
        f"os.chdir({str(clone)!r})\n"
        "os.environ['TMPDIR'] = " + repr(str(worker_tmp)) + "\n"
        "os.environ['ZIG_GLOBAL_CACHE_DIR'] = " + repr(str(worker_zig_cache)) + "\n"
        "os.environ['IZHYLL_BIN'] = " + repr(str(izhyll_bin)) + "\n"
        "cmd = [\n"
        "    'agy', '--no-server',\n"
        "    '--output-format', 'json',\n"
        f"    '--model', {model!r},\n"
        "    '--mode', 'accept-edits',\n"
        f"    '--print-timeout', '{max(30, timeout_s - 15)}s',\n"
        "    '-p', prompt,\n"
        "]\n"
        "os.execvp(cmd[0], cmd)\n",
        encoding="utf-8",
    )

    home = Path.home()
    gemini_cli = home / ".gemini/antigravity-cli"
    gemini_state = home / ".gemini/state.json"
    receipts_path = folder / "receipts.jsonl"

    izhyll_cmd = [
        str(izhyll_bin),
        "--workspace-dev", str(clone),
        "--allow-write", str(worker_tmp),
        "--allow-write", str(worker_zig_cache),
        "--allow-write", str(gemini_cli),
        "--allow-write", "/dev/ptmx",
        "--allow-write", "/dev/pts",
        "--receipts", str(receipts_path),
    ]
    if gemini_state.exists():
        izhyll_cmd += ["--allow-write", str(gemini_state)]
    izhyll_cmd += ["-c", f'python3 -I "{launcher}"']

    started = time.monotonic()
    print(f"[{task_name}] launching caged {model} in {clone}", flush=True)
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
        stdout_log.write_text((exc.stdout or b"").decode("utf-8", "replace") if isinstance(exc.stdout, bytes) else (exc.stdout or ""), encoding="utf-8")
        stderr_log.write_text((exc.stderr or b"").decode("utf-8", "replace") if isinstance(exc.stderr, bytes) else (exc.stderr or ""), encoding="utf-8")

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

    agy_json = None
    for line in reversed(stdout_log.read_text(encoding="utf-8").splitlines()):
        line = line.strip()
        if line.startswith("{") and line.endswith("}"):
            try:
                agy_json = json.loads(line)
                break
            except json.JSONDecodeError:
                pass

    target_exists = (clone / allowed_file).is_file()
    ownership_ok = (
        changed_committed == [allowed_file]
        or (not changed_committed and target_exists)
    )
    unexpected = [f for f in changed_committed if f != allowed_file]

    summary = {
        "run_id": run_id,
        "task": task_name,
        "model": model,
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
        "ownership_ok": ownership_ok and not unexpected,
        "agy_status": agy_json.get("status") if isinstance(agy_json, dict) else None,
        "agy_conversation_id": agy_json.get("conversation_id") if isinstance(agy_json, dict) else None,
        "agy_usage": agy_json.get("usage") if isinstance(agy_json, dict) else None,
        "agy_response_preview": (agy_json.get("response", "")[:500] if isinstance(agy_json, dict) else ""),
    }
    (folder / "result.json").write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")
    print(json.dumps(summary, indent=2), flush=True)
    return 0 if (rc == 0 and target_exists and not unexpected) else (rc or 1)


def main() -> None:
    parser = argparse.ArgumentParser(description="Run a Landlock-caged AGY worker for IZhyll")
    parser.add_argument("--task", required=True)
    parser.add_argument("--task-file", required=True)
    parser.add_argument("--allowed-file", required=True)
    parser.add_argument("--model", default="claude-opus-5-5-medium")
    parser.add_argument("--timeout", type=int, default=420)
    args = parser.parse_args()
    root = Path(__file__).resolve().parents[1]
    sys.exit(
        run_agy_worker(
            root=root,
            task_name=args.task,
            task_file=Path(args.task_file).resolve(),
            allowed_file=args.allowed_file,
            model=args.model,
            timeout_s=args.timeout,
        )
    )


if __name__ == "__main__":
    main()
