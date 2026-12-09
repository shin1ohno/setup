# frozen_string_literal: true
#
# cos-ledger-client: the Chief of Staff ledger client config and the 5-minute
# shadow-import timer (design 5898e407e00a4d22, M5) for the workstation user.
# An unattended converge runs as root; the cookbook resolves the workstation
# user itself. Assigning this role to a machine starts its import loop.
include_cookbook "cos-ledger-client"
