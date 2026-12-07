# pstack: vendored copy

The files under `upstream/` are a byte-for-byte copy of part of the upstream
pstack documents, pinned to one commit. They are MIT-licensed (see
`upstream/LICENSE`), unlike the rest of this repository. `cos/WORKER.md` and
`cos/CONTROLLER.md` are this repository's worker and controller adapters for them.

The recipe (`default.rb`) reads this file. The `Commit:`, `Adapter revision:`
and `Retired:` lines and the manifest lines below decide what it deploys; keep
their format.

Upstream: https://github.com/cursor/plugins (directory `pstack/`)
Commit: a0ddd1a6e4d568ff68fd6a7c3612192808f19c8e
Commit date: 2026-12-05T00:36:25Z
Upstream version: 0.15.51 (`pstack/plugin.json`)
pstack tree: defc4895e1ba72b7192d051a9560ee9d0c6ad363
Adapter revision: r2
Version directory: a0ddd1a6e4d5-r2

## Deployment

The recipe places every file below in `.agents/pstack/<version directory>/`
under the setup user's home: directories 755, files 644, owner and group the
setup user. `upstream/<path>` lands at `<path>`, and `cos/WORKER.md` and
`cos/CONTROLLER.md` at the same paths. `.agents/pstack/CURRENT` holds the version directory name and
is written after the files. Nothing here is a skill, a plugin or a command.

## Manifest

The output of `git ls-tree -r -l <commit> -- <path>...` for the vendored
paths, unchanged. Every other path under `pstack/` at this commit is not
vendored, and the files under `upstream/` must be exactly this list
(`bin/test-claude-distribution`).

