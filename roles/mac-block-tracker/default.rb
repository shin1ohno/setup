# frozen_string_literal: true
#
# mac-block-tracker: keeps one Mac inside the router's MAC block while its
# Private Wi-Fi Address rotates. home-monitor mac-block-tracker.tf declares the
# block's slot and the IAM user.
include_cookbook "mac-block-tracker"
