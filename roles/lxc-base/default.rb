# frozen_string_literal: true
#
# lxc-base: the baseline of every managed LXC. roles/lxc-core holds the
# cookbooks; it stays a bundle of its own because the PVE host includes it too.
# The journald parameters in role.json land in node[:lxc_journald]
# (cookbooks/lxc-mask-unsupported-units).
include_role "lxc-core"
