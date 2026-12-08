# frozen_string_literal: true
#
# Entry recipe for the dns-resolver LXC (CT 118): unbound LAN DNS resolver for
# 192.168.1.0/24. Replaces the RTX1210 forwarder, which does not serve TCP/53 —
# RFC 7766 TCP fallback on truncated responses fails there, breaking Linux name
# resolution.
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines, the parameters and the order. What
# each role installs is in roles/<name>/.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-dns-resolver.rb

include_recipe "../cookbooks/functions/default"

fleet_legacy_entry(machine: "dns-resolver", roles: ["dns-resolver"])
