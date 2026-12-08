# Controller adapter: pstack files in worker briefs

Read this before you write any worker or reviewer brief. It decides which
vendored pstack files the brief names. Names below resolve as in cos/WORKER.md,
"References": a skill X is `skills/X/SKILL.md`, `playbooks/<name>.md` is
`skills/poteto-mode/playbooks/<name>.md`. Workers read these files by path;
none of them is a skill, a plugin or a command.

## Rule

1. Pick exactly one primary purpose. Go down "Primary purposes"; the first row
   whose "Fits when" holds wins, so the same task gets the same purpose.
2. Pick at most one condition the same way from "Conditions". None is fine;
   `other` takes no condition.
3. Run `pstack_skills.py line --purpose <primary> [--purpose <condition>]`
   from the chief-of-staff scripts and paste its one output line into the
   brief unchanged. It names cos/WORKER.md first, then the primary files, then
   the condition file.
4. Run `pstack_skills.py check --brief <brief file>` before launch. Fix a
   failure by running `line` again, never by editing the line by hand.
5. A retry keeps the previous attempt's purposes. After two attempts failed
   the same check or criterion, the condition becomes `repeated-failure`.
6. A purpose changes neither the work-type row nor the reason convention.

Cap: 4 files, 32768 bytes. A primary row names at most 3 files and a condition
row exactly 1, so every pair stays within 4 files besides cos/WORKER.md.

## Primary purposes

| Purpose | Fits when | Files, in reading order |
|---|---|---|
| review | the brief is a reviewer brief (task kind review) | blast-radius, principle-minimize-reader-load |
| plan | a plan-stage brief: plan.md, no code edits (task kind plan) | playbooks/multi-phase-plan.md, architect, principle-sequence-verifiable-units |
| reframe | the owner asks to reframe a problem in expert terms; a document | reframe |
| recurring-mistake | make a mistake agents keep repeating impossible | correct, principle-encode-lessons-in-structure |
| agent-instructions | write or edit agent-facing prose: a skill, rule, instruction layer or brief template | no-prose, playbooks/authoring-a-skill.md, principle-encode-lessons-in-structure |
| docs | write or review documents for people: docs, ADR, README, report | technical-writing, unslop |
| migration | a migration or multi-part change in phases across modules | figure-it-out, principle-outcome-oriented-execution, principle-migrate-callers-then-delete-legacy-apis |
| bug-fix | correct wrong behavior a reproduction or failing check shows | playbooks/bug-fix.md, tdd, principle-fix-root-causes |
| refactor | change structure without changing behavior | playbooks/refactoring.md, principle-subtract-before-you-add, principle-laziness-protocol |
| perf | fix a performance problem tied to a measurement | playbooks/perf-issue.md, benchmark-checklist, principle-explain-the-number |
| hillclimb | improve one measurable metric step by step against a target | playbooks/hillclimb.md, benchmark-checklist, principle-explain-the-number |
| eval | design or run an eval or experiment that decides a change | playbooks/eval.md, principle-explain-the-number |
| formal-verification | add model checking or proofs where tests reach least | create-formal-verification-skill, statechart |
| formal-verification-maintain | bring existing formal verification in line with changed code | maintain-formal-verification-skill, statechart |
| verify-skill-create | create a project skill that drives the app as a user does | create-verification-skill |
| verify-skill-audit | audit and correct an existing verification skill | maintain-verification-skill |
| feature | add new behavior | playbooks/feature.md, architect, principle-redesign-from-first-principles |
| diagnosis-live | diagnose a running process or service by instrumenting it | playbooks/runtime-forensics.md, principle-fix-root-causes |
| diagnosis-artifact | diagnose from a captured trace, log, profile or dump | playbooks/trace-forensics.md, principle-fix-root-causes |
| investigation | answer a question about code or systems, read-only, cited | playbooks/investigation.md, how, why |
| explain | explain a body of work so the owner understands it | teach, how, why |
| other | nothing above fits (operations, chores) | none |

## Conditions

| Condition | Fits when | File |
|---|---|---|
| repeated-failure | two attempts failed the same check or criterion | principle-attack-the-premise |
| trust-boundary | the change touches authentication, secrets, sandbox or permission checks, or untrusted input | principle-boundary-discipline |
| concurrency | several actors may write the same file, key, branch or state | principle-separate-before-serializing-shared-state |
| idempotent-ops | a command, hook or loop that may rerun after a crash or retry | principle-make-operations-idempotent |
| typescript | the change edits .ts or .tsx files | typescript-best-practices |
| typed-design | the change designs types or signatures in typed code | principle-type-system-discipline |
| data-structures | the change chooses core data structures before logic | principle-foundational-thinking |
| stateful-logic | stateful or branch-heavy logic | principle-model-the-domain |
| tests | writing or changing tests is a main part of the work | principle-test-behavior-not-implementation |
| ui-parity | pixel-exact UI equivalence against a baseline | playbooks/visual-parity.md |
| ux-tradeoff | product or UX scope trade-offs | principle-experience-first |
| prototype | the brief authorizes a scratch path for throwaway prototypes | playbooks/prototype.md |
| novel-design | a design choice with no precedent in the codebase | principle-exhaust-the-design-space |
| decision-log | long or unattended work a person reviews afterwards | show-me-your-work |
| bulk-edits | many similar edits worth scripting | principle-build-the-lever |

## Never named

| Name | Why |
|---|---|
| bro, in-your-own-words, ketchup, sharpen | chat commands about the conversation itself; the controller owns the owner's wording and writes the brief |
| ketchup-video | needs video generation |
| automate-me, reflect | edit the user's own skills from chat transcripts; retrospectives are separate work |
| make-bot-ui | exposes a webhook UI on Tailscale |
| recall | rebuilds context from Cursor transcripts; the brief carries prior attempts |
| principle-guard-the-context-window, principle-never-block-on-the-human, principle-prove-it-works | always in force through cos/WORKER.md and the brief's Worker rules |
| playbooks/autonomous-run.md, playbooks/pause-safely.md, playbooks/session-pickup.md | loop, pause and resume belong to the controller and the ledger |
| playbooks/autopilot-full.md, playbooks/autopilot-stack.md, playbooks/babysit.md, playbooks/shipping.md, playbooks/opening-a-pr.md | workers never open, watch or merge pull requests |
| playbooks/worktree-cleanup.md | deletes worktrees and caches; Operation limits forbid it |
