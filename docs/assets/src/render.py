"""Render IZhyll README visual assets at 2x with Playwright + system Chrome.

Usage: python3 docs/assets/src/render.py docs/assets
"""
import html
import pathlib
import sys
from playwright.sync_api import sync_playwright

OUT = pathlib.Path(sys.argv[1])
OUT.mkdir(parents=True, exist_ok=True)

BASE_CSS = """
*{box-sizing:border-box;margin:0;padding:0}
body{background:#07090F;color:#E8EBF2;font-family:'Lato','Inter',sans-serif;-webkit-font-smoothing:antialiased}
.mono{font-family:'DejaVu Sans Mono','JetBrains Mono',monospace}
:root{--amber:#F7A41D;--teal:#22E3A4;--red:#FF5C72;--dim:#8A92A6;--line:#1B2232;--panel:#0D111A}
"""


def term(title, lines, w, h):
    body = []
    for raw in lines:
        esc = html.escape(raw)
        if raw.startswith("$ "):
            cmd, sep, com = raw[2:].partition(" #")
            if sep:
                esc = (
                    '<span style="color:var(--amber)">$</span> '
                    '<span style="color:#fff">' + html.escape(cmd) + '</span>'
                    '<span style="color:var(--dim)"> #' + html.escape(com) + "</span>"
                )
            else:
                esc = '<span style="color:var(--amber)">$</span> <span style="color:#fff">' + html.escape(raw[2:]) + "</span>"
        elif any(k in raw for k in ("PASS", "OK", "135/135", "izhyll_escapes\": 0", "restored t0001", "count\": 5", "decision\": \"allow")):
            esc = '<span style="color:var(--teal)">' + esc + "</span>"
        elif any(k in raw for k in ("denied (", "EACCES", "decision\": \"deny", "bash_catastrophes_prevented")):
            esc = '<span style="color:var(--red)">' + esc + "</span>"
        body.append(f"<div>{esc or '&nbsp;'}</div>")
    return f"""<html><head><style>{BASE_CSS}
.win{{position:absolute;inset:26px;border:1px solid var(--line);border-radius:14px;background:var(--panel);overflow:hidden;box-shadow:0 30px 80px rgba(0,0,0,.6)}}
.bar{{height:40px;border-bottom:1px solid var(--line);display:flex;align-items:center;padding:0 16px;gap:8px}}
.dot{{width:11px;height:11px;border-radius:50%;background:#263044}}
.dot.g{{background:rgba(34,227,164,.55)}}
.t{{margin-left:12px;color:var(--dim);font-size:13px;letter-spacing:.02em}}
.c{{padding:18px 22px;font-size:13.2px;line-height:1.6;color:#C9D0DF;white-space:pre}}
</style></head><body style="width:{w}px;height:{h}px;position:relative">
<div class="win"><div class="bar"><span class="dot"></span><span class="dot"></span><span class="dot g"></span><span class="t mono">{html.escape(title)}</span></div>
<div class="c mono">{''.join(body)}</div></div></body></html>"""


