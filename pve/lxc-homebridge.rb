# frozen_string_literal: true
#
# Entry recipe for the homebridge LXC (CT 120): Homebridge + the ECHONET Lite
# aircon plugin, exposing the bedroom / JIN's room Panasonic Eolia units to
# HomeKit. See cookbooks/lxc-homebridge.
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines, the parameters and the order. What
# each role installs is in roles/<name>/.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-homebridge.rb

include_recipe "../cookbooks/functions/default"

fleet_legacy_entry(
  machine: "homebridge",
  roles: ["homebridge"],
  params: {
    "lxc-base" => {
      # Named one by one: the rest of the storage path holds the UI's credentials
      # (auth.json, .uix-secrets, backups/) and the installed plugins.
      backup_sources: [
        "/var/lib/homebridge/persist",
        "/var/lib/homebridge/accessories",
        "/var/lib/homebridge/matter",
        "/var/lib/homebridge/config.json",
        "/var/lib/homebridge/echonet-lite-plus-devices.json",
      ],
      backup_nonempty: ["/var/lib/homebridge/persist"],
    },
  },
)
