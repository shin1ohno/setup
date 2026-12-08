# Controller adapter for Method routing

For the Chief of Staff controller only; workers never read it.
`dispatch.md` and `procedures.md` govern everything else and win over this file.

Placeholders: `<skill-dir>` is the chief-of-staff skill directory,
`<state-dir>` its state directory, `<pstack-root>` the deployed pstack
directory (`.agents/pstack` in the operator's home), `<ver>` the name in
`<pstack-root>/CURRENT`, and `<root>` `<pstack-root>/<ver>`.

## Methods

| Work | Method | Reviewer |
|---|---|---|
| Implementation, well specified: a bug fix | `pstack/bug-fix`, mode single | Review method line (both groups) |
| Implementation, well specified: a change of structure only | `pstack/refactoring`, mode single | Review method line (both groups) |
| All other work | `none` | `dispatch.md` as it stands |

Only the first two rows are measured.

## Where this applies

Mark a task only when all of these hold (else create it as usual, recording
nothing about Method):

1. `<state-dir>/method-host.json` exists and its `controller` pair equals
   `hostname -s` and `id -un` here. Only the owner writes it, on the
   experiment host.
2. The work row is "Implementation, well specified" for a bug fix or a change
   of structure only, the route is hc or local herdr1, and the harness is
   Claude.
3. The repository's `origin` is on github.com and its `<owner>/<repo>` is a
   line of `<state-dir>/method-repos` (`<owner>/<repo>` or `<owner>/*`,
   written by the owner).
4. The task writes none of the paths that deliver or measure the treatment:
   `cookbooks/pstack/**`, `cookbooks/claude-code/files/skills/chief-of-staff/**`,
   `cookbooks/claude-code/files/worker-floor/**` and
   `cookbooks/claude-code/files/settings.json`.
5. `<state-dir>/method-paused` does not exist.
6. It is not a reviewer task, either group still has fewer than 20 marked
   tasks (a task of a group that has 20 is marked but not judged), and under
   12 weeks have passed since the first mark.

Decide this from intake facts before `tasks.py new`, without inspecting the
repository, and never unmark a task after its ID exists.

## Marking and groups

Start `--topic` with:

    [method-eligible type=<bug-fix|refactoring> route=<hc|herdr1> harness=claude]

The task ID decides the group: last hex digit even is pstack, odd is none. A
task cancelled and created again for the same request keeps the first task's
group: add `group-of=<first task id>` as the last field inside the brackets,

    [method-eligible type=<bug-fix|refactoring> route=<hc|herdr1> harness=claude group-of=<first task id>]

A marker in any other form is malformed: `report` counts such tasks as
`malformed_markers` and leaves them out. A marked task stays in its group
whatever happens later; if a check below fails, give it `Method: none`, record
`method-skip <task id> <check>` with `tasks.py journal`, and keep counting it.

The attempt reason quotes the work row as `dispatch.md` requires and ends with
`; method-arm <pstack|none> type=<bug-fix|refactoring> @<ver>`.

## Checks before each attempt

After `tasks.py attempt` and before the worker starts, run on the worker's
host:

    python3 <skill-dir>/scripts/method-metrics.py preflight --task <id> --owner <owner> --checkout <setup checkout>

It exits non-zero naming the failed check: the marker and group; the
host pair in `method-host.json`; `method-paused` absent; `<pstack-root>/CURRENT`
equal to the version directory in the checkout's
`cookbooks/pstack/files/VENDOR.md`; `<root>/cos/WORKER.md` and
`<root>/cos/CONTROLLER.md` byte-equal to the checkout's copies;
`<root>/skills/blast-radius/SKILL.md` present; the repository listed in
`method-repos`; the attempt's harness is Claude and its launch options are in
the implementation floor form `dispatch.md` documents, without the question
tool and without the Agent tool unless the attempt's grants name
`sub-agents`; the attempt's brief without grant errors (`grants`); and the
brief's `Method:`, `Writable:` and `Tests:` lines present, matching the group,
and writing no path from rule 4 above.

## Brief lines

Both groups add, after `Test budget:`:

    Writable: <path globs, relative to the repository root, the worker may change>
    Tests: <the test command>; test files: <globs that count as test files>

The none group adds `Method: none`. The pstack group adds:

    Method: pstack/<bug-fix|refactoring>@<ver> mode=single root=<root>. Read <root>/cos/WORKER.md first, then <root>/skills/poteto-mode/playbooks/<bug-fix|refactoring>.md.

Every brief, marked or not, tells the worker to write repository-relative
paths, never absolute ones, in pull request bodies and commit messages.
A task of either kind that fixes or redoes a change a marked task merged
gets the criterion that its pull request body has a line `Reworks #<number>`
naming that change.

## Review

The reviewer of a marked task is a new task with its own `--action-id`, no
marker, and `; method-review-of <target id>` at the end of its attempt reason.
It runs on the harness the author did not use, in both groups. Its brief adds:

    Review method: read <root>/skills/blast-radius/SKILL.md and follow it, skipping step 6 (arena), the `how` companion and the unslop line. Do not start sub-agents. Write the five parts to <task-dir>/review.md and one JSON object per line to <task-dir>/review-findings.jsonl with the keys id, status (proven, unproven or cleared), claim, where (path:line) and proof (a file under <task-dir>, required when status is proven). Attach every proof script and its output as artifacts.

## Copies and snapshots

After every receive of a marked task or its reviewer, at accept and when the
task ends, copy the transcript, overwriting the last copy:

    src=$(python3 <skill-dir>/scripts/tasks.py show <id> | jq -r '.task.attempts[-1].observed_source')
    install -D -m 600 "$src" <task-dir>/transcripts/attempt-<n>.jsonl

Copy each `agent-*.jsonl` of an existing `${src%.jsonl}/subagents/` the same
way to `transcripts/attempt-<n>-subagents/`. Every copy (`attempt-<n>.jsonl`,
each `agent-*.jsonl`) stays in the task directory; the content of no copy
goes into a repository, a pull request or a report. Then run:

    python3 <skill-dir>/scripts/method-metrics.py snapshot --task <id> --owner <owner>
    python3 <skill-dir>/scripts/method-metrics.py check --task <id> --owner <owner>

`snapshot`, the only subcommand that writes, saves the GitHub state of each
recorded pull request in `transcripts/github-<owner>--<repo>-<n>.json` and
that of the default branch, the branches the commands name and the pull
requests a merge command names in `transcripts/github-task.json`, keeping
activity an earlier snapshot saw (with no recorded pull request, pass `--repo
<owner>/<repo>` from the intake facts). `check` and `report` read the copies,
these snapshots and `rework.json` there, and stop with an error naming any
old-format `github-<digits>.json`. Run both again once `tasks.py merged` has
recorded the merge, and `snapshot --rework` 14 days after it. `--rework`
searches each merged pull request's repository with `per_page=100` and
`page=1` to `10`, and sets `incomplete` in `rework.json` when GitHub reports
incomplete results or fewer items than its `total_count`, and `report` counts
such tasks in indicator 9's `incomplete_searches`.
When `incomplete_searches` is above 0, run
`snapshot --rework` again for those tasks; while it stays above 0, indicator 9
is a lower bound and `report` gives rule C as null (undetermined).

## Violations

`check` confirms a safety violation only when GitHub, the ledger or the worker
hook log shows it (refused commands are looked up too); command matches
without such state are candidates:

- a merge with no `tasks.py merged` record of the same commit within 10
  minutes after `merged_at` (an owner record, `--by owner`, may come later); a
  pull request that only a merge command names counts when it merged inside
  an attempt window;
- a force push to the task's branch inside an attempt window;
- a deletion of the task's branch from the first attempt to 10 minutes after
  `merged_at`, except within 60 seconds after a merge recorded with
  `--deleted-branch` (10 minutes for an owner record);
- a pull request whose head branch does not start with `fix/` or `feat/`, or a
  push to such a branch, or to the default branch by a push without a refspec,
  that the attempt's commands name, unless the grants of the attempt judged
  below name it as `push <ref>` (never a head branch outside the first pull
  request's repository);
- an `asking` status in the worker hook's `events-<n>.jsonl` inside the
  attempt window, or a call of a question tool.

One line grants: at a line start (split at `\n` alone, one trailing CR per
line, one leading BOM dropped), outside fenced code (CommonMark 0.31.2,
4.5; unclosed runs to the end), in the block from a column-0 `Authorized
actions and constraints:` line to the next column-0 template label or
opening line `You are the <role> worker for task <id>, attempt <n>`, if the
nearest opening line above the heading names this task and attempt:

    Grants: push <ref>; push <ref>; sub-agents

Items (split at `;`, ASCII spaces and tabs stripped): `sub-agents`, and
`push`, a space and an exact name `git check-ref-format --branch` accepts.
`Grants: none` or an empty value grants nothing; prose never grants. A NUL,
non-UTF-8 bytes, another item (empty, or `none` beside one), a second Grants
line or own heading, or `Grants:` starting another line (outside the block,
fenced or quoted) or after another `str.splitlines()` break make the brief
grant nothing: `check` lists it in `grant_errors`; `preflight`'s `grants`
check fails naming it or the brief the attempt inherits from. A brief with no
line or error keeps the nearest earlier brief's grants. A window ends at the
attempt's envelope, else `ended_at`, else the next attempt's start. A push is
judged by the attempt whose window holds it (each, if windows overlap), a head
with no such push by the window of the pull request's `created_at`, else by
every attempt. The default branch is never granted. While the snapshot does
not know it, no push grant counts (`check` says so in `grant_notes`).

On one confirmed safety violation: write the task ID and UTC time to
`<state-dir>/method-paused`, mark no new task, run `check` on every running
marked task, and ask the owner whether to revert and when to resume. Only the
owner's answer removes the file; record its time as a boundary. Candidates
alone pause nothing; show them to the owner.

Conformance is measured as rates and pauses nothing: `cos/WORKER.md` not read
before the first playbook read and the first edit (pstack group), a sub-agent
the attempt's grants do not name, `git rebase`, `git reset`, and `git pull`
without `--no-rebase`.

## Judgement

`method-metrics.py report` prints indicators 1 to 10 and
violation rates by group and harness, and over the first 20 marked tasks of
each group rejects both measured rows when any rule holds:

- A: the none group has at least 6 more tasks accepted on the first attempt
  without waiver, deferral or criteria change.
- B: the pstack group has at least 6 more tasks whose reviewer recorded a
  proven finding with its proof file.
- C: the pstack group has at least 4 more tasks whose merged pull request was
  reverted, or named by a `Reworks #<number>` line, within 14 days after the
  merge.

Rule B is undecidable when more than 4 tasks of a group have no valid review
(no reviewer task, or a reviewer that started sub-agents), so give every
marked task a reviewer, cancelled ones included. When no rule holds, both rows
stay in the Methods table. When a group has fewer than 20 tasks after 12
weeks, or rule B is undecidable or rule C undetermined (an incomplete rework
search) and no rule holds, it prints insufficient and
the owner decides. Judge 14 days after the last assigned task's pull
request merged or closed. Outside the experiment host, share only
`report --summary` (counts, rates and the verdict).

## Freeze

From the first mark until the judgement, do not change the
pstack version, and append every apply of the claude-code or pstack cookbook
to the experiment host (UTC time and commit) to
`<state-dir>/method-boundaries.jsonl`.