# frozen_string_literal: true
#
# elasticsearch-node: one master, data and ingest node of the Elasticsearch
# cluster (cookbooks/lxc-elasticsearch). role.json derives the node name from the
# machine key and the transport host from the machine's own address.
#
# Package updates (cookbooks/apt-upgrades), inert while the machine is in observe
# mode:
#   apt_upgrades_on_calendar       this node's apt-daily-upgrade window. Required,
#                                  and different on every node, so that no two
#                                  nodes upgrade at the same time
#   apt_upgrades_randomized_delay  15 minutes, well inside the gap between windows
#   apt_upgrades_es_gate           a run starts only while the cluster is green
#                                  with a scrape newer than this machine's boot
#
# observe.agent_inputs: the holder's elastic-agent collects its OWN node and
# node_stats (scope: node) for Kibana Stack Monitoring. The observability-stack
# holder collects the cluster-level metricsets and Kibana.

# Debian 13 minimal LXC bootstrap packages. Must precede awscli and any cookbook
# that uses jq, unzip or gpg --dearmor. Skipped when all six are installed.
execute "install bootstrap deps" do
  command "apt-get update -qq && apt-get install -y gnupg unzip ca-certificates curl jq python3"
  not_if "dpkg -s gnupg unzip ca-certificates curl jq python3 >/dev/null 2>&1"
end

include_cookbook "lxc-elasticsearch"
