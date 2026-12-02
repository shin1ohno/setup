# frozen_string_literal: true
#
# Entry recipe for the pro-dev LXC (CT 104): personal SSH workspace
# continuation of bare-metal `pro` — re-applies the linux.rb role set so
# `ssh pro-dev` retains the same ergonomics (profile.d, fzf, mise, etc.)
# that the legacy host had.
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

# pro-dev specifics. Pin tailscale identity to /tailscale/pro-dev-auth-key.
# codex_cli.remote_control: keep Codex remote control (ChatGPT app access to
# ~/.codex) running through systemd user units -- pro-dev only; see
# cookbooks/codex-cli/README.md. Set here, before lxc-dev-workstation pulls in
# roles/llm, because codex-cli reads it at compile time.
node.reverse_merge!(
  lxc_dev: {
    hostname: "pro-dev",
    tailscale_tag: "tag:dev-host",
    tailscale_ssm_key: "/tailscale/pro-dev-auth-key",
  },
  codex_cli: { remote_control: true },
  herdr_core: { manage_history: true },
  # journald cap (cookbooks/lxc-mask-unsupported-units): this CT wrote up to
  # 31.6 MB/day of journal before #365 masked it, so the 128M default would
  # keep about 4 days. 512M keeps about 16 days and is 0.6% of its free space.
  lxc_journald: { system_max_use: "512M" },
)

include_cookbook "lxc-dev-workstation"

# Drop conflicting LAN supernet from tailscale0 table 52 so inbound LAN
# ssh to 192.168.1.64 actually returns over eth0.
#
# Why this is needed: pro-dev runs `tailscale up --accept-routes` (configured
# by lxc-dev-workstation) so it can reach the AWS VPC at 10.33.128.0/18.
# `--accept-routes=true` ALSO installs every peer-advertised route into
# table 52, which `ip rule 5270: from all lookup 52` consults BEFORE
# the main table. pro-router (CT 102) advertises 192.168.1.0/24 — pro-dev's
# own LAN — so pro-dev → LAN replies route via tailscale0 instead of eth0,
# and inbound LAN ssh times out (Air → 192.168.1.64 SYN arrives, SYN-ACK
# leaves on the wrong interface, observed empirically 2026-05-07).
#
# Same shape as pro-router's tailnet-routes script (which deletes
# 192.168.0.0/16 from hnd-subnet-router) — pro-dev is a pure acceptor and
# does NOT need the ip_forward sysctl, SNAT, or `tailscale set` re-apply
# that pro-router has.
#
# Self-healing: a sibling `.timer` unit fires every 60s
# (OnBootSec=30s + OnActiveSec=30s + OnUnitInactiveSec=60s) so any future
# re-injection by tailscaled — peer route resync, daemon restart,
# magic-DNS bounce — is cleared within ≤60s without human intervention.
# Three trigger directives are needed:
#   - OnBootSec=30s: first fire 30s after boot
#   - OnActiveSec=30s: first fire 30s after timer (re)start, needed
#     because OnBootSec only counts boots — `systemctl restart timer`
#     after a cookbook update would have no reference point otherwise
#   - OnUnitInactiveSec=60s: recurring fire 60s after each service
#     completion. NOT OnUnitActiveSec — `Type=oneshot` without
#     `RemainAfterExit=true` spends ~0ms in the active state, so
#     OnUnitActiveSec produces no future trigger (`Trigger: n/a`).
# OnUnitInactiveSec measures from the moment the service finished, which
# matches the oneshot lifecycle. The script is idempotent
# (`ip route del 2>/dev/null || true`) so the recurring fire is a no-op
# whenever the route is already absent. The .service is NOT
# `enable --now`'d directly; the timer drives it.

# Defensive parent-dir guard per ~/ManagedProjects/setup/.claude/rules/ruby.md "Defensive
# `directory` resource for `node[:setup][:root]` and its subdirs".
directory node[:setup][:root] do
  mode "755"
end

