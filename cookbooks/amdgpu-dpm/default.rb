# frozen_string_literal: true
#
# amdgpu-dpm: pin every amdgpu-driven GPU to one DPM performance level, at
# boot (udev rule) and now (sysfs write).
#
# Why: the PVE host `pro` (Mac Pro Late 2013, MacPro6,1) is headless and its
# two FirePro D500 (Tahiti, GCN 1, amdgpu) do no work: no ROCm on GCN 1, no
# HEVC/AV1 decode, nothing passed through to a guest. Under the default
# `auto` level they still clock up and heat the shared thermal core. Writing
# `low` by hand dropped the temperatures (2026-12-21), but sysfs resets to
# `auto` on every boot, so the value has to be re-applied at device add.
#
# Scope: included from cookbooks/pve-host only, i.e. Proxmox VE hosts, never
# linux.rb or an LXC (a container has no udev of its own for host devices).
# The rule and the live write both match the amdgpu driver only, so a PVE
# host without an amdgpu GPU gets an inert rule file and no sysfs write.
#
# `low` stays usable: the card still drives a console monitor for boot
# trouble; it only stops raising its clocks. Overridable with `mitamae -j`
# via node[:amdgpu_dpm][:level] (auto | low | high); inventory-based
# per-host values need a parameter in roles/pve-hypervisor/role.json.
# `auto` restores the kernel default behaviour while keeping the rule in place.
#
# Linux-only (udev, sysfs): cookbooks/amdgpu-dpm/platform.

level = node.dig(:amdgpu_dpm, :level) || "low"
unless %w[auto low high].include?(level)
  raise "amdgpu-dpm: node[:amdgpu_dpm][:level] must be auto, low or high, got #{level.inspect}"
end

helper       = File.expand_path("../files/amdgpu-dpm.sh", __FILE__)
staging_dir  = "#{node[:setup][:root]}/amdgpu-dpm"
rule_staging = "#{staging_dir}/80-amdgpu-dpm.rules"
rule_system  = "/etc/udev/rules.d/80-amdgpu-dpm.rules"

directory staging_dir do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

# KERNEL=="card[0-9]*" also matches connector nodes (card1-DP-1, ...);
# ENV{DEVTYPE}=="drm_minor" keeps the rule to the card itself, whose
# `device` link is the PCI GPU that holds the attribute. DRIVERS walks up to
# that PCI device, so a GPU on another driver (radeon, i915) is untouched.
file rule_staging do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  content <<~RULES
    # Managed by setup/cookbooks/amdgpu-dpm. Do not edit
    # #{rule_system} by hand - the next mitamae run will overwrite it.
    # Pins every amdgpu GPU's DPM level at device add (boot, driver rebind);
    # the kernel default is `auto`.
    ACTION=="add", SUBSYSTEM=="drm", KERNEL=="card[0-9]*", ENV{DEVTYPE}=="drm_minor", DRIVERS=="amdgpu", ATTR{device/power_dpm_force_performance_level}="#{level}"
  RULES
end

# The rule file is 0644, so the diff guard is readable by a non-root apply.
execute "install amdgpu DPM udev rule" do
  command "sudo install -m 644 -o root -g root #{rule_staging} #{rule_system}"
  not_if "diff -q #{rule_staging} #{rule_system} 2>/dev/null"
  notifies :run, "execute[reload udev rules for amdgpu DPM]"
end

# udevd reads rules at start, so a boot needs no reload; this makes a later
# add event (driver rebind) in the same uptime use the new rule. Guarded on
# udevd's control socket (a stat any user can make), so a host or test
# container without a running udevd skips the reload instead of failing.
execute "reload udev rules for amdgpu DPM" do
  command "sudo udevadm control --reload"
  action :nothing
  only_if "test -S /run/udev/control"
end

# The udev rule covers the next boot; this makes the running cards match now,
# and puts back a level changed by hand. A no-op once every amdgpu card is at
# the level (and on a host with no amdgpu card, where check exits 0).
execute "set amdgpu DPM level to #{level}" do
  command "sudo bash #{helper} apply #{level}"
  not_if "bash #{helper} check #{level}"
end
