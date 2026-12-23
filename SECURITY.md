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

## Known gap: services outside the sandbox

Landlock restricts IZhyll and its descendants. A process that was already running is not a descendant, so if a sandboxed command can reach its socket, that service acts with its own permissions. Examples: `systemd-run --user` / `systemctl --user`, the Docker or Podman daemon, D-Bus services, an existing `tmux` or `screen` server, `at`/`cron` spools, and local HTTP or MCP servers that write files. Neither the policy layer nor the receipts see what such a service does.

The console adds one such service on request: `＋` → *claude-dash panel* runs claude-dash, and every session opened from it, outside Landlock. That pane is labelled *Unprotected*, and only a click on that menu entry opens it. While its `tmux` server runs, here or in any other terminal, a sandboxed command can reach its socket.

If an agent must not have that route, run it as another user, or in a container or VM without those sockets.

## Receipts and agent timeouts: limits

- The receipt chain detects edits, deletions in the middle and reordering. It does not detect removal of the newest entries, nor a full rewrite by someone who can write the file: keep it **outside** the workspace.
- `--agent` timeouts kill the call's whole session and the descendants still linked to it. A daemon that opened its own session **and** whose parent already exited is not tracked. Background jobs of a call that finished in time are left running on purpose.

## Reporting a vulnerability

If you find a policy bypass, Landlock confinement escape, receipt chain forgery, or safe-trash escape, please open a private security advisory on GitHub (or an issue with a minimal disposable `/tmp` reproducer — never run destructive reproducers against real directories).
