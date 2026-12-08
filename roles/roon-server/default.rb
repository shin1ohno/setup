# frozen_string_literal: true
#
# roon-server: Roon Server, with RAAT and SOOD multicast (cookbooks/lxc-roon). It
# runs in a privileged CT, where some Debian units fail on their systemd hardening
# directives; lxc-systemd-hardening-fix installs copies without them.
include_cookbook "lxc-roon"
include_cookbook "lxc-systemd-hardening-fix"
