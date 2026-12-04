---
paths:
  - "**/claude-code/files/instructions/**"
  - "**/.claude/rules/**"
  - "**/CLAUDE.md"
  - "**/AGENTS.md"
---
## Rule placement

| Target | Use when |
|---|---|
| `~/.claude/CLAUDE.md` (always) | Every conversation; 1-3 sentences; or a navigational pointer |
| `~/.agents/AGENTS.md` (always — Claude via `@`, Codex via `~/.codex/AGENTS.md`, agy via `~/.gemini/AGENTS.md`) | Tool-agnostic rule for all three agents; no Claude-only tool names. Permission-boundary text stays in CLAUDE.md / `rules/` (classifier input) |
| `~/.claude/rules/<topic>.md` (always — all auto-loaded) | Core rule or safety gate that fires in most sessions; >3 sentences; multiple sub-cases |
| Path-scoped rule (`rules/` file with `paths:` frontmatter; loads when a matching file is Read/Edited; globs relative to session cwd) | Matters only while working on matching files |
| `~/.claude/docs/<topic>.md` (on-demand via Read) | Task playbook or the detail/origin half of a split rule; reached via a playbooks row or `Detail: see …`; opens with `Load when …` |
| Project-scoped rules (`<repo>/.claude/rules/` + project `CLAUDE.md` からの `@` import) | その repo のセッションのみ常時ロード |

The global CLAUDE.md, AGENTS.md and `rules/` targets are generated: a new or moved rule goes into the layer file of its audience (`~/ManagedProjects/setup/cookbooks/claude-code/files/instructions/{cos,dev,common,writing}.md`) as a section whose `file=` is the target (a new target file first joins `LEGACY_FILES` in `bin/build-instructions` and the rules deploy list in `cookbooks/claude-code/default.rb`), followed by `bin/build-instructions`.

`docs/knowledge-persistence.md` is the one `@`-imported (always-loaded) `docs/` file. An agent definition with `omitClaudeMd: true` inherits no CLAUDE.md or rules, so it must carry its own discipline.

Default to `docs/`; promote to `rules/` only if it fires in most sessions, to CLAUDE.md only for 1-3 sentence steering rules. Split a rule past ~10 lines or with 3+ task-divergent sub-cases into `docs/<name>-detail.md` (summary keeps rule + `Detail: see …`).

Rule text is classifier input — permission-boundary の文言は実行時設定。実測と改訂規律: docs/rule-placement-detail.md

