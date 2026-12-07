# frozen_string_literal: true
#
# self-heal-observer: read-only loop that turns Elasticsearch and Kibana state
# into self-heal findings. Like fleet-orchestrator, it writes a textfile metric
# into the directory lxc-base creates, so its order (410) is after lxc-base.
include_cookbook "self-heal-observer"
