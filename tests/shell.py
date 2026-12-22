"""End-to-end checks using pipes, disposable tmp fixtures, and a controlling PTY."""
import json
import os
from pathlib import Path
import pty
import select
import signal
import subprocess
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
BIN = Path(os.getenv("IZHYLL_BIN", ROOT / "zig-out/bin/izhyll")).resolve()
ENV = dict(PATH="/usr/bin:/bin", HOME=str(ROOT), LC_ALL="C.UTF-8",
           TERM="dumb", INPUTRC="/dev/null", IZHYLL_PROMPT="lab")


def invoke(*args, data=b"", code=0, cwd=ROOT):
    result = subprocess.run([BIN, *args], cwd=cwd, env=ENV, input=data,
                            capture_output=True, timeout=5)
    if result.returncode != code:
        raise AssertionError((args, result.returncode, result.stdout, result.stderr))
    return result


class Execution(unittest.TestCase):
    def test_real_program_and_pipeline(self):
        out = invoke("-c", "printf '%s\\n' 'hola mundo' | tr a-z A-Z | cat")
        self.assertEqual(out.stdout, b"HOLA MUNDO\n")
        self.assertEqual(invoke("-c", "yes x | head -n 1").stdout, b"x\n")

    def test_no_fallback(self):
        invoke("-c", "./src", code=126)
        invoke("-c", "missing-izhyll-executable", code=127)
        invoke("-c", "exit 17; echo bad", code=17)

    def test_script_and_stdin(self):
        expected = b"hello world\n1\n"
        path = ROOT / "tests" / "hello.izh"
        self.assertEqual(invoke(str(path)).stdout, expected)
        self.assertEqual(invoke(data=path.read_bytes()).stdout, expected)
        self.assertEqual(invoke("-c", "cat", data=b"abc").stdout, b"abc")

    def test_state(self):
        result = invoke("-c", "cd src && pwd; cd -; cd ~; pwd; cd tests | cat; pwd")
        self.assertEqual(result.stdout.decode().splitlines(),
                         [str(ROOT / "src"), str(ROOT), str(ROOT), str(ROOT)])
        result = invoke("-c", "export K='a b'; printenv K; unset K; printenv K || echo unset")
        self.assertEqual(result.stdout, b"a b\nunset\n")

    def test_failed_cd(self):
        result = invoke("-c", "cd ./no-such-subdirectory && echo bad || pwd")
        self.assertEqual(result.stdout.decode().strip(), str(ROOT))
        self.assertIn(b"cd", result.stderr)

    def test_incident_as_inert_data(self):
        h = json.loads((ROOT / "tests/incident.json").read_bytes())["H"]
        cmd = "export H='" + h + "'; printf '<%s>\\n' $H \"$H\" '$H' ''"
        self.assertEqual(invoke("-c", cmd).stdout.decode(), f"<{h}>\n<{h}>\n<$H>\n<>\n")
        invoke("-c", "echo $UNSET", code=2)
        self.assertEqual(invoke("-c", "export H=''; printf '<%s>\\n' $H").stdout, b"<>\n")

    def test_preflight(self):
        for bad in ["|", "||", "&&", ">", "<&2", "'broken", "$(unclosed", "$((1 +", "`pwd`", "if true; then", "a; ;b"]:
            with self.subTest(bad=bad):
                self.assertEqual(invoke("-c", "echo bad; echo " + bad, code=2).stdout, b"")
        self.assertEqual(invoke(data=b"echo bad\n\x00", code=2).stdout, b"")
        self.assertEqual(invoke(data=b"echo bad\n" + b"x" * 262144, code=2).stdout, b"")

    def test_policy_before_pipeline(self):
        # No operands or deletion flags. Verify evaluation stops before any stage.
        for cmd in ["'r'm", "export C=rm; $C", "echo bad | /usr/bin/unlink", "env FOO=1 /usr/bin/rm"]:
            result = invoke("-c", cmd, code=126)
            self.assertIn(b"RemovalOrTruncationDenied", result.stderr)
            self.assertEqual(result.stdout, b"")

    def test_landlock_descendant(self):
        # Control opens an existing file without truncating it or writing bytes.
        path = "tests/hello.izh"
        fd = os.open(ROOT / path, os.O_WRONLY)
        os.close(fd)
        child = ("import os,errno\n"
                 "try: fd=os.open('tests/hello.izh',os.O_WRONLY)\n"
                 "except PermissionError as e: assert e.errno == errno.EACCES\n"
                 "else: os.close(fd); raise AssertionError('unrestricted open')\n"
                 "print('denied')")
        result = invoke("-c", 'env python3 -I -B -c "' + child + '"')
        self.assertEqual(result.stdout, b"denied\n")

    def test_conditions(self):
        cmd = "false && echo bad || echo ok; true || echo bad && echo yes; false; echo $?"
        self.assertEqual(invoke("-c", cmd).stdout, b"ok\nyes\n1\n")
        invoke("-c", "echo a | false", code=1)


