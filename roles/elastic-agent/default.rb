# frozen_string_literal: true
#
# elastic-agent: ships the machine's logs and metrics to the Elasticsearch
# cluster; a baseline of every managed LXC and PVE host. The tags and the
# enable_*_integration switches in node[:elastic_agent] come from the slice:
# [kind, key] plus observe.agent_tags of the machine's roles (or the machine's
# own tags), and observe.agent_inputs of those roles.
#
# The role runs on linux only, so the per-OS recipe is named here.
include_cookbook "elastic-agent::linux"
