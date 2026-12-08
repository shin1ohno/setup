# frozen_string_literal: true

# Debian security and point-release updates for the auto-mitamae fleet: the
# standard mechanism (unattended-upgrades driven by APT::Periodic and the
# apt-daily timers), restricted to Debian origins, plus the thin layers the
# standard mechanism lacks. Included by roles/lxc-core after
# apt-no-keep-downloads, so it reaches every LXC entry and the PVE host.
#
# Before this, no machine applied package updates: apt-daily*.timer fired on
# all 19 machines, but no APT::Periodic value was set and unattended-upgrades
# was installed nowhere, so /usr/lib/apt/apt.systemd.daily did nothing (plan
# of 2026-12-06, section 2.3; 40-104 pending per CT, 30-76 of them security).
#
# node[:apt_upgrades] (defaults in lib/render.rb; overridden through the
# apt_upgrades_* parameters of roles/*/role.json, by the role's default or the
# machine's own value, which are in the node before any role compiles):
#   mode                 "observe" | "auto". observe: packages and config in
#                        place, lists refreshed daily, Unattended-Upgrade "0",
#                        metrics only. auto: Unattended-Upgrade "1" plus the
#                        gate and recording drop-ins below.
#   origins              ["Debian-Security", "Debian"] (owner decision Q1 a;
#                        trixie-updates is not included)
#   package_blacklist    ["homebridge"] on CT 120 (Q10 a)
#   timer                { on_calendar:, randomized_delay: } apt-daily-upgrade
#                        window; nil keeps Debian's 06:00 + 60 min
#   es_gate              true on es-0/1/2: the gate also requires a green,
#                        fresh, post-boot cluster-health scrape
#   update_lists         false on the PVE host (pve-daily-update refreshes it)
#   needrestart          install needrestart in list mode (false on the PVE host)
#   unattended_upgrades  install the package (false on the PVE host: observe
#                        only, owner decision Q2 a; auto requires true)
#
# What auto mode adds, and why each layer exists:
#   - apt-daily-upgrade.service.d and apt-daily.service.d drop-ins:
#     ExecCondition=apt-upgrades-gate (owner kill-switch, no earlier
#     unattended-upgrade/dpkg/apt-get alive, and on the ES nodes a green
#     cluster scraped after this CT's boot), and a unit PATH that puts
#     /usr/local/lib/apt-upgrades/bin first, where a wrapper records
#     unattended-upgrade's own exit code (apt.systemd.daily swallows it, so
#     the unit always ends with Result=success).
#   - apt-daily-upgrade.timer.d: the ES nodes' distinct windows, with an
#     `OnCalendar=` reset line so the vendor 06:00 does not stay as a second
#     calendar.
# The metric writer (apt-upgrades-metrics.timer, both modes) turns the record,
# the gate's refusals and the pending counts into
# /var/lib/node_exporter/textfile/apt-upgrades.prom; alerts in
# cookbooks/lxc-monitoring/files/alerts/apt-upgrades.yml mail the owner.
#
# The owner's kill-switch, /etc/apt/apt.conf.d/99zz-apt-upgrades-disabled with
# `APT::Periodic::Unattended-Upgrade "0";`, sorts after 20auto-upgrades and
# stops both apt paths without a converge. This cookbook never creates,
# changes or deletes it.
#
# Order matters: everything that makes an installed unattended-upgrades safe
# (20auto-upgrades with the mode's value, the fleet origin pattern, the
# needrestart list mode, the gate, the wrapper and the drop-ins) is in place
# BEFORE the package is installed. Debian's postinst would otherwise write
# Unattended-Upgrade "1" (debconf enable_auto_updates defaults to true) and
# leave an observe machine in ungated auto mode until the converge reached
# the file; needrestart's default interactive mode restarts services under
# DEBIAN_FRONTEND=noninteractive. The debconf answer is also preseeded to
# false, and 20auto-upgrades is written once more after the install.
#
# Privilege: files under /etc and /usr/local are written through `execute`
# with user node[:setup][:system_user] (sudo; mitamae runs as the workstation
# user on pro-dev), content-aware guards read the 0644 files directly.
#
# Linux-only (cookbooks/apt-upgrades/platform).

