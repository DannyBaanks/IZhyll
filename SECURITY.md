# Security Policy & Threat Model

## What IZhyll protects against

IZhyll is designed to stop **accidental and malformed destructive operations** by humans and LLM coding agents, specifically the class of word-splitting, empty-variable, globbing, path-traversal, symlink, and helper-script escapes seen in `CLAUDE-INCIDENT-20261217-001` and `CLAUDE-INCIDENT-20261219-002`.

It enforces **three independent layers**:

1. **No implicit word-splitting or variable globbing** (`src/vars.zig`, `src/glob.zig`): one shell word expands to one argument, even when it contains spaces or wildcards.
2. **Provenance-aware pre-execution policy** (`src/policy.zig`): blocks unquoted parameters, unquoted command substitutions, empty parameter prefixes, out-of-scope targets, protected targets (`/`, `$HOME`, the workspace root itself and its ancestors), and wrapper bypasses (`env`, `command`, `nohup`, `nice`, `time`) before `fork` or `open`.
3. **Linux Landlock ABI 3+ kernel confinement** (`src/sandbox.zig`): irreversibly restricts writes, creates, truncates, renames, and unlinks for the shell and **every descendant process** (including child `/bin/bash`, `python3`, or native binaries).

## Explicit non-goals (read carefully)

Landlock ABI 3+ is a **filesystem-access LSM**, not a full VM or container:

- **Not isolated:** network sockets, IPC, `/proc` reads, file reads outside the workspace, CPU/RAM quotas, and metadata reads.
- **Not a login shell:** keep `/bin/bash` (or your usual login shell) as your system login shell.
- **Not a substitute for VM/container isolation** against actively adversarial untrusted binaries that exfiltrate readable files over the network. Pair IZhyll with network namespaces / containers / VMs when running untrusted code.
- **Linux kernel requirement:** IZhyll refuses to start on kernels without Landlock ABI 3 or newer (fail-closed, exit `125`).

## Reporting a vulnerability

If you find a policy bypass, Landlock confinement escape, receipt chain forgery, or safe-trash escape, please open a private security advisory on GitHub (or an issue with a minimal disposable `/tmp` reproducer — never run destructive reproducers against real directories).
