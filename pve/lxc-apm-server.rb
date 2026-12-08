# frozen_string_literal: true
#
# Entry recipe for CT 116 apm-server: standalone Elastic APM Server for
# OTLP ingestion from 4 home-fleet services (weave-server, edge-agent,
# roon-mcp, ai-memory-auth-proxy).
#
# A shim (role split phase 4): it names the machine's role, and the engine
# (lib/fleet/converge.rb) adds the order and the gate report. What the role
# installs is in roles/apm-server/.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-apm-server.rb

include_recipe "../cookbooks/functions/default"

# baselines: false keeps this CT without lxc-base and elastic-agent. It is not in
# the auto-mitamae hosts.json either, so it converges only by hand.
fleet_legacy_entry(machine: "apm-server", roles: ["apm-server"], baselines: false)
