## Kit: instr-authoring

Applies when the scope touches instruction layers, rules, CLAUDE.md or AGENTS.md.

## Rule placement

Before adding or moving a rule (CLAUDE.md / AGENTS.md / `rules/` / `docs/`): Read `~/.claude/rules/rule-placement.md` (target table; the generated files are edited through `~/ManagedProjects/setup/cookbooks/claude-code/files/instructions/{cos,dev,common,writing}.md` and `bin/build-instructions`).

Permission-boundary text stays in CLAUDE.md / `rules/` (classifier input), never in AGENTS.md or `docs/`. Rule text is classifier input — permission-boundary の文言は実行時設定。実測と改訂規律: docs/rule-placement-detail.md

- **Generated instruction files**: `CLAUDE.md`, `AGENTS.md`, `rules/*.md` and `docs/knowledge-persistence.md` in `~/ManagedProjects/setup/cookbooks/claude-code/files/` are generated from the layer files `instructions/{cos,dev,common,writing}.md` there. Edit the layer, run `bin/build-instructions`, commit layers and outputs together (CI runs `--check`); never hand-edit the generated files in the repo. Deployed copies (`~/.claude/CLAUDE.md`, `~/.agents/AGENTS.md`, `~/.claude/rules/`): **`diff` against the repo copy BEFORE touching them**; prefer edit source, build, apply. Detail: see `~/.claude/docs/claude-md-detail.md#dual-managed-files`.

## Detail playbooks (load on demand — Read when the task matches)

`docs/` files, not auto-loaded — `Read` when the task matches. Claude Code-only playbooks are indexed in `~/.claude/CLAUDE.md`.

| Topic | File |
|---|---|
| AWS / IAM / SSM / KMS / Terraform — drift, apply branch gate, host probe | `~/.claude/docs/aws-iam.md` |
| mitamae/Ruby・shell・infra ops rules (outside the setup project) | `~/ManagedProjects/setup/.claude/rules/{ruby,shell,infrastructure}.md` |
| Rust commit gate, Cargo.lock, crates.io tokens, cross-platform builds | `~/.claude/docs/rust.md` |
| Docker Compose ops — branch-dep check, `--force-recreate`, UDP host-net, up -d exit-1 | `~/.claude/docs/docker-compose.md` |
| Pre-PR cookbook checklist (IP literal / healthcheck / bind-mount UID / UDP) | `~/.claude/docs/cookbook-prs.md` |
| Homebrew→mise / direct-download migration checks | `~/.claude/docs/mise-migration.md` |
| iOS build (XcodeGen + Rust UniFFI) prereqs, keychain, deploy probe | `~/.claude/docs/ios-build.md` |
| Kibana Lens / saved-object NDJSON gotchas | `~/.claude/docs/kibana-lens.md` |
| Tailscale routing conflicts (`accept-routes`, DHCP option 121) | `~/.claude/docs/tailscale.md` |
| Frontend (Next.js / Vite) dev-server / HMR gotchas | `~/.claude/docs/frontend-dev.md` |
| Data-collection escalation, retry ladder, backing secondary summaries / URLs | `~/.claude/docs/data-collection.md` |
| Weave protocol publish → feedback contract | `~/.claude/docs/weave-protocol.md` |
| Elasticsearch `dense_vector` / kNN / mappings gotchas | `~/.claude/docs/elasticsearch.md` |
| Adding an OAuth-protected MCP service to mcp.ohno.be | `~/.claude/docs/mcp-deployment.md` |
| Neovim (AstroNvim) Lazy sync / lockfile gotchas | `~/.claude/docs/neovim.md` |
| release-plz failure-mode checklist | `~/.claude/docs/release-plz.md` |
| FFI boundary (UniFFI / JNI / WASM) encoding audit | `~/.claude/docs/ffi-audit.md` |
| PVE LXC gotchas — bind-mount UID, `pct exec` non-TTY, Docker-in-LXC | `~/.claude/docs/pve-lxc-detail.md` |
| fractal node trees + plasma-wiki — config home, cost caps, `--scope`, wiki lint, waves | `~/.claude/docs/fractal-nodes.md` |
| GPG subkey distribution to headless hosts via a secret store | `~/.claude/docs/gpg-key-distribution.md` |
| Codex shared-skill probes — description truncation, `[skills] max_context_tokens` | `~/.claude/docs/codex-skills-probe.md` |
| Source comments, error boundaries, retry backoff (any language) | `~/.claude/docs/coding.md` |
| GitHub Actions — SHA pinning, permissions, credentials, zizmor/actionlint, Dependabot | `~/.claude/docs/github-actions.md` |
| Writing or reviewing a README | `~/.claude/docs/readme.md` |

### Kit files

- Read ~/.claude/rules/rule-placement.md before the first edit of an instruction file.
- Detail when needed: ~/.claude/docs/claude-md-detail.md
