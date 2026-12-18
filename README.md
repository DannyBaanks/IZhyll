# IZhyll

**Execute fast. Fail safely.**

Interactive Zig shell for Linux. Runs foreground programs directly with execv, without shell fallback. The agent-facing diagnostics remain inspect-only. [Guía en español](GUIA.md) · [Batch ledger](LEDGER.md) · [Contract](SPEC.md).

Build from this directory with Zig 0.16.0, glibc, Linux headers, GNU Readline development files and Python 3.12. Running commands requires Landlock ABI 3+.

```sh
zig build -j1
zig build test -j1
python3 -I tests/cli.py -v
python3 -I tests/shell.py -v
```

Run `zig-out/bin/izhyll` in a terminal. Use `-c`, a script path or piped stdin for batch input. Use `--lex` and `--preview-argv` for diagnostics. See the [verified session checks](evidence/tty-01/check.log).

## Optional first-time user install

```sh
zig build -Doptimize=ReleaseSafe -j1 --prefix .runs/tty-release
IZHYLL_BIN="$PWD/.runs/tty-release/bin/izhyll" python3 -I tests/shell.py -v
python3 -I ops/install-user.py .runs/tty-release/bin/izhyll
```

The installer creates a user-local executable and desktop entry. It refuses collisions and leaves the login shell and terminal settings alone. The desktop launcher uses your system terminal emulator.

## Scope

This profile restricts new writable opens, creation, removal and truncation. Use trusted programs only. Existing descriptors, metadata, IPC and network remain relevant. Programs that write caches may fail. Redirection, globbing, background jobs, full Bash compatibility, agent execution, ISySentinel and recovery remain future work. Keep your usual login shell.
