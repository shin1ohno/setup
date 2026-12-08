# frozen_string_literal: true
#
# Entry recipe for the consent LXC (CT 110): Hydra consent app — Google
# OAuth login + DCR proxy + consent UI rendering. Tightly coupled to
# hydra LXC (admin API on node[:hydra_server][:lan_host]:4445, default
# hydra.home.local:4445) but isolated for per-service ZFS rollback
# granularity.
#
# RAM 0.5 GiB / CPU 1.
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines, the parameters and the order. What
# each role installs is in roles/<name>/.
#
# Run inside the LXC after the Terraform layer has provisioned it:
#   apt-get install -y git curl ca-certificates sudo
#   git clone https://github.com/shin1ohno/setup.git /root/setup
#   cd /root/setup && ./bin/setup
#   ./bin/mitamae local pve/lxc-consent.rb

include_recipe "../cookbooks/functions/default"

fleet_legacy_entry(machine: "consent", roles: ["consent-app"])
