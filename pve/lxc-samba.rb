# frozen_string_literal: true
#
# Entry recipe for the samba LXC (CT 101): SMB share for [Media] read-only.
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines, the parameters and the order. What
# each role installs is in roles/<name>/.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-samba.rb

include_recipe "../cookbooks/functions/default"

fleet_legacy_entry(machine: "samba", roles: ["samba-server"])
