# frozen_string_literal: true
#
# fleet-orchestrator: pushes converges to the fleet over ssh. It writes
# auto-mitamae.prom into node-exporter's textfile directory, which lxc-base
# creates, so its order (400) is after lxc-base (200).
include_cookbook "auto-mitamae-orchestrator"
