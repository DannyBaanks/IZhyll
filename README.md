# IZhyll

**Execute fast. Fail safely.**

Linux shell and agent console under development. This first cut has a byte-range lexer and a typed preview builder. Both are inspect-only. [Guía en español](GUIA.md) · [Batch ledger](LEDGER.md) · [Contract](SPEC.md).

Build and check with Zig 0.16.0 and Python 3.12 from this directory.

```sh
zig build -j1
zig build test -j1
python3 -I tests/cli.py -v
```

The executable is at `zig-out/bin/izhyll`. The integration checks are also captured in [check.sh](evidence/batch-01/check.sh). That file runs tests and two diagnostic examples. Neither operation needs an inference provider.

The parser, expansion engine, execution owner, ISySentinel integration, JSON agent protocol, recovery, scheduler and large-scale fuzzer remain future work. No global installation or shell replacement.
