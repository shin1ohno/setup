# frozen_string_literal: true
#
# subnet-router: the Tailscale subnet router, which advertises the LAN to the
# tailnet and carries the AWS VPC tunnel (cookbooks/lxc-pro-router). It is not the
# LAN's gateway, so a bad converge breaks only the Tailscale path.
#
# `tailscale up` is not part of this role: an operator fetches the auth key and
# sets the tag (see the log_warn hint in the cookbook).
include_cookbook "lxc-pro-router"
