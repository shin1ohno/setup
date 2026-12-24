# frozen_string_literal: true
#
# Entry recipe for the pro-dev LXC (CT 104): personal SSH workspace
# continuation of bare-metal `pro` — re-applies the linux.rb role set so
# `ssh pro-dev` retains the same ergonomics (profile.d, fzf, mise, etc.)
# that the legacy host had.
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines, the parameters and the order. What
# each role installs is in roles/<name>/; the tailnet-routes and
# ipv6-defrtr-guard units are in roles/dev-workstation/default.rb.
#
# Bind-mounts (set up by Terraform):
#   - /mnt/data/workspace (rw, idmap)
#   - /mnt/Media (ro, optional)
#
# Networking: vmbr1, independent tailscaled (Magic DNS = pro-dev,
# tag:dev-host). Separate from pro-router LXC's tailscaled to give barrier
# isolation — pro-router upgrade failure does not kill personal SSH access.
#
# RAM 12 GiB / CPU 6 / rootfs 200 GiB.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-pro-dev.rb
#
# Phase 4 follow-up: ManagedProjects rsync, AWS profile, GPG keys are
# restored from /mnt/data/pve-migration-backup-* via host bind-mount.

include_recipe "../cookbooks/functions/default"

fleet_legacy_entry(
  machine: "pro-dev",
  roles: ["dev-workstation", "self-heal-loops", "memory-mirror-client", "cos-ledger-client"],
  params: {
    # journald cap (cookbooks/lxc-mask-unsupported-units): this CT wrote up to
    # 31.6 MB/day of journal before #365 masked it, so the 128M default would
    # keep about 4 days. 512M keeps about 16 days and is 0.6% of its free space.
    "lxc-base" => {
      journald_system_max_use: "512M",
      backup_sources: ["/home", "/mnt/data/workspace"],
      backup_fresh: ["/home"],
    },
  },
)
