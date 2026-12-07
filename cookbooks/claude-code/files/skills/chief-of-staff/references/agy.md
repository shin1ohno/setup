# agy workers

### agy workers

agy runs as an `auto-v1` worker on local `herdr1` or local `hc`, with one of
the five model IDs in the model table (dispatch.md) and the matching effort. Its native
default is not profile-isolated (`profile_isolated: false`). Prepare the
task-local default plan with `worker-profile prepare --harness agy --route
<hc|herdr1>`, register the quota selection, then reserve with `tasks.py attempt
<task> --owner <owner> --kind agy --route <hc|herdr1> --default-plan
<task-dir>/<plan>.json --model <id> --effort <level>`.

On `herdr1`, start it through the ledger in this order:

1. `launch-command --prompt <launch-prompt>` freezes the first request; the
   prompt is in the frozen argv once.
2. `worker-open --herdr-session <s> --launch-file <task-dir>/<launch>.json`
   allocates a shell tab only.
3. `bind --pane <id> --terminal-id <id>` records the allocation as
   `allocated_not_started`.
4. `worker-start` journals the start intent, starts the frozen argv and reads
   back the live argv and executable.
5. `observe` reads the native transcript and cache; only a completed model
   response counts.

On `hc`, `launch-command` includes the controller `PATH`, `worker-open
--hc-session <s> --launch-file <task-dir>/<launch>.json` starts `agy` directly
via `/usr/bin/env`, then `bind` and `observe` run in order (no `worker-start`).

Never send the prompt again with `agent prompt` and never type into the pane.
(On `hc`, never use `hc send`.)
A resumed agy worker (`attempt --reuse-agent`) keeps the same conversation UUID
in a new tab and freezes a new turn request; `settle --session-id <uuid>` comes
first. The `herdr1` watch block (`# watch-route: herdr1` in `herdr1-route.md`) or `hc` watch block
(`# watch-route: hc` in `hc-route.md`) applies unchanged. agy has no Claude
hooks, so there is no `state-<n>.json` or `digest-<n>.json`: on
`reason=blocked` read the dialog with `agent read` and report it; never answer
it. (On `hc`, read it with `hc read`.) Reports arrive only through the inbox and the envelope; after acting on an
inbox message run `inbox-ack` and re-arm the watch. After a stop, a quota or
usage screen goes through `interruption-inspect` and the owner question with
quota unknown, never a fallback; agy has no read-only status, so only a known
reset or the owner's answer ends that wait. An `auto-v1` agy task has no
helpers.
