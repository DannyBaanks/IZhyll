# IZhyll · Execute fast. Fail safely.

Local Linux x86-64 prototype in Zig 0.16.0. No runtime dependencies on Bash or AI.
The planned human parser and typed agent protocol converge on byte fields and one
execution plan. A preview has no authority. Pending is the default. Do not perform
filesystem effects or dispatch commands in this bootstrap.

v1 preview example (data only)

    {"v":1,"id":"a1","action":"preview","workspace":"demo","op":{"kind":"builtin","name":"printf","args":[{"text":"%s\\n"},{"text":"ISyCo Git"}]}}

The second argument is one literal field. See tests/incident.json for the isolated
Bash fixture. Never replay a historical cleanup. The marker count is an expectation.
