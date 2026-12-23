# frozen_string_literal: true
#
# ac-loss-power-on: make the machine boot by itself when mains power returns.
#
# Why: the PVE host `pro` (MacPro6,1, C600/X79) stayed off after the outages of
# 2026-11-09 and 2026-12-20 until somebody started it, and every LXC with it
# (#1536). Its chipset had AFTERG3_EN = 1, "stay off after a power failure".
#
# The bit is in the battery-backed RTC well, so it survives the outage itself.
# It is written again on every boot all the same, because the firmware may put
# its own value back while it starts; without that, the second outage in a row
# would leave the host off again.
#
# Scope: included from cookbooks/pve-host only. The script refuses a machine
# whose 00:1f.0 is not a C600/X79 LPC bridge, and the unit's
# ConditionPathExists skips a machine without that device.
#
# With `on`, plugging the power cord back in can start the machine at once.
# Connect it last when working inside the case.
#
# Overridable with `mitamae -j` via node[:ac_loss_power_on][:state] (on | off).
# `off` is the rollback: it writes the firmware's old value back at every boot.
#
# Linux-only (setpci, systemd): cookbooks/ac-loss-power-on/platform.

state = node.dig(:ac_loss_power_on, :state) || "on"
unless %w[on off].include?(state)
  raise "ac-loss-power-on: node[:ac_loss_power_on][:state] must be on or off, got #{state.inspect}"
end

helper        = File.expand_path("../files/ac-loss-power-on.sh", __FILE__)
helper_system = "/usr/local/sbin/ac-loss-power-on"
staging_dir   = "#{node[:setup][:root]}/ac-loss-power-on"
unit_staging  = "#{staging_dir}/ac-loss-power-on.service"
lpc_vendor    = "/sys/bus/pci/devices/0000:00:1f.0/vendor"

directory staging_dir do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

execute "install pciutils for setpci" do
  command "sudo apt-get install -y pciutils"
  not_if "command -v setpci >/dev/null 2>&1 || test -x /usr/bin/setpci || test -x /usr/sbin/setpci"
end

execute "install #{helper_system}" do
  command "sudo install -m 755 -o root -g root #{helper} #{helper_system}"
  not_if "diff -q #{helper} #{helper_system} 2>/dev/null"
end

file unit_staging do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  content <<~UNIT
    # Managed by setup/cookbooks/ac-loss-power-on. Do not edit by hand - the
    # next mitamae run will overwrite it.
    [Unit]
    Description=Set the chipset to power #{state} after mains power returns
    ConditionPathExists=#{lpc_vendor}

    [Service]
    Type=oneshot
    RemainAfterExit=yes
    ExecStart=#{helper_system} apply #{state}

    [Install]
    WantedBy=multi-user.target
  UNIT
end

systemd_unit "ac-loss-power-on.service" do
  staging_path unit_staging
end

# The unit covers the next boot; this puts back a value changed by hand since.
# Skipped where the device is missing (test containers).
execute "set power-on after mains power returns to #{state}" do
  command "sudo #{helper_system} apply #{state}"
  only_if "test -e #{lpc_vendor}"
  not_if "sudo #{helper_system} check #{state}"
end
