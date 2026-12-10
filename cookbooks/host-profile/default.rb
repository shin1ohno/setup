# frozen_string_literal: true
#
# host-profile — resolve host facts ONCE and inject them into the node, so
# cookbooks consume them passively instead of each re-deriving identity / OS
# / paths at apply time.
#
# Included by cookbooks/functions/default.rb (the universal first include of
# every entry recipe), so darwin.rb / linux.rb / pve/*.rb all inherit these
# facts WITHOUT an explicit include line and WITHOUT copy-pasting a
# `node.reverse_merge!(setup: {...})` block (previously duplicated 22x).
#
# Sets:
#   node[:setup]    — paths/user/group, platform-resolved
#   node[:homebrew] — prefix/machine, set on ALL platforms (nil-safe on Linux)
#   node[:profile]  — { label:, hostname: } host identity for shared-entry hosts
#
# IDENTITY is resolved OFFLINE from the in-repo FLEET table below — NO SSM /
# AWS dependency, so hosts that previously resolved identity from a hardcoded
# Ruby hash (edge-agent, macos-hub, local-mcp, elastic-agent) keep working
# without credentials. This table is the offline mirror of the identity
# subset of the canonical registry; the source of truth remains
# home-monitor contracts/devices.json (pushed to SSM /host-registry/devices).
# Only hosts that SHARE an entry recipe need an entry here — service LXCs are
# identified by their own pve/lxc-<name>.rb recipe, not by this table.

darwin = node[:platform] == "darwin"

# --- baseline system PATH (darwin) -----------------------------------------
# macOS keeps sysctl, systemsetup, networksetup, scutil and diskutil in
# /usr/sbin and /sbin. A mitamae launched from a shell whose PATH lacks them
# (a stripped non-login shell, a wrapper that rebuilds PATH) aborts right here
# with `/bin/sh: sysctl: command not found`, and every LATER `only_if` /
# `not_if` that shells out to one of those tools (cookbooks/mosh/darwin.rb
# `systemsetup -getremotelogin`) silently evaluates false instead of failing.
# Append (never prepend) so Homebrew and user-local dirs keep their precedence,
# and do it before the first run_command below. darwin-only: the Linux fleet
# (auto-mitamae-runner) is left exactly as it behaves today.
if darwin
  system_dirs = %w[/usr/bin /bin /usr/sbin /sbin]
  path_dirs = ENV.fetch("PATH", "").split(File::PATH_SEPARATOR)
  missing_dirs = system_dirs.reject { |dir| path_dirs.include?(dir) }
  unless missing_dirs.empty?
    MItamae.logger.warn("PATH lacks #{missing_dirs.join(', ')}; appending for this run. (original: '#{ENV['PATH']}')")
    ENV["PATH"] = (path_dirs + missing_dirs).join(File::PATH_SEPARATOR)
  end
end

# --- setup paths / user / group -------------------------------------------
# darwin: group "staff" / system_group "wheel"; linux & LXC: `id -gn` / "root".
node.reverse_merge!(
  setup: {
    home: ENV["HOME"],
    root: "#{ENV["HOME"]}/.setup_shin1ohno",
    user: ENV["USER"],
    group: darwin ? "staff" : `id -gn`.strip,
    system_user: "root",
    system_group: darwin ? "wheel" : "root",
  },
)

# --- homebrew facts (set on EVERY platform; nil on non-darwin) -------------
# Set uniformly so the ~11 cookbooks that read node[:homebrew][:prefix] are
# never nil-prone on a missing key — on Linux the value is simply nil and the
# reads sit behind their own platform guards. M1/M2 Macs default to
# /opt/homebrew; Intel to /opt/brew (Homebrew install.sh L30-32).
machine = run_command("uname -m").stdout.strip
node.reverse_merge!(
  homebrew: {
    prefix: darwin ? (machine == "arm64" ? "/opt/homebrew" : "/opt/brew") : nil,
    machine: darwin ? machine : nil, # kept darwin-only for consumer compatibility; cross-OS arch is node[:hw][:machine]
  },
)

# --- hardware facts (cross-platform, resolved once) ------------------------
# Cookbooks read these instead of re-running `uname -m` / nproc / sysctl
# themselves (stream B of the hurdle-removal plan: elastic-agent, herdr,
# rbenv migrate onto them).
node.reverse_merge!(
  hw: {
    machine: machine, # "arm64" / "x86_64" / "aarch64" — raw `uname -m`
    ncpu: (darwin ? run_command("sysctl -n hw.ncpu") : run_command("nproc")).stdout.strip.to_i,
  },
)

# --- host identity (offline) ----------------------------------------------
# Match rule mirrors cookbooks/ssh-keys/default.rb: a host matches a FLEET
# entry when (hostname_override || key) OR any alias, downcased, equals the
# live `hostname -s`. `hostname_override` covers Macs whose factory
# serial-format short hostname is unrelated to the human label (work-pro).
fleet = {
  "pro" => {},
  "work-pro" => { "hostname_override" => "dgyk09tw31" }, # work MacBook Pro factory serial
  "neo" => { "aliases" => ["ohnos-macbook"] },      # ohnos-macbook OS hostname
  "sh1-cloud" => { "hostname_override" => "sh1-dev-instance-1" }, # always-on cloud dev box (keyless, OS Login)
  "work-claude" => {}, # work container on work-pro (apple/container); entry claude-container.rb
  # ES cluster nodes — `ip` is the node's own LAN transport_host, sourced here
  # so pve/lxc-es-{0,1,2}.rb stop hardcoding it. Canonical IP source remains
  # home-monitor contracts/devices.json (es-{0,1,2} entries).
  "es-0" => { "ip" => "192.168.1.77" },
  "es-1" => { "ip" => "192.168.1.78" },
  "es-2" => { "ip" => "192.168.1.79" },
}

current_hostname = run_command("hostname -s").stdout.strip.downcase
label, spec = fleet.find do |key, s|
  candidates = [s["hostname_override"] || key, *(s["aliases"] || [])]
  candidates.any? { |c| c.downcase == current_hostname }
end

node.reverse_merge!(
  profile: {
    label: label,             # "pro"/"work-pro"/"neo"/"es-0".."es-2"; nil if not a fleet host
    hostname: current_hostname,
    ip: spec && spec["ip"],   # LAN IP for FLEET entries that carry one (es-*); else nil
  },
)
