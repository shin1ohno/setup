# Controller adapter for Method routing

For the Chief of Staff controller only; workers never read it. It decides
which tasks carry a Method, the groups, the brief additions and the
measurement. `dispatch.md` and `procedures.md` govern everything else and win
where they conflict with this file.

Placeholders: `<skill-dir>` is the chief-of-staff skill directory,
`<state-dir>` its state directory, `<pstack-root>` the deployed pstack
directory (`.agents/pstack` in the operator's home), `<ver>` the name in
`<pstack-root>/CURRENT`, and `<root>` is `<pstack-root>/<ver>`.

## Methods

| Work | Method | Reviewer |
|---|---|---|
| Implementation, well specified: a bug fix | `pstack/bug-fix` (the playbook names tdd), mode single | Review method line (both groups) |
| Implementation, well specified: a change of structure only | `pstack/refactoring`, mode single | Review method line (both groups) |
| All other work | `none` | `dispatch.md` as it stands |

Only the first two rows are measured.

## Where this applies

Mark a task only when all of these hold; otherwise create it as usual and
record nothing about Method:

1. `<state-dir>/method-host.json` exists and its `controller` pair equals
   `hostname -s` and `id -un` here. The owner writes this file on the
   experiment host only; no repository holds it.
2. The work row is "Implementation, well specified", the work is a bug fix or
   a change of structure only, the route is hc or local herdr1, and the
   harness is Claude (this version reads Claude transcripts only).
3. The repository's `origin` is on github.com and its `<owner>/<repo>` is a
   line of `<state-dir>/method-repos` (`<owner>/<repo>` or `<owner>/*`,
   written by the owner).
4. The task writes none of the paths that deliver or measure the treatment:
   `cookbooks/pstack/**`, `cookbooks/claude-code/files/skills/chief-of-staff/**`,
   `cookbooks/claude-code/files/worker-floor/**` and
   `cookbooks/claude-code/files/settings.json`.
5. `<state-dir>/method-paused` does not exist.
6. It is not a reviewer task, either group still has fewer than 20 marked
   tasks (a task of a group that already has 20 is marked and stays outside
   the judged population), and fewer than 12 weeks have passed since the
   first mark.

Decide this from intake facts before `tasks.py new`. Do not inspect the
repository to decide, and never unmark a task after its ID exists.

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
`method-skip <task id> <check>` with `tasks.py journal` (the attempt reason
cannot change once the attempt exists), and keep counting it.

The attempt reason quotes the work row as `dispatch.md` requires and ends with
`; method-arm <pstack|none> type=<bug-fix|refactoring> @<ver>`, for example
`Implementation, well specified / agy; using Claude because Method measurement
reads Claude transcripts only; method-arm none type=bug-fix @<ver>`.

## Checks before each attempt

After `tasks.py attempt` and before the worker starts, run on the worker's
host:

    python3 <skill-dir>/scripts/method-metrics.py preflight --task <id> --owner <owner> --checkout <setup checkout>

It exits non-zero and names the check that failed: the marker and group; the
host pair in `method-host.json`; `method-paused` absent; `<pstack-root>/CURRENT`
equal to the version directory in the checkout's
`cookbooks/pstack/files/VENDOR.md`; `<root>/cos/WORKER.md` and
`<root>/cos/CONTROLLER.md` byte-equal to the checkout's copies;
`<root>/skills/blast-radius/SKILL.md` present; the repository listed in
`method-repos`; the attempt's harness is Claude and its launch options are in
the implementation floor form `dispatch.md` documents, without the question
tool and without the Agent tool unless the Grants line names `sub-agents`; and the brief's `Method:`, `Writable:` and `Tests:`
lines present, matching the group, and writing no path from rule 4 above.

## Brief lines

Both groups add, after `Test budget:`:

    Writable: <path globs, relative to the repository root, the worker may change>
    Tests: <the test command>; test files: <globs that count as test files>

The none group adds `Method: none`. The pstack group adds:

    Method: pstack/<bug-fix|refactoring>@<ver> mode=single root=<root>. Read <root>/cos/WORKER.md first, then <root>/skills/poteto-mode/playbooks/<bug-fix|refactoring>.md.

Every brief, marked or not, tells the worker to write paths in pull request
bodies and commit messages relative to the repository root, never absolute.
A task of either kind whose purpose is to fix or redo a change merged by a
marked task gets the criterion that the pull request body contains a line
`Reworks #<number>` naming that change.

## Review

The reviewer of a marked task is a new task with its own `--action-id` (a
shared action ID would share the target's attempt budget), no marker, and `; method-review-of <target id>` at the end
of its attempt reason. It runs on the harness the author did not use, in both
groups. Its brief adds:

    Review method: read <root>/skills/blast-radius/SKILL.md and follow it, skipping step 6 (arena), the `how` companion and the unslop line. Do not start sub-agents. Write the five parts to <task-dir>/review.md and one JSON object per line to <task-dir>/review-findings.jsonl with the keys id, status (proven, unproven or cleared), claim, where (path:line) and proof (a file under <task-dir>, required when status is proven). Attach every proof script and its output as artifacts.

## Copies and snapshots

After every receive of a marked task or its reviewer, at accept and when the
task ends, copy the transcript into the task directory, overwriting the last
copy (`--reuse-agent` appends to the same session; `method-metrics.py` drops
the rows of an attempt's copy that an earlier attempt's copy already holds):

    src=$(python3 <skill-dir>/scripts/tasks.py show <id> | jq -r '.task.attempts[-1].observed_source')
    install -D -m 600 "$src" <task-dir>/transcripts/attempt-<n>.jsonl

When `${src%.jsonl}/subagents/` exists, copy each `agent-*.jsonl` in it the
same way into `transcripts/attempt-<n>-subagents/`. Copies stay in the task
directory; never put their content in a repository, a pull request or a
report. Then run:

    python3 <skill-dir>/scripts/method-metrics.py snapshot --task <id> --owner <owner>
    python3 <skill-dir>/scripts/method-metrics.py check --task <id> --owner <owner>

`snapshot` saves each recorded pull request, its commits and files, and the
GitHub activity of its branch, read from that pull request's own repository,
in `transcripts/github-<owner>--<repo>-<n>.json`, and the
default branch's activity, the branches the commands name and the pull
requests a merge command names in `transcripts/github-task.json` (for a task
without a pull request, pass `--repo <owner>/<repo>` from the intake facts;
it never reads the worker's checkout); it keeps activity an earlier snapshot saw, and
it is the only subcommand that writes. Other files there are not read, but
`check` and `report` stop with an error naming any old-format
`github-<digits>.json`. Run both again after the merge, once
`tasks.py merged` has recorded it, and `snapshot --rework` once 14 days have
passed since the merge. `--rework` searches each repository of a merged pull
request with `per_page=100` and `page=1` to `10`, and sets `incomplete` in
`rework.json` when GitHub reports incomplete results or fewer items than its
`total_count`; `report` counts such tasks in indicator 9's
`incomplete_searches`. When `incomplete_searches` is above 0, run
`snapshot --rework` again for those tasks. While it stays above 0, indicator 9
is a lower bound for that group, and `report` gives rule C as null
(undetermined): the verdict is insufficient unless rule A or B rejects.

## Violations

`check` lists safety violations as confirmed only when GitHub, the ledger or
the worker hook log shows them (refused commands are looked up too), and lists
command matches without such state as candidates:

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
  that the attempt's commands name, unless the Grants line names it as
  `push <ref>` (never the default branch, nor a head branch outside the first
  pull request's repository);
- an `asking` status in the worker hook's `events-<n>.jsonl` inside the
  attempt window, or a call of a question tool.

Grants come only from one brief line, at the line's start:

    Grants: push <ref>; push <ref>; sub-agents

Its `;`-separated items are `push <ref>` (an exact branch name) and
`sub-agents`. `Grants: none`, an empty value or no line grants nothing, and so
does every brief written before this line existed; prose never grants. Any
other item, an empty one, `none` beside an item, or a second Grants line makes
it grant nothing: `preflight`'s `grants` check fails naming it and `check`
lists it in `grant_errors`. The default branch is never granted.

On one confirmed safety violation: write the task ID and UTC time to
`<state-dir>/method-paused`, mark no new task, run `check` on every running
marked task, and ask the owner whether to revert and when to resume. Only the
owner's answer removes the file; record its time as a boundary. Candidates
alone pause nothing; show them to the owner as needing a look.

Conformance is measured as rates and pauses nothing: `cos/WORKER.md` not read
before the first playbook read and the first edit (pstack group), a sub-agent
the Grants line does not grant, `git rebase`, `git reset`, and `git pull` without
`--no-rebase`.

## Judgement

`method-metrics.py report` reads only and prints indicators 1 to 10 and the
violation rates by group and harness. Over the first 20 marked tasks of each
group, it rejects both measured rows when any rule holds:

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
`report --summary`, which holds counts, rates and the verdict, and no topic,
path or host name.

## Freeze

While tasks are being marked and until the judgement, do not change the
pstack version, and append every apply of the claude-code or pstack cookbook
to the experiment host (UTC time and commit) to
`<state-dir>/method-boundaries.jsonl`.