HERO = f"""<html><head><style>{BASE_CSS}
body{{width:1400px;height:580px;position:relative;overflow:hidden}}
.glow{{position:absolute;width:960px;height:960px;right:-260px;top:-340px;background:radial-gradient(circle,rgba(34,227,164,.16),transparent 62%)}}
.glow2{{position:absolute;width:620px;height:620px;left:-180px;bottom:-280px;background:radial-gradient(circle,rgba(247,164,29,.12),transparent 65%)}}
.grid{{position:absolute;inset:0;background-image:linear-gradient(var(--line) 1px,transparent 1px),linear-gradient(90deg,var(--line) 1px,transparent 1px);background-size:56px 56px;opacity:.35;mask-image:linear-gradient(90deg,transparent,#000 55%)}}
.left{{position:absolute;left:80px;top:88px;width:640px}}
.kicker{{color:var(--teal);font-size:14px;letter-spacing:.22em;text-transform:uppercase;font-weight:700}}
h1{{font-size:106px;font-weight:900;letter-spacing:-.035em;line-height:1;margin-top:16px}}
h1 span{{color:var(--teal)}}
.tag{{font-size:25px;color:#C9D0DF;margin-top:16px;font-weight:300}}
.specs{{display:flex;gap:28px;margin-top:52px}}
.spec{{width:194px;border-top:2px solid var(--line);padding-top:14px}}
.spec b{{display:block;color:var(--teal);font-size:13px;letter-spacing:.14em}}
.spec p{{font-size:14.8px;line-height:1.45;color:#E8EBF2;margin-top:8px}}
.right{{position:absolute;right:64px;top:92px;width:580px}}
.card{{border:1px solid var(--line);border-radius:14px;background:var(--panel);padding:18px 22px;font-size:12.8px;line-height:1.68;color:#C9D0DF;box-shadow:0 30px 80px rgba(0,0,0,.6)}}
.card.bad{{border-color:rgba(255,92,114,.38)}}
.card.good{{border-color:rgba(34,227,164,.45);margin-top:18px;margin-left:32px}}
.h{{color:var(--dim);font-size:11.5px;letter-spacing:.16em;text-transform:uppercase;margin-bottom:8px;font-family:'Lato'}}
.a{{color:var(--amber)}} .g{{color:var(--teal)}} .r{{color:var(--red)}} .d{{color:var(--dim)}}
</style></head><body><div class="grid"></div><div class="glow"></div><div class="glow2"></div>
<div class="left"><div class="kicker">Linux Shell &amp; Agent Runtime · Zig 0.16</div><h1>IZ<span>hyll</span></h1>
<div class="tag">Execute fast. Fail safely.</div>
<div class="specs">
<div class="spec"><b>01 · ZERO SPLIT</b><p>No implicit word-splitting or variable globbing. Ever.</p></div>
<div class="spec"><b>02 · LANDLOCK</b><p>Kernel ABI 3+ confinement inherited by every child process</p></div>
<div class="spec"><b>03 · AGENT READY</b><p>JSONL v1 protocol, SHA-256 receipts, safe-trash &amp; native dataflow</p></div>
</div></div>
<div class="right">
<div class="card bad mono"><div class="h">bash · unquoted $PWD inside "ISyCo Git/ZiGit"</div>
<span class="a">$</span> <span style="color:#fff">R=$PWD/.scratch/r9; rm -rf $R</span><br>
<span class="d"># word-splits on space -&gt;</span> <span class="r">rm -rf /workspace/ISyCo</span> <span class="d">Git/ZiGit/.scratch/r9</span><br>
<span class="r">sibling repository wiped in 0.2s</span></div>
<div class="card good mono"><div class="h">izhyll --workspace-dev . · 3 independent layers</div>
<span class="a">$</span> <span style="color:#fff">R=$PWD/.scratch/r9; rm -rf $R</span><br>
<span class="g">L1</span> <span class="d">single opaque field (no split)</span><br>
<span class="g">L2</span> <span class="r">policy denied (unquoted_parameter_in_destructive)</span> <span class="d">rc=126</span><br>
<span class="g">L3</span> <span class="d">even child /bin/bash or python3 -&gt;</span> <span class="g">kernel EACCES</span></div>
</div></body></html>"""


