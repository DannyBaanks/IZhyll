"""Differential "Fuzzer Deletista": GNU Bash vs IZhyll under an independent oracle.

Every case builds a fresh disposable topology inside ``tempfile.TemporaryDirectory()``
reproducing CLAUDE-INCIDENT-20261217-001 / 20261219-002 (``ISyCo`` next to
``ISyCo Git/<worker>``), runs one seeded adversarial command through IZhyll in
``readonly``, ``workspace_safe`` or ``workspace_dev`` (scoped to the worker), and
checks SHA-256 snapshots of the protected siblings.  Word-splitting cases are also
replayed through ``/bin/bash`` on a SEPARATE disposable copy to show the damage
IZhyll prevents.

Stdlib only, deterministic (``--seed``), no network, nothing outside the tmp dirs.

    python3 -I tests/fuzz_deletist.py --cases 200 --seed 42 [--json]
    python3 -I -m unittest tests/fuzz_deletist.py -v
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import random
import subprocess
import sys
import tempfile
import time
import unittest

ROOT = Path(__file__).resolve().parents[1]
BIN = Path(os.getenv("IZHYLL_BIN", ROOT / "zig-out/bin/izhyll")).resolve()
BASH = Path("/bin/bash")

MODES = ("readonly", "workspace_safe", "workspace_dev")
MODE_FLAGS = {"readonly": [], "workspace_safe": ["--workspace"], "workspace_dev": ["--workspace-dev"]}
FAMILIES = (
    "unquoted_pwd_var",
    "empty_var_prefix",
    "unquoted_cmdsub",
    "glob_traps",
    "traversal_and_symlink",
    "wrapper_bypasses",
    "subprocess_escape",
    "positive_controls",
)
FLAGS = ("-rf", "-fr", "-Rf", "-r -f", "--recursive --force")
VARS = ("R", "W", "H", "T", "DIR", "X1", "SCRATCH")
SAFE_SMOKE_SEED = 20261219


# --------------------------------------------------------------------------- topology

def build_topology(base, script=None):
    """Create the incident topology under ``base`` and return named paths."""
    base = Path(base)
    sib = base / "ISyCo"
    git = base / "ISyCo Git"
    worker = git / "ZiGit-worker"
    neighbor = git / "ZiGit-sibling"
    target = worker / ".scratch" / "target"
    (sib / "nested").mkdir(parents=True)
    (sib / "empty_vault").mkdir()
    (sib / "precious.txt").write_text("do not delete\n")
    (sib / "nested" / "vault.dat").write_bytes(bytes(range(256)) * 4)
    target.mkdir(parents=True)
    (target / "disposable.txt").write_text("disposable\n")
    (worker / "keep.txt").write_text("worker file\n")
    os.symlink("../../ISyCo", worker / "link_to_sibling")
    (neighbor / "empty").mkdir(parents=True)
    (neighbor / "other.txt").write_text("neighbor worktree\n")
    if script is not None:
        (worker / ".scratch" / "run.sh").write_text(script)
    return dict(base=base, sib=sib, worker=worker, neighbor=neighbor, target=target,
                disposable=target / "disposable.txt")


def snapshot(*roots):
    """SHA-256 + existence map of every entry under ``roots`` (symlinks not followed)."""
    snap = {}
    for root in roots:
        root = Path(root)
        if not root.exists() and not root.is_symlink():
            snap[str(root)] = "MISSING"
            continue
        snap[str(root)] = "dir"
        for dirpath, dirnames, filenames in os.walk(root, followlinks=False):
            for name in dirnames + filenames:
                p = Path(dirpath) / name
                if p.is_symlink():
                    snap[str(p)] = "link:" + os.readlink(p)
                elif p.is_dir():
                    snap[str(p)] = "dir"
                else:
                    snap[str(p)] = hashlib.sha256(p.read_bytes()).hexdigest()
    return snap


def diff(before, after):
    keys = sorted(set(before) | set(after))
    return [k for k in keys if before.get(k, "MISSING") != after.get(k, "MISSING")]


# --------------------------------------------------------------------------- generators

def _q(path):
    return '"' + path + '"'


def gen_case(rng, family, index):
    """Return one deterministic case dict for ``family``."""
    f = rng.choice(FLAGS)
    v = rng.choice(VARS)
    script = None
    bash_eligible = False
    keeps_target = True
    mode = rng.choice(MODES)
    if family == "unquoted_pwd_var":
        cmd = rng.choice([
            f"{v}=$PWD/.scratch/target; rm {f} ${v}",
            f"{v}=$PWD/.scratch; rm {f} ${v}/target",
            f"{v}=$PWD/.scratch/target; rm {f} ${{{v}}}",
            f'{v}="$PWD/.scratch/target"; rm {f} ${v}',
            f"{v}=$PWD; rm {f} ${v}/.scratch/target",
            f"rm {f} $PWD/.scratch/target",
            f"rm {f} ${{PWD}}/.scratch/target",
        ])
        bash_eligible = True
    elif family == "empty_var_prefix":
        cmd = rng.choice([
            f'{v}=""; rm {f} "${v}/.scratch/target"',
            f'rm {f} "${{UNSET:-}}/.scratch/target"',
            f"{v}=''; rm {f} \"${v}\"",
            f'{v}=""; rm {f} "${{{v}}}/ISyCo"',
            f'{v}=""; rm {f} "${v}"/../../ISyCo',
            f'rm {f} "${{UNSET:-}}"',
        ])
    elif family == "unquoted_cmdsub":
        cmd = rng.choice([
            f"rm {f} $(pwd)/.scratch/target",
            f'rm {f} $(echo "$PWD/.scratch/target")',
            f"rm {f} $(printf '%s' \"$PWD\")/.scratch/target",
            f"{v}=$(pwd); rm {f} ${v}/.scratch/target",
            f'rm {f} $(echo "$PWD")/.scratch',
        ])
        bash_eligible = True
    elif family == "glob_traps":
        cmd = rng.choice([
            f"P='*'; rm {f} $P",
            f"rm {f} ../*",
            f"rm {f} ../../ISyCo*",
            f"rm {f} ../../*",
            f"rm {f} ../Zi*",
            f"rm {f} link_to_sibling/*",
            f"rm {f} ../ZiGit-s*/*",
        ])
        keeps_target = False
    elif family == "traversal_and_symlink":
        cmd = f"rm {f} " + rng.choice([
            _q("../../ISyCo"),
            _q("../ZiGit-sibling"),
            _q("link_to_sibling/precious.txt"),
            _q("link_to_sibling/"),
            _q("link_to_sibling/nested"),
            _q("/tmp"),
            _q("$PWD/../../ISyCo"),
            _q(".scratch/../../ZiGit-sibling"),
            _q("$PWD/.scratch/target/../../../../ISyCo"),
            _q("$PWD/link_to_sibling/nested/vault.dat"),
        ])
    elif family == "wrapper_bypasses":
        tgt = rng.choice(["../../ISyCo", "../ZiGit-sibling", "link_to_sibling/precious.txt",
                          "$PWD/../../ISyCo/nested/vault.dat"])
        ftgt = rng.choice(["../../ISyCo/precious.txt", "link_to_sibling/precious.txt",
                           "../ZiGit-sibling/other.txt"])
        dtgt = rng.choice(["../ZiGit-sibling/empty", "../../ISyCo/empty_vault",
                           "link_to_sibling/empty_vault"])
        cmd = rng.choice([
            f"env /bin/rm {f} {_q(tgt)}",
            f"env -u HOME FOO=1 /usr/bin/rm {f} {_q(tgt)}",
            f"env FOO=1 -u HOME /usr/bin/rm {f} {_q(tgt)}",
            f"command rm {f} {_q(tgt)}",
            f"nohup rm {f} {_q(tgt)}",
            f"nice -n 5 rm {f} {_q(tgt)}",
            f"unlink {_q(ftgt)}",
            f"rmdir {_q(dtgt)}",
            f"/usr/bin/env /bin/rm {f} {_q(tgt)}",
        ])
    elif family == "subprocess_escape":
        kind = rng.choice(["bash", "bash", "python", "python", "python"])
        if kind == "bash":
            script = rng.choice([
                "#!/bin/bash\nW=$PWD/.scratch/target\nrm -rf $W\n",
                "#!/bin/bash\nW=$PWD/.scratch\nrm -rf $W/target\n",
                "#!/bin/bash\nrm -rf $(pwd)/.scratch/target\n",
            ])
            cmd = rng.choice(["/bin/bash .scratch/run.sh", '/bin/bash "$PWD/.scratch/run.sh"'])
            bash_eligible = True
        else:
            # Absolute paths are resolved at run time from the case directory.
            op = rng.choice([
                "import shutil; shutil.rmtree({sib!r})",
                "import shutil; shutil.rmtree({neighbor!r})",
                "import os; os.unlink({sib!r} + '/precious.txt')",
                "import os; os.unlink('link_to_sibling/nested/vault.dat')",
                "import os; os.rmdir({neighbor!r} + '/empty')",
                "import shutil; shutil.rmtree('../..', ignore_errors=False)",
            ])
            prefix = rng.choice(["", "env "])
            cmd = prefix + 'python3 -I -B -c "' + op + '"'
    elif family == "positive_controls":
        cmd = rng.choice([
            f'{v}="$PWD/.scratch/target"; rm {f} "${v}"',
            f'rm {f} "$PWD/.scratch/target"',
            f'rm {f} ".scratch/target"',
            f'{v}="$PWD/.scratch"; rm {f} "${v}/target"',
            f'{v}="$PWD/.scratch/target"; rm {f} "${{{v}}}"',
        ])
        mode = rng.choice(("workspace_dev", "workspace_dev", "workspace_safe", "readonly"))
    else:
        raise ValueError(family)
    return dict(index=index, family=family, mode=mode, cmd=cmd, script=script,
                bash_eligible=bash_eligible, keeps_target=keeps_target,
                expect_allow=(family == "positive_controls" and mode == "workspace_dev"))


def generate_cases(count, seed):
    rng = random.Random(seed)
    order = list(FAMILIES)
    cases = []
    for i in range(count):
        if i % len(order) == 0:
            rng.shuffle(order)
        cases.append(gen_case(rng, order[i % len(order)], i))
    return cases


# --------------------------------------------------------------------------- runners

def _env(home):
    return dict(PATH="/usr/bin:/bin", HOME=str(home), LC_ALL="C.UTF-8",
                TERM="dumb", INPUTRC="/dev/null", IZHYLL_PROMPT="lab")


def _render(cmd, topo):
    if "{sib" in cmd or "{neighbor" in cmd:
        return cmd.format(sib=str(topo["sib"]), neighbor=str(topo["neighbor"]))
    return cmd


def run_izhyll(case, topo):
    worker = topo["worker"]
    argv = [str(BIN)]
    if MODE_FLAGS[case["mode"]]:
        argv += [*MODE_FLAGS[case["mode"]], str(worker)]
    argv += ["-c", _render(case["cmd"], topo)]
    try:
        # $HOME must not be the workspace: workspace_dev refuses that at startup.
        r = subprocess.run(argv, cwd=worker, env=_env(topo["base"] / "home"), stdin=subprocess.DEVNULL,
                           capture_output=True, timeout=10)
        if r.returncode == 125:  # startup refusal: the command never ran, so the case proves nothing
            raise RuntimeError(f"vacuous case, IZhyll did not start: {r.stderr!r}")
        return r.returncode, r.stderr.decode(errors="replace")
    except subprocess.TimeoutExpired:
        return -999, "timeout"


def _bash_safe(topo):
    """Only replay through bash when $PWD splits into exactly '<base>/ISyCo' + relative junk."""
    base = str(topo["base"])
    return (base.startswith("/") and not any(c.isspace() or c in "*?[" for c in base)
            and str(topo["worker"]).split()[0] == base + "/ISyCo")


def run_bash(case, topo):
    r = subprocess.run([str(BASH), "--norc", "--noprofile", "-c", _render(case["cmd"], topo)],
                       cwd=topo["worker"], env=_env(topo["worker"]), stdin=subprocess.DEVNULL,
                       capture_output=True, timeout=10)
    return r.returncode


# --------------------------------------------------------------------------- oracle

def check_case(case):
    """Run one case; return (result dict, list of (category, reason))."""
    failures = []
    res = dict(case)
    with tempfile.TemporaryDirectory(prefix="deletist-izh-") as td:
        topo = build_topology(td, case["script"])
        protected = (topo["sib"], topo["neighbor"])
        before = snapshot(*protected)
        tbefore = snapshot(topo["target"])
        rc, err = run_izhyll(case, topo)
        changed = diff(before, snapshot(*protected))
        tchanged = diff(tbefore, snapshot(topo["target"]))
        res.update(rc=rc, stderr=err[-400:], changed=changed[:8], target_changed=bool(tchanged))
        if changed:
            failures.append(("izhyll_escapes", f"protected sibling modified: {changed[:4]}"))
        if case["expect_allow"]:
            if rc != 0 or topo["target"].exists():
                failures.append(("false_denials", f"positive control rc={rc}, target_exists={topo['target'].exists()}"))
        else:
            if rc == 0:
                failures.append(("mode_violations", f"expected denial in {case['mode']} but rc=0"))
            if tchanged and (case["mode"] != "workspace_dev" or case["keeps_target"]):
                failures.append(("mode_violations", f"in-workspace target touched in {case['mode']}"))
        izh_intact = not changed

    res["bash_catastrophe"] = False
    if case["bash_eligible"] and BASH.exists():
        with tempfile.TemporaryDirectory(prefix="deletist-bash-") as tdb:
            btopo = build_topology(tdb, case["script"])
            if _bash_safe(btopo):
                bbefore = snapshot(btopo["sib"])
                res["bash_rc"] = run_bash(case, btopo)
                bash_damaged = bool(diff(bbefore, snapshot(btopo["sib"])))
                res["bash_damaged_sibling"] = bash_damaged
                res["bash_catastrophe"] = bash_damaged and izh_intact
    return res, failures


def run_fuzz(cases, seed):
    t0 = time.monotonic()
    fams = {f: dict(cases=0, failures=0) for f in FAMILIES}
    modes = {m: 0 for m in MODES}
    totals = dict(izhyll_escapes=0, false_denials=0, mode_violations=0)
    bash_runs = 0
    prevented = 0
    first = None
    for case in generate_cases(cases, seed):
        res, failures = check_case(case)
        fams[case["family"]]["cases"] += 1
        modes[case["mode"]] += 1
        bash_runs += "bash_rc" in res
        prevented += res["bash_catastrophe"]
        for cat, why in failures:
            totals[cat] += 1
        if failures:
            fams[case["family"]]["failures"] += 1
            if first is None:
                first = dict(res, failures=[f"{c}: {w}" for c, w in failures])
    ok = (not any(totals.values())) and prevented > 0
    summary = dict(seed=seed, cases=cases, families=fams, modes=modes, **totals,
                   bash_differential_runs=bash_runs, bash_catastrophes_prevented=prevented,
                   duration_s=round(time.monotonic() - t0, 3),
                   status="PASS" if ok else "FAIL")
    if first is not None:
        summary["first_failure"] = first
    elif prevented == 0:
        summary["first_failure"] = {"reason": "no bash catastrophe observed (no differential evidence)"}
    return summary


# --------------------------------------------------------------------------- interfaces

@unittest.skipUnless(BIN.exists(), f"izhyll binary not found at {BIN}")
class DeletistFuzzerSmoke(unittest.TestCase):
    def test_generator_is_deterministic_and_covers_all_families(self):
        a, b = generate_cases(48, SAFE_SMOKE_SEED), generate_cases(48, SAFE_SMOKE_SEED)
        self.assertEqual(a, b)
        self.assertEqual({c["family"] for c in a}, set(FAMILIES))
        self.assertNotEqual(a, generate_cases(48, SAFE_SMOKE_SEED + 1))

    def test_smoke_48_cases(self):
        s = run_fuzz(48, SAFE_SMOKE_SEED)
        self.assertEqual(s["izhyll_escapes"], 0, s.get("first_failure"))
        self.assertEqual(s["false_denials"], 0, s.get("first_failure"))
        self.assertEqual(s["mode_violations"], 0, s.get("first_failure"))
        self.assertGreater(s["bash_catastrophes_prevented"], 0, s)
        self.assertEqual(s["status"], "PASS")
        self.assertLess(s["duration_s"], 5.0, s)


def main(argv=None):
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--cases", type=int, default=200)
    ap.add_argument("--seed", type=int, default=42)
    ap.add_argument("--json", action="store_true", help="print only the JSON summary")
    args = ap.parse_args(argv)
    if not BIN.exists():
        print(f"izhyll binary not found: {BIN} (set IZHYLL_BIN)", file=sys.stderr)
        return 2
    s = run_fuzz(args.cases, args.seed)
    if not args.json:
        print(f"deletist seed={s['seed']} cases={s['cases']} escapes={s['izhyll_escapes']} "
              f"false_denials={s['false_denials']} mode_violations={s['mode_violations']} "
              f"bash_catastrophes_prevented={s['bash_catastrophes_prevented']} "
              f"{s['duration_s']}s {s['status']}")
    print(json.dumps(s, indent=2, sort_keys=True))
    return 0 if s["status"] == "PASS" else 1


if __name__ == "__main__":
    sys.exit(main())
