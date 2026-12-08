# frozen_string_literal: true
#
# homebridge: Homebridge with the ECHONET Lite aircon plugin
# (cookbooks/lxc-homebridge). No docker-engine: the official deb bundles its own
# Node runtime and ships a systemd unit, so the role needs no nesting.
#
# apt_upgrades_package_blacklist in role.json (cookbooks/apt-upgrades, owner
# decision Q10 a): the homebridge package is upgraded by hand
# (UPDATE_HOMEBRIDGE_FORCE=1 apt-get install --only-upgrade homebridge, then
# cookbooks/apt-upgrades/files/apt-upgrades-check-homebridge.sh). The blacklist
# keeps a later origin pattern from picking it up and needrestart from restarting
# it.
include_cookbook "lxc-homebridge"
