# frozen_string_literal: true

# Eternal Terminal (et) - Remote shell that automatically reconnects
# A resilient SSH alternative that maintains connectivity during network changes
# https://github.com/MisterTea/EternalTerminal

# DISTRO, not platform: et's install path differs *within* the linux family —
# Ubuntu uses the Launchpad PPA, Debian uses MisterTea's debian-et repo, Arch
# uses pacman. node[:platform] cannot express this (functions normalizes every
# debian-family host to "ubuntu", which is why a debian host would otherwise
# land in the PPA branch and fail with "add-apt-repository: not found"), so read
# /etc/os-release ID directly. The darwin arm of the old derivation is gone —
# that decision now belongs to the include layer.
et_distro = `. /etc/os-release && echo $ID`.strip

# Oldest et release this cookbook leaves in place. 7.1.0 fixed etserver's
# pre-authentication and privilege-escalation flaws (#784) and 7.1.1 fixed its
# crashes (#903, #908); etserver runs as root and listens on 2022 on every
# host. The install resources below only act when et is missing, so the
# upgrade blocks after the case raise an older installed et to this release.
# Keep in sync with darwin.rb.
et_min_version = "7.1.1"

case et_distro
when "ubuntu"
  # Install via PPA on Ubuntu. add-apt-repository on Ubuntu 24.04+ writes
  # deb822-format `.sources` files instead of legacy `.list`, so the guard
  # must check both extensions — otherwise this re-runs every mitamae apply
  # and trips on transient Launchpad outages even when the PPA is already
  # registered locally.
  execute "add eternal-terminal ppa" do
    command "add-apt-repository -y ppa:jgmath2000/et"
    user node[:setup][:system_user]
    not_if { run_command("grep -rqE 'jgmath2000/(ubuntu/)?et' /etc/apt/sources.list.d/ 2>/dev/null", error: false).exit_status == 0 }
  end

  execute "apt-get update for eternal-terminal" do
    command "apt-get update"
    user node[:setup][:system_user]
    # Skip if `et` is already installed (the PPA was already added in a
    # previous run and the package landed). Ruby File.exist? avoids the
    # PATH-dependent `which et` which fails when wrapped via `sudo -u root`.
    not_if { File.exist?("/usr/bin/et") }
  end

  package "et" do
    user node[:setup][:system_user]
    action :install
    not_if { run_command("dpkg-query -W -f='${Status}' et 2>/dev/null | grep -q 'install ok installed'", error: false).exit_status == 0 }
  end

  # Enable and start etserver service
  execute "enable etserver service" do
    command "systemctl enable --now et.service"
    user node[:setup][:system_user]
    not_if { run_command("systemctl is-active et.service", error: false).exit_status == 0 }
  end

when "debian"
  # Install via custom repository on Debian
  execute "setup eternal-terminal repository" do
    command <<~BASH
      mkdir -m 0755 -p /etc/apt/keyrings
      echo "deb [signed-by=/etc/apt/keyrings/et.gpg] https://mistertea.github.io/debian-et/debian-source/ $(grep VERSION_CODENAME /etc/os-release | cut -d= -f2) main" > /etc/apt/sources.list.d/et.list
      curl -sSL https://github.com/MisterTea/debian-et/raw/master/et.gpg -o /etc/apt/keyrings/et.gpg
    BASH
    not_if "test -f /etc/apt/sources.list.d/et.list"
    user node[:setup][:system_user]
  end

  execute "apt update for eternal-terminal" do
    command "apt-get update"
    not_if "which et"
    user node[:setup][:system_user]
  end

  package "et" do
    user node[:setup][:system_user]
    action :install
    not_if { run_command("dpkg-query -W -f='${Status}' et 2>/dev/null | grep -q 'install ok installed'", error: false).exit_status == 0 }
  end

  # Enable and start etserver service
  execute "enable etserver service" do
    command "systemctl enable --now et.service"
    user node[:setup][:system_user]
    not_if { run_command("systemctl is-active et.service", error: false).exit_status == 0 }
  end