eval(File.read(File.join(File.dirname(__FILE__), "lib", "render.rb")))

node.reverse_merge!(apt_upgrades: AptUpgrades::Render.defaults)
apt_upgrades = AptUpgrades::Render.config(node[:apt_upgrades])
apt_upgrades_render = AptUpgrades::Render
apt_upgrades_root = node[:setup][:system_user]
apt_upgrades_staging = "#{node[:setup][:root]}/apt-upgrades"

# Write one file from rendered content: single execute (heredoc + chmod +
# rename), no `file` resource (its owner handling runs a bare chown that fails
# for the non-root mitamae on pro-dev). The guard compares the content.
apt_upgrades_write = lambda do |path, content, notify|
  execute "apt-upgrades write #{path}" do
    command "install -d -m 0755 #{File.dirname(path)} && " \
            "cat > #{path}.apt-upgrades-tmp <<'APT_UPGRADES_EOF' && chmod 0644 #{path}.apt-upgrades-tmp && " \
            "mv -f #{path}.apt-upgrades-tmp #{path}\n#{content}APT_UPGRADES_EOF\n"
    user apt_upgrades_root
    not_if { File.exist?(path) && File.read(path) == content }
    notifies :run, "execute[apt-upgrades daemon-reload]" if notify
  end
end

execute "apt-upgrades daemon-reload" do
  command "systemctl daemon-reload"
  user apt_upgrades_root
  action :nothing
end

directory node[:setup][:root] do
  mode "755"
end

directory apt_upgrades_staging do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
end

# Scripts: staged from files/, installed root-owned when they differ.
{
  "apt-upgrades-gate.sh" => ["/usr/local/sbin/apt-upgrades-gate", "0755"],
  "apt-upgrades-metrics.sh" => ["/usr/local/sbin/apt-upgrades-metrics", "0755"],
  "apt-upgrades-procs.sh" => ["/usr/local/lib/apt-upgrades/procs.sh", "0644"],
  "unattended-upgrade-wrapper.sh" => ["/usr/local/lib/apt-upgrades/bin/unattended-upgrade", "0755"],
}.each do |src, spec|
  dest = spec[0]
  perm = spec[1]
  staged = "#{apt_upgrades_staging}/#{src}"
  remote_file staged do
    source "files/#{src}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
  end
  execute "apt-upgrades install #{dest}" do
    command "install -D -m #{perm} -o root -g root #{staged} #{dest}"
    user apt_upgrades_root
    not_if "cmp -s #{staged} #{dest}"
  end
end

execute "apt-upgrades create /var/lib/apt-upgrades" do
  command "install -d -m 0755 -o root -g root /var/lib/apt-upgrades"
  user apt_upgrades_root
  not_if "test -d /var/lib/apt-upgrades"
end

apt_upgrades_write.call("/etc/default/apt-upgrades", apt_upgrades_render.env_file(apt_upgrades), false)

# apt configuration, before any package of this cookbook is installed.
apt_upgrades_write.call("/etc/apt/apt.conf.d/20auto-upgrades", apt_upgrades_render.auto_upgrades(apt_upgrades), false)
apt_upgrades_write.call("/etc/apt/apt.conf.d/52fleet-unattended-upgrades", apt_upgrades_render.unattended_upgrades(apt_upgrades), false)
apt_upgrades_write.call("/etc/apt/apt.conf.d/52fleet-dpkg-lock", apt_upgrades_render.dpkg_lock(apt_upgrades), false)
if apt_upgrades["needrestart"]
  apt_upgrades_write.call("/etc/needrestart/conf.d/50fleet.conf", apt_upgrades_render.needrestart(apt_upgrades), false)
end

# Drop-ins: written in auto mode; in observe mode any left from an earlier
# auto converge are removed, so `mode: "observe"` is a complete stop.
apt_upgrades_dropins = apt_upgrades_render.dropins(apt_upgrades)
apt_upgrades_dropins.each do |path, content|
  apt_upgrades_write.call(path, content, true)
