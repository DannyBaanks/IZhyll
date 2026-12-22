#!/usr/bin/env python3
"""Reproducible benchmarks for IZhyll 1.0.0 & IZhyll Console (M7).

Measures:
  1. VT500/xterm/TrueColor throughput on a 10 MiB payload (`izhyll --vt-dump`).
  2. Interactive Linux PTY round-trip latency (50 iterations, p50/p95/mean ms).
  3. Idle RSS memory of `izhyll` (and `izhyll-console` under Xvfb if available).
  4. Binary sizes and SHA-256 digests.

Optionally writes raw JSON + SHA256SUMS.txt to `--out-dir`.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import pty
import select
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SHELL_BIN = Path(os.getenv("IZHYLL_BIN", ROOT / "zig-out/bin/izhyll")).resolve()
CONSOLE_BIN = Path(os.getenv("IZHYLL_CONSOLE_BIN", ROOT / "zig-out/bin/izhyll-console")).resolve()


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def read_rss_kib(pid: int) -> int:
    try:
        for line in Path(f"/proc/{pid}/status").read_text(encoding="utf-8").splitlines():
            if line.startswith("VmRSS:"):
                return int(line.split()[1])
    except OSError:
        return 0
    return 0


def bench_vt_throughput(size_mib: int = 10) -> dict:
    line = b"\x1b[38;2;224;255;79mIZhyll\x1b[0m \xe2\x94\x82 \x1b[38;2;97;78;250mLandlock ABI3+\x1b[0m \xe2\x94\x80\xe2\x94\x80 ok:128 deny:0\r\n"
    target_bytes = size_mib * 1024 * 1024
    # `izhyll --vt-dump` caps single stdin read at 4 MiB; stream in 2 MiB chunks
    chunk_bytes = 2 * 1024 * 1024
    chunk = (line * (chunk_bytes // len(line) + 1))[:chunk_bytes]
    runs = max(1, target_bytes // len(chunk))
    total_bytes = len(chunk) * runs

    t0 = time.perf_counter()
    for _ in range(runs):
        proc = subprocess.run(
            [str(SHELL_BIN), "--vt-dump", "120", "36"],
            input=chunk,
            capture_output=True,
            check=True,
            timeout=30,
        )
        data = json.loads(proc.stdout.decode("utf-8"))
        if data.get("cols") != 120 or data.get("rows") != 36:
            raise AssertionError("unexpected vt-dump dimensions")
    elapsed = time.perf_counter() - t0
    mb_per_s = (total_bytes / (1024 * 1024)) / max(elapsed, 1e-6)
    return {
        "total_bytes": total_bytes,
        "chunks": runs,
        "elapsed_s": round(elapsed, 4),
        "throughput_mib_s": round(mb_per_s, 2),
    }


def bench_pty_latency(iterations: int = 50) -> dict:
    # Interactive shells save history: do not write it into the repository.
    home = tempfile.TemporaryDirectory(prefix="izhyll_bench_home_")
    master, slave = pty.openpty()
    env = {
        "PATH": "/usr/bin:/bin",
        "HOME": home.name,
        "TERM": "xterm-256color",
        "LC_ALL": "C.UTF-8",
        "INPUTRC": "/dev/null",
        "IZHYLL_PROMPT": "bench",
    }
    proc = subprocess.Popen(
        [str(SHELL_BIN), "--readonly"],
        stdin=slave,
        stdout=slave,
        stderr=slave,
        cwd=str(ROOT),
        env=env,
        start_new_session=True,
        close_fds=True,
    )
    os.close(slave)

    def read_until(marker: bytes, timeout_s: float = 5.0) -> bytes:
        buf = bytearray()
        deadline = time.monotonic() + timeout_s
        while marker not in buf:
            rem = deadline - time.monotonic()
            if rem <= 0 or not select.select([master], [], [], rem)[0]:
                raise TimeoutError(f"timeout waiting for {marker!r}; got {bytes(buf[-200:])!r}")
            buf.extend(os.read(master, 8192))
        return bytes(buf)

    try:
        read_until(b"] > ")
        idle_rss_kib = read_rss_kib(proc.pid)
        samples_ms: list[float] = []
        for i in range(iterations):
            token = f"PING_{i}_OK".encode("ascii")
            t0 = time.perf_counter()
            os.write(master, b"printf '%s\\n' " + token + b"\n")
            chunk = read_until(b"] > ")
            if token + b"\r\n" not in chunk:
                raise AssertionError(f"missing {token!r} in {chunk!r}")
            samples_ms.append((time.perf_counter() - t0) * 1000.0)
        os.write(master, b"exit\n")
        proc.wait(timeout=3)
    finally:
        os.close(master)
        if proc.poll() is None:
            proc.kill()
            proc.wait()

    samples_sorted = sorted(samples_ms)
    p50 = statistics.median(samples_sorted)
    p95_idx = min(len(samples_sorted) - 1, int(len(samples_sorted) * 0.95))
    return {
        "iterations": iterations,
        "p50_ms": round(p50, 3),
        "p95_ms": round(samples_sorted[p95_idx], 3),
        "mean_ms": round(statistics.mean(samples_sorted), 3),
        "shell_idle_rss_mib": round(idle_rss_kib / 1024.0, 2),
    }


def bench_console_startup_xvfb() -> dict | None:
    xvfb = shutil.which("Xvfb")
    if not xvfb or not CONSOLE_BIN.exists():
        return None
    display = f":{150 + (os.getpid() % 40)}"
    xvfb_proc = subprocess.Popen(
        [xvfb, display, "-screen", "0", "1280x760x24", "-nolisten", "tcp"],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.DEVNULL,
    )
    try:
        time.sleep(0.35)
        env = os.environ.copy()
        env["DISPLAY"] = display
        env["LIBGL_ALWAYS_SOFTWARE"] = "1"
        env["SDL_VIDEODRIVER"] = "x11"
        env["SDL_AUDIODRIVER"] = "dummy"
        t0 = time.perf_counter()
        proc = subprocess.run(
            [
                str(CONSOLE_BIN),
                "--readonly",
                "--theme",
                "nebius",
                "--hud",
                "--shell",
                str(SHELL_BIN),
                "-c",
                "echo BENCH_OK",
                "--smoke-frames",
                "10",
            ],
            cwd=str(ROOT),
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
            check=True,
        )
        elapsed_ms = (time.perf_counter() - t0) * 1000.0
        _ = proc
        return {
            "frames": 10,
            "software_gl_total_ms": round(elapsed_ms, 2),
            "ms_per_frame_swgl": round(elapsed_ms / 10.0, 2),
        }
    finally:
        xvfb_proc.terminate()
        try:
            xvfb_proc.wait(timeout=3)
        except subprocess.TimeoutExpired:
            xvfb_proc.kill()
            xvfb_proc.wait()


def main() -> int:
    parser = argparse.ArgumentParser(description="Benchmark IZhyll 1.0.0 shell & console")
    parser.add_argument("--size-mib", type=int, default=10, help="VT throughput payload in MiB (default: 10)")
    parser.add_argument("--iterations", type=int, default=50, help="PTY round-trip iterations (default: 50)")
    parser.add_argument("--out-dir", type=Path, default=None, help="Directory to persist JSON + SHA256SUMS.txt")
    args = parser.parse_args()

    if not SHELL_BIN.exists():
        raise SystemExit(f"missing {SHELL_BIN}; build first")

    binaries = {
        "izhyll": {
            "bytes": SHELL_BIN.stat().st_size,
            "mib": round(SHELL_BIN.stat().st_size / (1024 * 1024), 2),
            "sha256": sha256_file(SHELL_BIN),
        }
    }
    if CONSOLE_BIN.exists():
        binaries["izhyll_console"] = {
            "bytes": CONSOLE_BIN.stat().st_size,
            "mib": round(CONSOLE_BIN.stat().st_size / (1024 * 1024), 2),
            "sha256": sha256_file(CONSOLE_BIN),
        }

    report = {
        "schema_version": 1,
        "platform": platform.platform(),
        "machine": platform.machine(),
        "binaries": binaries,
        "vt_throughput": bench_vt_throughput(args.size_mib),
        "pty_latency": bench_pty_latency(args.iterations),
        "console_xvfb_smoke": bench_console_startup_xvfb(),
    }

    encoded = json.dumps(report, indent=2, sort_keys=True) + "\n"
    if args.out_dir is not None:
        args.out_dir.mkdir(parents=True, exist_ok=True)
        out_json = args.out_dir / "bench_report.json"
        out_json.write_text(encoded, encoding="utf-8")
        sums = args.out_dir / "SHA256SUMS.txt"
        sums.write_text(f"{sha256_file(out_json)}  bench_report.json\n", encoding="utf-8")

    sys.stdout.write(encoded)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
