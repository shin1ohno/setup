## Kit: git-pr

Applies when the brief allows commit, push or a PR, or the task builds or fixes code.

- **Every meaningful unit of work**: commit immediately

## Default to PR Branch; Do Not Push to main

**setup main (2026-12-03, ADR 0013 Decision 10)**: every file class, including HANDOFF / CHANGELOG / logs, uses a PR with green required checks. The direct-push opt-ins and historical conventions below apply only to other repositories. GitHub accepts a local merge of a green open PR as that PR's merge; do not add commits outside the PR. On setup, agents merge only PRs whose required checks all succeeded through the normal path enforced by the ruleset, and never use `--admin`, the REST merge API or GraphQL `mergePullRequest` while a required check is failed or pending. The receiving guard is accident prevention: agents retain administrator reach and can change the rule. The owner activates it after review; verify the active rule before claiming protection.

To reach remote `main`: branch from latest `origin/main` → commit → `git push -u origin <branch>` → `gh pr create --base main` (summary + test plan). Never default to `git push origin main`. Direct push needs explicit opt-in (the user said "push directly to main" in this conversation, or "skip PR for this one" on a single-developer repo with no CI) or an **established convention**: `git log --oneline origin/main -10` shows the last 5+ commits reached `main` directly with the same shape (no `Merge pull request #`, no `(#nnn)`). The convention is per-file-class and only skips the PR question — still present `! git push origin main`, never auto-push. A commit on local `main`: `git branch -m <branch>; git push -u origin <branch>; gh pr create`. Detail: see `~/.claude/docs/git-commit-detail.md#default-to-pr-branch`.

**Push permission shape (since 2026-09-08; mechanism corrected 2026-12-06)**: a `fix/` or `feat/` **branch** push runs without asking — do not present one as `! git push …`, just run it. No settings.json allow rule covers it (a `:*` rule matches only its exact prefix or the prefix plus a space, so the former `fix/:*` / `feat/:*` rules never matched a branch name); under `defaultMode: auto` the auto mode classifier decides the call. Still gated by settings.json: `main`-targeting pushes in their canonical spellings and every history-rewriting or remote-deleting form (`--force`, `-f`, `--force-with-lease`, `--mirror`, `--delete`) are **denied**; a bare `git push` with no refspec still **asks**. Three residual holes the config cannot close, where this rule is the only enforcement: **a rewrite flag placed after the refspec**, **`main` batched into a branch push**, and **a non-canonical `main` spelling** (`origin main:main`). So never put a rewrite flag after the refspec, never batch `main` into a branch push, and never reach `main` by an unusual spelling. Detail: see `~/.claude/docs/git-commit-detail.md#push-permission-shape`.

**Deny-list scope note**: the matchers only match commands that *start with* `git push`, so a compound `cd /repo && git push ...` or an exotic non-GitHub remote (CodeCommit `codecommit::...`, GitLab custom remote, internal Gitea) can bypass them. The behavioral rule is the enforcement: present a blocked push, and any push to a non-GitHub remote, as `! git push <remote> <branch>`; never exploit the compound-form loophole to auto-push. Detail: see `~/.claude/docs/git-commit-detail.md#deny-list-nongithub-remote`.

**Non-GitHub remote with a PR-only convention** (home-monitor on CodeCommit, whose CLAUDE.md bans pushing to `main`): the `!` rule covers the first feature-branch push of a plan. Once the user explicitly authorizes push + merge + apply for that plan in chat (e.g. 「許可するので push & merge apply までお願い」), it covers every later feature-branch push, PR and merge in the same plan and repo — no `!` per PR cycle. It never covers a `main`-targeting or history-rewriting push, a different repo, or work outside the plan.

### Re-check after any long-running background operation

Re-run `git branch --show-current` before **every** `git add` / `git commit` after any async gap — background Bash, a repo-writing sub-agent, a user `!` pause, an AskUserQuestion / credential-retry wait, a `Shell cwd was reset to ...` line, or a loop sharing the tree. For a repo KNOWN to host a recurring autonomous git loop, use a worktree unconditionally (prefer `.claude/worktrees/` via EnterWorktree; `/private/tmp/<name>-wt` can be sandbox-denied), never gated on a liveness probe. A shared-tree hook warning naming a different repo than your `git -C` target is a resolution artifact, not a false positive, and loop-repos.json non-registration is not clearance — go to a worktree. The worktree default covers file writes too; contamination diagnosis stays read-only until every dirty file's owner is known. Detail: see `~/.claude/docs/git-commit-detail.md#recheck-after-background-op`.

**Never use `cd` to set git context** — use `git -C /absolute/path` on every git call (`cd` does not survive the CWD reset and its `chpwd` hook masks the reset line; general form: `~/ManagedProjects/setup/.claude/rules/shell.md` "No leading bare `cd` in a command whose exit code or stdout you read"). **Required pattern** for a fix/feat-branch commit — verification and commit in the SAME Bash call, `git checkout -b` never in a separate call:

```bash
test "$(git -C /Users/sh1/ManagedProjects/setup branch --show-current)" = "fix/X" &&
  git -C /Users/sh1/ManagedProjects/setup add <files> &&
  git -C /Users/sh1/ManagedProjects/setup commit -m "..."
```

**EnterWorktree-isolated session: the chained form is refused there — serialize into plain calls.** The harness rejects `git -C` at the shared checkout and any compound git command (this chain, even one git call with a redirect): run `git add <files>`, then `git commit -m …`, from the worktree cwd. The check is textual — a non-git command containing the substring `git` (a `github_pat_` grep pattern, a heredoc mentioning `.git`, a path from a variable) is refused too; pass such text by file (`grep -f patterns.txt`, `python3 script.py`). Elsewhere the chained form stays required. Detail: see `~/.claude/docs/git-commit-detail.md#worktree-isolated-serialization`.