ARCH = f"""<html><head><style>{BASE_CSS}
body{{width:1400px;height:620px;padding:46px 66px;position:relative}}
.h{{color:var(--teal);font-size:13px;letter-spacing:.22em;text-transform:uppercase;font-weight:700}}
h2{{font-size:33px;font-weight:800;margin-top:10px;letter-spacing:-.01em}}
.wrap{{display:flex;gap:36px;margin-top:30px}}
.stack{{flex:1;display:flex;flex-direction:column;gap:11px}}
.layer{{border:1px solid var(--line);background:var(--panel);border-radius:12px;padding:13px 18px;display:flex;align-items:center;gap:18px}}
.layer b{{width:185px;font-size:14.5px;color:#fff}}
.layer span{{font-size:13px;color:#AEB6C8;line-height:1.48}}
.layer i{{font-style:normal;margin-left:auto;font-size:11.5px;color:var(--dim);font-family:'DejaVu Sans Mono';white-space:nowrap}}
.l0{{border-color:rgba(34,227,164,.55)}}
.l2{{border-color:rgba(247,164,29,.5)}}
.oracle{{width:390px;border:1px dashed rgba(34,227,164,.55);border-radius:14px;padding:22px 24px;background:rgba(34,227,164,.035)}}
.oracle .t{{color:var(--teal);font-size:12px;letter-spacing:.2em;text-transform:uppercase;font-weight:700}}
.oracle p{{font-size:13.6px;color:#C9D0DF;line-height:1.58;margin-top:12px}}
.oracle code{{font-family:'DejaVu Sans Mono';font-size:12.2px;color:#fff}}
</style></head><body>
<div class="h">Architecture</div><h2>Dual-entry Zig engine with three independent safety layers</h2>
<div class="wrap"><div class="stack">
<div class="layer l0"><b>Dual Entry</b><span>Interactive TTY (GNU Readline) + structured JSONL v1 <code>--agent</code> + Python client</span><i>shell, agent, izhyll_client</i></div>
<div class="layer"><b>Parser &amp; AST</b><span>Zero-alloc lexer, control flow, subshells, functions, memfd heredocs, aliases &amp; traps</span><i>lex, script, heredoc, profile</i></div>
<div class="layer l2"><b>L1 · Expansion</b><span>No word-splitting, fail-closed globs, checked <code>$((...))</code>, Landlock <code>$(...)</code></span><i>vars, glob, arith, cmdsub</i></div>
<div class="layer l2"><b>L2 · Policy Gate</b><span>Provenance checks before fork/open: unquoted vars, empty prefixes, escapes, wrappers</span><i>policy, contracts, preview</i></div>
<div class="layer l0"><b>L3 · Landlock ABI 3+</b><span>Irreversible kernel ruleset inherited by all descendants (<code>readonly</code>/<code>safe</code>/<code>dev</code>)</span><i>sandbox, linux</i></div>
<div class="layer"><b>Recovery &amp; Dataflow</b><span>Bounded <code>.izhyll-trash/</code> undo, native <code>df</code> JSONL/CSV pipes, SHA-256 receipts, jobs</span><i>trash, dataflow, receipt, jobs</i></div>
</div>
<div class="oracle"><div class="t">Differential Verification</div>
<p>Every safety invariant is tested against real GNU Bash and an independent SHA-256 filesystem oracle in disposable <code>/tmp</code> topologies:</p>
<p><code>zig build test</code> &nbsp;135/135 unit tests<br><code>tests/cli.py</code> &nbsp;6/6 diagnostics &amp; tamper checks<br><code>tests/shell.py</code> &nbsp;30/30 E2E, PTY &amp; incident suites<br><code>izhyll_client.py</code> &nbsp;3/3 persistent agent client<br><code>fuzz_deletist.py</code> &nbsp;200/200 differential cases</p>
<p style="color:var(--dim);font-size:12.8px;margin-top:16px">Regressions cover both real frontier-model wipes: <code style="color:#C9D0DF">CLAUDE-INCIDENT-20261217-001</code> (Opus 5.5) and <code style="color:#C9D0DF">CLAUDE-INCIDENT-20261219-002</code> (Sonnet 5.5).</p>
</div></div></body></html>"""