```text
100644 blob 6b5400237fdf6545be0b8fae370d6f2fcff8fb25    1067	pstack/LICENSE
100644 blob 0c1a1338ff46497bf9086abab9dd9c44d244cd66     722	pstack/skills/architect/SKILL.md
100644 blob 1f5c95140597b8aa42fadf165e1aa0bca01639ff    3819	pstack/skills/blast-radius/SKILL.md
100644 blob 0e9e734ed6e940a7ac512befb73f03bb7e6a150c    2347	pstack/skills/poteto-mode/playbooks/bug-fix.md
100644 blob e7367ed4cc37c48caafcc1b20d1a66146e22976c     845	pstack/skills/poteto-mode/playbooks/opening-a-pr.md
100644 blob d4db06bb057f7b8a7df68d90896d9078a0656938    3243	pstack/skills/poteto-mode/playbooks/refactoring.md
100644 blob 5ee25b02e701ca3e304122248a412d2372ab097c     958	pstack/skills/principle-attack-the-premise/SKILL.md
100644 blob 95b2209ce7d15ddbca7c2bf6ef3626ffdc8d595e     911	pstack/skills/principle-boundary-discipline/SKILL.md
100644 blob 8f9b5a931b10839ad5ef71ce43d5411c2c7a1f6b    1127	pstack/skills/principle-build-the-lever/SKILL.md
100644 blob 4a96f77fe70e36cb030f9c5efa142f66877bf58a     558	pstack/skills/principle-encode-lessons-in-structure/SKILL.md
100644 blob 395a0839126bb231430a9c9da02ebab5422557d5     395	pstack/skills/principle-exhaust-the-design-space/SKILL.md
100644 blob 5ea51741302cf3af4cc0b90ec70815bd3208dbf2    1184	pstack/skills/principle-experience-first/SKILL.md
100644 blob 7ff00fcf8805872cfb500308ed2bdf5fdd5d6b8b    1200	pstack/skills/principle-explain-the-number/SKILL.md
100644 blob b5e41168eb5944f583cf1d225e39552a48473dfe    1060	pstack/skills/principle-fix-root-causes/SKILL.md
100644 blob 4571b23e34a5037d44c152d966e37650450c9724     807	pstack/skills/principle-foundational-thinking/SKILL.md
100644 blob 0a1d3cfcf4539fe048887174000fecbf2fa40e81     519	pstack/skills/principle-guard-the-context-window/SKILL.md
100644 blob 016c3c7c8dfffd995c1a02135a62248e6625879b     552	pstack/skills/principle-laziness-protocol/SKILL.md
100644 blob 7c61fe4b203bfae1de7db570af4c57fd0ba0a3d3    1052	pstack/skills/principle-make-operations-idempotent/SKILL.md
100644 blob 57ddd7b27d06ba4ee9e2d3811880476a18b88df6     637	pstack/skills/principle-migrate-callers-then-delete-legacy-apis/SKILL.md
100644 blob 19dd4876d6e92c04caa2729d37ac87ac126d20ed    1004	pstack/skills/principle-minimize-reader-load/SKILL.md
100644 blob 88ba012f47bd51b2db0758c657610d56f871e1ba    1035	pstack/skills/principle-model-the-domain/SKILL.md
100644 blob 4f59bdc69f79d536b30b0014a563ed3be05b8b62     910	pstack/skills/principle-never-block-on-the-human/SKILL.md
100644 blob c49be0bc74783f0dee013101365ae09b2abb48a2    1078	pstack/skills/principle-outcome-oriented-execution/SKILL.md
100644 blob 1c293b3c3ad0f7cb021858b17e7588d30a0a1acb     768	pstack/skills/principle-prove-it-works/SKILL.md
100644 blob 5ca5246cbb0fa08884ce17b0d22c117ae1ad67b8     758	pstack/skills/principle-redesign-from-first-principles/SKILL.md
100644 blob 6a4c3b876b694097a12003996588f557d2b55d0e     947	pstack/skills/principle-separate-before-serializing-shared-state/SKILL.md
100644 blob 3998185a29f287f6f30f0909c98ac4e2af5ddb97     883	pstack/skills/principle-sequence-verifiable-units/SKILL.md
100644 blob b8740ba6f06922d8e7ef3b23f9fb16e0fc4a876f     909	pstack/skills/principle-subtract-before-you-add/SKILL.md
100644 blob 094b9427aa64294afd64d83e9495a5ee303631e0    1408	pstack/skills/principle-test-behavior-not-implementation/SKILL.md
100644 blob 852aab0340246c0d0dfd59ea6be962ce40a31272    1036	pstack/skills/principle-type-system-discipline/SKILL.md
100644 blob ca6f24c963001d9d518db2936dfe3d12f29b4e94    3143	pstack/skills/tdd/SKILL.md
100644 blob 99397830ddc11c8d7118272a4a3b2e59c8803891     551	pstack/skills/why/SKILL.md
```

## Why each file is here

