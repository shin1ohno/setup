# frozen_string_literal: true
#
# Entry recipe for the kibana LXC (CT 115): Kibana 8.x — log analytics UI
# for the 3-node ES cluster.
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines, the parameters and the order. What
# each role installs is in roles/<name>/.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-kibana.rb

include_recipe "../cookbooks/functions/default"

fleet_legacy_entry(machine: "kibana", roles: ["kibana"])