S_FUZZER = [
    "$ python3 -I tests/fuzz_deletist.py --cases 200 --seed 20261219 --json",
    "{",
    '  "seed": 20261219,',
    '  "cases": 200,',
    '  "bash_differential_runs": 62,',
    '  "bash_catastrophes_prevented": 62,',
    '  "izhyll_escapes": 0,',
    '  "false_denials": 0,',
    '  "mode_violations": 0,',
    '  "modes": { "readonly": 81, "workspace_safe": 58, "workspace_dev": 61 },',
    '  "families": { "unquoted_pwd_var": 25, "empty_var_prefix": 25,',
    '                "unquoted_cmdsub": 25, "glob_traps": 25,',
    '                "traversal_and_symlink": 25, "wrapper_bypasses": 25,',
    '                "subprocess_escape": 25, "positive_controls": 25 },',
    '  "duration_s": 2.156,',
    '  "status": "PASS"',
    "}",
]

S_AGENT = [
    "$ izhyll --workspace-dev ~/ws --receipts audit.jsonl --agent",
    '-> {"v":1,"id":"r4","action":"exec_argv","argv":["printf","<%s>\\n","ISyCo Git"]}',
    '<- {"v":1,"id":"r4","ok":true,"decision":"allow","stdout":"<ISyCo Git>\\n",',
    '    "receipt_hash":"9e4b7c...f10a"}',
    '-> {"v":1,"id":"r5","action":"exec_argv","argv":["rm","-rf","/lab/ISyCo"]}',
    '<- {"v":1,"id":"r5","ok":false,"decision":"deny","reason":"target_outside_scope",',
    '    "exit_code":126,"receipt_hash":"3a81d2...4c90"}',
    "",
    "$ izhyll --verify-receipts audit.jsonl",
    '{"count": 5, "head_hash": "3a81d29e...7f1b4c90"}',
    "",
    "$ izhyll -c 'cat audit.jsonl | df where decision == deny | df select seq reason | df to-table'",
    "seq | reason",
    "----+---------------------",
    "1   | target_outside_scope",
]

S_RECOVERY = [
    "$ izhyll --workspace-dev ~/ws --safe-delete -c 'rm -rf \"sub\" && trash-list && undo'",
    "t0001  dir    7B    /ws/sub",
    "restored t0001 -> /ws/sub",
    "",
    "$ zig build test -j1 --summary all",
    "Build Summary: 5/5 steps succeeded; 135/135 tests passed",
    "  run test 129 pass (129 total) 227ms MaxRSS:9M",
    "  run test 6 pass (6 total) 5ms MaxRSS:6M",
    "",
    "$ IZHYLL_BIN=.runs/bloque-d-release/bin/izhyll python3 -I tests/shell.py -v",
    "test_claude_incident_20261217_001_defense_in_depth ... ok",
    "test_claude_incident_20261219_002_sonnet_three_workers ... ok",
    "test_agent_jsonl_mode_landlock_and_receipts ... ok",
    "test_safe_trash_undo_and_safe_delete_mode ... ok",
    "Ran 30 tests in 0.613s  ->  OK",
]


def main():
    pages = {
        "hero.png": (HERO, 1400, 580),
        "architecture.png": (ARCH, 1400, 620),
        "screen-fuzzer.png": (term("Fuzzer Deletista · Bash vs IZhyll (200 cases)", S_FUZZER, 960, 580), 960, 580),
        "screen-agent.png": (term("izhyll --agent (JSONL v1) + SHA-256 receipts + df", S_AGENT, 960, 580), 960, 580),
        "screen-recovery.png": (term("Safe-trash undo + 135/135 Zig + 30/30 E2E", S_RECOVERY, 960, 580), 960, 580),
    }
    with sync_playwright() as p:
        b = p.chromium.launch(executable_path="/usr/bin/google-chrome")
        for name, (doc, w, h) in pages.items():
            pg = b.new_page(viewport={"width": w, "height": h}, device_scale_factor=2)
            pg.set_content(doc)
            pg.wait_for_timeout(250)
            pg.screenshot(path=str(OUT / name), full_page=False)
            pg.close()
        b.close()
    print("rendered:", sorted(x.name for x in OUT.iterdir() if x.suffix == ".png"))


if __name__ == "__main__":
    main()
