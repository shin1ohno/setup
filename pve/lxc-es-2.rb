# frozen_string_literal: true
#
# Entry recipe for the es-2 LXC (CT 114): Elasticsearch master+data+ingest
# node, member of the 3-node cluster (es-0/1/2). See pve/lxc-es-0.rb for
# notes — this file differs only in node_name / transport_host.

execute "install bootstrap deps" do
  command "apt-get update -qq && apt-get install -y gnupg unzip ca-certificates curl jq python3"
  not_if "dpkg -s gnupg unzip ca-certificates curl jq python3 >/dev/null 2>&1"
end

include_recipe "../cookbooks/functions/default"

# transport_host == this node's own LAN IP, resolved once by
# cookbooks/host-profile from its offline FLEET table (canonical source:
# home-monitor contracts/devices.json). Fail fast if the hostname didn't
# match a FLEET es-* entry rather than binding ES transport to nil.
es_ip = node[:profile][:ip]
raise "lxc-es-2: node[:profile][:ip] nil for hostname '#{node[:profile][:hostname]}' — add an es-2 entry to cookbooks/host-profile FLEET" unless es_ip
# apt_upgrades (cookbooks/apt-upgrades): this node's apt-daily-upgrade window,
# distinct from the other two ES nodes (04:00 / 05:30 / 07:00, 15 min random
# delay), and the gate's cluster check: a run starts only while the cluster is
# green with a scrape newer than this CT's boot. Inert while the node is in
# observe mode. Must stay before lxc_entry (first-wins).
node.reverse_merge!(
  elasticsearch: {
    node_name: "es-2",
    transport_host: es_ip,
  },
  apt_upgrades: {
    timer: { on_calendar: "*-*-* 07:00", randomized_delay: "15m" },
    es_gate: true,
  }
)

include_cookbook "lxc-elasticsearch"
# enable_es_node_monitoring_integration: this node's elastic-agent collects
# its OWN node + node_stats (scope: node) for Kibana Stack Monitoring. The
# cluster-level ES metricsets + Kibana are collected centrally on CT 111.
lxc_entry(
  tags: ["lxc", "elasticsearch", "es-2"],
  elastic_agent_extra: { enable_es_node_monitoring_integration: true },
)