| Path | Read by |
|---|---|
| `LICENSE` | Required with every copy (MIT) |
| `skills/poteto-mode/playbooks/bug-fix.md` | Method bug-fix |
| `skills/tdd/SKILL.md` | Method bug-fix (named by bug-fix) |
| `skills/poteto-mode/playbooks/refactoring.md` | Method refactoring |
| `skills/poteto-mode/playbooks/opening-a-pr.md` | Run at the end of bug-fix and refactoring |
| `skills/architect/SKILL.md` | Named by bug-fix and refactoring |
| `skills/why/SKILL.md` | Named by bug-fix and blast-radius |
| `skills/principle-sequence-verifiable-units/SKILL.md` | Named by bug-fix and refactoring; indexed in cos/WORKER.md (Principles) |
| `skills/principle-model-the-domain/SKILL.md` | Named by refactoring; indexed in cos/WORKER.md (Principles) |
| `skills/principle-foundational-thinking/SKILL.md` | Named by refactoring; indexed in cos/WORKER.md (Principles) |
| `skills/principle-redesign-from-first-principles/SKILL.md` | Named by refactoring; indexed in cos/WORKER.md (Principles) |
| `skills/principle-subtract-before-you-add/SKILL.md` | Named by refactoring; indexed in cos/WORKER.md (Principles) |
| `skills/principle-laziness-protocol/SKILL.md` | Named by refactoring; indexed in cos/WORKER.md (Principles) |
| `skills/principle-migrate-callers-then-delete-legacy-apis/SKILL.md` | Named by refactoring; indexed in cos/WORKER.md (Principles) |
| `skills/principle-prove-it-works/SKILL.md` | Named by refactoring; indexed in cos/WORKER.md (Principles) |
| `skills/principle-minimize-reader-load/SKILL.md` | Named by refactoring; indexed in cos/WORKER.md (Principles) |
| `skills/principle-attack-the-premise/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-boundary-discipline/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-build-the-lever/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-encode-lessons-in-structure/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-exhaust-the-design-space/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-experience-first/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-explain-the-number/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-fix-root-causes/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-guard-the-context-window/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-make-operations-idempotent/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-never-block-on-the-human/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-outcome-oriented-execution/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-separate-before-serializing-shared-state/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-test-behavior-not-implementation/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/principle-type-system-discipline/SKILL.md` | Owner's choice to ship every principle; indexed in cos/WORKER.md (Principles) |
| `skills/blast-radius/SKILL.md` | The reviewer of a Method task |

## References that are not vendored

Surveyed by hand for r1 over the files a worker reads (every file above
except `LICENSE` and `blast-radius`). Each one has a row in
`cos/WORKER.md` under "Unavailable references": arena (architect),
interrogate (bug-fix), `how` (why), figure-it-out (refactoring), the Feature
playbook (refactoring), the Subagents section and delegation to subagents
(bug-fix, refactoring, principle-build-the-lever,
principle-guard-the-context-window), a model for a role (bug-fix,
refactoring), the control skill and Non-negotiables (bug-fix, refactoring),
`/loop` (bug-fix), asking the user (bug-fix,
principle-never-block-on-the-human), rebasing (refactoring, opening-a-pr), a
worktree off trunk, `/deslop`, the PR title and body, the PR tool and babysit
(opening-a-pr), benchmark-checklist (principle-explain-the-number),
typescript-best-practices (principle-type-system-discipline) and throwaway
prototypes (principle-exhaust-the-design-space, principle-experience-first).
Skill, principle and playbook names resolve to vendored paths by the rule in
`cos/WORKER.md` under "References". The reviewer does not read
`cos/WORKER.md`; the review brief settles the `how`, arena and unslop
references in `blast-radius`.

## Replacing this version

1. Bump only when no running task or experiment names the current version
   directory.
2. In a clone of the upstream repository outside this repository, compare
   `git rev-parse <new commit>:pstack` with the pstack tree above. If they are
   equal, upstream did not change.
3. Run `git ls-tree -r -l <new commit> -- <paths>` and compare each blob SHA
   with the manifest. Compare blob SHAs, not a compare API listing.
4. Copy each file with `git cat-file blob <new commit>:pstack/<path>`. Never
   copy from a working tree and never run an upstream script.
5. Survey the references of every changed file again and update
   `cos/WORKER.md` and the section above.
6. Rewrite `Commit:`, `Commit date:`, `Upstream version:`, `pstack tree:`,
   `Version directory:` and the manifest, and set `Adapter revision:` to r1.
   At the same Commit, any change to the manifest or to the files under
   `cos/` raises the revision by one instead: a version directory never
   changes content in place. Add the new version's content digest to
   `PSTACK_CONTENT` in the distribution test, which fails when the
   content of a pinned version changes.
7. In a later pull request, once no brief names the old version directory,
   add `Retired: <old version directory>` on its own line at column 0, right
   after `Version directory:`. Each retired version is its own `Retired:`
   line; no other line names retired versions. Until then the old directory
   stays deployed, and reverting the bump restores it.
