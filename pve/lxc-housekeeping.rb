# frozen_string_literal: true
#
# Entry recipe for the housekeeping LXC (CT 103): personal sync isolation —
# s3-backup (sensitive files → S3 GPG-encrypted) + obsidian_file_sync
# (rclone → iCloud, every 15 min). Isolated from the MCP service stack so
# backup failures or rclone issues don't impact the OAuth chain.
#
# Bind-mount (set up by Terraform):
#   - /mnt/data/obsidian-vault (rw, optional — vault 実体が sdc にあるため)
#
# Also holds mac-block-tracker (moved from pro-dev with pin version 6), the
# only machine allowed to rewrite rtx-hnd's MAC block filters.
#
# RAM 512 MiB / CPU 1. s3-backup and obsidian-sync run as user (systemd --user
# timers); mac-block-tracker is a system timer.
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines, the parameters and the order. What
# each role installs is in roles/<name>/.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-housekeeping.rb

include_recipe "../cookbooks/functions/default"

fleet_legacy_entry(
  machine: "housekeeping",
  roles: ["s3-backup", "obsidian-sync", "mac-block-tracker"],
  params: {
    # The unattended-upgrades canary (cookbooks/apt-upgrades, owner decision Q9 a):
    # auto here while every other machine is observe. Its first run is started by
    # the owner after the live wiring checks; until then the owner's kill-switch
    # (/etc/apt/apt.conf.d/99zz-apt-upgrades-disabled) holds it.
    "lxc-base" => { apt_upgrades_mode: "auto" },
  },
)
