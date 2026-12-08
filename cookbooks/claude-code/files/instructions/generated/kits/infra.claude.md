## Kit: infra

Applies when the task names a host, CT/LXC, mitamae, converge, apply or the fleet, or edits recipes, roles or pve definitions.

## Fleet Status Verification — Functional Probe in the Agent Prompt

A fleet health-check prompt MUST name the per-service FUNCTIONAL probe (data flowing, components active); otherwise agents default to artifact checks (`systemctl is-active`, `docker ps`) that report a degraded service HEALTHY. Detail: see `~/.claude/docs/sub-agents-detail.md#fleet-status-verification`.

- **AWS/Terraform 作業は `~/.claude/docs/aws-iam.md` を先に読む**（terraform apply は main からのみ、SSM/KMS ゲートは実ホストで probe）
- **Verify functional state, not deployment artifacts**: e.g. a timer's next-elapse (`systemctl status <name>.timer` / `list-timers`), not `systemctl is-active`; `show --property=Trigger` is NOT a valid check. Detail: see `~/.claude/docs/agents-md-detail.md#verify-functional-state`.
- **Hotfix layering**: weigh change frequency vs resource recreation; fix at the right layer, not where it was edited on the server
**Existing-facility probe before asking or building**: before asking where keys/backups/credentials live, or writing a NEW backup/restore/keepalive/wrapper mechanism, run `rg -i '<keyword>' ~/ManagedProjects/setup/cookbooks/ ~/ManagedProjects/setup/bin/ ~/ManagedProjects/setup/docs/` — the owning cookbook names the location and its config knobs. To work around OS behavior, tune the config knob of the cookbook that already owns the feature rather than adding a runtime layer. Detail: see `~/.claude/docs/agents-md-detail.md#existing-facility-probe`.


### Kit files

- Pushed with this kit: setup:CLAUDE.md
- Pushed with this kit: setup:.claude/rules/infrastructure.md
- Read ~/ManagedProjects/setup/.claude/rules/shell.md before writing a shell script, a heredoc pipeline or a ! block.
- Detail when needed: ~/.claude/docs/pve-lxc-detail.md
- Detail when needed: ~/.claude/docs/docker-compose.md
- Detail when needed: ~/.claude/docs/cookbook-prs.md
- Detail when needed: ~/.claude/docs/aws-iam.md
