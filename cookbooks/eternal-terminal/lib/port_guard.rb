# frozen_string_literal: true
#
# Renders /etc/et-port-guard.nft, the nftables table that limits who may reach
# etserver on TCP 2022, from node[:eternal_terminal][:port_guard][:allowed_sources].
#
#   EtPortGuard.defaults        -> the default setting (site name => prefixes)
#   EtPortGuard.config(setting) -> the checked setting; raises on a bad entry
#   EtPortGuard.render(config)  -> the file's text
#
# linux.rb loads this with eval and renders at compile time, so a bad entry
# stops the converge before any resource runs and nothing is installed or
# loaded. The tests load it under CRuby too, so it keeps to the Ruby subset
# that CRuby and mitamae's mruby share: no require, no IPAddr.
module ::EtPortGuard
  # Always allowed; a setting cannot remove them. loopback is the host itself
  # (et-watchdog probes 127.0.0.1:2022, and self-heal-probe runs on the host);
  # tailnet is the address ranges Tailscale assigns to nodes.
  FIXED = [
    ["loopback", ["127.0.0.0/8", "::1/128"]],
    ["tailnet", ["100.64.0.0/10", "fd7a:115c:a1e0::/48"]],
  ].freeze

  # Shortest prefix a setting may hold, a guard against a typo that would open
  # TCP 2022 to most of the internet (0.0.0.0/0, 10.0.0.0/1).
  MIN_LEN = { v4: 8, v6: 16 }.freeze
  SITE = /\A[a-z][a-z0-9_]*\z/
  PREFIX = %r{\A([0-9A-Fa-f:.]+)/([0-9]{1,3})\z}
  V4_OCTET = /\A(0|[1-9][0-9]{0,2})\z/
  V6_GROUP = /\A[0-9A-Fa-f]{1,4}\z/

  # Default sources, probed 2026-12-20 (home-monitor is the source of truth).
  # node.reverse_merge! merges per site, so a host that sets one site keeps the
  # others; set a site to [] to drop it.
  #   home_lan  192.168.1.0/24: the HND LAN (home-monitor variables-network.tf
  #             home_network_cidr, RTX DHCP scope 192.168.1.20-99, every
  #             address in contracts/devices.json). Clients of HND's
  #             L2TP/IPsec remote VPN draw from the same DHCP scope.
  #             fd97:b085:767d::/64: the ULA the HND RTX advertises as prefix 2
  #             (devices.tf ula_prefix_64), used by the home.local AAAA records.
  #   itm_site  192.168.1.0/24 again: the ITM site is bridged into the HND LAN at
  #             layer 2 over L2TPv3 (config/rtx-routers/itm/config.txt.tftpl:
  #             bridge1 192.168.1.254/24, DHCP 192.168.1.150-225, remote VPN pool
  #             192.168.1.226-249). Listed on its own so that narrowing
  #             home_lan does not cut ITM off. No IPv6: rtx-hnd.tf
  #             tunnel-v6-block rejects all IPv6 on the bridge.
  #   office    no prefix: home-monitor, the HND RTX configuration and setup
  #             record no office network, route or tunnel. Office devices
  #             reach home over the tailnet or the remote VPN, both allowed above.
  def self.defaults
    {
      "home_lan" => ["192.168.1.0/24", "fd97:b085:767d::/64"],
      "itm_site" => ["192.168.1.0/24"],
      "office" => [],
    }
  end

  def self.fail!(message)
    raise "et-port-guard: #{message} (node[:eternal_terminal][:port_guard][:allowed_sources])"
  end

  # {site => [[family, prefix text], ...]}, sites in name order.
  def self.config(setting)
    fail!("expected a map of site name to a list of prefixes, got #{setting.inspect}") unless setting.is_a?(Hash)
    entries = {}
    setting.each { |site, prefixes| entries[site.to_s] = prefixes }
    out = {}
    entries.keys.sort.each do |site|
      prefixes = entries[site]
      fail!("site name #{site.inspect} must be lower-case letters, digits and _") unless site =~ SITE
      fail!("#{site} is always allowed and cannot be set") if FIXED.any? { |name, _| name == site }
      prefixes = [] if prefixes.nil?
      fail!("#{site}: expected a list of prefixes, got #{prefixes.inspect}") unless prefixes.is_a?(Array)
      out[site] = prefixes.map { |p| prefix(p, site) }
    end
    out
  end

  # [family, text] for one prefix written as address/length, in the text nft
  # lists it with (lower case, IPv6 compressed, bare address for a host).
  def self.prefix(value, site)
    text = value.to_s
    bad = "#{site}: #{text.inspect}"
    m = value.is_a?(String) ? PREFIX.match(text) : nil
    fail!("#{bad} is not address/length (e.g. 192.168.1.0/24)") unless m
    addr = m[1]
    len = m[2].to_i
    if addr.include?(".") && !addr.include?(":")
      v4(addr, len, bad)
    elsif addr.include?(":") && !addr.include?(".")
      v6(addr.downcase, len, bad)
    else
      fail!("#{bad} is neither an IPv4 nor an IPv6 address")
    end
  end

  def self.v4(addr, len, bad)
    octets = addr.split(".", -1)
    unless octets.size == 4 && octets.all? { |o| o =~ V4_OCTET && o.to_i <= 255 }
      fail!("#{bad} is not an IPv4 address")
    end
    fail!("#{bad}: length must be #{MIN_LEN[:v4]} to 32") unless len >= MIN_LEN[:v4] && len <= 32
    n = octets.inject(0) { |acc, o| (acc << 8) | o.to_i }
    host = n & ((1 << (32 - len)) - 1)
    unless host == 0
      net = n - host
      fail!("#{bad} has host bits set; the network is #{[24, 16, 8, 0].map { |s| (net >> s) & 255 }.join(".")}/#{len}")
    end
    [:v4, len == 32 ? addr : "#{addr}/#{len}"]
  end

  def self.v6(addr, len, bad)
    halves = addr.split("::", -1)
    fail!("#{bad} is not an IPv6 address") if halves.size > 2
    head = halves[0].empty? ? [] : halves[0].split(":", -1)
    tail = halves.size == 2 && !halves[1].empty? ? halves[1].split(":", -1) : []
    groups = head + tail
    ok = groups.all? { |g| g =~ V6_GROUP } && (halves.size == 2 ? groups.size <= 7 : groups.size == 8)
    fail!("#{bad} is not an IPv6 address") unless ok
    words = head.map { |g| g.to_i(16) } + ([0] * (8 - groups.size)) + tail.map { |g| g.to_i(16) }
    fail!("#{bad}: length must be #{MIN_LEN[:v6]} to 128") unless len >= MIN_LEN[:v6] && len <= 128
    masked = (0...8).map do |i|
      keep = len - (16 * i)
      if keep >= 16 then words[i]
      elsif keep <= 0 then 0
      else words[i] & (0xffff ^ ((1 << (16 - keep)) - 1))
      end
    end
    fail!("#{bad} has host bits set; the network is #{v6_text(masked)}/#{len}") unless masked == words
    [:v6, len == 128 ? v6_text(words) : "#{v6_text(words)}/#{len}"]
  end

  # RFC 5952 text: the longest run of two or more zero groups (the first on a
  # tie) becomes ::.
  def self.v6_text(words)
    best_at = nil
    best_len = 1
    i = 0
    while i < 8
      j = i
      j += 1 while j < 8 && words[j] == 0
      if j - i > best_len
        best_at = i
        best_len = j - i
      end
      i = j == i ? i + 1 : j
    end
    hex = words.map { |w| format("%x", w) }
    return hex.join(":") if best_at.nil?
    "#{hex[0...best_at].join(":")}::#{hex[(best_at + best_len)..-1].join(":")}"
  end

  def self.render(config)
    rows = FIXED.map { |name, ps| ["#{name} (always)", ps.map { |p| prefix(p, name) }] }
    config.keys.sort.each { |site| rows << [site, config[site]] }
    v4 = []
    v6 = []
    rows.each do |_, prefixes|
      prefixes.each { |family, text| (family == :v4 ? v4 : v6) << text }
    end
    width = rows.map { |name, _| name.size }.max
    listing = rows.map do |name, prefixes|
      shown = prefixes.empty? ? "(none)" : prefixes.map { |_, text| text }.join(" ")
      "#   #{name.ljust(width)}  #{shown}".rstrip
    end
    <<~NFT
      #!/usr/sbin/nft -f
      # Managed by setup cookbooks/eternal-terminal (lib/port_guard.rb); edits are
      # overwritten on the next converge. The sources come from
      # node[:eternal_terminal][:port_guard][:allowed_sources] plus the two fixed rows.
      #
      # et-port-guard: who may reach etserver on TCP 2022. etserver runs as root and
      # listens on 0.0.0.0:2022 and [::]:2022; TCP 2022 from any source not listed
      # here is dropped. Dropped, not rejected: the fleet's probes read a fast
      # refusal as "etserver is not listening" and a timeout as "filtered or asleep"
      # (cookbooks/self-heal-loops/files/self-heal-probe.sh, classify_port).
      #
      # Blast radius: the chain's policy is accept and every rule matches
      # `tcp dport 2022`, so no other port or protocol is affected. This file adds,
      # deletes and recreates only `inet et_port_guard`, in one transaction (the add
      # keeps the delete from failing on the first load, and the delete drops set
      # elements an older version of this file added). It never flushes the ruleset.
      # auto-merge lets the sets take overlapping prefixes from different sites.
      #
      # Allowed sources (anything arriving on lo is allowed too):
      #{listing.join("\n")}
      add table inet et_port_guard
      delete table inet et_port_guard

      table inet et_port_guard {
      \tset allowed_v4 {
      \t\ttype ipv4_addr
      \t\tflags interval
      \t\tauto-merge
      \t\telements = { #{v4.uniq.join(", ")} }
      \t}

      \tset allowed_v6 {
      \t\ttype ipv6_addr
      \t\tflags interval
      \t\tauto-merge
      \t\telements = { #{v6.uniq.join(", ")} }
      \t}

      \tchain input {
      \t\ttype filter hook input priority -10; policy accept;
      \t\ttcp dport 2022 iif "lo" accept
      \t\ttcp dport 2022 ip saddr @allowed_v4 accept
      \t\ttcp dport 2022 ip6 saddr @allowed_v6 accept
      \t\ttcp dport 2022 drop
      \t}
      }
    NFT
  end
end