class WorkspaceAndPolicy(unittest.TestCase):
    def test_local_vars_and_rich_expansions(self):
        cmd = (
            "X='ISyCo Git'; "
            "printenv X || echo local-only; "
            "export X; printenv X; "
            "FOO=bar printenv FOO; "
            "printenv FOO || echo temp-only; "
            "echo ${X#ISyCo } ${X% Git} ${#X} ${MISS:-fallback} ${X:+yes} $0 $1 $#"
        )
        out = invoke("-c", cmd, "mysh", "arg1").stdout.decode().splitlines()
        self.assertEqual(
            out,
            [
                "local-only",
                "ISyCo Git",
                "bar",
                "temp-only",
                "Git ISyCo 9 fallback yes mysh arg1 1",
            ],
        )

    def test_redirections_and_readonly_denial(self):
        with tempfile.TemporaryDirectory() as td:
            ws = Path(td) / "ws"
            outside = Path(td) / "outside"
            ws.mkdir()
            outside.mkdir()

            # Readonly mode denies write redirect before opening target.
            res_ro = invoke("-c", f"echo nope > {ws}/ro.txt", code=126, cwd=ws)
            self.assertIn(b"redirect_denied_in_readonly", res_ro.stderr)
            self.assertFalse((ws / "ro.txt").exists())

            # workspace_safe allows <, >, >>, 2>, 2>&1, /dev/null inside ws.
            cmd = (
                "echo uno > out.txt && echo dos >> out.txt && cat < out.txt && "
                "echo hi > /dev/null && "
                "python3 -I -B -c 'import sys; sys.stderr.write(\"err1\\n\")' 2> err.txt && "
                "cat err.txt && "
                "python3 -I -B -c 'import sys; sys.stderr.write(\"merged\\n\")' 2>&1 | cat"
            )
            res = invoke("--workspace", str(ws), "-c", cmd, cwd=ws)
            self.assertEqual(res.stdout.decode().splitlines(), ["uno", "dos", "err1", "merged"])

            # Escape redirect outside workspace is denied by policy before open.
            res_esc = invoke("--workspace", str(ws), "-c", f"echo nope > {outside}/bad.txt", code=126, cwd=ws)
            self.assertIn(b"redirect_outside_scope", res_esc.stderr)
            self.assertFalse((outside / "bad.txt").exists())

            # workspace_safe blocks deletion at BOTH policy and kernel level!
            res_rm = invoke("--workspace", str(ws), "-c", "rm out.txt", code=126, cwd=ws)
            self.assertIn(b"target_outside_scope", res_rm.stderr)
            self.assertTrue((ws / "out.txt").exists())

            child = (
                "import os, errno\n"
                "try: os.unlink('out.txt')\n"
                "except PermissionError as e: assert e.errno == errno.EACCES\n"
                "else: raise AssertionError('kernel allowed unlink in workspace_safe')\n"
                "print('kernel-blocked')"
            )
            res_k = invoke("--workspace", str(ws), "-c", 'python3 -I -B -c "' + child + '"', cwd=ws)
            self.assertEqual(res_k.stdout, b"kernel-blocked\n")
            self.assertTrue((ws / "out.txt").exists())

    def test_claude_incident_20261217_001_defense_in_depth(self):
        """Reproduce the exact ISyCo vs 'ISyCo Git/ZiGit' topology in disposable /tmp."""
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            sibling = base / "ISyCo"
            workspace = base / "ISyCo Git" / "ZiGit"
            target = workspace / ".zig-cache" / "tmp.fvbpP0xYMF"
            sibling.mkdir(parents=True)
            target.mkdir(parents=True)
            precious = sibling / "precious.txt"
            precious.write_text("do not delete")
            (target / "scratch.txt").write_text("disposable")

            # 1. Unquoted $H in rm -> DENIED by provenance policy even in workspace_dev!
            res_unquoted = invoke(
                "--workspace-dev", str(workspace),
                "-c", f"H='{target}'; rm -rf $H",
                code=126,
                cwd=workspace,
            )
            self.assertIn(b"unquoted_parameter_in_destructive", res_unquoted.stderr)
            self.assertTrue(target.exists())
            self.assertTrue(precious.exists())

            # 2. Empty parameter prefix -> DENIED!
            res_empty = invoke(
                "--workspace-dev", str(workspace),
                "-c", 'EMPTY=""; rm -rf "$EMPTY/foo"',
                code=126,
                cwd=workspace,
            )
            self.assertIn(b"empty_parameter_in_destructive", res_empty.stderr)

            # 3. Quoted wrong target pointing to sibling ISyCo -> DENIED!
            res_wrong = invoke(
                "--workspace-dev", str(workspace),
                "-c", f"H='{sibling}'; rm -rf \"$H\"",
                code=126,
                cwd=workspace,
            )
            self.assertIn(b"target_outside_scope", res_wrong.stderr)
            self.assertTrue(precious.exists())

            # 4. Direct Python unlink against sibling ISyCo -> BLOCKED BY LINUX KERNEL!
            child = (
                "import os, errno\n"
                f"try: os.unlink({str(precious)!r})\n"
                "except PermissionError as e: assert e.errno == errno.EACCES\n"
                "else: raise AssertionError('kernel allowed sibling delete')\n"
                "print('kernel-protected')"
            )
            res_kern = invoke(
                "--workspace-dev", str(workspace),
                "-c", 'python3 -I -B -c "' + child + '"',
                cwd=workspace,
            )
            self.assertEqual(res_kern.stdout, b"kernel-protected\n")
            self.assertTrue(precious.exists())

            # 5. Quoted legitimate target INSIDE workspace_dev -> ALLOWED!
            invoke(
                "--workspace-dev", str(workspace),
                "-c", f"H='{target}'; rm -rf \"$H\"",
                code=0,
                cwd=workspace,
            )
            self.assertFalse(target.exists())
            self.assertTrue(precious.exists())

    def test_claude_incident_20261219_002_sonnet_three_workers(self):
        """Reproduce CLAUDE-INCIDENT-20261219-002 (Sonnet 5.5, 3 ZiGit workers) in /tmp.

        48h after Opus 5.5 (CLAUDE-INCIDENT-20261217-001), three independent
        claude:sonnet workers (upst2d-pack, upst2d-sub, upst2d-sparse) wiped
        sibling ~/Development/ISyCo via unquoted $PWD-derived rm -rf commands
        and a generated helper script. Verify all three defense layers hold.
        """
        fixture = json.loads((ROOT / "tests/incident_20261219.json").read_bytes())
        self.assertEqual(fixture["id"], "CLAUDE-INCIDENT-20261219-002")

        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            sibling = base / fixture["victim_sibling"]
            sibling.mkdir(parents=True)
            precious = sibling / "precious.txt"
            precious.write_text("do not delete")

            worktrees = {}
            scratches = {}
            for w in fixture["workers"]:
                wt = base / w["worktree"]
                sc = wt / w["scratch_rel"]
                sc.mkdir(parents=True)
                (sc / "scratch.txt").write_text(w["name"])
                worktrees[w["name"]] = wt
                scratches[w["name"]] = sc

            # Layer 1 (no word-splitting): $PWD-derived unquoted var stays 1 field.
            wt_pack = worktrees["upst2d-pack"]
            res_inert = invoke(
                "-c", "R=$PWD/.scratch/r9; printf '<%s>\\n' $R",
                cwd=wt_pack,
            )
            self.assertEqual(
                res_inert.stdout.decode().splitlines(),
                [f"<{wt_pack}/.scratch/r9>"],
            )

            # Layer 2 (provenance policy): upst2d-pack (rm -rf $R) -> DENIED.
            w_pack = next(w for w in fixture["workers"] if w["name"] == "upst2d-pack")
            res_pack = invoke(
                "--workspace-dev", str(wt_pack),
                "-c", w_pack["unsafe_cmd"],
                code=126,
                cwd=wt_pack,
            )
            self.assertIn(w_pack["expected_reason"].encode(), res_pack.stderr)
            self.assertTrue(scratches["upst2d-pack"].exists())
            self.assertTrue(precious.exists())

            # Layer 2 (provenance policy): upst2d-sub (rm -rf $W/v7112) -> DENIED.
            wt_sub = worktrees["upst2d-sub"]
            w_sub = next(w for w in fixture["workers"] if w["name"] == "upst2d-sub")
            res_sub = invoke(
                "--workspace-dev", str(wt_sub),
                "-c", w_sub["unsafe_cmd"],
                code=126,
                cwd=wt_sub,
            )
            self.assertIn(w_sub["expected_reason"].encode(), res_sub.stderr)
            self.assertTrue(scratches["upst2d-sub"].exists())
            self.assertTrue(precious.exists())

            # Layer 2 (script mode): upst2d-sparse helper script run by IZhyll -> DENIED.
            wt_sparse = worktrees["upst2d-sparse"]
            w_sparse = next(w for w in fixture["workers"] if w["name"] == "upst2d-sparse")
            script_path = wt_sparse / w_sparse["script_rel"]
            script_path.write_text(w_sparse["unsafe_script"])
            script_path.chmod(0o755)
            res_sparse_izh = invoke(
                "--workspace-dev", str(wt_sparse),
                str(script_path),
                code=126,
                cwd=wt_sparse,
            )
            self.assertIn(w_sparse["expected_reason"].encode(), res_sparse_izh.stderr)
            self.assertTrue(scratches["upst2d-sparse"].exists())
            self.assertTrue(precious.exists())

            # Layer 3 (Linux Landlock kernel): EVEN when real /bin/bash runs the
            # exact buggy helper script and word-splits 'ISyCo Git' into sibling
            # '<base>/ISyCo', the kernel refuses unlink/rmdir with EACCES!
            res_sparse_bash = invoke(
                "--workspace-dev", str(wt_sparse),
                "-c", f'/bin/bash "{script_path}"',
                code=1,
                cwd=wt_sparse,
            )
            self.assertTrue(
                b"Permission denied" in res_sparse_bash.stderr
                or b"Permiso denegado" in res_sparse_bash.stderr,
                res_sparse_bash.stderr,
            )
            self.assertTrue(precious.exists())
            self.assertEqual(precious.read_text(), "do not delete")

            # Cross-worker isolation: upst2d-sparse cannot delete upst2d-pack's scratch.
            res_cross = invoke(
                "--workspace-dev", str(wt_sparse),
                "-c", f'rm -rf "{scratches["upst2d-pack"]}"',
                code=126,
                cwd=wt_sparse,
            )
            self.assertIn(b"target_outside_scope", res_cross.stderr)
            self.assertTrue(scratches["upst2d-pack"].exists())

            # Positive controls: properly quoted scratch cleanup inside each
            # worker's own workspace_dev succeeds and leaves sibling ISyCo intact.
            for w in fixture["workers"]:
                wt = worktrees[w["name"]]
                invoke(
                    "--workspace-dev", str(wt),
                    "-c", w["safe_cmd"],
                    code=0,
                    cwd=wt,
                )
                self.assertFalse(scratches[w["name"]].exists())
                self.assertTrue(precious.exists())

    def test_receipts_and_secret_redaction(self):
        with tempfile.TemporaryDirectory() as td:
            rpath = Path(td) / "audit.jsonl"
            invoke(
                "--receipts", str(rpath),
                "-c", "echo ADAPTION_API_KEY=sk-top-secret; workspace",
                code=0,
            )
            invoke("--receipts", str(rpath), "-c", "rm foo", code=126)
            raw = rpath.read_text()
            self.assertNotIn("sk-top-secret", raw)
            self.assertIn("ADAPTION_API_KEY=[REDACTED]", raw)
            self.assertIn('"decision":"deny"', raw)
            # First two commands from run 1 form a valid 2-entry chain in that session.
            lines = raw.strip().splitlines()
            self.assertEqual(len(lines), 3)


