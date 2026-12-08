# frozen_string_literal: true
#
# hydra-server: Ory Hydra, the OAuth 2.0 / OIDC server (cookbooks/lxc-hydra).
#
# admin_bind_host defaults to 0.0.0.0 in role.json because the consent app runs
# on another machine and calls the admin API for the login and consent flow; the
# cookbook's own default, loopback, breaks /consent/login. The bind is only the
# reachability: the admin port has no authentication, and the access control is
# the nftables source guard the cookbook installs
# (cookbooks/lxc-hydra/files/hydra-admin-guard.nft). It drops tcp/4445 from every
# source except loopback and the three addresses role.json derives: this machine
# (self_ip), the consent-app holder (consent_ip) and the observability-stack
# holder (monitoring_ip), whose uptime probe reads /health/alive.
include_cookbook "lxc-hydra"
