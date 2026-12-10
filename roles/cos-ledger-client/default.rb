# frozen_string_literal: true
#
# cos-ledger-client: the Chief of Staff ledger client config (design 5898e407e00a4d22).
# On a personal Linux host it renders the personal config and the 5-minute shadow-import timer (M5): assigning
# this role there starts its import loop. On a work-boundary host (work-pro, sh1-cloud, work-claude, or
# node[:cos_ledger_client][:boundary] "work") it renders only a local SQLite config (M4w): no AWS access, no
# timer. An unattended converge runs as root; the cookbook resolves the workstation user itself.
include_cookbook "cos-ledger-client"