end
apt_upgrades_stale = apt_upgrades_render.all_dropin_paths - apt_upgrades_dropins.keys
unless apt_upgrades_stale.empty?
  execute "apt-upgrades remove unused drop-ins" do
    command "rm -f #{apt_upgrades_stale.join(" ")}"
    user apt_upgrades_root
    only_if apt_upgrades_stale.map { |p| "test -e #{p}" }.join(" || ")
    notifies :run, "execute[apt-upgrades daemon-reload]"
  end
end

# Metric writer: oneshot service driven by its timer.
%w[apt-upgrades-metrics.service apt-upgrades-metrics.timer].each do |unit|
  remote_file "#{apt_upgrades_staging}/#{unit}" do
    source "files/#{unit}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
  end
end
systemd_unit "apt-upgrades-metrics.service" do
  staging_path "#{apt_upgrades_staging}/apt-upgrades-metrics.service"
  start false
end
systemd_unit "apt-upgrades-metrics.timer" do
  staging_path "#{apt_upgrades_staging}/apt-upgrades-metrics.timer"
end
execute "apt-upgrades ensure apt-upgrades-metrics.timer active" do
  command "systemctl daemon-reload && systemctl enable --now apt-upgrades-metrics.timer"
  user apt_upgrades_root
  not_if "systemctl is-active apt-upgrades-metrics.timer >/dev/null 2>&1"
end

# Packages, last. The lists of 8 CTs were so old (2026-09-20) that their
# candidates could be gone from the mirror (the jq 404 of PR 1357), so refresh
# them first, only while a package is missing and the security list is older
# than a day.
apt_upgrades_packages = []
apt_upgrades_packages << "unattended-upgrades" if apt_upgrades["unattended_upgrades"]
apt_upgrades_packages << "needrestart" if apt_upgrades["needrestart"]
unless apt_upgrades_packages.empty?
  execute "apt-upgrades apt-get update" do
    command "apt-get update -qq"
    user apt_upgrades_root
    only_if "! dpkg -s #{apt_upgrades_packages.join(" ")} >/dev/null 2>&1 && " \
            "! find /var/lib/apt/lists -maxdepth 1 -name '*security*_InRelease' -mtime -1 2>/dev/null | grep -q ."
  end
end

if apt_upgrades["unattended_upgrades"]
  execute "apt-upgrades preseed enable_auto_updates false" do
    command "echo 'unattended-upgrades unattended-upgrades/enable_auto_updates boolean false' | debconf-set-selections"
    user apt_upgrades_root
    not_if "dpkg -s unattended-upgrades >/dev/null 2>&1"
  end
end

apt_upgrades_packages.each do |pkg|
  package pkg do
    user apt_upgrades_root
    not_if { run_command("dpkg-query -W -f='${Status}' #{pkg} 2>/dev/null | grep -q 'install ok installed'", error: false).exit_status == 0 }
  end
end

# The package's postinst may have rewritten it through ucf; put the mode's
# value back in the same converge.
if apt_upgrades["unattended_upgrades"]
  apt_upgrades_conf = "/etc/apt/apt.conf.d/20auto-upgrades"
  apt_upgrades_conf_body = apt_upgrades_render.auto_upgrades(apt_upgrades)
  execute "apt-upgrades rewrite #{apt_upgrades_conf} after the package" do
    command "cat > #{apt_upgrades_conf}.apt-upgrades-tmp <<'APT_UPGRADES_EOF' && chmod 0644 #{apt_upgrades_conf}.apt-upgrades-tmp && " \
            "mv -f #{apt_upgrades_conf}.apt-upgrades-tmp #{apt_upgrades_conf}\n#{apt_upgrades_conf_body}APT_UPGRADES_EOF\n"
    user apt_upgrades_root
    not_if { File.exist?(apt_upgrades_conf) && File.read(apt_upgrades_conf) == apt_upgrades_conf_body }
  end
end