file "#{node[:setup][:root]}/lxc-pro-dev-tailnet-routes.sh" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  content <<~SH
    #!/bin/bash
    # Managed by setup/pve/lxc-pro-dev.rb. Do not edit by hand.
    #
    # Tailscale's `--accept-routes=true` installs peer-advertised routes
    # into both the main routing table and table 52 (selected by
    # `ip rule 5270: from all lookup 52`). pro-router advertises
    # 192.168.1.0/24 (its own / pro-dev's LAN subnet) — and table 52 is
    # consulted BEFORE main, so any reply from pro-dev to a LAN host (Air,
    # other 192.168.1.x clients) gets routed via tailscale0 instead of
    # eth0, breaking inbound LAN ssh entirely.
    #
    # Fix: drop 192.168.1.0/24 from BOTH tables. Keep 10.33.128.0/18
    # (AWS VPC) and 100.64.0.0/10 (CGNAT) which are legitimate
    # tailscale-only routes.
    set -euo pipefail
    /usr/sbin/ip route del 192.168.1.0/24 dev tailscale0 2>/dev/null || true
    /usr/sbin/ip route del 192.168.1.0/24 dev tailscale0 table 52 2>/dev/null || true
  SH
end

execute "install pro-dev tailnet-routes script" do
  command "sudo install -m 755 -o root -g root #{node[:setup][:root]}/lxc-pro-dev-tailnet-routes.sh /usr/local/sbin/lxc-pro-dev-tailnet-routes.sh"
  not_if "diff -q #{node[:setup][:root]}/lxc-pro-dev-tailnet-routes.sh /usr/local/sbin/lxc-pro-dev-tailnet-routes.sh 2>/dev/null"
end

file "#{node[:setup][:root]}/lxc-pro-dev-tailnet-routes.service" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  content <<~UNIT
    [Unit]
    Description=Drop conflicting LAN supernet (192.168.1.0/24) from tailscale0 (pro-dev)
    After=tailscaled.service network-online.target
    Wants=tailscaled.service network-online.target

    [Service]
    Type=oneshot
    ExecStart=/usr/local/sbin/lxc-pro-dev-tailnet-routes.sh

    [Install]
    WantedBy=multi-user.target
  UNIT
end

execute "install pro-dev tailnet-routes systemd unit" do
  command "sudo install -m 644 -o root -g root #{node[:setup][:root]}/lxc-pro-dev-tailnet-routes.service /etc/systemd/system/lxc-pro-dev-tailnet-routes.service"
  not_if "diff -q #{node[:setup][:root]}/lxc-pro-dev-tailnet-routes.service /etc/systemd/system/lxc-pro-dev-tailnet-routes.service 2>/dev/null"
  notifies :run, "execute[reload + enable pro-dev tailnet-routes timer]"
end

file "#{node[:setup][:root]}/lxc-pro-dev-tailnet-routes.timer" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  content <<~UNIT
    [Unit]
    Description=Periodically drop conflicting LAN supernet from tailscale0 (pro-dev)

    [Timer]
    OnBootSec=30s
    OnActiveSec=30s
    OnUnitInactiveSec=60s
    Unit=lxc-pro-dev-tailnet-routes.service

    [Install]
    WantedBy=timers.target
  UNIT
end

execute "install pro-dev tailnet-routes systemd timer" do
  command "sudo install -m 644 -o root -g root #{node[:setup][:root]}/lxc-pro-dev-tailnet-routes.timer /etc/systemd/system/lxc-pro-dev-tailnet-routes.timer"
  not_if "diff -q #{node[:setup][:root]}/lxc-pro-dev-tailnet-routes.timer /etc/systemd/system/lxc-pro-dev-tailnet-routes.timer 2>/dev/null"
  notifies :run, "execute[reload + enable pro-dev tailnet-routes timer]"
end

execute "reload + enable pro-dev tailnet-routes timer" do
  # daemon-reload picks up the new .timer / .service body. `enable` is
  # idempotent. `restart timer` is required because `enable --now` on an
  # already-active timer is a no-op — without restart, the running timer
  # keeps the old in-memory config after a cookbook update. `start
  # service` immediately afterwards seeds OnUnitInactiveSec's reference
  # point (the bound service must have a "last deactivation" timestamp
  # for the timer to compute its next fire).
  command "sudo systemctl daemon-reload && " \
          "sudo systemctl enable lxc-pro-dev-tailnet-routes.timer && " \
          "sudo systemctl restart lxc-pro-dev-tailnet-routes.timer && " \
          "sudo systemctl start lxc-pro-dev-tailnet-routes.service"
  action :nothing
