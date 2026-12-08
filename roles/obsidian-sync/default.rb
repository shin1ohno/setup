# frozen_string_literal: true
#
# obsidian-sync: syncs the Obsidian vault with rclone from a systemd user timer
# (cookbooks/obsidian_file_sync). An operator creates the rclone remote on the
# holder.
include_cookbook "obsidian_file_sync"
