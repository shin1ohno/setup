# frozen_string_literal: true
#
# dns-watchdog: restarts the LAN resolver's unbound from outside its CT
# (cookbooks/unbound-watchdog). It runs on the PVE host because an unbound that is
# active but sends no replies on eth0 (the wedge of 2026-05-31) is invisible to a
# probe inside the CT; the host probes the resolver over the LAN and restarts
# unbound via `pct exec`.
#
# Its order (400) puts it after roles/lxc-core, whose node-exporter reads the
# metrics it writes, and after gate-report.
include_cookbook "unbound-watchdog"
