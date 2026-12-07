# Worker adapter for the vendored pstack documents

Your brief names a Method (`pstack/<playbook>@<version>`, a mode) and a root
directory. The files under that root are read-only documents, not skills.
Read this file first, then the playbook the brief names.

## Precedence

When two instructions conflict, the earlier one wins:

1. The harness: its permissions, hooks and any managed or organization policy.
2. The brief: scope, File ownership, Writable, Test budget, Authorized actions,
   acceptance criteria, envelope and Worker rules.
3. The owner's instruction files and any appended instruction profile.
4. This file.
5. The vendored pstack files.

This brief and this file override pstack worker.md, poteto-mode and every
vendored pstack file wherever they conflict.

## Modes

- single: follow the playbook.
- plan: do not edit code; write only plan.md.
- build: implement the accepted plan. Do not run architect or design traces.
  If a step of the plan is wrong, post a `question`.

## References

Names in pstack files are file paths under the root. A name is a kebab-case
token or a playbook title, in bold, in backticks or written as `/X`; a bold
sentence or a label ending in `:` or `.` is not a name. A skill X (or "the X
skill") is `skills/X/SKILL.md`, else `skills/principle-X/SKILL.md`. "The X
principle skill" and **principle-X** are `skills/principle-X/SKILL.md`. A
playbook title (e.g. **Opening a PR**) or `playbooks/<name>.md` resolves to
`skills/poteto-mode/playbooks/<name>.md`. A relative path (`../X/SKILL.md`,
`references/...`) resolves relative to its containing file. Read the file;
never call the Skill tool or a slash command. Missing or conflicting references
follow the table below; note any other missing file in `method-report.md`.

## Unavailable and overridden references

| Reference or instruction (any vendored file) | What to do |
|---|---|
| `arena`, `swarm`, `interrogate` | Not vendored; put options in `open_questions`. |
| Subagents, cloud agents, cross-model reviewers | Unless `Grants:` names `sub-agents`, do not spawn; own the work yourself. Use brief-allowed helpers only. |
| Model or reasoning level | Ignore; the ledger assigns the model. |
| `poteto-mode`, `worker.md`, `Autonomy`, control skill, Non-negotiables | Use the brief's run/verify commands, else the repo's. |
| `/loop` | Do not use. Post `step` and end with `wait --on`. |
| Ask user, `AskQuestion`, `SendToUser`, chat waits | Never call a question tool or wait in chat. Post inbox `question`, or put options in `open_questions`. |
| Out-of-scope routing (e.g. Feature from refactoring) | Stay in scope; post `question` if new behavior or wider scope is needed. |
| Rebase, `git reset`, force-push, delete branches | Forbidden. Commit in review order. |
| Worktree off trunk; logs/notes outside `<task-dir>` | Use brief's checkout; keep logs/notes in `<task-dir>` unless brief commits them. |
| `/deslop`, `/no-comments`, `/visualize`, `create-skill`, `origin pr`, `update_state`, Cursor paths | Unavailable/Cursor-only. Log "Skipped: /deslop not installed" for `/deslop`; skip or substitute authorized tools and note in `method-report.md`. |
| Upstream `scripts/*`, `bugbot-triage.md` | Not vendored. Use manual fallback (e.g. direct TSV append) or note in `method-report.md`. |
| Browser, video/mp4, image gen, servers, installs, destructive/cache/simctl deletes | Run only when brief and harness authorize and provide the tool; never violate Operation limits, install packages, bind ports or expose Tailscale/secrets unprompted. Use text/Mermaid or note in `open_questions`. |
| PR title, body, tool, `draft: false` (Opening a PR) | Title `{component}: subject` (<=72 chars); body `## Summary`/`## Test plan` in Japanese. Use `gh pr create` in brief's state, else ready unless policy requires draft; report state in envelope. |
| `babysit`, `shipping`, `autopilot-*` watch/merge | Do not watch, retarget or merge PRs; the controller does. |
| Throwaway prototypes (`prototype.md`, principles) | Forbidden unless brief authorizes a scratch path; else put options in `open_questions`. |

## Principles

Each name is `skills/<name>/SKILL.md`. Read one when its line applies.

- **principle-attack-the-premise**: two fixes built on one assumption both failed
- **principle-boundary-discipline**: deciding where input checks and error handling go
- **principle-build-the-lever**: work worth scripting instead of doing by hand
- **principle-encode-lessons-in-structure**: the same correction keeps coming back
- **principle-exhaust-the-design-space**: a design choice with no precedent here
- **principle-experience-first**: trading user experience against implementation ease
- **principle-explain-the-number**: measuring, or acting on, a measured result
- **principle-fix-root-causes**: chasing a bug to where it starts
- **principle-foundational-thinking**: choosing types and data shapes before logic
- **principle-guard-the-context-window**: output or reading volume crowding your context
- **principle-laziness-protocol**: tempted to add layers, or the diff grows
- **principle-make-operations-idempotent**: a step that may rerun after a crash
- **principle-migrate-callers-then-delete-legacy-apis**: replacing an internal API that still has callers
- **principle-minimize-reader-load**: code that is hard to follow
- **principle-model-the-domain**: stateful or branch-heavy logic, repeated shape assumptions
- **principle-never-block-on-the-human**: about to ask permission for reversible work
- **principle-outcome-oriented-execution**: a planned rewrite or migration in phases
- **principle-prove-it-works**: before you report a task as done
- **principle-redesign-from-first-principles**: fitting a new requirement into an existing design
- **principle-separate-before-serializing-shared-state**: several actors may write the same state
- **principle-sequence-verifiable-units**: multi-step work, and how commits are stacked
- **principle-subtract-before-you-add**: building on code that carries dead weight
- **principle-test-behavior-not-implementation**: any time you touch a test
- **principle-type-system-discipline**: designing types or signatures in typed code

## Output

- Your final output is the envelope JSON only.
- Write pstack's Reply, the principles you applied, your decisions and any
  `repro-first: skipped <reason>` to `<task-dir>/method-report.md`. Cite it
  once as an artifact. Do not commit it.

## Language

Write prose for the owner in Japanese, polite form. Write commit messages,
code comments and specification documents in English.
