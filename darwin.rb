# frozen_string_literal: true

include_recipe "cookbooks/functions/default"

# node[:setup] / node[:homebrew] are resolved once by cookbooks/host-profile
# (included via functions/default above) — no per-entry reverse_merge needed.

# Cut sudo prompts FIRST so every sudo-using resource below shares one auth.
# (macOS tty_tickets re-prompts per specinfra subshell; mac-sudo switches the
# apply user to a global timestamp + enables Touch ID.)
include_cookbook "mac-sudo"

# Foundation: ssh keys / AWS / gh credentials FIRST, before heavy installs.
# (dirs/profile bootstrap + homebrew + git + ssh + awscli + ssh-keys)
include_role "foundation"

# Include modular roles
include_role "core"
include_role "programming"
include_role "llm"
include_role "network"
include_role "extras"

# Legacy roles for backwards compatibility
include_role "manage" # Managed projects setup

# macOS-specific client setup (integrated from client role)
include_cookbook "mac-settings"
include_cookbook "mac-apps"
include_cookbook "macism"
include_cookbook "altserver"
include_cookbook "zed"
include_cookbook "dot-config-zed"
include_cookbook "herdr-app" # desktop app only; herdr / herdr-core come from roles/core above
include_cookbook "gpg-backup::darwin"
include_cookbook "remind"
include_cookbook "edge-agent::darwin"
include_cookbook "elastic-agent::darwin"
include_cookbook "macos-hub"
# File-memory mirror credentials + config; self-gates to mini / neo.
include_cookbook "memory-mirror"
# Chief of Staff ledger client config (M11); self-gates: only Macs listed in its
# mac_hosts get the personal config, every other Mac is skipped and stays on
# files, and a work Mac (work-pro) is skipped unless
# node[:cos_ledger_client][:work_backend] is set explicitly (M4w gates first).
include_cookbook "cos-ledger-client"

# Gate visibility report — must stay the LAST include so its compile phase
# runs after every require_external_auth gate has recorded its outcome.
include_cookbook "gate-report"

