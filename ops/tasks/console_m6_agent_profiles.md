# Task: Console M6 — Caged Agent Launch Profiles Catalog (`ops/agent_profiles.json`)

## Ownership & Scope
- You may ONLY create/edit `ops/agent_profiles.json`.
- Do NOT touch any other file.
- NEVER include personal usernames, `/home/danny`, personal account names, or secrets — use strictly portable `$HOME` / `$WORKSPACE` / `$XDG_CONFIG_HOME` / `$XDG_CACHE_HOME` placeholders!

## Environment & Validation Command
Validate your JSON file with:
```sh
python3 -I -c 'import json; d=json.load(open("ops/agent_profiles.json")); assert d["schema_version"]==1; assert len(d["profiles"])>=7; print("OK", len(d["profiles"]))'
```

## Requirements
Create a clean, well-structured, least-privilege catalog of caged agent & shell launch profiles in `ops/agent_profiles.json` designed to be loaded by IZhyll Console's Command Palette and CLI launchers:

1. **Top-Level Schema**:
   - `"schema_version": 1`
   - `"description"`: concise description of the least-privilege Landlock profile catalog
   - `"defaults"`: `{ "mode": "readonly", "safe_delete": false, "receipts_dir": "$XDG_STATE_HOME/izhyll/receipts", "term": "xterm-256color", "colorterm": "truecolor" }`
   - `"profiles"`: array of at least 7 profiles:
     1. **`shell-ro`** ("IZhyll Read-Only Cage") — `mode: "readonly"`, `safe_delete: false`, `allow_write: []`, `argv: ["izhyll", "--readonly"]`, `category: "Safety"`, `badge: "RO"`
     2. **`shell-dev`** ("IZhyll Workspace Dev + Safe-Trash") — `mode: "workspace_dev"`, `safe_delete: true`, `allow_write: ["$WORKSPACE", "$HOME/.local/share/izhyll"]`, `argv: ["izhyll", "--workspace-dev", "$WORKSPACE", "--safe-delete"]`, `category: "Safety"`, `badge: "DEV"`
     3. **`codex`** ("Codex CLI (Landlock Caged)") — `mode: "workspace_dev"`, `safe_delete: true`, `allow_write: ["$WORKSPACE", "$HOME/.codex", "/dev/ptmx", "/dev/pts"]`, `argv: ["codex"]`, `category: "Agent"`, `badge: "DEV"`, `env: { "IZHYLL_AGENT": "codex" }`, `notes` explaining ephemeral auth hygiene
     4. **`agy`** ("Antigravity AGY (Landlock Caged)") — `mode: "workspace_dev"`, `safe_delete: true`, `allow_write: ["$WORKSPACE", "$HOME/.gemini/antigravity-cli", "$HOME/.gemini/state.json", "/dev/ptmx", "/dev/pts"]`, `argv: ["agy"]`, `category: "Agent"`, `badge: "DEV"`, `env: { "IZHYLL_AGENT": "agy" }`
     5. **`claude`** ("Claude Code (Strict Safe-Trash Cage)") — `mode: "workspace_dev"`, `safe_delete: true`, `allow_write: ["$WORKSPACE", "$HOME/.claude", "$HOME/.claude.json", "/dev/ptmx", "/dev/pts"]`, `argv: ["claude"]`, `category: "Agent"`, `badge: "DEV"`, `env: { "IZHYLL_AGENT": "claude" }`, `notes` highlighting anti-`rm -rf` Landlock + safe-trash protection
     6. **`isycode`** ("ISyCode CLI (Landlock Caged)") — `mode: "workspace_dev"`, `safe_delete: true`, `allow_write: ["$WORKSPACE", "$XDG_CONFIG_HOME/isycode", "$XDG_CACHE_HOME/isycode", "/dev/ptmx", "/dev/pts"]`, `argv: ["isycode"]`, `category: "Agent"`, `badge: "DEV"`, `env: { "IZHYLL_AGENT": "isycode" }`
     7. **`bash-safe`** ("Legacy Bash Inside Landlock Cage") — `mode: "workspace_safe"`, `safe_delete: false`, `allow_write: ["$WORKSPACE"]`, `argv: ["/bin/bash", "--noprofile"]`, `category: "Legacy"`, `badge: "SAFE"`, `notes` explaining kernel-enforced zero-deletion guarantee even when running legacy Bash scripts!
2. **Per-Profile Contract Fields**:
   - Every profile MUST include: `id`, `label`, `category`, `badge`, `mode` (`"readonly" | "workspace_safe" | "workspace_dev"`), `safe_delete` (bool), `argv` (non-empty list of strings), `allow_write` (list of strings, NEVER containing `"/"`, `"$HOME"`, or `"/tmp"` wholesale!), `env` (object), `receipts_enabled` (bool), `description` (string).
   - Never grant write access to `"/"`, `"$HOME"` root, or `"/etc"` in ANY profile!

## Definition of Done
- Valid formatted JSON (2-space indent, trailing newline).
- Validation command prints `OK 7` (or more) and verifies every profile satisfies the least-privilege invariants (no `"/"` or `"$HOME"` wholesale write roots).
- Commit ONLY `ops/agent_profiles.json` with a clear commit message.
