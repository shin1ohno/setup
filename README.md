#  setup

## Quick start (new machine)

Pick the column that matches the target. Each step assumes you start in the repo root after `git clone`.

| Step | macOS | Bare-metal Linux | PVE host |
|---|---|---|---|
| 0. Prereq | `softwareupdate --install-rosetta` (Apple Silicon)<br>install git via xcode-select | — | fresh PVE 9.x install |
| 1. Fetch mitamae | `./bin/setup` | `./bin/setup` | `./bin/setup` |
| 2. Apply | `./bin/mitamae local darwin.rb` | `./bin/mitamae local linux.rb` | `./bin/mitamae local pve/pve-host.rb` |
| 3. First-run pauses | AWS CLI auth + sudo password (see [Interactive bootstrap](#interactive-bootstrap-first-time-machine)) | same | AWS CLI auth |
| 4. Manual extras | install AppStore apps (Twingate etc.) | — | — |

**Prereq for any host**: the device's public key must already be registered to GitHub via `home-monitor/` Terraform (`github_user_ssh_key.device[*]`) — `ssh-keys` cookbook fetches the matching private key from SSM during step 2.

**LXC fleet** (dev workstation + service LXCs): provision each CT via `home-monitor/` Terraform, seed the machine's own `fleet/<key>` principal with `./bin/bootstrap-lxc-creds --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/<key> --check-reads <file> <CT>` (the pair comes from `/home-monitor/iam/fleet/<key>/*`, read with `sh1admn`), then let auto-mitamae converge it; `./bin/apply-pve-lxcs <label>` on the PVE host is the `pct exec` recovery path. Per-LXC details in the table below.

### Preflight / fresh machine

Run `./bin/doctor` before step 2. It is read-only — it changes nothing, locally or remotely — and reports every external prerequisite the apply cannot supply for itself (aws CLI, credentials and per-prefix SSM grants; host registration in the FLEET table; gh auth; GPG signing capability; tailscale; headless claude tokens; egress and LAN DNS), each with the exact command that fixes it. `FAIL` means the apply will not converge (exit 1); `WARN` means it converges but something is degraded. The host type is inferred; override it with `--type darwin|lxc|pve-host|bare-linux`.

**Use `bin/converge <entry.rb>` on a fresh machine.** It runs `bin/setup`, applies `bootstrap.rb` (the prerequisite tools the auth gates test for at compile time — today `aws`), runs `bin/doctor`, and only then applies the entry recipe in a fresh mitamae process, so every SSM-gated cookbook sees its tool and evaluates for real. Exit 3 means INCOMPLETE: a required gate was still skipped (or doctor FAILed) — the message names the fix. Optional features you decline at a prompt are listed as skipped and do not make the run incomplete. Background: `require_external_auth` probes `aws` while the recipe compiles, before the resource that installs it converges, which is why a bare `./bin/mitamae local <entry>.rb` on a fresh machine used to need a second run (ADR 0012).

## Entry recipe by host type

Pick the entry recipe that matches the target host. Running the wrong
one is now a hard failure for `linux.rb` — it refuses to apply inside
any container — so the right one matters.

| Host type | Example | Entry recipe | What it installs |
|---|---|---|---|
| Physical Linux workstation | `pro` (Mac Pro 5,1) | `linux.rb` | Standard roles + physical-hardware cookbooks (arp-flux, bluez, zeroconf, broadcom-wifi, edge-agent) + elastic-agent. MCP servers and Roon are NOT here — they live in their own LXCs |
| Proxmox VE host | the PVE host that hosts the LXCs | `pve/pve-host.rb` | Minimal hypervisor stack: `pve-host` (bridges + arp-flux), `ssh-keys`, `lxc-core` (node-exporter + auto-mitamae-target), elastic-agent |
| Developer workstation LXC | `pro-dev` (CT 104), future `*-dev` | `pve/lxc-pro-dev.rb` (delegates to `lxc-dev-workstation` cookbook) | Standard roles minus hardware cookbooks. New dev LXCs follow the same shape — set `node[:lxc_dev][:hostname]` / `:tailscale_ssm_key` and include the cookbook |
| Service LXC | `lxc-hydra`, `lxc-memory`, `lxc-monitoring`, `lxc-roon`, `lxc-roon-mcp`, `lxc-weave`, `lxc-samba`, `lxc-housekeeping`, `lxc-consent`, `lxc-pro-router`, `lxc-es-0`/`lxc-es-1`/`lxc-es-2` (Elasticsearch cluster), `lxc-kibana`, `lxc-apm-server` | matching `pve/lxc-<service>.rb` | Service-specific (existing). Converged by auto-mitamae; `bin/apply-pve-lxcs <label>` is the recovery path |
| macOS | `work-pro`, `ohnos-macbook` | `darwin.rb` | macOS dev environment + mac-settings, mac-apps, macism, herdr-app, altserver, gpg-backup, edge-agent, elastic-agent, macos-hub |

Override the `linux.rb` container guard with `MITAMAE_FORCE_BARE_METAL=1`
only if `systemd-detect-virt -c` misclassifies a genuine bare-metal host.

## Interactive bootstrap (first-time machine)

The cookbook expects an interactive TTY on first run. It pauses for AWS auth and any sudo prompts; otherwise everything is wired up by ordering (the `ssh-keys` cookbook places the device's private key, registers a `Host github.com` stanza, and downstream cookbooks that need GitHub access depend on it).

**Prerequisite (one-time, before running on this machine):**

The new device's public key must already be registered to https://github.com/shin1ohno via home-monitor's Terraform (`github_user_ssh_key.device[*]`). Run `terraform apply` in `home-monitor/` if you've added a new device to `local.ssh_devices`.

**Pause points during the run:**

- **AWS CLI auth** (gates `ssh-keys` and the SSM-fetching cookbooks: `mcp`, `codex-cli`, `edge-agent`, `elastic-agent`. `hydra` / `ai-memory` / `roon-mcp` have migrated to their own LXCs and gate auth there)
  ```
  aws configure                              # default profile
  # OR
  aws configure --profile <name>
  export AWS_PROFILE=<name>                  # for the running shell
  ```
  Run in another terminal, then return and press Enter to resume.

  The `mcp` cookbook's gate and its SSM-fetching steps (Claude Desktop config generator, Claude Code register) all run as the setup user through `cookbooks/mcp/files/as_user_aws_env.sh`, which passes `AWS_PROFILE`, `AWS_REGION`, `AWS_CONFIG_FILE` and `AWS_SHARED_CREDENTIALS_FILE` on to `sudo -H -u` explicitly (mitamae's own `sudo` wrap would drop them). A named profile therefore works for the whole `mcp` run, and the gate may ask for your sudo password once, before the AWS prompt. Credentials exported only as `AWS_ACCESS_KEY_ID` / `AWS_SECRET_ACCESS_KEY` / `AWS_SESSION_TOKEN` are deliberately not forwarded (the secret would land in a command line and in mitamae's log): the gate fails at this pause point, so use a profile (`aws configure --profile <name>` or `aws sso login --profile <name>`, then `export AWS_PROFILE=<name>`).

- **sudo password** (e.g. `pm2 startup launchd`, `mac-apps fdautil`, `zsh chsh`)
  - Just type your password when prompted.

After the first successful bootstrap, every subsequent run goes straight through (the auth checks pass immediately).