when "arch", "manjaro", "endeavouros"
  # Install via pacman on Arch Linux
  package "eternal-terminal" do
    user node[:setup][:system_user]
    action :install
  end

  # Enable and start etserver service
  execute "enable etserver service" do
    command "systemctl enable --now et.service"
    user node[:setup][:system_user]
    not_if { run_command("systemctl is-active et.service", error: false).exit_status == 0 }
  end
end

# ---------------------------------------------------------------------------
# Upgrade an installed et older than et_min_version.
#
# Each source decides on its own whether it has the release: on 2026-12-20 the
# PPA published 7.1.1 for jammy, noble and resolute but only 7.0.0 for
# questing, and debian-et published 7.1.1 for trixie. A host whose source has
# no release at or above the minimum keeps its et and the run logs a WARN
# instead of failing.
#
# The guards carry no `user`, so they run as the invoking user (dpkg-query,
# apt-cache and pacman's queries need no root); the commands elevate with
# sudo, as the et-watchdog resources below do. The restart is notified only by
# an upgrade that ran, so an et that is already new enough is never restarted,
# and right away: a run that fails later, before delayed notifications, would
# leave the old etserver running and the next run would see nothing to do.
# (The deb's own maintainer scripts also stop et.service before the upgrade
# and start it after; the restart makes sure the new etserver runs either
# way.) Restarting etserver drops every live et connection on the host; a
# 7.1.1 etterminal keeps a pty session waiting for it and ends a pipe session
# (EternalTerminal src/terminal/UserTerminalHandlerUnix.cpp, reconnectRouter).
if %w[ubuntu debian].include?(et_distro)
  # LC_ALL=C keeps apt-cache's "Candidate:" label unlocalized. The candidate
  # must start with a digit: apt prints "(none)" when no source has et, and
  # dpkg --compare-versions ranks "(none)" above 7.1.1.
  et_apt_installed = "dpkg-query -W -f='${Status}' et 2>/dev/null | grep -q 'install ok installed'"
  et_apt_below_min = "#{et_apt_installed} && " \
                     "dpkg --compare-versions \"$(dpkg-query -W -f='${Version}' et)\" lt #{et_min_version}"
  et_apt_candidate_ok = "c=$(LC_ALL=C apt-cache policy et | sed -n 's/^ *Candidate: *//p') && " \
                        "case \"$c\" in [0-9]*) dpkg --compare-versions \"$c\" ge #{et_min_version} ;; " \
                        "*) false ;; esac"

  # Refresh the lists only when the cached ones do not offer the release yet.
  execute "apt-get update for the et #{et_min_version} upgrade" do
    command "sudo apt-get update"
    only_if "#{et_apt_below_min} && ! { #{et_apt_candidate_ok}; }"
  end

  # confold keeps a locally edited /etc/et.cfg.
  execute "upgrade et to #{et_min_version} or later" do
    command "sudo env DEBIAN_FRONTEND=noninteractive apt-get install --only-upgrade -y " \
            "-o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold et"
    only_if "#{et_apt_below_min} && #{et_apt_candidate_ok}"
    notifies :run, "execute[restart etserver after the et upgrade]", :immediately
  end

  local_ruby_block "warn: et stays below #{et_min_version}" do
    block do
      MItamae.logger.warn(
        "[eternal-terminal] et #{`dpkg-query -W -f='${Version}' et 2>/dev/null`.strip} is older than " \
        "#{et_min_version}, and this host's apt source offers " \
        "#{`LC_ALL=C apt-cache policy et | sed -n 's/^ *Candidate: *//p'`.strip}; leaving it installed as is.",
      )
    end
    only_if "#{et_apt_below_min} && ! { #{et_apt_candidate_ok}; }"
  end
end

