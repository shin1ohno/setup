# frozen_string_literal: true
#
# Entry recipe for the es-1 LXC (CT 113): Elasticsearch master+data+ingest
# node, member of the 3-node cluster (es-0/1/2). A shim; see pve/lxc-es-0.rb for
# notes — this file differs only in the machine, its window and its tags.

include_recipe "../cookbooks/functions/default"

# transport_host == this node's own LAN IP, resolved once by
# cookbooks/host-profile from its offline FLEET table (canonical source:
# home-monitor contracts/devices.json). Fail fast if the hostname didn't
# match a FLEET es-* entry rather than binding ES transport to nil.
es_ip = node[:profile][:ip]
raise "lxc-es-1: node[:profile][:ip] nil for hostname '#{node[:profile][:hostname]}' — add an es-1 entry to cookbooks/host-profile FLEET" unless es_ip

fleet_legacy_entry(
  machine: "es-1",
  roles: ["elasticsearch-node"],
  facts: { ip: es_ip },
  params: {
    # Distinct from the other two ES nodes (04:00 / 05:30 / 07:00).
    "elasticsearch-node" => { apt_upgrades_on_calendar: "*-*-* 05:30" },
    "elastic-agent" => { tags: ["lxc", "elasticsearch", "es-1"] },
  },
)