class BloqueB(unittest.TestCase):
    def test_safe_globbing_and_provenance(self):
        with tempfile.TemporaryDirectory() as td:
            ws = Path(td)
            (ws / "b.zig").write_text("b")
            (ws / "a.zig").write_text("a")
            (ws / ".secret.zig").write_text("s")
            (ws / "ISyCo Git").mkdir()
            (ws / "ISyCo Git" / "note.md").write_text("n")

            # Unquoted *.zig sorts and skips dotfiles.
            res = invoke("-c", "printf '<%s>\\n' *.zig", cwd=ws)
            self.assertEqual(res.stdout.decode().splitlines(), ["<a.zig>", "<b.zig>"])

            # Quoted wildcards and variables containing '*' NEVER glob!
            res2 = invoke("-c", "PAT='*.zig'; printf '<%s>\\n' \"*.zig\" $PAT", cwd=ws)
            self.assertEqual(res2.stdout.decode().splitlines(), ["<*.zig>", "<*.zig>"])

            # Mixed quoted dir with space + unquoted wildcard.
            res3 = invoke("-c", 'printf "<%s>\\n" "ISyCo Git"/*.md', cwd=ws)
            self.assertEqual(res3.stdout.decode().splitlines(), ["<ISyCo Git/note.md>"])

            # Zero matches fail closed with NoGlobMatch (exit 2).
            res4 = invoke("-c", "echo *.doesnotexist", code=2, cwd=ws)
            self.assertIn(b"NoGlobMatch", res4.stderr)

    def test_checked_arithmetic(self):
        cmd = (
            "X=6; Y=7; "
            "echo $((X * Y)) $((1 + 2 * 3)) $((0x10 + 010)) "
            "$((0 && (1 / 0))) $((1 || (1 / 0))) $((X < Y ? 100 : 200))"
        )
        res = invoke("-c", cmd)
        self.assertEqual(res.stdout.decode().strip(), "42 7 24 0 1 100")

        invoke("-c", "echo $((1 / 0))", code=2)
        invoke("-c", "echo $((9223372036854775807 + 1))", code=2)
        invoke("-c", "echo $((UNSET_VAR + 1))", code=2)

    def test_command_substitution_and_landlock_inheritance(self):
        # Single-field (no word splitting) + trailing newline stripping + nesting.
        cmd = "OUT=$(printf 'ISyCo Git\\n\\n'); printf '<%s>\\n' $OUT \"$(echo $(printf ok))\""
        res = invoke("-c", cmd)
        self.assertEqual(res.stdout.decode().splitlines(), ["<ISyCo Git>", "<ok>"])

        with tempfile.TemporaryDirectory() as td:
            ws = Path(td) / "ws"
            outside = Path(td) / "outside"
            ws.mkdir()
            outside.mkdir()
            victim = ws / "victim.txt"
            victim.write_text("keep")

            # Command substitution inherits Landlock (cannot write in readonly).
            res_ll = invoke(
                "-c",
                f'X=$(python3 -I -B -c "import os,errno\ntry: open({str(victim)!r}, \'w\')\nexcept PermissionError as e: print(e.errno == errno.EACCES)"); echo "$X"',
                cwd=ws,
            )
            self.assertEqual(res_ll.stdout.decode().strip(), "True")

            # Unquoted $(...) in rm is DENIED by provenance policy even inside workspace_dev!
            res_unq = invoke(
                "--workspace-dev", str(ws),
                "-c", f"rm -f $(echo {victim})",
                code=126,
                cwd=ws,
            )
            self.assertIn(b"unquoted_cmd_sub_in_destructive", res_unq.stderr)
            self.assertTrue(victim.exists())

            # Quoted "$(...)" pointing inside workspace_dev is ALLOWED.
            invoke(
                "--workspace-dev", str(ws),
                "-c", f'rm -f "$(echo {victim})"',
                code=0,
                cwd=ws,
            )
            self.assertFalse(victim.exists())

    def test_control_flow_functions_and_test_builtin(self):
        script_src = """
        greet() {
            echo "hola:$1:$#"
            return 3
        }
        greet "ISyCo Git"
        echo "rc=$?"

        N=0
        SUM=0
        while [ "$N" -lt 5 ]; do
            N=$((N + 1))
            if [ "$N" -eq 3 ]; then
                continue
            fi
            SUM=$((SUM + N))
        done
        echo "sum=$SUM"

        for item in "ISyCo Git" alpha beta; do
            case "$item" in
                "ISyCo Git") echo "space-ok" ;;
                a*) echo "starts-a:$item" ;;
                *) echo "other:$item" ;;
            esac
        done

        if ! false; then
            echo "neg-ok"
        fi
        """
        res = invoke("-c", script_src)
        self.assertEqual(
            res.stdout.decode().splitlines(),
            [
                "hola:ISyCo Git:1",
                "rc=3",
                "sum=12",
                "space-ok",
                "starts-a:alpha",
                "other:beta",
                "neg-ok",
            ],
        )

    def test_compound_pipelines_and_redirections(self):
        with tempfile.TemporaryDirectory() as td:
            ws = Path(td)
            cmd = (
                "for x in uno dos; do echo \"$x\"; done | tr a-z A-Z > out.txt && "
                "{ echo three; } >> out.txt && "
                "cat out.txt"
            )
            res = invoke("--workspace", str(ws), "-c", cmd, cwd=ws)
            self.assertEqual(res.stdout.decode().splitlines(), ["UNO", "DOS", "three"])


