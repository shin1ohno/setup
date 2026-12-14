# frozen_string_literal: true

# Entry for work-claude: the container on work-pro (apple/container) that runs
# the interactive Claude Code, herdr/hc, the Chief of Staff and its workers.
# mitamae runs inside the container as the owner's user, never as root; the
# image's sudo shim runs a `sudo -H -u <self>` wrapper and refuses every other
# form, and the image (not this entry) installs the packages. Claude Code is
# the native build claude-code/default.rb installs into the home volume, where
# it updates itself. Like claude-cloud.rb, it lists only the cookbooks it needs.
#
# Label gates that keep root, systemd and personal-MCP recipes out of this
# entry (node[:profile][:label] == "work-claude", resolved by host-profile):
#   claude-code/default.rb       skips include_platform_cookbook "mcp"
#                                (servers.yml, awscli, the `sudo -- env` wrapper)
#   session-search/linux.rb      returns before the systemd user units
#   codex-cli, antigravity-cli   skip the servers.yml MCP renders
# bin/test-claude-container-reach walks this entry's includes and fails on any
# reachable package install, sudo/systemctl/launchctl or root resource the
# image and those gates do not cover. Do not set node[:codex_cli][:remote_control]
# here: that recipe needs systemd user units.
include_recipe "cookbooks/functions/default"

# roles/programming sets this on the full entries; this entry skips that role.
node.reverse_merge!(nodejs: { versions: %w(lts) })

include_cookbook "mise"
include_cookbook "nodejs"
include_cookbook "claude-code"
include_cookbook "herdr"
include_cookbook "herdr-core"
include_cookbook "pstack"
include_platform_cookbook "session-search"
include_platform_cookbook "git"
include_cookbook "codex-cli"
include_cookbook "antigravity-cli"
include_cookbook "gws"
include_cookbook "notion"
