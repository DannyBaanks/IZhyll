"""First install only. Do not replace another executable, launcher or login shell."""
import os
from pathlib import Path
import shutil
import subprocess
import sys

binary = Path.home() / ".local/bin/izhyll"
data = Path(os.environ.get("XDG_DATA_HOME") or Path.home() / ".local/share")
launcher = data / "applications/izhyll.desktop"
if not data.is_absolute() or any(ch in str(binary) for ch in '"\n\r%$\x60\\'):
    sys.exit("Cannot encode this path in a desktop entry")
if len(sys.argv) != 2:
    sys.exit("Usage: python3 -I ops/install-user.py PATH_TO_BUILT_IZHYLL")
source = Path(sys.argv[1]).resolve(strict=True)
if shutil.which("izhyll") or any(os.path.lexists(p) for p in [binary, launcher]):
    sys.exit("An executable or launcher already exists. No changes.")
binary.parent.mkdir(parents=True, exist_ok=True)
launcher.parent.mkdir(parents=True, exist_ok=True)
with source.open("rb") as src, binary.open("xb") as dst:
    shutil.copyfileobj(src, dst)
    os.fchmod(dst.fileno(), 0o755)
subprocess.run([binary, "-c", "echo IZhyll"], check=True, timeout=5)
with launcher.open("x") as dst:
    dst.write(f"""[Desktop Entry]
Type=Application
Name=IZhyll
Comment=Interactive Linux shell with Landlock
Comment[es]=Shell interactiva de Linux con Landlock
Exec="{binary}" -i
Icon=utilities-terminal
Terminal=true
Categories=System;TerminalEmulator;
Keywords=Zig;Shell;Console;Terminal;
""")
print(binary)
print(launcher)
