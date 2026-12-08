# frozen_string_literal: true
#
# consent-app: Hydra's consent app, with the Google OAuth login, the DCR proxy and
# the consent UI (cookbooks/lxc-consent). It calls the hydra-server holder's admin
# API; a machine of its own keeps ZFS rollback per service.
include_cookbook "lxc-consent"
