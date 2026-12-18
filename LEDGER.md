# First serial batch · 2026-12-17 CDMX

Coordinator integration `52462b5`. Local ISyCode 1.0.0rc1 in Flow mode with Adaption `deepseek-v4.1-flash-1017`. Each task had a ten-minute ceiling. Workers ran sequentially with private clones, Bubblewrap, 35% of one CPU core, low I/O priority and a 1500M memory cap. The monorepo and ZiGit were outside their mounts. A local relay confined requests to the selected model and kept the provider credential out of the clones. Blocking specific utilities in these sandboxes is not a general protection against arbitrary filesystem operations.

| Assignment | Worker ref | Integrated result |
|---|---|---|
| Canary | `worker/canary` at `4df9248` | Literal byte and cardinality controls for the incident. No destructive operation. |
| Lexer | `worker/lex` at `872f47e` | Coordinator corrected command boundaries, preserving newline as an operator outside quotes, and added regression coverage. |
| Typed preview | `worker/preview` at `3d056ca` | Borrowed fields. No interpolation, allocation or grant. Invalid inputs leave caller storage untouched. |

The coordinator checked file ownership and repeated the tests. `python3 -I ops/worker.py check lex` checks the original single-file commit in the local branch. The same check accepts canary and preview. The integrated files reside on main.

The earlier OpenISy probe returned HTTP 404 for the retired model ID. Danny selected ISyCode and V4.1 Flash. A DNS error interrupted the preview task after one metered response and before any edit. It was retried in a new clone within the original time limit. [Receipts](evidence/batch-01/workers.json) separate unsuccessful attempts and usage from the completed runs. Price is unknown. Raw private logs remain in the local ignored .runs directory.

[Integration](evidence/batch-01/integration.log) and [fresh clone](evidence/batch-01/clean.log) show the verification commands' output. No benchmark or full Bash compatibility claim follows from these tests.
