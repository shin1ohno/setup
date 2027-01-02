# frozen_string_literal: true

# Common base role for every PVE LXC entry recipe (pve/lxc-*.rb) and the
# bare-metal PVE host (pve/pve-host.rb). Bundles the two primitives that
# every host in the auto-mitamae fleet needs.
#
# - node-exporter: Prometheus scrape target on :9100. Scraped by the
#   monitoring LXC (CT 111, 192.168.1.76) — see
#   cookbooks/lxc-monitoring/files/prometheus.yml `node-*` jobs. Same
#   cookbook used uniformly across the fleet (LXC guests + PVE host).
# - auto-mitamae-target: receiver-side of the centralised auto-apply
#   system. Installs the forced-command authorized_keys entry that the
#   orchestrator on the monitoring LXC uses to SSH-push `mitamae local
#   <role>` runs. Replaces the deprecated Phase 1 per-host systemd timer.
# - lxc-mask-unsupported-units: masks Debian systemd units that LXC
#   guests structurally cannot run (mount, getty, networkd, sysctl,
#   tmpfiles, udev). journald, which an LXC CAN run, is restored by
#   default; privileged CTs stay masked, and a CT opts out with
#   node[:lxc_journald][:enabled] = false (see that cookbook). Nothing else
#   captures the CT's service output, so a masked CT sends it to
#   /dev/null. The cookbook self-guards via `systemd-detect-virt
#   --container` so it no-ops on the bare-metal PVE host.
# - apt-no-keep-downloads: stops /var/cache/apt/archives growing without
#   bound (0.9-3.1 GB per LXC when measured, ~23% of the disk on the 4 GB
#   CTs) and reclaims what is already there. Belongs to ALL hosts, not one:
#   a full root filesystem aborts the whole mitamae run at
#   `execute[update_package_index]`, before any cookbook's own resources
#   are reached — which is how CT 108 sat undeployed for five days (#913).
# - apt-upgrades: Debian security and point-release updates through
#   unattended-upgrades, restricted to Debian origins, with a recording
#   wrapper, a gate on the apt-daily units, textfile metrics and the owner's
#   kill-switch. Every machine starts in observe mode (lists refreshed,
#   nothing installed unattended); an entry sets node[:apt_upgrades] before
#   lxc_entry to differ (housekeeping auto as the canary, the PVE host observe
#   only, es-0/1/2 windows, homebridge blacklisted). See that cookbook.
#
# Add a primitive here only if it applies to ALL hosts in this role pool.
# Host-specific primitives (docker-engine, awscli, tailscale, ssh-keys)
# stay in pve/lxc-X.rb or pve/pve-host.rb.

# These primitives are Linux-only — their cookbooks were previously
# self-guarded with `return if node[:platform] == "darwin"`; the OS gate now
# lives here at the include site. lxc-core only runs on Linux LXCs + the
# bare-metal PVE host, so the guard is defensive (never darwin in practice).
unless node[:platform] == "darwin"
  include_cookbook "node-exporter"
  include_cookbook "auto-mitamae-target"
  include_cookbook "lxc-mask-unsupported-units"
  include_cookbook "resolv-options"
  include_cookbook "lan-vpc-route"
  include_cookbook "apt-no-keep-downloads"
  include_cookbook "apt-upgrades"
  # jq: the role split's phase 5 runner and bin/fleet-verify parse
  # fleet/pin.json with it on every LXC and the PVE host; 9 of the 18 CTs
  # lacked it on 2026-12-05. Some entries also list it in their bootstrap-deps
  # execute, which is fine: an installed package is a no-op here.
  # Refresh the apt lists first, only while jq is missing: on 8 of those 9
  # CTs the lists were so old that their candidate (1.7.1-6+deb13u3) was
  # gone from the mirror (404), so a bare install would fail the converge.
  # With jq present both resources are no-ops.
  execute "apt-get update for jq" do
    command "apt-get update -qq"
    not_if "dpkg -s jq >/dev/null 2>&1"
  end
  package "jq"
end

include_cookbook "timezone"

# A machine whose inventory entry names backup sources backs them up daily; its
# bucket and grant are declared by home-monitor (backups.tf).
include_cookbook "restic-backup" unless (node.dig(:restic_backup, :sources) || []).empty?
