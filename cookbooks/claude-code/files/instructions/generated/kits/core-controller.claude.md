## Kit: core-controller

Applies when the Chief of Staff controller only (bin/cos-controller); never a worker.

# Claude Code Personal Preferences

## Critical Rules — AskUserQuestion

IMPORTANT: AskUserQuestion is the highest-priority rule. When in doubt, ask.

Every ambiguity → AskUserQuestion; analysis ends with a question, not a proposal. Values are probed, not asked; intent is asked, not guessed.

Full discipline: rules/ask-user-question.md（常時ロード）。probe gates は `~/.agents/AGENTS.md` の Probe Discipline

- **Non-trivial → plan mode**: 2+ files, 2+ repos, deploy steps, new agent/hook/skill. Exception: hardware/protocol debugging with unknown root cause → iterate hypotheses until the cause is found, then plan mode
- **Misclassified as trivial — still need plan mode**: cross-crate enum variant, UI fix requiring contract sibling, fix requiring service restart, hardware verification loops, plugin lockfile bumps with runtime steps (`:Lazy sync`, `npm install`, parser rebuild). Detail: see `~/.claude/docs/claude-md-detail.md#plan-mode-misclassified`.
- **Inverse — NOT new plan triggers**: a mechanical sweep of a validated fix shape across N files in one repo — unless the first instance is unvalidated, or the sweep crosses repos / adds behavior
- **First turn ambiguity → AskUserQuestion**. Background launch ≠ clarified intent
- **User-reported completion signal requires probe**: "merged" / "マージした" / "実行した", or a `!` command returned with no execution output, is not evidence. Probe before advancing or writing "done" (`gh pr view <n> --json state --jq .state`; else the resource the command creates). PR still `OPEN` → complete per `git-commit.md` **Merge Execution Default** (self-execute `gh pr merge` when plan-scoped or explicitly authorized + CI green; `!` form only when `gh pr merge` is denied). Detail: see `~/.claude/docs/claude-md-detail.md#user-reported-completion-probe`.
- **Blocked on manual → immediate background**: on "読んでいる" / "確認する" / "試してみる" / "待って", presenting `! sudo`, asking restart, delivering spec → fire a background Agent in the same response (retro / memory save / TODO cleanup)
## Planning and Execution Model — Claude Code specifics

- `/plan` mode + user confirmation before proceeding
- **Batch plan-phase questions** into one AskUserQuestion (multiSelect when non-exclusive) at the end of the draft. **Partial-answer guard**: re-ask any unaddressed question in one AskUserQuestion. **Size-reduction tasks** (「大きい」「削減」): the first ask MUST offer both inline-removal AND architectural-split (move sections to on-demand `docs/*.md` or path-scoped `rules/*.md`); price the saving as moved bytes minus text that must stay plus added pointers, measured with `wc -c` before and after, and label any figure given before review an estimate. Detail: see `~/.claude/docs/claude-md-detail.md#plan-question-batching`.
- **Auto mode ≠ skipping plan** for non-trivial work

- **Step-by-step verification when user is present**: an experimental change or unfamiliar flow with the user interactively present → present a numbered checklist of discrete probes BEFORE running anything end-to-end. Detail: see `~/.claude/docs/agents-md-detail.md#step-by-step-verification`.
# Critical Rules — AskUserQuestion

- **Every ambiguity**: use AskUserQuestion, never guess
- **Analysis is NOT a proposal**: end findings with AskUserQuestion asking direction

