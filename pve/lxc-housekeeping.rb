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
# RAM 512 MiB / CPU 1. Runs as user (systemd --user timers).
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-housekeeping.rb

include_recipe "../cookbooks/functions/default"

include_cookbook "s3-backup"
include_cookbook "obsidian_file_sync"

# journald canary (cookbooks/lxc-mask-unsupported-units): this CT is the first
# to get its journald back. Chosen because it serves no client (a logging
# fault cannot reach another host), its elastic-agent journald input has no
# saved cursor and the CT has no pre-mask journal (so ES shows only new
# entries), its root obsidian-sync user timer starts a fresh process every
# 15 min (logs reach the journal with no service restart), and its 4 GB root
# fs with 2.2 GB free is the tightest disk class the cap must fit.
node.reverse_merge!(lxc_journald: { enabled: true })

lxc_entry(tags: ["lxc", "housekeeping"])
