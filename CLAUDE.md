# CLAUDE.md

Guidance for Claude Code (claude.ai/code) in this repository: **mitamae-based** (Ruby) setup automation for macOS and Linux hosts.

## Scope

This repository configures:

- Bare-metal Linux workstation (`pro`): `linux.rb`, which refuses to run inside a container.
- Proxmox VE host: `pve/pve-host.rb`.
- Each LXC, developer workstation or service: a machine entry in the fleet inventory with the roles it holds (`bin/fleet-plan table`). auto-mitamae converges it with `converge.rb`; `bin/fleet-apply <key>` on the PVE host is the pct-exec recovery path.
- macOS (`work-pro`, `ohnos-macbook`): `darwin.rb`.

Which machine holds which role is decided in home-monitor `contracts/devices.json`; setup defines the roles (`roles/<name>/role.json`) and how each is converged, and `fleet/pin.json` picks the inventory version in force. The `pve/` entry recipes remain as shims for `bin/fleet-apply --legacy` until the role split's phase 6 deletes them.

`linux.rb` is bare-metal-only: MCP servers (ai-memory, hydra, hydra-consent), Roon Server / MCP and the Elastic stack (`docs/adr/0005-rtx-logs-loki-to-elasticsearch.md`) run in dedicated LXCs, NOT on bare-metal pro.

Not configured here: AWS-managed EC2 (Amazon Linux 2023, `nrt-subnet-router`) — `~/ManagedProjects/home-monitor/scripts/tailscale-setup/`; physical network devices (YAMAHA RTX) — `~/ManagedProjects/home-monitor/`.

**Decision rule** for new fixes: a root cause that reproduces across multiple Linux / macOS hosts (even if found on one) is fixed here. The inverse (OS-specific Ubuntu fixes in a cookbook that also runs on AL2023) is the Cross-OS Scope Gate in `~/ManagedProjects/setup/.claude/rules/infrastructure-cookbook.md`.

### Roles

`ls roles/` lists them. `roles/catalog.json` is the list of assignable roles (each has `roles/<name>/role.json`); a role without `role.json` is a bundle that recipes include with `include_role`.

### Key Commands

```bash
./bin/setup                               # download mitamae (macOS and Linux)
./bin/mitamae local darwin.rb             # full macOS setup (linux.rb on bare-metal Linux)
./bin/mitamae local darwin.rb --dry-run   # dry run
./bin/fleet-apply <key>                   # recovery: converge a machine via pct exec, from the PVE host
./bin/bootstrap-lxc-creds ...             # seed a machine's own fleet/<key> principal; usage in the script header
```

Auto-mitamae: `cookbooks/auto-mitamae-target` installs the forced-command `mitamae-runner` on each LXC; `cookbooks/auto-mitamae-orchestrator` drives periodic fleet apply from cron on monitoring (CT 111) — drift-checker every 2 min, orchestrator every 5 min, watchdog every 3 min.

## Claude Code Hooks

- Hook scripts in `cookbooks/claude-code/files/hooks/` must be written in Ruby

## Work-side placeholders

`work-org`, `work-repo` and `work-overlay` in this repo stand for the owner's employer GitHub org, its private repo and its private cookbook overlay. The real names and values live only in host-local files outside git: `~/.claude/rules/work-overlay.local.md` (legend, auto-loaded), `~/.claude/loop-repos.local.json` (loop repos, read by `warn-loop-repo-shared-tree.rb`) and, on CT 119, the `memory-v2-proxy.service.d/allowed-subs.conf` drop-in (extra `ALLOWED_SUBS`). Never write the real names into this repo, its commits, PRs or issues.

## Important Notes

- Test cookbook changes with `--dry-run` first. `.claude/hooks/guard-mitamae-dry-run.rb` blocks **`sudo mitamae`** without `--dry-run`; bare `./bin/mitamae local <recipe>.rb` is allowed (cookbooks elevate per resource via `execute "sudo ..."`, prompting each time) — add `--dry-run` whenever the apply must NOT actually run. `remind-cookbook-dry-run.rb` reminds after cookbook edits.
- **sudo context by host type**: resources use `execute "sudo install …"` and mitamae runs without sudo (`.claude/rules/ruby.md`); for the OUTER invocation, infer from the recipe path and never prepend `sudo` "to be safe":
  - Bare-metal Linux + macOS (`pro`, `work-pro`, `ohnos-macbook`): `./bin/mitamae local <platform>.rb` as the regular user — `sudo` sets `$HOME` to `/root` and breaks rbenv/mise/pyenv path resolution.
  - Service LXCs: run inside the CT, already root — no `sudo`. The PVE host runs as root anyway.
  - Origin 2026-05-09: `sudo ./bin/mitamae local pve/lxc-pro-dev.rb` broke rbenv path resolution.
- `run_command("command", error: false)` for status-code checks; profile scripts load from `~/.setup_shin1ohno/profile.d/` by priority.

## Project rules — what loads when

- Always loaded: `.claude/rules/shell.md` (Bash usage in this repo) and `.claude/rules/infrastructure.md` (ops rules: managed-file ownership, incident first response, blocked commands, the auto-mode classifier boundary, systemd timer verification).
- Loaded when you Read/Edit a file that matches the rule's own `paths:` frontmatter (the frontmatter is the scope, and ruby.md's differs from the other two): `.claude/rules/ruby.md` (mitamae / mruby), `.claude/rules/infrastructure-cookbook.md` (blast radius, merge semantics, cross-OS gate, canary, …) and `.claude/rules/cookbook-conventions.md` (helpers, conventions, guardrails, host registry).
- Planning a cookbook change before opening any file: Read those three first — the plan needs them (IP literals, auth-gate profile, platform purity).
