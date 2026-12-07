# frozen_string_literal: true
#
# self-heal-loops: cron runners for the self-heal create and resolve loops.
# They need interactive claude credentials, gh repo scope and reach into the
# fleet, so the cookbook checks for the one machine that has them; role split
# phase 8 removes that check. See docs/self-heal-github-issues-plan.md.
include_cookbook "self-heal-loops"
