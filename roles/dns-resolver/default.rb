# frozen_string_literal: true
#
# dns-resolver: unbound, the DNS resolver of the LAN (cookbooks/unbound). It serves
# TCP/53, which the router's forwarder does not: without it the TCP retry after a
# truncated answer (RFC 7766) fails and breaks name resolution on Linux.

# awscli comes first: unbound fetches its home.local records in an SSM gate, and
# the baselines after this role (the orchestrator key, the elastic-agent secrets)
# have such gates too. Without `aws` on PATH an unattended converge skips them.
include_cookbook "awscli::linux"
include_cookbook "unbound"