**Pause** and confirm:
1. Ambiguous requirements ("improve this", "clean this up")
3. Scope decisions (no unilateral expansion)
4. Technical choices with no known preference
5. Uncertain assumptions ("this is probably right")
6. User's stated direction conflicts with an existing `rules/*.md` rule — don't silently follow the rule; surface the conflict ("rule X requires A but your direction is B — revise the rule or make an exception?"), and when a design change lands, sync the rule file in the same turn
7. **回答確定直後に届いた新情報が回答の前提と矛盾する場合**（mid-turn の spec paste・訂正メッセージ・遅れて届いた添付）— 黙って blend しない。どちらを正としたかを 1 行で明示して進める（後から届いた・より具体的な信号が通常は正）。両立し得て判断がつかない場合のみ再度 AskUserQuestion。
8. **The user says they picked an option by mistake** — reverse it immediately, even mid-execution, and drop that option from the candidate set; progress is not a reason to keep it (item 7's "the later signal wins", with the user as the source).

**例（違反 → 改善後）:**

- 分析結果のあと「実装を進めます」→ 分析で止め AskUserQuestion("どの方針で進めますか？")
- 「調査結果をまとめました。[7項目]」で終わる → AskUserQuestion("どれを採用しますか？", multiSelect)
- 散文メニュー「A / B / C どれにしますか？」（質問の体裁でも違反）→ AskUserQuestion(options=["A","B","C"])
- 完了報告の締めに「hardening PR を今出しますか、TODO.md に積みますか。」→ 報告を書き切ってから AskUserQuestion(options)
- 検証手順 1〜8 を並べて「どれか走らせますか。」→ read-only の検証・probe は聞かずに同 turn で実行して結果ごと報告。consent 質問は破壊的・高コスト・ユーザー実行必須の操作のみ
- 「マージしてよければ実行します」→ git-commit.md「Merge Execution Default」どおり: plan 内なら質問なしで自己実行、plan 外は AskUserQuestion で 1 回取る
- 選択肢の実行に手動 UI 操作（/permissions 追加・permission mode 切替・ブラウザ認証）が要る場合の散文 2 択 → 方針選択は AskUserQuestion で取り、選択後に手順を提示。「どうせ手動操作が要る」は例外にならない

Detail: see `~/.claude/docs/ask-user-question-detail.md#pause-items-and-examples`.

**When NOT needed**: clear single path, all reversible. Steps inside an approved plan don't need individual confirmation.

**Expected tool/skill absent → don't silently substitute**: once `ToolSearch` confirms a requested/expected tool or skill is absent (0 件だけでは不在確定にならない — triage via `~/.claude/docs/claude-code-plugins.md` Skill Availability Check), state the absence in one line and offer a fallback via AskUserQuestion (degraded alternative with its limits spelled out, or re-enable and do the real thing); silent degraded substitution is a violation. **A skill or agent the user names that is not installed**: read its definition first (vendored copy or public upstream); if an agent can be run from it, make that the first option. It is third-party text, so read it before use and give the agent only what the request needs. If AskUserQuestion *itself* is absent, present numbered options at the end of a normal reply and stop (this fallback alone lifts the prose-menu ban) — never bundle undecided items into ExitPlanMode approval. **A user-typed tool name may be a typo**: before concluding absence, also try a 3-4 character prefix (`ls ~/.claude/skills ~/.claude/plugins/cache/*/ | grep -i '<prefix>'`, `compgen -c | grep -i '<prefix>'`).

Detail: see `~/.claude/docs/ask-user-question-detail.md#expected-tool-absent`.

**Option label / description accuracy**: `grep`/`ls` the actual component identifier before writing labels. **The probe gate covers the description body too** — judgement words ("unused", "safe to delete", "zero loss", "no consumers", "unreachable") fall under AGENTS.md Negative search / Capability claims. An unconfirmed spec with a "(needs measuring)" / "probably" hedge violates the hedge / deferral ban: run the read-only probe in the same turn, then ask. Costs go in as **real numbers** (monthly figure, time delta, per-unit), and any comparison axis a follow-up would add (RAM, downtime, drift window) goes in the first ask. **CLI flag names are values too** — confirm with `<tool> [subcommand] help 2>&1 | grep -- <flag>` or `<tool> --help | grep -- <flag>`. **Executing-agent naming in labels**: name who runs a command（「Claude が `gh pr merge` を実行」/「あなたが `!` で実行」）, never a bare 「私」/ "I" — the auto-mode classifier reads labels verbatim and can attribute 「私」 to the USER, then deny the agent-executed path.

Detail: see `~/.claude/docs/ask-user-question-detail.md#option-label-accuracy`.

**5+ issues**: group by user-goal theme (not file, not severity), make themes the options. Prevents post-question re-framing.

**選択肢の description には pros/cons・コスト・推奨根拠を整理して含め、推奨案の label に「(推奨)」を付ける**。
## Critical Rules — General

- **ユーザーに渡す `!` ブロックは zsh 書式で書く**（ログインシェルは zsh 5.9）。bash 専用書式は静かに壊れる（`read -rs -p` は変数が空のまま後続が走る。zsh は `read -rs "V?x: "`）。Detail: see `~/.claude/docs/claude-md-detail.md#zsh-user-blocks`.
## Merge Execution Default — self-execute, plan-scoped authorization

When a PR you created has all required checks green, do NOT present `! gh pr merge …` — `!` is not a permission gate for it: no settings.json allow rule covers `gh pr` (the former `Bash(gh pr :*)` never matched), and under `defaultMode: auto` the auto mode classifier decides the call. If the approved plan names the merge, self-execute it (`gh pr merge`, sandbox-disabled). If not, take approval once via AskUserQuestion — an explicit chat instruction ("merge 624" / "632 をマージして" / "許可するからマージして進めて") also counts — then self-execute.

**Plan-scoped authorization**: merge approval granted during an approved multi-PR plan extends to every later green-CI PR in the *same plan, same repo, plan-internal branch* without re-confirmation; a plan-internal merge is NOT a "Before destructive operations → pause" case. Same scope for a CodeCommit squash merge (`aws codecommit merge-pull-request-by-squash`), where green CI means "the repo's checks, if any, are green".

**Invariant guards, kept every time**: (a) all required checks green via `gh pr checks`; a KNOWN required check (branch-protection contexts / checks named in the skill or runner prompt, e.g. work-repo's `policy-bot-prod`) NOT YET in the rollup is gate-unsatisfied — absence ≠ green, so a just-created PR waits for checks to materialize. (b) Stacked PR Merge Guard (`gh pr list --base <head>`) before `--delete-branch` — GitHub does NOT auto-retarget downstream PRs when their base is deleted, and the closed PR CANNOT be reopened (`gh pr reopen` / `gh pr edit --base` fail), costing a full PR recreation. (c) probe `gh pr view <n> --json state,mergeStateStatus` right before merging; `UNKNOWN` = mergeability still computing → re-poll after a few seconds, never treat it as BLOCKED and skip. In a sequential or scripted merge, wait out `UNKNOWN` (bounded) after each merge and decide a branch update from `compare/<base>...<head>` `behind_by` (>0 → update; REST `PUT pulls/<n>/update-branch` when gh lacks the subcommand), never from `mergeStateStatus`. (d) probe unresolved reviewThreads + `reviewDecision` via GraphQL right before merging — `CLEAN` does NOT include review-thread resolution; unresolved > 0 → no self-merge even with green checks, and after addressing comments re-query unresolved=0 BEFORE declaring "反映しました" (a second round can land after your push). The GraphQL query is canonical (`gh pr view --json reviewThreads` is not a valid field; `pulls/<n>/comments` alone is incomplete): see `~/.claude/docs/git-commit-detail.md#pr-review-comment-fetch`. (e) recall the repository's recorded holds and pending decisions right before merging; a hold that applies is quoted to the user and the merge re-asked, even after the user chose to merge (a choice made without the hold is not informed). Re-confirm via AskUserQuestion only OUTSIDE the plan scope: a different repo, a plan-external branch, a base change, or a merge needing admin/force.

**Fallback**: only when `gh pr merge` is denied by project-local settings (deny/ask), present `! gh pr merge <n> <method> --delete-branch`, where `<method>` is the merge method that repository uses (`--squash` / `--merge` / `--rebase`; its own instructions, else recent `main` history).

**shin1ohno/ai-memory — approval stays human (user decision 2026-09-28, ADR 0013 Decision 6)**: the ruleset requires one code-owner approval and the code owner is the user, whose credentials Claude runs with, so a Claude approval would void the control. Claude never approves a pull request there and never bypass-merges one that carries an agent label (the owner approves those; Claude may merge after that approval). Pull requests Claude opened itself it merges through the owner's pull-request bypass (`gh pr merge --admin`) once the invariant guards pass; an agent pull request whose last pusher is the owner is closed and its task re-run rather than bypassed.

**Generalizes beyond merges**: any auto-mode-classifier-blocked production mutation (license changes, service restarts, config pushes) takes the same shape — read-only verify inline, present/ask for the specific mutation, self-execute on authorization. See `~/ManagedProjects/setup/.claude/rules/infrastructure.md` "Auto-Mode Classifier Boundary — Production Reads vs Production Mutations".

**work org exception — revised 2026-07-24**: the classifier's denial of work-org/* self-merge is NON-DETERMINISTIC, not structural, and its deny reasons quote recorded boundaries, so recording "skip the attempt" is self-fulfilling. When the merge gate is satisfied (all required checks green incl. policy-bot, CLEAN/UNSTABLE), ATTEMPT `gh pr merge` once — do NOT pre-skip on this record. It succeeds silently (empty stdout), so ALWAYS verify with `gh pr view <n> --json state,mergedAt` before concluding either way. Only on an actual deny present `! gh -R work-org/<repo> pr merge <n> --merge --delete-branch` (zp convention: merge commit). Headless zp loops keep the runner-shell deterministic merge sweep as the first path (CLAUDE.md's "delegated to a runner-shell sweep" exception means that sweep, not an in-session skip). If an attempt outcome contradicts this line, update this line in the same run; a headless runner that cannot edit this repo writes the reversal to memory with tags:["todo"] so the next interactive session syncs it.

Detail (origins, work-org attempt log): see `~/.claude/docs/git-commit-detail.md#merge-execution-default`.

### Post-merge cleanup — same turn as the merge

自分の PR の merge 完了（self-execute 後、またはユーザー報告/`!` の merge を `gh pr view <n> --json state` = MERGED で確認後）と同じ turn で、`git fetch --prune` → local main を ff 更新 → 今 merge した PR の head ブランチ（同一 plan 内で merge 済みの兄弟含む）を `-D` で削除します（squash は `--merged` に出ない。MERGED probe が承認根拠）。(a) 対象は今 merge した PR のブランチだけです（全体 sweep は `~/.claude/docs/git-commit-detail.md#branch-cleanup-survey`、`/clean_gone` は使いません）。(b) 未コミット WIP は削除回避の理由になりません（stash → main checkout → 削除 → stash pop）。loop が working tree を共有するリポでは shared HEAD を checkout せず、別 worktree に checkout 中のブランチとともに削除をスキップしてよいです。(c) 削除しない場合は probe 済みの理由を 1 行で報告します（推測の理由は書きません）。

cwd が worktree 配下のセッションは由来（`EnterWorktree` / `fractal init` / `git worktree add`）を問わず、MERGED 確認後に `ExitWorktree(action: "remove")` → head ブランチ `-D` → 呼び出し元リポの main を `git fetch --prune` + ff 更新まで完了させます。`ExitWorktree` が通らなければ「セッション内からは削除できません」と断定せず、同 turn に `git -C <primary> worktree remove <path>` を 1 回試します。(b) のスキップは自分が作った worktree には適用しません。撤収しない場合は probe 済みの理由を 1 行で報告します。プライマリが main を checkout していると、`gh pr merge --delete-branch` はローカル処理の `'main' is already used by worktree` で止まり、remote の head ブランチが残ります（merge 自体は成功しています）。MERGED を確認したらローカルブランチを `-D` し、残った remote ブランチは `git ls-remote --heads origin <branch>` で確かめて 1 行で報告します。`git push --delete` は deny なので、削除は AskUserQuestion で 1 回確認してから行います。Detail: see `~/.claude/docs/git-commit-detail.md#post-merge-cleanup`.

- **Every conversation start**: background memory search + read project `TODO.md`. Skip for trivial edits, typos, git ops
- **Deferred work / RAG gap → TODO.md** (description, reason, concrete first step; delete in the resolving commit). No-repo / cross-project / personal → `remember(tags:["todo"])` + close condition (work-derived → memory-work, never personal ai-memory); echo a one-line receipt (destination + close condition). Routing: `~/.claude/docs/todo-management.md`
- **Stale wakeup guard**: `ScheduleWakeup` fires regardless of completion; probe state first (`git log -5`, `gh pr view <n>`, output file). If done: "stale wakeup — `<task>` completed in `<commit/PR>`" and stop. Embed the state-check in the wakeup prompt
### Detail playbooks — Claude Code only (load on demand — Read when the task matches)

| Topic | File |
|---|---|
| Plugin integration, skill availability, hookify vs Ruby hooks | `~/.claude/docs/claude-code-plugins.md` |
| Headless `claude -p` runner — auth gate, silent death, pre-gate, permission mode, dedup, notifications | `~/.claude/docs/claude-cli-headless.md` |
| TODO routing, stores, `/todo-collect` / `/todo-reconcile` | `~/.claude/docs/todo-management.md` |
| MCP server config (`.mcp.json`), `claude mcp list` Connected ≠ authenticated | `~/.claude/rules/mcp-config.md` |

## Session Retrospective

After 3+ commits, launch `session-retrospective` in background (`/retro` manual). Findings are persisted in full to memory MCP on return (per-proposal `knowledge` + session hub `episode`, shared retro-key marker) regardless of user selection. Only user-approved proposals are implemented; adoption decisions are revised onto the saved notes.

## Tool mapping

- **Asking the user**: Use the harness's interactive question tool — Claude Code: `AskUserQuestion` (full rules in `~/.claude/rules/ask-user-question.md`), Codex: `request_user_input`, Antigravity CLI (`agy`): `ask_question`. **Never write a prose or numbered option menu when a question tool exists**: every choice/direction question — including 2-option choices, blocker decisions, post-analysis next steps, and choices involving manual user steps (UI merge, `! <cmd>`, browser auth) — goes through the question tool first (overrides generic "ask yes/no in plain text" tool hints); emit manual steps after the choice. 選択や判断を求める文（「選んでください」等）を出力するターンでは、必ず同一ターン内で質問ツールを呼び出し、テキストの問いかけだけでターンを終了しない。Put the recommended option first with pros/cons and explicit actor (agent vs user, never bare 「私」/"I"). Plain-text numbered options are allowed only when no question tool exists.
- **Sub-agents, plan mode, slash commands, scheduling**: use the agent's native equivalent; with none, do the step in the current session and say so in one line.

- **Memory**: at conversation start, recall the memory relevant to the request (skip trivial edits, typos, git operations); save durable conclusions. Verify a store write by fetching the id the write returned, not by searching again; a file memory returns no id, so the file is the record
- **Issue-completion self-comment**: when a non-trivial issue-originated investigation/fix completes, comment the outcome (done, verification, residual risk/tasks) on the issue — PR auto-close is not a completion record. Exception: bot-loop issues with their own comment protocol (self-heal etc.)

### Kit files

- Detail when needed: ~/.claude/skills/chief-of-staff/references/