if %w[arch manjaro endeavouros].include?(et_distro)
  # The package that owns etserver, whatever its name: the official repos have
  # no eternal-terminal package, and the AUR one is called eternalterminal.
  # The sync database is not refreshed here (`pacman -Sy` alone is a partial
  # upgrade), so an upgrade happens only when it already holds the release;
  # a host that installed et from the AUR gets the WARN and rebuilds it there.
  et_pacman_pkg = "p=$(pacman -Qqo /usr/bin/etserver 2>/dev/null)"
  et_pacman_below_min = "#{et_pacman_pkg} && " \
                        "[ \"$(vercmp \"$(pacman -Q \"$p\" | cut -d' ' -f2)\" #{et_min_version})\" -lt 0 ]"
  et_pacman_sync_ok = "#{et_pacman_pkg} && " \
                      "s=$(LC_ALL=C pacman -Si \"$p\" 2>/dev/null | sed -n 's/^Version *: *//p' | head -n 1) && " \
                      "[ -n \"$s\" ] && [ \"$(vercmp \"$s\" #{et_min_version})\" -ge 0 ]"

  execute "upgrade eternal-terminal to #{et_min_version} or later" do
    command "#{et_pacman_pkg} && sudo pacman -S --noconfirm \"$p\""
    only_if "#{et_pacman_below_min} && #{et_pacman_sync_ok}"
    notifies :run, "execute[restart etserver after the et upgrade]", :immediately
  end

  local_ruby_block "warn: eternal-terminal stays below #{et_min_version}" do
    block do
      MItamae.logger.warn(
        "[eternal-terminal] #{`pacman -Qo /usr/bin/etserver 2>/dev/null`.strip} is older than " \
        "#{et_min_version}, and the pacman sync database has no newer build of it; " \
        "leaving it installed as is (rebuild it from the AUR if it came from there).",
      )
    end
    only_if "#{et_pacman_below_min} && ! { #{et_pacman_sync_ok}; }"
  end
end

execute "restart etserver after the et upgrade" do
  command "sudo systemctl restart et.service"
  action :nothing
end

# ---------------------------------------------------------------------------
# et-watchdog — port-listener self-heal (issue #567)
#
# et's supervisor only watches PROCESS liveness, not whether etserver is
# actually accepting on port 2022: launchd KeepAlive(NetworkState) on darwin and
# systemd on linux both miss the "alive-but-not-listening" wedge. That is
# exactly the 2026-06 mini incident — PID up ~4 days, zero listening sockets,
# `et` login refused. This periodic probe restarts etserver when the listener is
# gone.
#
# FAILURE-CLASS DISTINCTION — do not conflate (setup #567 vs #603):
#   - #567 REAL WEDGE: etserver alive but holds zero sockets → loopback connect
#     REFUSED (RST), `lsof -p <pid>` shows 0 sockets; recovery needs an explicit
#     restart. THIS watchdog is the fix.
#   - #603 SLEEP (NOT a wedge): a host that idle-sleeps drops its net stack, so
#     external probes TIMEOUT (SYN drop) and it self-recovers on wake. Fix is
#     power management, NOT this watchdog. Classify by connect behavior:
#     refused = wedge (restart); timeout = sleep/network (fix power/reachability).
#
# systemd watchdog (mirror cookbooks/unbound-watchdog install posture: stage
# in user-space, sudo install into system paths with diff guards, single
# delayed activator running the full daemon-reload/enable/restart/start chain).
wd_files_dir = "#{node[:setup][:root]}/eternal-terminal/files"

directory node[:setup][:root] do
  mode "755"
end

directory wd_files_dir do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
end

# node_exporter textfile dir (also created by node-exporter; declare here so
# include order is irrelevant). Root-owned -> sudo install -d.
execute "create /var/lib/node_exporter/textfile for et-watchdog" do
  command "sudo install -d -m 0755 -o root -g root /var/lib/node_exporter/textfile"
  not_if "test -d /var/lib/node_exporter/textfile"
end

wd_script_staging = "#{wd_files_dir}/et-watchdog.sh"

remote_file wd_script_staging do
  source "files/et-watchdog.linux.sh"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "0755"
end

execute "install et-watchdog.sh to /usr/local/bin" do
  command "sudo install -m 0755 -o root -g root #{wd_script_staging} /usr/local/bin/et-watchdog.sh"
  not_if "test -f /usr/local/bin/et-watchdog.sh && diff -q #{wd_script_staging} /usr/local/bin/et-watchdog.sh >/dev/null 2>&1"
  notifies :run, "execute[reload + enable et-watchdog.timer]"