## When `gh pr create --body-file` is denied

The denial `the body content is unverifiable` (seen 2026-05-07, mode not recorded) is a tool-permission denial, so Blocked Command Boundary (`~/ManagedProjects/setup/.claude/rules/infrastructure.md`) applies as for any other denial. Recovery: present the command as a `!` block with the body inline (next section). Never re-send a denied command as `cat <file> | gh pr create --body-file -`: only the `cat` line is added, so the body stays unseen if it never appeared in the transcript, and only the command's shape changes. To prevent the denial, make the body appear in the transcript first; the inline form does that. Detail: see `~/.claude/docs/git-commit-detail.md#body-file-stdin`.

### Cross-sandbox TMPDIR isolation — never reference a `$TMPDIR` file across sandbox modes

A sandbox-disabled call sees a different `$TMPDIR` than the sandbox, so `cat "$TMPDIR/body.md"` returns 0 bytes silently and the PR body ships blank. Build the body inline in the same call:

```
gh pr create --base main --title "..." --body-file - <<'EOF'
## Summary
- ...
## Test plan
- `cmd1` … `cmd2` …
EOF
```

User-run `!` commands cannot see the scratchpad (`/private/tmp/claude-501/...`) or sandbox `$TMPDIR` either: inline via heredoc (`git commit -F - <<'EOF' … EOF`) or write under the repo's `.git/`. Pre-emit check: scan every `!` block for such a path. 相対パスの cwd 依存・`</parameter>` 等のタグ断片の検査（`~/ManagedProjects/setup/.claude/rules/shell.md`「User-run block self-containment」）も同じタイミングで行います。Detail: see `~/.claude/docs/git-commit-detail.md#cross-sandbox-tmpdir`.

## gh CLI network access requires `dangerouslyDisableSandbox`

`gh` calls and HTTPS `git push` fail in the sandbox (`tls: failed to verify certificate`) — run them with `dangerouslyDisableSandbox: true` from the start; SSH `git push` works in-sandbox. A `dial tcp …:443: i/o timeout` gets up to 3 retries (now → 5s → 15s); probe `gh pr view <n> --json state` before re-issuing a timed-out merge. `gh auth refresh` refuses while `GITHUB_TOKEN` is exported (always, here): wrap it and every following `gh` call needing the new credential in `env -u GITHUB_TOKEN`, and prefer the web UI for one-off account-level operations (`-s admin:public_key` widens the token permanently). Detail: see `~/.claude/docs/git-commit-detail.md#gh-network-sandbox` and `#gh-auth-refresh`.

## GPG Signing Failures

On a GPG signing error or timeout, hand the user both halves as one fenced block (reload alone does not prime pinentry; a truncated `--clearsign` fails the same way):

```
! gpg-connect-agent reloadagent /bye && echo "test" | gpg --clearsign > /dev/null
```

Never bypass signing with `-c commit.gpgsign=false` unless the user asks. Detail: see `~/.claude/docs/git-commit-detail.md#gpg-signing-failures`.

## Autonomous Execution Boundary

| Situation | Action |
|-----------|--------|
| Plan approved, implementation straightforward | Proceed autonomously |
| Tests fail during implementation | Fix and retry, do not ask |
| Same observable symptom persists after 3 fix attempts | Stop loop — synthesize failed hypotheses, challenge design assumption with AskUserQuestion |
| Ambiguity discovered not covered by the plan | AskUserQuestion |
| Scope creep temptation | AskUserQuestion |
| Destructive operation not in the plan | AskUserQuestion |
| Technically-necessary additive change mid-implementation (extra schema field/variant, no scope change) | Proceed without asking; append a one-line note to the plan file in the same turn so the plan alone reconstructs the decision |
| Implementation complete | No PR gate or controller watches the PR: create PR, launch a background `gh pr checks --watch` loop at once; on failure read the log, fix, push unprompted, repeat. Not complete (no user notice) until every required check is green. A PR gate or controller watches it (chief-of-staff `pr_gate.py`): hand it over at push, with no separate watch, rerun or poll. A required job cancelled for runner capacity (`not acquired by Runner`) is not a finding about the change |
| `gh pr checks --watch` exits non-zero with `HTTP 504` / `Bad Gateway` / `no checks reported on the '<branch>' branch` | Re-launch once; on a second failure read `gh pr view <n> --json statusCheckRollup,mergeStateStatus`: `DIRTY` / `CONFLICTING` → rebase, force-push, re-watch; only an empty rollup with `CLEAN` / `UNSTABLE` / `BEHIND` is transient. A single exit-1 is not a CI-failure verdict. Detail: see `~/.claude/docs/planning-detail.md#autonomous-execution-boundary` |
| Unit of work committed, more items remain | Proceed to next item immediately |
| ~8-10 consecutive foreground tool calls with no user-facing text, or a harness "hasn't heard from you in a while" reminder | Emit one line (current step + next) before the next tool call; after the reminder the reply must carry progress. Foreground counterpart of CLAUDE.md's background-poll rule |
| All plan items complete but plan mode still active | Exit plan mode immediately, do not re-enter |
| Blocked waiting for manual user action (sudo, restart, deploy) | Launch background retro/memory/TODO agents immediately |


### Kit files

- Read ~/.claude/docs/git-commit-detail.md before-commit: before the first commit, push or PR body.
