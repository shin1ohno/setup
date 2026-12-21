# frozen_string_literal: true
#
# dev-workstation: an LXC developer workstation (cookbooks/lxc-dev-workstation)
# plus two guards for its network: tailnet-routes and ipv6-defrtr-guard, and
# key-only sshd (cookbooks/sshd-hardening).
# role.json holds the defaults and the values derived from the machine key
# (node[:lxc_dev], node[:codex_cli], node[:herdr_core]). The engine sets them
# before this file compiles, because codex-cli and herdr-core read theirs at
# compile time.

# The machine key. The guards' resource names, paths and notify targets are
# built from it. The file and unit contents below still spell out one
# machine's name and its LAN; role split phase 8 rewrites them. Until then this
# role works on that machine only.
key = node[:lxc_dev][:hostname]

include_cookbook "lxc-dev-workstation"

# Public keys only, root and the login user only, and tighter limits on
# connections still authenticating, for the workstation's sshd.
include_cookbook "sshd-hardening"

# Drop the LAN's own subnet from tailscale0 and its table 52, so a reply to an
# inbound LAN ssh connection leaves over eth0.
#
# Why this is needed: the workstation runs `tailscale up --accept-routes`
# (configured by lxc-dev-workstation) so it can reach the AWS VPC.
# `--accept-routes=true` ALSO installs every peer-advertised route into
# table 52, which `ip rule 5270: from all lookup 52` consults BEFORE the main
# table. The subnet router advertises the workstation's own LAN, so replies to
# LAN hosts route via tailscale0 instead of eth0, and inbound LAN ssh times out
# (the SYN arrives, the SYN-ACK leaves on the wrong interface, observed
# 2026-05-07).
#
# Same shape as the subnet router's tailnet-routes script, but the workstation
# only accepts routes: it does NOT need the ip_forward sysctl, SNAT or
# `tailscale set` re-apply that cookbooks/lxc-pro-router has.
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

file "#{node[:setup][:root]}/lxc-#{key}-tailnet-routes.sh" do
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

execute "install #{key} tailnet-routes script" do
  command "sudo install -m 755 -o root -g root #{node[:setup][:root]}/lxc-#{key}-tailnet-routes.sh /usr/local/sbin/lxc-#{key}-tailnet-routes.sh"
  not_if "diff -q #{node[:setup][:root]}/lxc-#{key}-tailnet-routes.sh /usr/local/sbin/lxc-#{key}-tailnet-routes.sh 2>/dev/null"
end

file "#{node[:setup][:root]}/lxc-#{key}-tailnet-routes.service" do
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

execute "install #{key} tailnet-routes systemd unit" do
  command "sudo install -m 644 -o root -g root #{node[:setup][:root]}/lxc-#{key}-tailnet-routes.service /etc/systemd/system/lxc-#{key}-tailnet-routes.service"
  not_if "diff -q #{node[:setup][:root]}/lxc-#{key}-tailnet-routes.service /etc/systemd/system/lxc-#{key}-tailnet-routes.service 2>/dev/null"
  notifies :run, "execute[reload + enable #{key} tailnet-routes timer]"
end

file "#{node[:setup][:root]}/lxc-#{key}-tailnet-routes.timer" do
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

execute "install #{key} tailnet-routes systemd timer" do
  command "sudo install -m 644 -o root -g root #{node[:setup][:root]}/lxc-#{key}-tailnet-routes.timer /etc/systemd/system/lxc-#{key}-tailnet-routes.timer"
  not_if "diff -q #{node[:setup][:root]}/lxc-#{key}-tailnet-routes.timer /etc/systemd/system/lxc-#{key}-tailnet-routes.timer 2>/dev/null"
  notifies :run, "execute[reload + enable #{key} tailnet-routes timer]"
end

execute "reload + enable #{key} tailnet-routes timer" do
  # daemon-reload picks up the new .timer / .service body. `enable` is
  # idempotent. `restart timer` is required because `enable --now` on an
  # already-active timer is a no-op — without restart, the running timer
  # keeps the old in-memory config after a cookbook update. `start
  # service` immediately afterwards seeds OnUnitInactiveSec's reference
  # point (the bound service must have a "last deactivation" timestamp
  # for the timer to compute its next fire).
  command "sudo systemctl daemon-reload && " \
          "sudo systemctl enable lxc-#{key}-tailnet-routes.timer && " \
          "sudo systemctl restart lxc-#{key}-tailnet-routes.timer && " \
          "sudo systemctl start lxc-#{key}-tailnet-routes.service"
  action :nothing
end

# Keep the RA-learned IPv6 default route only while eth0 has a global address.
#
# Why this is needed: the router advertises both a ULA prefix and the delegated
# prefix (home-monitor rtx-hnd.tf), and its RA also installs a default route
# here. When the delegated prefix goes missing (observed 2026-12-02), the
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

file "#{node[:setup][:root]}/lxc-#{key}-ipv6-defrtr-guard.sh" do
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

execute "install #{key} ipv6-defrtr-guard script" do
  command "sudo install -m 755 -o root -g root #{node[:setup][:root]}/lxc-#{key}-ipv6-defrtr-guard.sh /usr/local/sbin/lxc-#{key}-ipv6-defrtr-guard.sh"
  not_if "diff -q #{node[:setup][:root]}/lxc-#{key}-ipv6-defrtr-guard.sh /usr/local/sbin/lxc-#{key}-ipv6-defrtr-guard.sh 2>/dev/null"
end

file "#{node[:setup][:root]}/lxc-#{key}-ipv6-defrtr-guard.service" do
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

execute "install #{key} ipv6-defrtr-guard systemd unit" do
  command "sudo install -m 644 -o root -g root #{node[:setup][:root]}/lxc-#{key}-ipv6-defrtr-guard.service /etc/systemd/system/lxc-#{key}-ipv6-defrtr-guard.service"
  not_if "diff -q #{node[:setup][:root]}/lxc-#{key}-ipv6-defrtr-guard.service /etc/systemd/system/lxc-#{key}-ipv6-defrtr-guard.service 2>/dev/null"
  notifies :run, "execute[reload + enable #{key} ipv6-defrtr-guard timer]"
end

file "#{node[:setup][:root]}/lxc-#{key}-ipv6-defrtr-guard.timer" do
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

execute "install #{key} ipv6-defrtr-guard systemd timer" do
  command "sudo install -m 644 -o root -g root #{node[:setup][:root]}/lxc-#{key}-ipv6-defrtr-guard.timer /etc/systemd/system/lxc-#{key}-ipv6-defrtr-guard.timer"
  not_if "diff -q #{node[:setup][:root]}/lxc-#{key}-ipv6-defrtr-guard.timer /etc/systemd/system/lxc-#{key}-ipv6-defrtr-guard.timer 2>/dev/null"
  notifies :run, "execute[reload + enable #{key} ipv6-defrtr-guard timer]"
end

execute "reload + enable #{key} ipv6-defrtr-guard timer" do
  # Same sequence as the tailnet-routes timer above: restart so a changed
  # .timer takes effect, then start the service once to run the guard now and
  # seed OnUnitInactiveSec's reference point.
  command "sudo systemctl daemon-reload && " \
          "sudo systemctl enable lxc-#{key}-ipv6-defrtr-guard.timer && " \
          "sudo systemctl restart lxc-#{key}-ipv6-defrtr-guard.timer && " \
          "sudo systemctl start lxc-#{key}-ipv6-defrtr-guard.service"
  action :nothing
end