end

%w[et-watchdog.service et-watchdog.timer].each do |unit|
  unit_staging = "#{wd_files_dir}/#{unit}"

  remote_file unit_staging do
    source "files/#{unit}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "0644"
  end

  execute "install #{unit} to /etc/systemd/system" do
    command "sudo install -m 0644 -o root -g root #{unit_staging} /etc/systemd/system/#{unit}"
    not_if "test -f /etc/systemd/system/#{unit} && diff -q #{unit_staging} /etc/systemd/system/#{unit} >/dev/null 2>&1"
    notifies :run, "execute[reload + enable et-watchdog.timer]"
  end
end

# All four steps per the systemd-timer verification rule (see unbound-watchdog).
execute "reload + enable et-watchdog.timer" do
  command "sudo systemctl daemon-reload && " \
          "sudo systemctl enable et-watchdog.timer && " \
          "sudo systemctl restart et-watchdog.timer && " \
          "sudo systemctl start et-watchdog.service"
  action :nothing
end

# ---------------------------------------------------------------------------
# et-port-guard — who may reach etserver on TCP 2022
#
# etserver runs as root on every address, and it accepts a reconnect without
# proof of the passkey from anyone who knows the client id (EternalTerminal
# src/base/ServerConnection.cpp, legacyPeer). /etc/et-port-guard.nft is a
# dedicated nftables table that drops TCP 2022 from every source except
# loopback, the tailnet and the sites in
# node[:eternal_terminal][:port_guard][:allowed_sources]; lib/port_guard.rb
# renders it and holds the defaults (home LAN, ITM site, office) with where
# each prefix comes from. Its chain has policy accept and matches nothing but
# TCP 2022, and it replaces only its own table, never the whole ruleset
# (test/test-port-guard.sh checks both in a throwaway network namespace).
#
# To change the sources for one host, set the attribute before this recipe
# compiles, e.g. in its pve/*.rb entry before fleet_legacy_entry:
#   node.reverse_merge!(eternal_terminal: { port_guard: { allowed_sources: {
#     "office" => ["10.20.0.0/16"] } } })
# Sites merge one by one with the defaults; a site set to [] is dropped.
# loopback and the tailnet are always allowed. The render runs at compile
# time, so a malformed or too broad prefix stops the converge before any
# resource runs: nothing is installed and the loaded table stays as it was.
#
# A dedicated oneshot unit loads it, ordered after nftables.service and
# PartOf it, so the `flush ruleset` at the top of a Debian or Ubuntu
# /etc/nftables.conf cannot remove the table at boot or on a restart. The
# cookbook does not enable nftables.service itself: on a running host that
# flush would also wipe Docker's and Tailscale's rules. Installing the
# nftables package neither enables nor starts it (its postinst re-enables
# only a unit that was enabled before).
#
# Off switch for one host, kept across converges until the unit or the rules
# file changes:
#   sudo systemctl disable --now et-port-guard.service   (ExecStop deletes the table)
eval(File.read(File.join(File.dirname(__FILE__), "lib", "port_guard.rb")))
node.reverse_merge!(eternal_terminal: { port_guard: { allowed_sources: EtPortGuard.defaults } })
guard_rules_text = EtPortGuard.render(EtPortGuard.config(node[:eternal_terminal][:port_guard][:allowed_sources]))
guard_unit = "et-port-guard.service"
guard_unit_staging = "#{wd_files_dir}/#{guard_unit}"
guard_rules = "/etc/et-port-guard.nft"
guard_rules_staging = "#{wd_files_dir}/et-port-guard.nft"

package "nftables" do
  user node[:setup][:system_user]
  action :install
  not_if "test -x /usr/sbin/nft"
end

file guard_rules_staging do
  content guard_rules_text
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "0644"
end

# `nft -c` checks the staged file against the running kernel, so a file that
# would not load is never installed.
execute "install #{guard_rules}" do
  command "sudo nft -c -f #{guard_rules_staging} && " \
          "sudo install -m 0644 -o root -g root #{guard_rules_staging} #{guard_rules}"
  not_if "diff -q #{guard_rules_staging} #{guard_rules} >/dev/null 2>&1"
  notifies :run, "execute[reload #{guard_unit}]"