end

# Keep the RA-learned IPv6 default route only while eth0 has a global address.
#
# Why this is needed: the RTX advertises both the ULA fd97:b085:767d::/64 and
# the delegated prefix (home-monitor rtx-hnd.tf), and its RA also installs a
# default route here. When the delegated prefix goes missing (observed
# 2026-12-02: ULA only, while pro-dev held 240f:146:70c8:2::/64 in August), the
# default route stays, every internet-bound IPv6 connect leaves with a ULA
# source, nothing upstream routes it, and the SYN sits unanswered for the
# kernel SYN timeout (~127 s). glibc/curl hide this with Happy Eyeballs, but
# Zig 0.16's std http client (static, own resolver, connect race that runs
# inline when its thread pool is busy) stalls on it, so `zig build --fetch`
# of ghostty's deps from deps.files.ghostty.org hangs for minutes and can end
# in TlsInitializationFailed. A source-scoped rule (`from fc00::/7`) does NOT
# help: the route lookup happens before source address selection.
#
# Fix: while eth0 has no 2000::/3 address, set accept_ra_defrtr=0 and drop the
# RA default route, so v6 connects fail at once and IPv4 wins. accept_ra_defrtr
# only gates the default route; SLAAC addresses still arrive, so when the
# delegated prefix comes back the guard sets it to 1 and the next RA
# re-installs the route. Proved both ways in a rootless netns (slirp4netns
# ULA + RA default route): chief-of-staff task d71d6a43afee41e7 logs/16.
#
# A /etc/sysctl.d drop-in would not do: systemd-sysctl is masked in this
# unprivileged CT (see cookbooks/lxc-pro-router), and an unconditional 0 would
# keep IPv6 off the internet after the prefix returns. Same timer shape as
# tailnet-routes above (OnBootSec + OnActiveSec + OnUnitInactiveSec).

file "#{node[:setup][:root]}/lxc-pro-dev-ipv6-defrtr-guard.sh" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  content <<~SH
    #!/bin/bash
    # Managed by setup/pve/lxc-pro-dev.rb. Do not edit by hand.
    #
    # Keep an RA-learned IPv6 default route only while the interface holds a
    # global (2000::/3) address to source internet traffic from.
    #
    # With only a ULA, a default route sends every internet-bound v6 connect out
    # with a ULA source; nothing upstream routes it, so the SYN is dropped and the
    # connect blocks for the kernel SYN timeout (about 127 s). Clients without
    # Happy Eyeballs (Zig 0.16's std http client) stall on it.
    #
    # accept_ra_defrtr only controls the default route: SLAAC addresses still
    # arrive while it is 0, so once a global prefix comes back this script sees it
    # and turns the default route back on (the next RA re-installs it).
    #
    # usage: lxc-pro-dev-ipv6-defrtr-guard.sh [iface]   (default eth0)
    set -euo pipefail
    export PATH=/usr/sbin:/usr/bin:/sbin:/bin
    iface="${1:-eth0}"
    conf="/proc/sys/net/ipv6/conf/${iface}/accept_ra_defrtr"
    [ -w "$conf" ] || { echo "ipv6-defrtr-guard: $conf not writable" >&2; exit 1; }

    # Capture first: `ip ... | grep -q` under pipefail reads as "no match" when
    # grep exits early and ip dies of SIGPIPE.
    addrs="$(ip -6 addr show dev "$iface" scope global)"
    if grep -Eq 'inet6 [23][0-9a-f]{0,3}:' <<<"$addrs"; then
      want=1
    else
      want=0
    fi

    cur="$(cat "$conf")"
    if [ "$cur" != "$want" ]; then
      echo "$want" > "$conf"
      echo "ipv6-defrtr-guard: ${iface} accept_ra_defrtr ${cur} -> ${want}"
    fi

    if [ "$want" = 0 ]; then
      while [ -n "$(ip -6 route show default dev "$iface" proto ra)" ]; do
        ip -6 route del default dev "$iface" proto ra
        echo "ipv6-defrtr-guard: dropped RA default route on ${iface} (no global address)"
      done
    fi
  SH
end

