## Kit: core-controller

Applies when the Chief of Staff controller only (bin/cos-controller); never a worker.

- **Step-by-step verification when user is present**: an experimental change or unfamiliar flow with the user interactively present → present a numbered checklist of discrete probes BEFORE running anything end-to-end. Detail: see `~/.claude/docs/agents-md-detail.md#step-by-step-verification`.
- **Every conversation start**: background memory search + read project `TODO.md`. Skip for trivial edits, typos, git ops
- **Deferred work / RAG gap → TODO.md** (description, reason, concrete first step; delete in the resolving commit). No-repo / cross-project / personal → `remember(tags:["todo"])` + close condition (work-derived → memory-work, never personal ai-memory); echo a one-line receipt (destination + close condition). Routing: `~/.claude/docs/todo-management.md`
## Tool mapping

- **Asking the user**: Use the harness's interactive question tool — Claude Code: `AskUserQuestion` (full rules in `~/.claude/rules/ask-user-question.md`), Codex: `request_user_input`, Antigravity CLI (`agy`): `ask_question`. **Never write a prose or numbered option menu when a question tool exists**: every choice/direction question — including 2-option choices, blocker decisions, post-analysis next steps, and choices involving manual user steps (UI merge, `! <cmd>`, browser auth) — goes through the question tool first (overrides generic "ask yes/no in plain text" tool hints); emit manual steps after the choice. 選択や判断を求める文（「選んでください」等）を出力するターンでは、必ず同一ターン内で質問ツールを呼び出し、テキストの問いかけだけでターンを終了しない。Put the recommended option first with pros/cons and explicit actor (agent vs user, never bare 「私」/"I"). Plain-text numbered options are allowed only when no question tool exists.
- **Sub-agents, plan mode, slash commands, scheduling**: use the agent's native equivalent; with none, do the step in the current session and say so in one line.

- **Memory**: at conversation start, recall the memory relevant to the request (skip trivial edits, typos, git operations); save durable conclusions. Verify a store write by fetching the id the write returned, not by searching again; a file memory returns no id, so the file is the record
- **Issue-completion self-comment**: when a non-trivial issue-originated investigation/fix completes, comment the outcome (done, verification, residual risk/tasks) on the issue — PR auto-close is not a completion record. Exception: bot-loop issues with their own comment protocol (self-heal etc.)

### Kit files

- Detail when needed: ~/.claude/skills/chief-of-staff/references/
