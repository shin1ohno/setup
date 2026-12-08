# frozen_string_literal: true
#
# Entry recipe for the es-0 LXC (CT 112): Elasticsearch master+data+ingest
# node, member of the 3-node cluster (es-0/1/2).
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines, the parameters and the order. What
# each role installs is in roles/<name>/.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-es-0.rb

include_recipe "../cookbooks/functions/default"

# transport_host == this node's own LAN IP, resolved once by
# cookbooks/host-profile from its offline FLEET table (canonical source:
# home-monitor contracts/devices.json). Fail fast if the hostname didn't
# match a FLEET es-* entry rather than binding ES transport to nil.
es_ip = node[:profile][:ip]
raise "lxc-es-0: node[:profile][:ip] nil for hostname '#{node[:profile][:hostname]}' — add an es-0 entry to cookbooks/host-profile FLEET" unless es_ip

fleet_legacy_entry(
  machine: "es-0",
  roles: ["elasticsearch-node"],
  facts: { ip: es_ip },
  params: {
    # Distinct from the other two ES nodes (04:00 / 05:30 / 07:00).
    "elasticsearch-node" => { apt_upgrades_on_calendar: "*-*-* 04:00" },
    "elastic-agent" => { tags: ["lxc", "elasticsearch", "es-0"] },
  },
)
