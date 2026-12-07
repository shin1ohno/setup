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
skill") is `skills/X/SKILL.md`; if that file does not exist, read
`skills/principle-X/SKILL.md`. "The X principle skill" and **principle-X** are
`skills/principle-X/SKILL.md`. A playbook title such as **Opening a PR** is
`skills/poteto-mode/playbooks/<title in kebab case>.md`. A relative link such
as `../X/SKILL.md` resolves relative to the file that contains it, so it is
`skills/X/SKILL.md`. Read the file. Never call the Skill tool or a slash
command for these names. A name with no file under the root is in the table
below; if it is not there either, treat it as unavailable and note it in
method-report.md.

## Unavailable references

| Reference (file) | What to do |
|---|---|
| arena (architect) | Do not run it. Put a recommendation in `open_questions`. |
| interrogate (bug-fix) | Same as arena. |
| `how` (why) | Read the code yourself. |
| figure-it-out (refactoring) | Put a recommendation in `open_questions`. |
| Feature playbook (refactoring) | Not vendored. If the work needs new behavior, post a `question`. |
| Subagents section; delegate, spawn or hand work to a subagent (bug-fix, refactoring, principle-build-the-lever, principle-guard-the-context-window) | You are a subagent forbidden to spawn: own the diff yourself. Use helpers only as the brief allows. |
| A model or reasoning level for a role (bug-fix, refactoring) | Ignore it. The ledger assigns the model. |
| control skill, Non-negotiables (bug-fix, refactoring) | Use the brief's run and verify commands, else the repository's test and run commands. |
| `/loop` (bug-fix) | Do not use it. If the turn cannot finish, post `step` and end the turn with `wait --on`. |
| Ask the user (bug-fix, principle-never-block-on-the-human) | Post an inbox `question`. |
| Rebase into small commits (refactoring, Opening a PR) | Never rebase. Commit in review order from the start. |
| Worktree off trunk (Opening a PR) | Use the checkout the brief assigns. |
| `/deslop` and its kit (Opening a PR) | Record "Skipped: /deslop not installed". |
| PR title and body (Opening a PR) | Title `{component}: subject`, at most 72 characters. Body `## Summary` and `## Test plan`, prose in Japanese. |
| PR tool, `draft: false`, other PR CLIs (Opening a PR) | Use `gh pr create`. Open the PR in the state the brief names; if it names none, open it ready unless a managed or organization policy of the harness requires a draft. Report the state in the envelope. |
| babysit (Opening a PR) | Do not watch or merge the PR. The controller does. |
| benchmark-checklist (principle-explain-the-number) | Not vendored. Follow the principle's own text and the repository's conventions. |
| typescript-best-practices (principle-type-system-discipline) | Same as benchmark-checklist. |
| Prototypes (principle-exhaust-the-design-space, principle-experience-first) | No throwaway prototypes. Put the options in `open_questions`. |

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