end

remote_file guard_unit_staging do
  source "files/#{guard_unit}"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "0644"
end

# Installs the unit and, when it changed, reloads systemd, enables it and
# restarts it. Keep it after the rules file: the definition's restart runs
# when the definition ends, not at the end of the recipe, so on a first
# converge a unit installed earlier would start before /etc/et-port-guard.nft
# exists.
systemd_unit guard_unit do
  staging_path guard_unit_staging
end

# nft -f applies the file as one transaction: the table is replaced with no
# moment in which TCP 2022 is open to everyone.
execute "reload #{guard_unit}" do
  command "sudo systemctl reload-or-restart #{guard_unit}"
  action :nothing
end

# Puts the table back when the unit is enabled but the table is not loaded:
# the unit was stopped (`systemctl stop nftables.service` stops it too), or
# the table went with a `nft flush ruleset` while the unit still reads active.
# Only root can list the table, which is how auto-mitamae runs; a run as
# another user trusts the unit's state. A unit disabled by hand is left alone
# (see the off switch above).
execute "restore #{guard_unit}" do
  command "sudo systemctl reload-or-restart #{guard_unit}"
  only_if "systemctl is-enabled --quiet #{guard_unit}"
  not_if "systemctl is-active --quiet #{guard_unit} && " \
         "{ [ \"$(id -u)\" -ne 0 ] || /usr/sbin/nft list table inet et_port_guard >/dev/null 2>&1; }"
end

# ---------------------------------------------------------------------------
# etserver's settings: /etc/et.cfg and a drop-in for the package's et.service
#
# files/et.cfg replaces the package's /etc/et.cfg (the upgrade above keeps it:
# confold). Against the package's copy it sets telemetry = false, so etserver
# sends no errors or crash reports upstream, and logdirectory = /var/log/et
# instead of the shared /tmp, where each log names every client id that
# connected. files/et.service.d/50-setup.conf turns telemetry off a second
# time (ET_NO_TELEMETRY), caps etserver's tasks, memory and open files, and
# keeps /var/log/et root-only and pruned; its comments give the reasons.
#
# One execute installs both files and restarts etserver, so a change of either
# takes effect with a single restart, and an unchanged pair restarts nothing.
# try-restart leaves a stopped etserver stopped. Like the upgrade's restart, it
# drops every live et connection on the host.
et_cfg_staging = "#{wd_files_dir}/et.cfg"
et_dropin_dir = "/etc/systemd/system/et.service.d"
et_dropin = "#{et_dropin_dir}/50-setup.conf"
et_dropin_staging = "#{wd_files_dir}/et.service.d-50-setup.conf"

remote_file et_cfg_staging do
  source "files/et.cfg"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "0644"
end

remote_file et_dropin_staging do
  source "files/et.service.d/50-setup.conf"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "0644"
end

# Only where the package installed et.service; a host without it gets no
# /etc/et.cfg that a later package install would have to reconcile.
execute "install etserver settings and restart etserver" do
  command "sudo install -m 0644 -o root -g root #{et_cfg_staging} /etc/et.cfg && " \
          "sudo install -d -m 0755 -o root -g root #{et_dropin_dir} && " \
          "sudo install -m 0644 -o root -g root #{et_dropin_staging} #{et_dropin} && " \
          "sudo systemctl daemon-reload && " \
          "sudo systemctl try-restart et.service"
  only_if "systemctl cat et.service >/dev/null 2>&1"
  not_if "diff -q #{et_cfg_staging} /etc/et.cfg >/dev/null 2>&1 && " \
         "diff -q #{et_dropin_staging} #{et_dropin} >/dev/null 2>&1"
end

# Delete the prior documentation-only profile entry. Pure comments still
# take ~1-3ms to parse on every shell start; `man et` and the cookbook
# itself are the documentation channels. (Twin of the same resource at the
# end of darwin.rb — 1 resource, duplicated rather than hoisted to common.rb.)
file "#{node[:setup][:root]}/profile.d/50-eternal-terminal.sh" do
  action :delete
end
