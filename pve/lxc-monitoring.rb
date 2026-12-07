# frozen_string_literal: true
#
# Entry recipe for the monitoring LXC (CT 111): the fleet's Prometheus and
# Grafana stack, the ssh-push orchestrator and the self-heal observer.
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines, the parameters and the order. What
# each role installs is in roles/<name>/.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-monitoring.rb

# Service LXCs do not include the ssh-keys cookbook — login keys are
# injected at LXC provision time via the home-monitor terraform
# `local.ssh_devices` for_each loop (matches pve/lxc-weave.rb /
# pve/lxc-hydra.rb convention). Operator direct SSH
# uses the SSM-stored private key for /ssh-keys/devices/monitoring/private.

include_recipe "../cookbooks/functions/default"

fleet_legacy_entry(
  machine: "monitoring",
  roles: ["observability-stack", "fleet-orchestrator", "self-heal-observer"],
)
