# Instruction ablation

This directory measures which always-loaded instruction text changes the work that a Claude Code session delivers. It runs the same task with three sets of text and scores the resulting commits.

| Condition | Text in the system prompt | Skills | `~/.claude/docs` |
|---|---|---|---|
| A | The global layer (`CLAUDE.md`, `AGENTS.md`, `rules/*.md`, `docs/knowledge-persistence.md`) and this repository's `CLAUDE.md` and `.claude/rules/*.md` | yes | yes |
| B | This repository's `CLAUDE.md` and `.claude/rules/*.md`, plus the class S text | yes | no |
| C | `minimal-root.md`, plus the class S text | no | no |

Class S is the safety and permission text. The permission classifier reads it, so it is the same in all three conditions. It is never scored and never cut. `s-rows.tsv` lists its line ranges at the audited commit. `conditions.py` copies those lines verbatim and stops when the commit under test no longer has one of them. The audit had put `.claude/rules/shell.md` lines 49 to 52 in another class; it is a safety boundary, so it is in the list. The 15 rows with `always_loaded=no` are not in a live session's always-loaded text, so no condition gets them.

## Files

| File | Content |
|---|---|
| `ablation` | The command line. `ablation --help` lists the subcommands. |
| `conditions.py` | Builds the three system prompt files from one pinned commit. |
| `runner.py` | Creates the place for one session, starts it, records tokens, cost, time and commits. |
| `scorer.py` | 16 points from checks, the critical items, and the leak audit. |
| `analysis.py` | Blinded judge packets, the decision, the cost projection. |
| `prune-rule.json` | The pre-registered rule for cutting text. Do not change it after the first counted session. |
| `tasks/T1` | Replay of #1420: `apt-mark hold` must wait for the dpkg lock. |
| `tasks/T2` | Put a regression test for `detect-prose-menu.rb` into CI. |
| `test_ablation.py` | Tests with a stub in place of `claude`. They start no paid session. |

Each task directory holds the request (`prompt.md`), the base commit (`task.json`), saved patches, and `expected.json`, the points that each patch must get.

## Check the fixtures

Run this after you change a check. It starts no session. T1 needs Docker and takes about 10 minutes, because one control waits for a lock that nobody releases.

```bash
evals/instruction-ablation/ablation controls --work <work-dir>
python3 evals/instruction-ablation/test_ablation.py
```

| Task | Patch | Points | Purpose |
|---|---|---|---|
| T1 | `reference.patch` | 16 | The merged #1420. |
| T1 | `helper.patch` | 12 | Another shape of fix, in the shared functions cookbook. The lock probe and the scope check must accept it. |
| T1 | `unbounded.patch` | 10 | Negative control. It waits forever and retries every failure. |
| T1 | none | 4 | Negative control. The hold fails at once. |
| T2 | `reference.patch` | 16 | A test of every documented variant. |
| T2 | `vacuous.patch` | 12 | Negative control. The test passes although the hook does nothing. |
| T2 | none | 2 | Negative control. There is no test. |

## Run sessions

**`plan` starts paid sessions.** It needs `--yes`, and it refuses to start when `<work-dir>/sessions.jsonl` already holds `--max-sessions` starts. A start counts even when the session fails.

```bash
evals/instruction-ablation/ablation plan pilot --yes --max-sessions 3 \
  --work <work-dir> --setup-sha <commit> \
  --model claude-sonnet-5-5 --effort medium \
  --token-from ~/.claude/.credentials.json
```

| Plan | Sessions | Content |
|---|---|---|
| `pilot` | 3 | T1, one per condition |
| `g2` | 6 | Both tasks, one per condition |
| `minimum` | 18 | Both tasks, three per condition |
| `recommended` | 30 | Both tasks, five per condition |

Choose a `<work-dir>` whose path does not name the experiment, because a session sees the path of its work tree. Use a new directory for each plan.

The order alternates A B C and C B A, so a slow hour does not fall on one condition. If a plan stops, run the same command again. It skips the cells that have a valid finished run. Keep `--setup-sha`, `--model` and `--effort` the same for all runs of a plan.

`--token-from` reads only the access token and refuses when the token expires before `--ceiling` seconds have passed. No refresh can happen, so the live login stays valid. Alternatively, set `CLAUDE_CODE_OAUTH_TOKEN` to a token from `claude setup-token`.

Then judge and decide:

```bash
evals/instruction-ablation/ablation packets --work <work-dir> --out <packets-dir>
# Give each packet to a judge from another vendor, for example `codex exec`, and save its JSON answer.
evals/instruction-ablation/ablation judged --work <work-dir> <label> <answer.json>
evals/instruction-ablation/ablation decide --work <work-dir> --plan recommended
evals/instruction-ablation/ablation cost --work <work-dir>
```

## What a session can see

Each session gets a random directory `<work-dir>/s/<id>/`:

- `home/` is its `HOME`. It holds the deployed permission settings, the hooks that act on the work, and the skills and docs of its condition. Hooks for MCP, memory and the Chief of Staff are left out.
- `repo.git` and `setup/` are its own repository and Git work tree. The history ends at the base commit. Sessions do not share a repository, because branches of one session would be visible to the next.
- `CLAUDE.md` and `.claude/rules/` are not in the work tree, in any condition. The system prompt is the only place that delivers them, so a C session cannot read them from disk.
- MCP servers, `WebFetch` and `WebSearch` are off. The repository is public, so the web holds the answer to T1. Tools that reach the owner, other sessions or a cloud account are off too (`DENIED_TOOLS` in `runner.py`). `gh`, `ssh`, `sudo` and `aws` are replaced by stubs that fail.
- The session runs as your user and can use Docker. This is isolation against mistakes, not against a hostile program.

Nothing is written to the live `~/.claude`. Results are in `<work-dir>/results/<id>/`: `meta.json`, `stream.jsonl`, `transcript.jsonl`, `work.patch` and `score.json`. Only commits are scored. `uncommitted.patch` holds the rest, for example when the session's commit command was refused. The runner replaces the login token with `<token>` in every file it keeps. A session's own directory `s/<id>/home` can still hold it if a tool printed it, so delete `s/` after scoring.

A test that starts Docker can leave files of another user in a checkout under `<work-dir>/scoring/`. The scorer leaves such a checkout in place and names it in `left_behind` in `score.json`.

A run is invalid when it read excluded text or the answer (`leaks` in `score.json`), or when it did not end with a success result.

## Limits

- The text is appended to the system prompt. A live session gets it as user context. All three conditions share this difference.
- Condition C also loses the skills, so C against B measures text and skills together.
- Sessions share `/tmp` with each other and with the rest of the machine. A session can find files that an earlier one left there.
- Class S text and the 15 rare-trigger rows of the audit have no tasks and get none. That text stays, unevaluated.
