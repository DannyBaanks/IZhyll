"""Offline review of a worker's contribution. No inference or dispatch."""
import argparse
import json
import subprocess

AREAS = {"canary": "tests/canary/argv.zig", "lex": "src/lex.zig", "preview": "src/preview.zig"}


def git(*args):
    return subprocess.check_output(["git", *args], text=True).strip()


def check(area):
    ref = "refs/heads/worker/" + area
    sha = git("rev-parse", "--verify", ref + "^{commit}")
    base = git("merge-base", "main", sha)
    if git("rev-list", "--count", base + ".." + sha) != "1":
        raise SystemExit("Expected a single worker commit")
    expected = AREAS[area]
    if git("diff", "--name-status", "--no-renames", base, sha) != "A\t" + expected:
        raise SystemExit("Unexpected worker scope")
    if not git("ls-tree", sha, "--", expected).startswith("100644 blob "):
        raise SystemExit("Expected a regular source file")
    git("diff", "--check", base, sha)
    print(json.dumps({"area": area, "base": base, "commit": sha, "path": expected}))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["check"])
    parser.add_argument("area", choices=AREAS)
    args = parser.parse_args()
    check(args.area)
