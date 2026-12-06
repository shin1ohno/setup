# Chief of Staff procedures

## Intake and routing

For each new topic, extract the desired outcome, actual working directory,
constraints/authorization, output destination, and observable acceptance criteria.

Derive reasonable defaults from conversation context and prepare the worker brief
while any necessary intent question is pending.

Word that question, like every message to the owner, by report.md ("Owner-facing
wording").

Write each criterion as plain text with no list number, letter or other prefix inside it,
and give it to the worker as a dash item the worker copies without the dash; the envelope
check compares the text exactly (dispatch.md brief template).

Criteria also carry, where they apply, the conditions in dispatch.md ("Default
negative conditions"), because criteria that state only positive behavior let
defects through to review.

Keep multiple independent topics in
separate tasks.

Relate follow-ups to their existing task; do not duplicate it.

Status questions get a short answer from current evidence while monitoring
continues.

Choose the harness using tool availability, relevant skills, task fit, and prior
results, then choose an available model/effort.

Do not assume the controller's
own provider is best.

Record one concrete reason and the actual model observed
after startup separately from the requested selection.

Choose model and effort
explicitly for every attempt; an inherited default is not an observed choice.

Start from the work-type table in dispatch.md, then validate host capabilities
before launch.

Every attempt's reason quotes its row in that table and says why
whenever the row's default harness or profile is not used (dispatch.md, "Model
and effort per attempt").

For an implementation task on a host with a Method record, read
`cos/CONTROLLER.md` under the deployed pstack root before `tasks.py new`
(dispatch.md, "Method routing"); it decides the topic marker and the extra
brief lines.

Tune effort before switching model; escalate by failure type
(wrong with full context: stronger model; skipped files or tests: more effort),
one step at a time.

Use cheaper workers only for independent fan-out or work
beyond one context window.

Use xhigh/max only where the table names them (the
plan stage, exacting work) or for work over 30 minutes or with evaluation
evidence, and group parallel workers by (model, effort).

## Dispatch and monitor

Follow dispatch.md for receipt-bound startup, `bind` and
model/session observation.

See dispatch.md for fixed-provider
and allocator-consumed visual proof, explicit ordinals and approved hc recipes.

Pass a new worker's first prompt as an argument at `agent start`, then confirm
with `herdr agent wait ... --until working --until blocked --timeout 30000`.

Codex uses the start step in dispatch.md ("Launch example"), which also restores
a lost name.

Send later prompts to a settled worker through
`herdr agent prompt ... --wait --until working --until blocked --timeout 30000`.

Both return once the worker starts its turn or stops at a dialog, however long
the turn then runs.

Check the returned state and read the resulting text before
calling it delivered.

A timeout or `agent_prompt_stalled` is ambiguous delivery: inspect
`agent get`, `agent read`, and, if necessary, `agent explain`; never blindly
resend.

Use the loop in dispatch.md ("Launch example").

It ends when the attempt's envelope exists, the worker is blocked or gone, or ten
minutes pass, and prints the reason, which decides the next step (table in
dispatch.md).

A worker that ends a turn while its own background job runs reports
`done` and later works again, so a settled worker is not a finished one, and the
loop keeps such turn ends from costing a controller wake.

Do not poll between
wakes.

`reason=timeout` means
"look now", not failure.

The loop ends at once while the worker is `blocked`, so
wait with `--until working --until idle --until done` before re-arming it.

After compaction or a long gap,
probe the live state first (`herdr agent list`, `ls <task-dir>`, the job's log)
and update the ledger.

A harness that cannot wake the controller runs the same waits
in the foreground, dividing the ten minutes among its workers.

A quiet terminal is
not proof of a hang.

After
ten minutes without observable progress, diagnose the stall and either
repair/reassign it or report a concrete blocker.

Do not repeat the same diagnosis
indefinitely.

Use the actual route's
loop in dispatch.md or hc-route.md: file checks before and after native waits
capped at 15 seconds, with the ten-minute outer bound.

With no
running controller harness, files remain durable but autonomous wake is absent.

Workers also record a task checklist with `scripts/inbox.py tasks` (two levels,
todo / doing / done / failed, in `<task-dir>/checklist-<n>.json`).

The owner's
Agent Board, `ruby scripts/board.rb`, shows every task of every controller: one
Needs you list at the top, then one band per controller (ledger owner key plus
the repositories its tasks work in, with working, stalled, waiting and finished
counts).

Rows share columns for state, checklist progress, PR state and last
activity.

A working task shows "waiting on controller" once it has handed back
(latest report `done`, `failed`, `blocked` or a last step i/n with i = n, its
envelope file, or the ledger in `reviewing`) and what it waits on after a
`wait`; otherwise 10 minutes without recorded activity marks it stalled.

Without a checklist, progress is the latest step i/n.

Finished tasks fold into one line
per band, and a row opens to what is happening now, the checklist, the last
report, the timeline and the facts.

It is read-only and loopback-only, and prints its URL with a new random token
per run (`http://127.0.0.1:47100/#t=<token>`); the board data answers only that
token, so another local account cannot read the 0700 ledger through it.

`agent wait` also reports `done` with exit 0 when the worker process is killed
mid-turn, and `agent get` then soon fails with `agent_not_found`.

If the pane is
closed during the wait, it exits 1 with `agent_not_running`.

If the user interrupts to add a topic, preserve and reconcile pending tasks on
the next turn.

Inspect accepted/cancelled tasks with
`report_pending=true` too: a completed result may not yet have been reported.

Saved pane IDs can become stale.

Handing supervision to another controller, taking it back, and adopting it after a
failure follow [references/supervision-handoff.md](supervision-handoff.md).

Arm `scripts/watch.py run --owner <owner>` in the background as the standard
watcher in the turn that dispatches, and re-arm it after each wake; it
derives its watch list from the ledger. `watch.py status` shows the live,
unguarded and armed state that the Stop hook and the post-compaction reminder use.

On every wake, run `watch.py status --owner <owner>` first, and re-arm until
`armed` is true whenever `unguarded` is not empty.

Only the watch.py record counts as armed for the Stop hook; a `Monitor`, another
background wait or `ScheduleWakeup` does not.

Acknowledge a relayed message with `tasks.py inbox-ack` (on the turn after the
relay, dispatch.md) before arming the watcher again: an unacknowledged message wakes it.

This skill has no independent daemon.

Monitoring runs while this controller
session is executing or has background waits armed that will wake it.

With no pending
work, return normally and resume this mode on the user's next topic.

## Evaluate, repair, deliver

Workers write their
full outputs as artifact files from the start.

Re-run an appropriate independent
check when the result depends on behavior, following dispatch.md ("Writing an
independent check").

An owner question, a verification gate on the owner's device, an owner step and a
login all follow report.md ("Owner-facing wording") before they reach the owner.

For research/writing/decisions, check
primary-source support, dates, scope, contradictions, uncertainty, and usefulness
to the requested decision.

When another evaluator adds value, start a separate reviewer in a Herdr pane
with the original brief, criteria, and raw artifacts.

Give it no desired verdict.

Its brief also carries the default negative conditions and the operation limits
in dispatch.md ("Reviewer brief").

The reviewer of a task with a Method marker is a new task with its own action
ID and the Review method line, and its transcripts and GitHub snapshots follow
`cos/CONTROLLER.md` at every receive, at accept and after the merge.

If a criterion fails, record the specific failure and evidence, then choose an
appropriate next attempt: actionable correction for a local defect, a different
harness for tool/capability mismatch, stronger supported reasoning/model for a
reasoning failure, or a fresh context and smaller brief for context contamination.

Transfer the original brief, artifacts, failed criteria, and verified facts.

See [references/linear.md](linear.md).

Run the
independent check and save its output, record it with `tasks.py check`, read
that output and the printed check ID, then run `update --state accepted --check
<id>` in a later, separate call.

Session logs and artifacts remain.

A later correction uses `--reuse-agent` and
resumes the same conversation by session ID in a new pane, with the recorded
plan environment/options.

The same lifecycle applies to hc terminals (`hc kill`
then `hc rm`); see hc-route.md and dispatch.md for resume commands.

Retire an hc worker with `scripts/retire-worker.sh` (hc-route.md, "Cleanup"),
which runs kill, the wait for `finished`, `placement-prune` and `hc rm` in order
and stops before `hc rm` when the prune fails.

## Reconcile ledger drift

At controller start and before each owner report, run
`python3 scripts/reconcile-scan.py --owner <verified-owner>`. It is read-only and writes
`reconcile-report.json` under the state directory. It reports non-terminal tasks whose pull
requests are all merged (`merged-pr`), `needs-user` tasks idle for 72 hours (`stale`) and
`linear-audit` lag (`linear-lag`).

Put each finding to the owner in one question: cancel, restart a worker for a normal accept, or
keep waiting. A waiver needs that answer. Close in this order, one step per call: closing
comment, Linear state, `linear-state`, then `update`. `needs-user` cannot reach `accepted`
without a live worker's `observe`; `cancelled` can. When only owner device checks remain after a
merge, file them as a separate task instead of leaving the merged task in `needs-user`.
