#!/usr/bin/env python3
"""Reproducible Debian (.deb) packager for IZhyll + IZhyll Console (M7).

Produces a clean amd64 `.deb` containing:
  - /usr/bin/izhyll
  - /usr/bin/izhyll-console
  - /usr/share/applications/izhyll-console.desktop
  - /usr/share/icons/hicolor/scalable/apps/izhyll-console.svg
  - /usr/share/izhyll/agent_profiles.json
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "ops"))
import desktop_integration  # noqa: E402


def sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(65536), b""):
            h.update(chunk)
    return h.hexdigest()


def build_deb(
    version: str,
    arch: str,
    shell_bin: Path,
    console_bin: Path,
    profiles_json: Path,
    out_path: Path,
) -> dict:
    if not shell_bin.is_file():
        raise FileNotFoundError(f"missing shell binary: {shell_bin}")
    if not console_bin.is_file():
        raise FileNotFoundError(f"missing console binary: {console_bin}")
    if not profiles_json.is_file():
        raise FileNotFoundError(f"missing agent profiles: {profiles_json}")
    dpkg_deb = shutil.which("dpkg-deb")
    if not dpkg_deb:
        raise RuntimeError("dpkg-deb not installed")

    with tempfile.TemporaryDirectory(prefix="izhyll_deb_") as td:
        stage = Path(td) / f"izhyll-console_{version}_{arch}"
        debian_dir = stage / "DEBIAN"
        usr_bin = stage / "usr/bin"
        apps_dir = stage / "usr/share/applications"
        icons_dir = stage / "usr/share/icons/hicolor/scalable/apps"
        share_dir = stage / "usr/share/izhyll"

        for d in (debian_dir, usr_bin, apps_dir, icons_dir, share_dir):
            d.mkdir(parents=True, exist_ok=True)

        dst_shell = usr_bin / "izhyll"
        dst_console = usr_bin / "izhyll-console"
        shutil.copy2(shell_bin, dst_shell)
        shutil.copy2(console_bin, dst_console)
        os.chmod(dst_shell, 0o755)
        os.chmod(dst_console, 0o755)

        (apps_dir / "izhyll-console.desktop").write_text(
            desktop_integration.render_desktop_entry(Path("/usr/bin/izhyll-console")),
            encoding="utf-8",
        )
        (icons_dir / "izhyll-console.svg").write_text(
            desktop_integration.render_svg_icon(),
            encoding="utf-8",
        )
        shutil.copy2(profiles_json, share_dir / "agent_profiles.json")

        installed_kib = max(
            1,
            sum(p.stat().st_size for p in stage.rglob("*") if p.is_file()) // 1024,
        )
        control = (
            f"Package: izhyll-console\n"
            f"Version: {version}\n"
            f"Section: shells\n"
            f"Priority: optional\n"
            f"Architecture: {arch}\n"
            f"Installed-Size: {installed_kib}\n"
            f"Recommends: zenity\n"
            f"Depends: libc6, libreadline8t64 | libreadline8, libsdl2-2.0-0, libgl1, libfontconfig1, libfreetype6, libharfbuzz0b\n"
            f"Maintainer: DannyBaanks <danielbaanksyy@gmail.com>\n"
            f"Homepage: https://github.com/DannyBaanks/IZhyll\n"
            f"Description: IZhyll Landlock-isolated shell and GPU Zero-Top-Tabs terminal\n"
            f" Native Zig 0.16 Linux shell and SDL2/OpenGL terminal emulator with\n"
            f" per-pane Landlock ABI 3+ isolation, SHA-256 receipts, safe-trash undo,\n"
            f" fuzzy command palette, and live Agent HUD.\n"
        )
        (debian_dir / "control").write_text(control, encoding="utf-8")

        out_path.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run(
            [dpkg_deb, "--build", "--root-owner-group", str(stage), str(out_path)],
            check=True,
            capture_output=True,
            text=True,
        )
        contents = subprocess.check_output([dpkg_deb, "--contents", str(out_path)], text=True)

    return {
        "package": str(out_path),
        "version": version,
        "arch": arch,
        "bytes": out_path.stat().st_size,
        "sha256": sha256_file(out_path),
        "entries": [line.split()[-1] for line in contents.strip().splitlines() if line.strip()],
    }


def self_test() -> int:
    shell_bin = ROOT / "zig-out/bin/izhyll"
    console_bin = ROOT / "zig-out/bin/izhyll-console"
    profiles = ROOT / "ops/agent_profiles.json"
    with tempfile.TemporaryDirectory(prefix="izhyll_deb_test_") as td:
        out = Path(td) / "izhyll-console_1.0.0_amd64.deb"
        res = build_deb("1.0.0", "amd64", shell_bin, console_bin, profiles, out)
        assert out.is_file() and res["bytes"] > 100_000
        joined = "\n".join(res["entries"])
        for required in (
            "./usr/bin/izhyll",
            "./usr/bin/izhyll-console",
            "./usr/share/applications/izhyll-console.desktop",
            "./usr/share/icons/hicolor/scalable/apps/izhyll-console.svg",
            "./usr/share/izhyll/agent_profiles.json",
        ):
            assert required in joined, f"missing {required} in deb contents"
        print(json.dumps({"ok": True, **res}, indent=2))
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Build a reproducible .deb for IZhyll 1.0.0")
    parser.add_argument("--version", default="1.0.0")
    parser.add_argument("--arch", default="amd64")
    parser.add_argument("--shell-bin", type=Path, default=ROOT / "zig-out/bin/izhyll")
    parser.add_argument("--console-bin", type=Path, default=ROOT / "zig-out/bin/izhyll-console")
    parser.add_argument("--profiles", type=Path, default=ROOT / "ops/agent_profiles.json")
    parser.add_argument("--out", type=Path, default=ROOT / "dist/izhyll-console_1.0.0_amd64.deb")
    parser.add_argument("--self-test", action="store_true")
    args = parser.parse_args()

    if args.self_test:
        return self_test()

    res = build_deb(args.version, args.arch, args.shell_bin, args.console_bin, args.profiles, args.out)
    print(json.dumps(res, indent=2))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
