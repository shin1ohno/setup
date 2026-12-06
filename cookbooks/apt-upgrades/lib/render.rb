# frozen_string_literal: true
#
# Pure rendering for cookbooks/apt-upgrades: node attributes in, file contents
# out. default.rb loads it with eval (mitamae has no require) and the tests
# load it under CRuby, so it uses only the Ruby subset both share: no File,
# no format, no String#%, no keyword arguments.
#
# Every method takes the normalised config hash of `config` (string keys).
module ::AptUpgrades
  module Render
    MODES = ["observe", "auto"].freeze

    # Debian's own Origins-Pattern lines for the two origins the fleet allows
    # (50unattended-upgrades of unattended-upgrades 2.12). trixie-updates
    # (label Debian, codename trixie-updates) matches neither, on purpose (Q1 a).
    ORIGIN_PATTERNS = {
      "Debian" => ["origin=Debian,codename=${distro_codename},label=Debian"],
      "Debian-Security" => ["origin=Debian,codename=${distro_codename},label=Debian-Security",
                            "origin=Debian,codename=${distro_codename}-security,label=Debian-Security"],
    }.freeze

    GATE = "/usr/local/sbin/apt-upgrades-gate"
    METRICS = "/usr/local/sbin/apt-upgrades-metrics"
    WRAPPER_DIR = "/usr/local/lib/apt-upgrades/bin"
    # The default service PATH of systemd 257 on these hosts, with the wrapper
    # directory first so apt.systemd.daily finds the recording wrapper.
    UNIT_PATH = "#{WRAPPER_DIR}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin"
    KILL_SWITCH = "/etc/apt/apt.conf.d/99zz-apt-upgrades-disabled"

    DROPIN_UPGRADE_SERVICE = "/etc/systemd/system/apt-daily-upgrade.service.d/50-fleet.conf"
    DROPIN_DAILY_SERVICE = "/etc/systemd/system/apt-daily.service.d/50-fleet.conf"
    DROPIN_UPGRADE_TIMER = "/etc/systemd/system/apt-daily-upgrade.timer.d/50-fleet.conf"

    HEADER = "// Managed by setup cookbooks/apt-upgrades; edits are overwritten on the next converge.\n"

    # Attribute defaults; node.reverse_merge! is first-wins, so an entry's
    # override placed before lxc_entry keeps its value.
    def self.defaults
      {
        "mode" => "observe",
        "origins" => ["Debian-Security", "Debian"],
        "package_blacklist" => [],
        "timer" => { "on_calendar" => nil, "randomized_delay" => nil },
        "es_gate" => false,
        "update_lists" => true,
        "needrestart" => true,
        "unattended_upgrades" => true,
      }
    end

    def self.plain(v)
      if v.is_a?(Hash)
        h = {}
        v.each { |k, x| h[k.to_s] = plain(x) }
        h
      elsif v.is_a?(Array)
        v.map { |x| plain(x) }
      elsif v.is_a?(Symbol)
        v.to_s
      else
        v
      end
    end

    # Merge the node's apt_upgrades attributes over the defaults and validate.
    def self.config(attrs)
      a = plain(attrs || {})
      d = defaults
      c = {}
      d.each_key { |k| c[k] = a.key?(k) && !a[k].nil? ? a[k] : d[k] }
      t = c["timer"].is_a?(Hash) ? c["timer"] : {}
      c["timer"] = { "on_calendar" => t["on_calendar"], "randomized_delay" => t["randomized_delay"] }
      raise "apt-upgrades: mode must be observe or auto, got #{c["mode"].inspect}" unless MODES.include?(c["mode"])
      c["origins"].each do |o|
        raise "apt-upgrades: unknown origin #{o.inspect} (known: #{ORIGIN_PATTERNS.keys.join(", ")})" unless ORIGIN_PATTERNS.key?(o)
      end
      c["package_blacklist"].each do |p|
        raise "apt-upgrades: bad package name #{p.inspect}" unless p.to_s =~ /\A[a-z0-9][a-z0-9.+-]*\z/
      end
      if c["mode"] == "auto" && !c["unattended_upgrades"]
        raise "apt-upgrades: mode auto needs the unattended-upgrades package (unattended_upgrades: true)"
      end
      [c["timer"]["on_calendar"], c["timer"]["randomized_delay"]].each do |v|
        raise "apt-upgrades: bad timer value #{v.inspect}" unless v.nil? || v.to_s =~ /\A[0-9A-Za-z*:,. \/~-]+\z/
      end
      c
    end

    def self.auto?(c)
      c["mode"] == "auto"
    end

    # /etc/apt/apt.conf.d/20auto-upgrades, written in both modes and before
    # the package is installed (the package's own postinst would otherwise
    # leave "1" there until the converge reaches this file).
    def self.auto_upgrades(c)
      HEADER +
        "// mode: #{c["mode"]}\n" \
        "APT::Periodic::Update-Package-Lists \"#{c["update_lists"] ? 1 : 0}\";\n" \
        "APT::Periodic::Unattended-Upgrade \"#{auto?(c) ? 1 : 0}\";\n"
    end

    # /etc/apt/apt.conf.d/52fleet-unattended-upgrades, read after the
    # package's 50unattended-upgrades: clears its lists and sets the fleet's.
    def self.unattended_upgrades(c)
      patterns = c["origins"].map { |o| ORIGIN_PATTERNS[o] }.flatten
      s = HEADER.dup
      s << "#clear Unattended-Upgrade::Allowed-Origins;\n"
      s << "#clear Unattended-Upgrade::Origins-Pattern;\n"
      s << "Unattended-Upgrade::Origins-Pattern {\n"
      patterns.each { |p| s << "    \"#{p}\";\n" }
      s << "};\n"
      s << "#clear Unattended-Upgrade::Package-Blacklist;\n"
      s << "Unattended-Upgrade::Package-Blacklist {\n"
      c["package_blacklist"].each { |p| s << "    \"#{p}\";\n" }
      s << "};\n"
      s << "Unattended-Upgrade::Automatic-Reboot \"false\";\n"
      s << "Unattended-Upgrade::Remove-Unused-Dependencies \"false\";\n"
      s
    end

    # /etc/apt/apt.conf.d/52fleet-dpkg-lock: a converge's apt-get waits up to
    # 120 s for a dpkg lock that an unattended-upgrade run holds.
    # unattended-upgrade itself takes the lock once and does not wait.
    def self.dpkg_lock(_c = nil)
      HEADER + "DPkg::Lock::Timeout \"120\";\n"
    end

    # /etc/needrestart/conf.d/50fleet.conf: list only, no kernel hints (a CT
    # cannot change its kernel), and never a blacklisted package's service.
    def self.needrestart(c)
      s = "# Managed by setup cookbooks/apt-upgrades; edits are overwritten on the next converge.\n".dup
      s << "$nrconf{restart} = 'l';\n"
      s << "$nrconf{kernelhints} = 0;\n"
      c["package_blacklist"].each do |p|
        s << "$nrconf{override_rc} = { %{$nrconf{override_rc} || {}}, qr(^#{p}) => 0 };\n"
      end
      s
    end

    # /etc/default/apt-upgrades, read by the metric writer.
    def self.env_file(c)
      "# Managed by setup cookbooks/apt-upgrades.\nAPT_UPGRADES_MODE=#{c["mode"]}\n"
    end

    def self.gate_command(c, refresh)
      cmd = GATE.dup
      cmd << " --es" if c["es_gate"]
      cmd << " --refresh" if refresh
      cmd
    end

    # Drop-ins, auto mode only. { path => content }.
    def self.dropins(c)
      return {} unless auto?(c)
      h = {}
      h[DROPIN_UPGRADE_SERVICE] =
        "# Managed by setup cookbooks/apt-upgrades.\n" \
        "[Service]\n" \
        "ExecCondition=#{gate_command(c, false)}\n" \
        "Environment=PATH=#{UNIT_PATH}\n" \
        "TimeoutStartSec=45min\n" \
        "ExecStartPost=-#{METRICS}\n"
      h[DROPIN_DAILY_SERVICE] =
        "# Managed by setup cookbooks/apt-upgrades.\n" \
        "[Service]\n" \
        "ExecCondition=#{gate_command(c, true)}\n" \
        "Environment=PATH=#{UNIT_PATH}\n"
      t = c["timer"]
      if t["on_calendar"]
        s = "# Managed by setup cookbooks/apt-upgrades.\n[Timer]\nOnCalendar=\nOnCalendar=#{t["on_calendar"]}\n".dup
        s << "RandomizedDelaySec=#{t["randomized_delay"]}\n" if t["randomized_delay"]
        h[DROPIN_UPGRADE_TIMER] = s
      end
      h
    end

    def self.all_dropin_paths
      [DROPIN_UPGRADE_SERVICE, DROPIN_DAILY_SERVICE, DROPIN_UPGRADE_TIMER]
    end
  end
end
