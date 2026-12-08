## Kit: lang-python

Applies when a *.py file is in scope.

- **Side effects of a NEW CLI command** — run it once and `find <likely-paths> -newer /tmp/sentinel -type f` (or `strace`) before designing around its output/cache/state.
- **Codebase investigation = local clone**: read another repo's code from a local clone in `~/ManagedProjects/` (`git clone --filter=blob:none`, sparse-checkout OK) with Read/Grep/`git grep`; remote code-search MCPs (Sourcegraph) silently truncate and are not the primary probe. Pass the local path to sub-agents and codex prompts too. Detail: see `~/.claude/docs/agents-md-detail.md#codebase-investigation-local-clone`.

### Kit files

- Read ~/.claude/docs/coding.md before the first source edit.
