---
paths:
  - "cookbooks/**"
  - "roles/**"
  - "pve/**"
  - "bin/**"
  - "config/**"
  - "*.rb"
  - "test-cookbook.rb"
  - ".github/workflows/**"
---

# Cookbook Conventions (setup)

Path-scoped part of the project CLAUDE.md.

## Development Patterns

**Adding New Tools:** a new cookbook must be included by a role (`bin/audit-cookbook-reachability` fails one that is not). Use conditional checks (`not_if`, `only_if`) to prevent redundant execution.

**Cookbook Best Practices:**

- Use `not_if "which [command]"` or `test -f [file]` for installation checks
- Always include user/group/mode for file operations
- **External URLs**: Verify external resources (GitHub releases, Homebrew packages, URLs) with `curl -sI` before commit. Dry-run does not fetch external resources — it is not evidence that a URL exists

**Custom helpers** (`include_cookbook`, `require_external_auth`, `compose_service`, `systemd_unit`, `deploy_with_ssm_env`, …) are defined in `cookbooks/functions/default.rb`; read the signature and the comment above each before writing a custom `execute`. `deploy_with_ssm_env` fits the single generate→copy→delete shape; cookbooks with cert-fetch / keystore / multi-gate flows keep their explicit form. **Node attributes** (`node[:setup]`, `node[:homebrew]`, `node[:profile]`, `node[:hw]`): resolved in `cookbooks/host-profile/default.rb`; read it for the keys and values.

**Conventions (audited/established by the 2026-06 refactor + the 2026-08 hurdle-removal campaign — see `docs/refactoring/`):**

- **node[:setup]/[:homebrew]/[:profile] are resolved ONCE** in `cookbooks/host-profile` (included first by `cookbooks/functions/default.rb`). Cookbooks READ these; never re-derive them with a local `node.reverse_merge!(setup: {...})` (that pattern was de-duplicated from 22 sites). Per-host identity comes from `node[:profile][:label]` (e.g. `air`), also host-profile-resolved. Cross-platform hardware facts (`node[:hw][:machine]`, `node[:hw][:ncpu]`) are host-profile-resolved too — never re-run `uname -m` / `nproc` in a cookbook.
- **Cookbooks are platform-pure** (`bin/lint-cookbooks` check 12 fails `node[:platform]` in cookbooks/). OS selection happens at the CALLER: a single-OS caller includes the per-OS recipe statically (`include_cookbook "elastic-agent::linux"`), a dual-OS role uses `include_platform_cookbook`, and a single-OS cookbook carries a `cookbooks/<name>/platform` marker ("darwin"|"linux") that makes a cross-OS include raise instead of silently no-opping. Value-only differences use `install_package` (package names), `platform_value(darwin:, linux:)` (paths/tokens/flags), or `node[:hw]` facts. Split shape: `darwin.rb` + `linux.rb` (no default.rb), shared fragments ≥2 resources or ≥5 lines go to a sub-recipe (`common.rb`) included via bare `include_recipe`.
- **Roles partition cookbooks, and roles name no host** (`bin/lint-cookbooks` checks 18 and 17; check 17's header lists what counts as a host name). Bundles are included with `include_role` and have no `role.json`; assignable roles (`roles/<name>/` with a `role.json`) are assigned to machines by the fleet inventory and never included. A bundle and an assignable role may share a cookbook (`s3-backup`). Role code takes a machine-specific value from a role parameter or a derived fact in `role.json`; a change that removes a leak listed in `config/host-leak-baseline.json` deletes its entry. A value that only contains such a name, like a model or package name with `pro` or `mini` in it, stays in `cookbooks/`, not in `roles/`.
- **Service logic lives in cookbooks**: `cookbooks/lxc-<name>/`, attached to machines through a role (`roles/<name>/role.json`), never inline in a `pve/` shim (reference: lxc-roon-mcp, lxc-weave, lxc-pro-router, lxc-consent).
- **Guardrails run in CI** (job `generators`, under the required check `syntax-check`): `bin/audit-cookbook-reachability` and `bin/lint-cookbooks`, whose header comment is the check list. Run both before committing a cookbook change.
- **AWS profile resolution — two tiers, never the ambient `default`**: fleet/LXC cookbooks pin an EXPLICIT `--profile` (the scoped `pve-bootstrap-ssm`, read from `cookbooks/ssh-keys/files/aws-config.json`) so the gate is deterministic on the **non-TTY** fleet (auto-discovery is TTY-only and never runs there). darwin/admin cookbooks either use a BARE gate + `require_external_auth` profile auto-discovery (`mcp`, `local-mcp` — operator needs no profile name) or an explicitly-named admin profile (`sh1admn`, for `ce:*`/admin-scope work like `aws-cost-monitor`; `elastic-agent` darwin branch). Nothing relies on the per-machine ambient `default`. `pve-bootstrap-ssm` is least-privilege (scoped SSM read on `/ssh-keys/* /monitoring/* /hydra/* /memory/*` + per-path KMS `EncryptionContext`) — **NEVER give an unattended fleet LXC admin (`sh1admn`) keys** (blast-radius containment; a compromised network-exposed LXC must not reach admin/billing). `lint-cookbooks` check #3 enforces gate==invocation profile per cookbook. Origin: 2026-06 AWS-profile design review (multi-lens; chose two-tier "Option E") + the cognee/memory/hydra fleet pin-vs-grant fix.

## Cross-repo Host Registry (Phase A round-table 2026-05-07)

Host registry の canonical source は **AWS SSM Parameter `/host-registry/devices`**。実体は `~/ManagedProjects/home-monitor/contracts/devices.json` (git-managed。件数は `jq '.devices | length'` で数える)、Terraform で SSM に push。setup cookbook と CI は SSM から fetch:

| Component | Role |
|---|---|
| `cookbooks/ssh-keys/files/aws-config.json` | Bootstrap minimal config (`aws_profile` + `aws_region` のみ、SSM 接続用) |
| `cookbooks/ssh-keys/default.rb` | `aws ssm get-parameter --name /host-registry/devices` で fetch、新ネスト型スキーマ (`d["ssh"]["ssm_prefix"]` 等) で参照 |
| `.github/workflows/ssm-validation.yml` `ssm-validation` job | GitHub OIDC role (`AWS_OIDC_ROLE_ARN` secret) で SSM fetch + jq sanity check |

3 cookbook (`auto-mitamae-orchestrator` / `auto-mitamae-target` / `lxc-monitoring`) は `aws-config.json` から `aws_profile` / `aws_region` のみ参照 (devices map に touch せず)。

新ホストの追加: `home-monitor/contracts/devices.json` に roles 付きの entry を追加して `terraform apply` し、setup で `bin/fleet-pin --version N` を実行して pin の PR を出す。新しい bare CT は PVE ホストで `bin/fleet-apply --bootstrap <key>`。setup の `pve/` recipe は追加しない。

廃案 (Phase A round-table で却下): submodule 経由配送 (cross-VCS auth + protocol.codecommit.allow=always 運用負担)、第 3 リポ抽出 (privilege aggregation anti-pattern)、モノレポ化 (IAM 信頼境界破壊)。詳細: `docs/adr/0001-0004-*.md`。アプリケーションだけのリポ (ai-memory、IAM・KMS・SSM 書き込みを持たない) はこの却下の対象外 (`docs/adr/0013-ai-memory-own-repo.md`)。
