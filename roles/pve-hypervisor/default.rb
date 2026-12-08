# frozen_string_literal: true
#
# pve-hypervisor: the baseline of a Proxmox VE host: the bridges, data disk
# mounts, resolver and break-glass tailscaled of cookbooks/pve-host, the SSH keys,
# and the fleet base roles/lxc-core that every LXC has too. role.json takes the
# service NIC and the data disks from the machine, because both are hardware
# facts.
#
# Package updates (cookbooks/apt-upgrades): the role's defaults keep the host
# observe only, also once the cookbook default turns auto (owner decision Q2 a).
# No unattended-upgrades or needrestart package, Unattended-Upgrade "0", and no
# list refresh of its own, because pve-daily-update.timer refreshes daily. The
# metric writer reports what is pending. Upgrades stay the owner's monthly
# `apt full-upgrade`.
include_cookbook "pve-host"

# The host's own private key and /root/.ssh/authorized_keys with the public keys
# of the operator seats in the host registry. Needs AWS credentials; on a fresh
# host without them the cookbook's require_external_auth gate skips with a
# warning, and the next apply after they are seeded catches up.
include_cookbook "ssh-keys"

include_role "lxc-core"
