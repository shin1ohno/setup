# frozen_string_literal: true
#
# Entry point for Proxmox VE host bootstrap.
#
# This is intentionally separate from linux.rb — the PVE host runs a tiny
# subset of cookbooks (network bridges + arp-flux + minimal tailscaled).
# All workloads (Roon, samba, docker stacks, dev workspace) live inside
# LXC guests, each with its own entry recipe pve/lxc-*.rb, invoked via mitamae
# from inside the LXC after Terraform provisioning.
#
# A shim (role split phase 4): it names the machine's roles, and the engine
# (lib/fleet/converge.rb) adds the baselines (pve-hypervisor and elastic-agent
# on this kind of machine), the parameters and the order. What each role
# installs is in roles/<name>/.
#
# Auto-mitamae applies this file to the bare-metal hypervisor, network bridges
# included. Recovery from a misconfigured vmbr1 is via console / IPMI; a ZFS
# snapshot of rpool/ROOT/pve-1 before the first apply is the operator's pre-flight
# (zfs snapshot rpool/ROOT/pve-1@phase-3c-pre).
#
# Run after fresh PVE 9.x install (see ~/pve-auto-install/dist/pve-auto_9.1-1.iso):
#   ./bin/setup                     # Fetch mitamae binary
#   ./bin/mitamae local pve/pve-host.rb # Apply

include_recipe "../cookbooks/functions/default"

fleet_legacy_entry(
  machine: "pve-host",
  roles: ["dns-watchdog"],
  facts: { kind: "pve-host" },
  params: {
    "pve-hypervisor" => {
      # The `pro` Mac Pro 5,1 install exposes the onboard Intel NIC pair as
      # `nic0` (UP, used by the installer-created vmbr0 management bridge) and
      # `nic1` (DOWN, claimed here as vmbr1's LXC service LAN parent).
      service_nic: "nic1",
      # The same list as the fallback in cookbooks/pve-host (owner decision
      # Q20). Change both together.
      data_mounts: [
        {
          path: "/mnt/Media",
          uuid: "cceb11bc-9685-4932-aa2d-660b0827a2c5", # sdb1, 3.6 TB
          fstype: "ext4",
          options: "defaults,nofail,x-systemd.device-timeout=10s",
        },
        {
          path: "/mnt/data",
          uuid: "0a85e7ba-b61f-4f84-bef8-8101a760c82b", # sdc1, 1.8 TB
          fstype: "ext4",
          options: "defaults,nofail,x-systemd.device-timeout=10s",
        },
      ],
      # /etc/pve/lxc is a symlink to this directory. /etc/pve/priv (keys and
      # token secrets) stays out.
      backup_sources: ["/etc/pve/nodes/pro/lxc", "/etc/pve/storage.cfg", "/etc/pve/user.cfg"],
      backup_nonempty: ["/etc/pve/nodes/pro/lxc"],
    },
    # Tagged apart from the LXC fleet, so that Kibana isolates the hypervisor.
    "elastic-agent" => { tags: ["pve-host", "hypervisor"] },
  },
)