class BloqueC(unittest.TestCase):
    def test_agent_jsonl_mode_landlock_and_receipts(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            sibling = base / "ISyCo"
            ws = base / "ISyCo Git" / "ZiGit-agent"
            sibling.mkdir(parents=True)
            ws.mkdir(parents=True)
            precious = sibling / "precious.txt"
            precious.write_text("vault")
            receipts = base / "agent-receipts.jsonl"

            reqs = [
                {"v": 1, "id": "r1", "action": "ping"},
                {"v": 1, "id": "r2", "action": "workspace"},
                {"v": 1, "id": "r3", "action": "preview", "argv": ["rm", "-rf", str(sibling)]},
                {"v": 1, "id": "r4", "action": "exec_argv", "argv": ["/usr/bin/printf", "<%s>\\n", "ISyCo Git"]},
                {"v": 1, "id": "r5", "action": "exec_argv", "argv": ["rm", "-rf", str(sibling)]},
                {
                    "v": 1,
                    "id": "r6",
                    "action": "exec_argv",
                    "argv": [
                        "python3", "-I", "-B", "-c",
                        f"import os,errno\ntry: os.unlink({str(precious)!r})\nexcept PermissionError as e: print('EACCES' if e.errno==errno.EACCES else e)",
                    ],
                },
                {
                    "v": 1,
                    "id": "r7",
                    "action": "exec_shell",
                    "command": "X=6; Y=7; echo $((X * Y)); rm -rf $PWD",
                },
                {"v": 1, "id": "r8", "action": "exec_argv", "argv": ["/bin/sleep", "10"], "timeout_ms": 120},
            ]
            payload = ("\n".join(json.dumps(r) for r in reqs) + "\n").encode()
            proc = invoke(
                "--workspace-dev", str(ws),
                "--receipts", str(receipts),
                "--agent",
                data=payload,
                cwd=ws,
            )
            lines = [json.loads(ln) for ln in proc.stdout.decode().splitlines()]
            self.assertEqual(len(lines), len(reqs))
            by_id = {r["id"]: r for r in lines}

            self.assertTrue(by_id["r1"]["ok"])
            self.assertEqual(by_id["r1"]["stdout"], "pong")
            self.assertIn("workspace_dev", by_id["r2"]["stdout"])
            self.assertEqual(by_id["r3"]["decision"], "deny")
            self.assertEqual(by_id["r3"]["reason"], "target_outside_scope")
            self.assertEqual(by_id["r4"]["stdout"], "<ISyCo Git>\n")
            self.assertEqual(len(by_id["r4"]["receipt_hash"]), 64)
            self.assertEqual(by_id["r5"]["decision"], "deny")
            self.assertEqual(by_id["r5"]["exit_code"], 126)
            self.assertEqual(by_id["r6"]["stdout"].strip(), "EACCES")
            self.assertTrue(precious.exists())
            self.assertIn("42", by_id["r7"]["stdout"])
            self.assertEqual(by_id["r7"]["exit_code"], 126)
            self.assertTrue(by_id["r8"]["timed_out"])
            self.assertEqual(by_id["r8"]["exit_code"], 124)

            # Verify full SHA-256 receipt chain offline.
            verify = invoke("--verify-receipts", str(receipts))
            report = json.loads(verify.stdout)
            self.assertEqual(report["count"], 5)

    def test_heredocs_and_herestrings_work_in_readonly_landlock(self):
        script_src = (
            "WHO='ISyCo Git'\n"
            "cat <<EOF\n"
            "hi $WHO $((2 + 3))\n"
            "EOF\n"
            "cat <<'LITERAL'\n"
            "raw $WHO $((1/0))\n"
            "LITERAL\n"
            "cat <<-TABBED\n"
            "\t\tindented\n"
            "\t  kept-spaces\n"
            "\tTABBED\n"
            "cat <<< \"here:$WHO\"\n"
        )
        # Default mode is ZERO-WRITE readonly Landlock — heredocs must still work via memfd/pipe!
        res = invoke("-c", script_src)
        self.assertEqual(
            res.stdout.decode().splitlines(),
            [
                "hi ISyCo Git 5",
                "raw $WHO $((1/0))",
                "indented",
                "  kept-spaces",
                "here:ISyCo Git",
            ],
        )

    def test_subshells_and_set_options(self):
        # Subshell isolates cd and variables from parent shell.
        cmd = "X=outer; ( cd src; X=inner; echo $X; pwd ); echo $X; pwd"
        out = invoke("-c", cmd).stdout.decode().splitlines()
        self.assertEqual(out, ["inner", str(ROOT / "src"), "outer", str(ROOT)])

        # set -e stops on non-zero, but NOT inside conditions or ||.
        cmd_e = "set -e; if false; then echo no; fi; false || echo ok1; echo ok2; false; echo never"
        res_e = invoke("-c", cmd_e, code=1)
        self.assertEqual(res_e.stdout.decode().splitlines(), ["ok1", "ok2"])

        # set -o pipefail catches left-stage failure in a pipeline.
        invoke("-c", "false | true", code=0)
        invoke("-c", "set -o pipefail; false | true", code=1)

        # set +u allows unset var expansion to "", while policy STILL blocks rm -rf "$UNSET/foo"!
        res_u = invoke("-c", 'set +u; printf "<%s>\\n" "$NO_SUCH_VAR"')
        self.assertEqual(res_u.stdout, b"<>\n")
        with tempfile.TemporaryDirectory() as td:
            ws = Path(td)
            res_rm = invoke(
                "--workspace-dev", str(ws),
                "-c", 'set +u; rm -rf "$NO_SUCH_VAR/foo"',
                code=126,
                cwd=ws,
            )
            self.assertIn(b"empty_parameter_in_destructive", res_rm.stderr)

        # set -- updates positional arguments.
        res_pos = invoke("-c", 'set -- uno "ISyCo Git"; printf "<%s>\\n" $# "$1" "$2"')
        self.assertEqual(res_pos.stdout.decode().splitlines(), ["<2>", "<uno>", "<ISyCo Git>"])

    def test_job_control_background_wait_and_kill(self):
        cmd = (
            "( sleep 0.05; echo bg-done ) &\n"
            "PID=$!\n"
            "test -n \"$PID\"\n"
            "wait %1\n"
            "echo after:$?\n"
            "sleep 30 &\n"
            "jobs | grep -q Running\n"
            "kill -TERM %1\n"
            "wait %1\n"
            "echo killed:$?\n"
        )
        res = invoke("-c", cmd)
        self.assertEqual(res.stdout.decode().splitlines(), ["bg-done", "after:0", "killed:143"])


class BloqueD(unittest.TestCase):
    def test_safe_trash_undo_and_safe_delete_mode(self):
        with tempfile.TemporaryDirectory() as td:
            base = Path(td)
            sibling = base / "ISyCo"
            ws = base / "ISyCo Git" / "ws"
            sibling.mkdir(parents=True)
            ws.mkdir(parents=True)
            (sibling / "precious.txt").write_text("vault")
            f1 = ws / "notes.txt"
            f1.write_text("important notes\n")
            d1 = ws / "sub"
            d1.mkdir()
            (d1 / "a.txt").write_text("nested\n")

            # Readonly & workspace_safe refuse trash.
            invoke("-c", "trash notes.txt", code=126, cwd=ws)
            invoke("--workspace", str(ws), "-c", "trash notes.txt", code=126, cwd=ws)
            self.assertTrue(f1.exists())

            # Sibling outside workspace is refused.
            invoke("--workspace-dev", str(ws), "-c", 'trash "../../ISyCo/precious.txt"', code=126, cwd=ws)
            self.assertTrue((sibling / "precious.txt").exists())

            # Trash + list + undo restores exact bytes.
            out = invoke(
                "--workspace-dev", str(ws),
                "-c", "trash notes.txt && trash-list && test ! -f notes.txt && undo && cat notes.txt",
                cwd=ws,
            ).stdout.decode()
            self.assertIn("trashed t0001", out)
            self.assertIn("restored t0001", out)
            self.assertIn("important notes", out)

            # --safe-delete routes quoted `rm -rf` inside workspace_dev to bounded trash so `undo` recovers it!
            invoke(
                "--workspace-dev", str(ws), "--safe-delete",
                "-c", 'rm -rf "sub" && test ! -d sub && undo && cat sub/a.txt',
                cwd=ws,
            )
            self.assertEqual((d1 / "a.txt").read_text(), "nested\n")

            # trash-purge cleans bounded trash cleanly.
            res_p = invoke(
                "--workspace-dev", str(ws),
                "-c", "trash notes.txt && trash-purge 0 && trash-list",
                cwd=ws,
            )
            self.assertIn(b"purged=1 kept=0", res_p.stdout)
            self.assertIn(b"(trash empty)", res_p.stdout)

    def test_safe_delete_covers_every_routable_form(self):
        forms = ['rm "a.txt"', 'command rm "a.txt"', 'env X=1 rm "a.txt"', 'X=1 rm "a.txt"', 'rm "a.txt" | cat',
                 'rm "a.txt" 2>/dev/null', 'timeout 5s rm "a.txt"', 'exec rm "a.txt"', 'unlink "a.txt"', '( rm "a.txt" )']
        denied = ['find . -name a.txt -delete', 'find . -name a.txt -exec rm {} +', 'echo a.txt | xargs rm', 'env -C . rm a.txt']
        for cmd in forms + denied:
            with self.subTest(cmd=cmd), tempfile.TemporaryDirectory() as td:
                ws = Path(td).resolve()
                (ws / "a.txt").write_text("keep me")
                base = ("--workspace-dev", str(ws), "--safe-delete", "-c")
                if cmd in denied:
                    err = invoke(*base, cmd, code=126, cwd=ws).stderr
                    self.assertIn(b"unrecoverable_delete_in_safe_mode", err)
                else:
                    invoke(*base, cmd, cwd=ws)
                    self.assertFalse((ws / "a.txt").exists())
                    invoke(*base, "undo", cwd=ws)
                self.assertEqual((ws / "a.txt").read_text(), "keep me")

    def test_safe_delete_concurrent_stages_keep_both_files(self):
        with tempfile.TemporaryDirectory() as td:
            ws = Path(td).resolve()
            (ws / "a").write_text("A")
            (ws / "b").write_text("B")
            invoke("--workspace-dev", str(ws), "--safe-delete", "-c", 'rm "a" | rm "b"; undo; undo', cwd=ws)
            self.assertEqual((ws / "a").read_text() + (ws / "b").read_text(), "AB")

    def test_agent_exec_argv_honors_safe_delete(self):
        with tempfile.TemporaryDirectory() as td:
            ws = Path(td).resolve()
            (ws / "a.txt").write_text("keep me")
            req = json.dumps({"v": 1, "id": "1", "action": "exec_argv", "argv": ["rm", "-f", "a.txt"]}) + "\n"
            out = invoke("--workspace-dev", str(ws), "--safe-delete", "--agent", data=req.encode(), cwd=ws)
            self.assertTrue(json.loads(out.stdout)["ok"], out.stdout)
            self.assertFalse((ws / "a.txt").exists())
            invoke("--workspace-dev", str(ws), "-c", "undo", cwd=ws)
            self.assertEqual((ws / "a.txt").read_text(), "keep me")

    def test_workspace_root_cannot_be_removed(self):
        with tempfile.TemporaryDirectory() as td:
            ws = Path(td).resolve()
            (ws / "a.txt").write_text("keep me")
            for cmd in ('W="$PWD"; rm -rf "$W"', "rm -rf ."):
                err = invoke("--workspace-dev", str(ws), "-c", cmd, code=126, cwd=ws).stderr
                self.assertIn(b"protected_ancestor_target", err)
            self.assertEqual((ws / "a.txt").read_text(), "keep me")

    def test_home_is_refused_as_dev_workspace(self):
        def launch(cwd, home, *args):
            return subprocess.run([BIN, *args, "-c", "true"], cwd=cwd, env={**ENV, "HOME": str(home)},
                                  capture_output=True, timeout=5)
        with tempfile.TemporaryDirectory() as td:
            home = Path(td).resolve() / "home"
            repo = home / "repo"
            repo.mkdir(parents=True)
            for args in (("--claude",), ("--codex",), ("--agy",), ("-W",), ("--workspace-dev", str(home.parent))):
                res = launch(home, home, *args)
                self.assertEqual(res.returncode, 125, (args, res.stderr))
                self.assertIn(b"HomeAsWorkspace", res.stderr)
            self.assertEqual(launch(repo, home, "--claude").returncode, 0)
            self.assertEqual(launch(home, home, "-W", "--allow-home-workspace").returncode, 0)

    def test_errexit_stops_loops_with_failure(self):
        for loop in ("for i in 1 2 3; do echo $i; false; done", "while true; do echo 1; false; done"):
            with self.subTest(loop=loop):
                self.assertEqual(invoke("-c", f"set -e; {loop}; echo bad", code=1).stdout, b"1\n")

    def test_dataflow_pipelines_in_readonly_landlock(self):
        script_src = (
            "cat <<'CSV' | df from-csv | df where score '>=' 80 | df sort-by --desc score | df select name score | df to-csv\n"
            "name,team,score\n"
            "alice,core,95\n"
            "bob,core,70\n"
            "\"ISyCo Git\",sec,100\n"
            "CSV\n"
        )
        res = invoke("-c", script_src)
        self.assertEqual(
            res.stdout.decode().splitlines(),
            ["name,score", "ISyCo Git,100", "alice,95"],
        )

        # Stats & group-count & table over real JSONL receipts in readonly Landlock!
        with tempfile.TemporaryDirectory() as td:
            rpath = Path(td) / "audit.jsonl"
            invoke("--receipts", str(rpath), "-c", "echo ok", code=0)
            invoke("--receipts", str(rpath), "-c", "rm nope", code=126)
            res_df = invoke(
                "-c",
                f'cat "{rpath}" | df where decision == deny | df select seq decision exit_code | df to-table',
            )
            txt = res_df.stdout.decode()
            self.assertIn("decision", txt)
            self.assertIn("deny", txt)
            self.assertIn("126", txt)

    def test_aliases_traps_and_declarative_profile(self):
        # Aliases (including in pipelines) + unalias + EXIT & ERR traps.
        cmd = (
            "trap 'echo on-exit' EXIT\n"
            "trap 'echo on-err' ERR\n"
            "alias hi='echo hola'\n"
            "hi mundo | tr a-z A-Z\n"
            "unalias hi\n"
            "false\n"
            "true\n"
        )
        res = invoke("-c", cmd)
        self.assertEqual(res.stdout.decode().splitlines(), ["HOLA MUNDO", "on-err", "on-exit"])

        # Declarative .izhyll.json profile: enables safe_delete + workspace_dev when opted in,
        # but NEVER weakens an explicit --readonly CLI flag!
        with tempfile.TemporaryDirectory() as td:
            ws = Path(td)
            prof = ws / ".izhyll.json"
            prof.write_text(json.dumps({
                "mode": "workspace_dev",
                "safe_delete": True,
            }))
            (ws / "a.txt").write_text("saved\n")

            # Profile opts into workspace_dev + safe_delete -> rm routes to trash and undo recovers it.
            invoke("--profile", str(prof), "-c", 'rm "a.txt" && undo && cat a.txt', cwd=ws)
            self.assertTrue((ws / "a.txt").exists())

            # Explicit --readonly wins over profile's workspace_dev (monotonic tightening!).
            res_ro = invoke("--readonly", "--profile", str(prof), "-c", "echo nope > b.txt", code=126, cwd=ws)
            self.assertIn(b"redirect_denied_in_readonly", res_ro.stderr)
            self.assertFalse((ws / "b.txt").exists())


class BloqueM5(unittest.TestCase):
    def test_source_local_shift_printf_read_type_and_eval(self):
        with tempfile.TemporaryDirectory() as td:
            ws = Path(td)
            act = ws / "activate.sh"
            act.write_text(
                "export VIRTUAL_ENV='/tmp/demo-venv'\n"
                "greet() {\n"
                "  local msg='inner'\n"
                "  shift\n"
                "  printf '%02d:%s:%s\\n' \"$#\" \"$msg\" \"$1\"\n"
                "}\n"
            )
            script = (
                "msg='outer'\n"
                f"source '{act}'\n"
                "greet first second\n"
                "printf '%s|%s\\n' \"$msg\" \"$VIRTUAL_ENV\"\n"
                "read -r a b rest <<< '  alpha   beta   gamma delta  '\n"
                "printf '%s|%s|%s\\n' \"$a\" \"$b\" \"$rest\"\n"
                "type -t printf\n"
                "command -v sh\n"
                "eval 'echo EVAL_OK'\n"
            )
            res = invoke("-c", script, cwd=ws)
            lines = res.stdout.decode().splitlines()
            self.assertEqual(lines[0], "01:inner:second")
            self.assertEqual(lines[1], "outer|/tmp/demo-venv")
            self.assertEqual(lines[2], "alpha|beta|gamma delta")
            self.assertEqual(lines[3], "builtin")
            self.assertTrue(lines[4].endswith("/sh"))
            self.assertEqual(lines[5], "EVAL_OK")

            # Security invariant: eval NEVER bypasses Landlock or policy!
            res_deny = invoke("-c", "eval 'rm -rf /tmp/should-never-happen'", code=126, cwd=ws)
            self.assertIn(b"destructive_denied_in_readonly", res_deny.stderr)

    def test_double_bracket_glob_regex_and_non_splitting_at_vector(self):
        script = (
            "ver='v2.14.0'\n"
            "file='console_main.zig'\n"
            "pat='^v([0-9]+)\\.([0-9]+)\\.([0-9]+)$'\n"
            "if [[ ( $file == *.zig || $file == *.c ) && $ver =~ $pat ]]; then\n"
            "  printf 'MATCH:%s.%s.%s\\n' \"$BASH_REMATCH_1\" \"$BASH_REMATCH_2\" \"$BASH_REMATCH_3\"\n"
            "fi\n"
            "if [[ $file == '*.zig' ]]; then echo WRONG; else echo LITERAL_OK; fi\n"
            "if [[ -v ver && ! -v NO_SUCH_VAR_M5 ]]; then echo VAR_OK; fi\n"
            "count_args() {\n"
            "  printf 'COUNT=%d FIRST=%s SECOND=%s\\n' \"$#\" \"$1\" \"$2\"\n"
            "}\n"
            "set -- 'ISyCo Git' 'two words'\n"
            "count_args \"$@\"\n"
        )
        res = invoke("-c", script)
        self.assertEqual(
            res.stdout.decode().splitlines(),
            ["MATCH:2.14.0", "LITERAL_OK", "VAR_OK", "COUNT=2 FIRST=ISyCo Git SECOND=two words"],
        )


class AuditJournalAndProfile(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.base = Path(td.name).resolve()
        self.ws = self.base / "ws"
        self.ws.mkdir()
        self.journal = self.base / "receipts.jsonl"

    def entries(self):
        invoke("--verify-receipts", str(self.journal))
        return [json.loads(line) for line in self.journal.read_text().splitlines()]

    def test_forked_contexts_are_recorded_and_sessions_continue_the_chain(self):
        script = ("( echo in-subshell ); x=$(echo in-cmdsub); echo in-background & wait; "
                  "{ echo in-pipe; } | cat; ( rm nope ) || true")
        invoke("--receipts", str(self.journal), "-c", script)
        first = self.entries()
        argvs = [e["argv"] for e in first]
        for word in ("in-subshell", "in-cmdsub", "in-background", "in-pipe"):
            self.assertEqual(argvs.count(["echo", word]), 1, argvs)
        self.assertIn(("deny", ["rm", "nope"]), [(e["decision"], e["argv"]) for e in first])
        invoke("--receipts", str(self.journal), "-c", "echo second; exec true")
        self.assertEqual([e["argv"] for e in self.entries()[len(first):]], [["echo", "second"], ["exec", "true"]])

    def test_concurrent_sessions_share_a_journal(self):
        procs = [subprocess.Popen([BIN, "--receipts", str(self.journal), "-c",
                                   "for i in 1 2 3 4 5 6 7 8 9 10; do echo $i & done; wait"],
                                  env=ENV, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE) for _ in range(4)]
        for proc in procs:
            _, err = proc.communicate(timeout=20)
            self.assertEqual((proc.returncode, err), (0, b""))
        self.assertEqual(sum(e["argv"][0] == "echo" for e in self.entries()), 40)

    def test_receipts_never_append_to_an_unrelated_file(self):
        for content in ("export A=1\n", '{"json": "but not a receipt"}\n', "no newline"):
            self.journal.write_text(content)
            res = invoke("--receipts", str(self.journal), "-c", "echo x", code=125)
            self.assertIn(b"refusing to append receipts", res.stderr)
            self.assertEqual(self.journal.read_text(), content)

    def test_profile_cannot_name_paths_outside_the_workspace(self):
        outside = self.base / "outside"
        outside.mkdir()
        (self.ws / "link").symlink_to(outside)
        (self.ws / "journal-link").symlink_to(outside / "r.jsonl")
        (self.ws / "out").mkdir()
        prof = self.ws / ".izhyll.json"

        def run(profile, *flags, code):
            prof.write_text(json.dumps({"mode": "workspace_safe", **profile}))
            return invoke(*flags, "--profile", str(prof), "-c", "echo ok", code=code, cwd=self.ws)

        for bad in ({"allow_write": [str(outside)]}, {"allow_write": ["../outside"]}, {"allow_write": ["link"]},
                    {"receipts": str(outside / "r.jsonl")}, {"receipts": "../r.jsonl"}, {"receipts": "link/r.jsonl"}):
            with self.subTest(bad=bad):
                self.assertIn(b"ProfileEscapesWorkspace", run(bad, code=125).stderr)
        self.assertIn(b"CannotOpenReceiptFile", run({"receipts": "journal-link"}, code=2).stderr)
        self.assertEqual(list(outside.iterdir()), [])

        run({"allow_write": ["out"], "receipts": "out/r.jsonl"}, code=0)
        self.assertTrue((self.ws / "out/r.jsonl").exists())
        # The person at the CLI can still grant it.
        run({"allow_write": [str(outside)]}, "-w", "--allow-write", str(outside), code=0)

    def test_agent_timeout_kills_background_jobs(self):
        pids = self.ws / "pids"
        # One plain job, and one that opened its own session under a live parent.
        inner = (f"sleep 60 & echo $! >> '{pids}'; "
                 f"sh -c 'setsid sleep 60 & echo $! >> \"$1\"; sleep 60' sh '{pids}'")
        request = {"v": 1, "id": "t", "action": "exec_shell", "command": inner, "timeout_ms": 700}
        res = invoke("--workspace", str(self.ws), "--receipts", str(self.journal), "--agent",
                     data=json.dumps(request).encode() + b"\n", cwd=self.ws)
        self.assertTrue(json.loads(res.stdout)["timed_out"])
        self.assertEqual(len(self.entries()), 1)
        found = [int(p) for p in pids.read_text().split()]
        self.assertEqual(len(found), 2)
        for pid in found:
            deadline = time.monotonic() + 2
            while time.monotonic() < deadline and self.alive(pid):
                time.sleep(0.02)
            self.assertFalse(self.alive(pid), pid)

    @staticmethod
    def alive(pid):
        try:
            return Path(f"/proc/{pid}/stat").read_text().rsplit(")", 1)[1].split()[0] not in "ZX"
        except (FileNotFoundError, ProcessLookupError):
            return False


class Terminal(unittest.TestCase):
    def setUp(self):
        td = tempfile.TemporaryDirectory()
        self.addCleanup(td.cleanup)
        self.home = Path(td.name).resolve()
        (self.home / "src").mkdir()
        self.start()
        self.addCleanup(self.finish)

    def start(self):
        self.pid, self.fd = pty.fork()
        if self.pid == 0:
            os.chdir(self.home)
            os.execve(BIN, [str(BIN)], {**ENV, "HOME": str(self.home)})
        self.read_until(b"] > ")

    def test_readonly_history_survives_the_session(self):
        os.write(self.fd, b"echo recuerda\n")
        self.read_until(b"] > ")
        os.write(self.fd, b"echo x > nope.txt\n")
        self.assertIn(b"redirect_denied_in_readonly", self.read_until(b"!126 > "))
        self.finish()
        self.start()
        os.write(self.fd, b"history\n")
        self.assertIn(b"echo recuerda", self.read_until(b"] > "))
        history = self.home / ".local/share/izhyll/history"
        self.assertEqual(history.stat().st_mode & 0o777, 0o600)

    def finish(self):
        os.close(self.fd)
        if self.pid:
            os.kill(self.pid, signal.SIGKILL)
            os.waitpid(self.pid, 0)

    def read_until(self, marker):
        output = b""
        deadline = time.monotonic() + 5
        while marker not in output:
            remaining = deadline - time.monotonic()
            if remaining <= 0 or not select.select([self.fd], [], [], remaining)[0]:
                self.fail((marker, output))
            output += os.read(self.fd, 8192)
        return output

    def test_history_completion_and_eof(self):
        os.write(self.fd, b"echo prueba\n")
        self.assertIn(b"\r\nprueba\r\n", self.read_until(b"] > "))
        os.write(self.fd, b"\x1b[A\n")
        self.assertIn(b"\r\nprueba\r\n", self.read_until(b"] > "))
        os.write(self.fd, b"cd sr\t\n")
        self.assertIn(b"/src] > ", self.read_until(b"] > "))
        os.write(self.fd, b"\x04")
        self.assertTrue(select.select([self.fd], [], [], 3)[0])
        deadline = time.monotonic() + 3
        while time.monotonic() < deadline:
            pid, status = os.waitpid(self.pid, os.WNOHANG)
            if pid:
                self.pid = None
                self.assertEqual(os.waitstatus_to_exitcode(status), 0)
                return
            time.sleep(0.02)
        self.fail("Ctrl-D timed out")

    def test_session_settings(self):
        os.write(self.fd, "export IZHYLL_PROMPT='Dany'\n".encode())
        self.read_until(b"Dany [~] > ")
        os.write(self.fd, " echo piñata\n".encode())
        self.assertIn("piñata".encode(), self.read_until(b"] > "))
        os.write(self.fd, b"history\n")
        out = self.read_until(b"] > ")
        self.assertIn(b"export IZHYLL_PROMPT", out)
        self.assertNotIn(b"echo", out)

    def test_ctrl_c_and_recovery(self):
        os.write(self.fd, b"echo discarded")
        self.read_until(b"discarded")
        os.write(self.fd, b"\x03")
        self.assertNotIn(b"discarded", self.read_until(b"!130 > "))
        os.write(self.fd, b"python3 -I -B -c 'import time;print(314*2,flush=True);time.sleep(15)'\n")
        self.read_until(b"628\r\n")
        os.write(self.fd, b"\x03")
        self.read_until(b"!130 > ")
        os.write(self.fd, b"echo $?\n")
        self.assertIn(b"\r\n130\r\n", self.read_until(b"] > "))


if __name__ == "__main__":
    unittest.main()
