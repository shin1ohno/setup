# frozen_string_literal: true
#
# Entry recipe for the hydra LXC (CT 106): Ory Hydra OAuth 2.0 / OIDC server
# (native Go binary + systemd unit, Aurora DSN from SSM).
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines, the parameters and the order. What
# each role installs is in roles/<name>/.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-hydra.rb

include_recipe "../cookbooks/functions/default"

# The addresses the admin port's source guard allows (roles/hydra-server).
# IP source of truth: home-monitor/contracts/devices.json.
fleet_legacy_entry(
  machine: "hydra",
  roles: ["hydra-server"],
  facts: {
    ip: "192.168.1.71",
    peers: {
      "consent-app" => { key: "consent", ip: "192.168.1.75" },
      "observability-stack" => { key: "monitoring", ip: "192.168.1.76" },
    },
  },
)