execute "install pro-dev ipv6-defrtr-guard script" do
  command "sudo install -m 755 -o root -g root #{node[:setup][:root]}/lxc-pro-dev-ipv6-defrtr-guard.sh /usr/local/sbin/lxc-pro-dev-ipv6-defrtr-guard.sh"
  not_if "diff -q #{node[:setup][:root]}/lxc-pro-dev-ipv6-defrtr-guard.sh /usr/local/sbin/lxc-pro-dev-ipv6-defrtr-guard.sh 2>/dev/null"
end

file "#{node[:setup][:root]}/lxc-pro-dev-ipv6-defrtr-guard.service" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  content <<~UNIT
    [Unit]
    Description=Drop the RA IPv6 default route while eth0 has no global address (pro-dev)
    After=network-online.target
    Wants=network-online.target

    [Service]
    Type=oneshot
    ExecStart=/usr/local/sbin/lxc-pro-dev-ipv6-defrtr-guard.sh eth0

    [Install]
    WantedBy=multi-user.target
  UNIT
end

execute "install pro-dev ipv6-defrtr-guard systemd unit" do
  command "sudo install -m 644 -o root -g root #{node[:setup][:root]}/lxc-pro-dev-ipv6-defrtr-guard.service /etc/systemd/system/lxc-pro-dev-ipv6-defrtr-guard.service"
  not_if "diff -q #{node[:setup][:root]}/lxc-pro-dev-ipv6-defrtr-guard.service /etc/systemd/system/lxc-pro-dev-ipv6-defrtr-guard.service 2>/dev/null"
  notifies :run, "execute[reload + enable pro-dev ipv6-defrtr-guard timer]"
end

file "#{node[:setup][:root]}/lxc-pro-dev-ipv6-defrtr-guard.timer" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  content <<~UNIT
    [Unit]
    Description=Periodically re-check the IPv6 default route guard on eth0 (pro-dev)

    [Timer]
    OnBootSec=30s
    OnActiveSec=30s
    OnUnitInactiveSec=60s
    Unit=lxc-pro-dev-ipv6-defrtr-guard.service

    [Install]
    WantedBy=timers.target
  UNIT
end

execute "install pro-dev ipv6-defrtr-guard systemd timer" do
  command "sudo install -m 644 -o root -g root #{node[:setup][:root]}/lxc-pro-dev-ipv6-defrtr-guard.timer /etc/systemd/system/lxc-pro-dev-ipv6-defrtr-guard.timer"
  not_if "diff -q #{node[:setup][:root]}/lxc-pro-dev-ipv6-defrtr-guard.timer /etc/systemd/system/lxc-pro-dev-ipv6-defrtr-guard.timer 2>/dev/null"
  notifies :run, "execute[reload + enable pro-dev ipv6-defrtr-guard timer]"
end

execute "reload + enable pro-dev ipv6-defrtr-guard timer" do
  # Same sequence as the tailnet-routes timer above: restart so a changed
  # .timer takes effect, then start the service once to run the guard now and
  # seed OnUnitInactiveSec's reference point.
  command "sudo systemctl daemon-reload && " \
          "sudo systemctl enable lxc-pro-dev-ipv6-defrtr-guard.timer && " \
          "sudo systemctl restart lxc-pro-dev-ipv6-defrtr-guard.timer && " \
          "sudo systemctl start lxc-pro-dev-ipv6-defrtr-guard.service"
  action :nothing
end

# Headless cron runners for the self-heal create/resolve loops. pro-dev is the
# only host with interactive claude creds + gh repo scope + fleet reach, so the
# cookbook self-guards on hostname. Persists what was previously interactive
# `/loop`. See docs/self-heal-github-issues-plan.md.
include_cookbook "self-heal-loops"

# File-memory mirror credentials + config for the workstation user (the
# auto-mitamae apply runs as root; the cookbook resolves shin1ohno itself).
include_cookbook "memory-mirror"

# Keeps ann's Mac inside the rtx-hnd MAC block across Private Wi-Fi Address
# rotation (home-monitor mac-block-tracker.tf declares the slot and IAM user).
include_cookbook "mac-block-tracker"

lxc_entry(tags: ["lxc", "pro-dev", "dev-workstation"])
