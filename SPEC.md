# IZhyll · Execute fast. Fail safely.

Local Linux x86-64 prototype in Zig 0.16.0. No runtime dependencies on Bash or AI.
Human execution and typed preview share the Plan shape. A typed preview is
always pending and carries no authority. The agent protocol below is a design.

Human sessions require Linux Landlock ABI 3 or newer before evaluating input.
The shell validates syntax for one input (a line, -c text or a whole script)
before dispatch. Each pipeline expands all words and checks direct command
names before forking its first stage. One word produces one field, even when
a parameter contains whitespace or an empty string. Missing parameters fail.
This deliberately differs from Bash. The incident fixture records the reference
and the intended authorization policy. Fine-grained grants remain future work.

The execution profile denies new writable opens, creation, unlink, rmdir,
cross-directory referrals and truncation via an inherited Landlock ruleset.
Metadata changes, pre-opened descriptors, reads, IPC and network remain in
scope for child programs. Treat commands as trusted. The shell is unsuitable
for unattended agents or use as a login shell. No general confinement claim.

Up to 32 stages per foreground pipeline, 256 KiB per input, 131071 bytes
per expanded argument. The final stage supplies the pipeline exit status.
Builtins inside pipelines run in children. The terminal foreground group is
shared, with no background jobs or suspend/resume yet.

v1 preview example (data only)

    {"v":1,"id":"a1","action":"preview","workspace":"demo","op":{"kind":"builtin","name":"printf","args":[{"text":"%s\\n"},{"text":"ISyCo Git"}]}}

The second argument is one literal field. See tests/incident.json for the isolated
Bash fixture. Never replay a historical cleanup. The marker count is an expectation.
