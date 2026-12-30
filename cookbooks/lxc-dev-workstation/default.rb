# frozen_string_literal: true
#
# lxc-dev-workstation: developer workstation LXC pattern.
#
# A long-lived LXC that re-applies linux.rb's modular role set so SSH
# sessions get the same shell ergonomics (profile.d / fzf-tab / mise /
# lazygit / tmux resurrect etc.) as the bare-metal box. Hardware-coupled
# cookbooks (bluez / zeroconf / broadcom-wifi / edge-agent / roon-server)
# are intentionally absent — a developer LXC does not own physical
# hardware.
#
# Per-host customization is driven by node[:lxc_dev]:
#   hostname           — short hostname (defaults to `hostname -s`)
#   tailscale_tag      — tag:* assertion (defaults to "tag:dev-host")
#   tailscale_ssm_key  — SSM parameter path for the tailscale auth-key
#                        (defaults to "/tailscale/<hostname>-auth-key")
#
# Entry recipes (e.g. lxc-pro-dev.rb) set those attributes before
# include_cookbook "lxc-dev-workstation".

# functions + node[:setup] seeded by the entry recipe.
# Cookbooks must be invoked via that entry, not directly with
# `mitamae local cookbooks/lxc-dev-workstation/default.rb`.

# Defaults — entry recipes can override any of these via reverse_merge!.
detected_hostname = run_command("hostname -s", error: false).stdout.strip
node.reverse_merge!(
  lxc_dev: {
    hostname: detected_hostname,
    tailscale_tag: "tag:dev-host",
    tailscale_ssm_key: nil,
  }
)
lxc_hostname = node[:lxc_dev][:hostname]
tailscale_tag = node[:lxc_dev][:tailscale_tag]

# Phase B-4: resolve tailscale_ssm_key from /host-registry/outputs/ssm-paths
# instead of hardcoding the template here. Falls back to the historical
# hardcoded template if the SSM read fails (fresh LXC, IAM grant pending).
# Explicit override via node[:lxc_dev][:tailscale_ssm_key] still wins.
ssh_keys_config = JSON.parse(File.read(File.join(File.dirname(__FILE__), "..", "ssh-keys", "files", "aws-config.json")))
aws_profile     = ssh_keys_config["aws_profile"]
aws_region      = ssh_keys_config["aws_region"]

tailscale_ssm_key = node[:lxc_dev][:tailscale_ssm_key] || begin
  raw = `aws ssm get-parameter --name /host-registry/outputs/ssm-paths --query Parameter.Value --output text --profile #{aws_profile} --region #{aws_region} 2>/dev/null`.strip
  tmpl = raw.empty? ? nil : JSON.parse(raw)["tailscale_auth_key_template"]
  if tmpl
    tmpl.sub("{hostname}", lxc_hostname)
  else
    MItamae.logger.warn("lxc-dev-workstation: /host-registry/outputs/ssm-paths fetch failed; falling back to /tailscale/#{lxc_hostname}-auth-key")
    "/tailscale/#{lxc_hostname}-auth-key"
  end
end

# Common LXC user provisioning (shin1ohno + sudo + ssh authorized_keys).
include_cookbook "lxc-shared-user"

# The pve-bootstrap-ssm profile this machine's cookbooks read through is
# seeded by the operator (bin/bootstrap-lxc-creds --stdin, role split phase 1:
# this machine's own fleet/pro-dev principal). The former aws-credentials
# include fetched the shared user's key from SSM with that same profile, which
# the shared user may not read: under the runner it only produced an hourly
# AccessDenied on /home-monitor/iam/pve-bootstrap-ssm/access-key-id.

# Full development environment, mirrors linux.rb's modular role set
# minus server/mcp-server/edge-agent/roon-server/roon-mcp which live
# in their own LXCs. The core role pulls in ssh-keys, which finds the
# operator-seeded pve-bootstrap-ssm profile.
include_role "core"
include_role "programming"
include_role "llm"
include_role "extras"
include_role "manage"
include_role "network"

# Independent tailscaled. ssh-keys (already pulled in via core) handles
# the private key fetch from /ssh-keys/devices/<hostname>/private.
# Static ::linux — this cookbook is linux-only (cookbooks/lxc-dev-workstation/
# platform), so it names the per-OS recipe directly rather than dispatching.
include_cookbook "tailscale::linux"
include_cookbook "ssh-keys"

# Sandbox dependencies (bubblewrap, socat) for the Claude Code and Codex
# agents this workstation runs; linux.rb includes it on bare metal.
include_cookbook "bwrap-userns"

# Keep SSH on OpenSSH (authorized_keys) so MagicDNS connections do not hit
# Tailscale SSH check prompts when clients (e.g. yebisu) use public-key auth.
execute "disable Tailscale SSH on #{lxc_hostname}" do
  command "sudo tailscale set --ssh=false"
  only_if "tailscale debug prefs 2>/dev/null | grep -q '\"RunSSH\": true'"
end

local_ruby_block "log lxc-dev-workstation tailscale up hint" do
  block do
    state = `tailscale status --json 2>/dev/null`
    if state.empty? || state.include?('"BackendState":"NeedsLogin"')
      MItamae.logger.warn(<<~MSG)
        lxc-dev-workstation (#{lxc_hostname}): tailscaled installed but not authenticated. Run:
          sudo tailscale up \\
            --auth-key=$(aws ssm get-parameter --name #{tailscale_ssm_key} --with-decryption --query Parameter.Value --output text) \\
            --advertise-tags=#{tailscale_tag} \\
            --hostname=#{lxc_hostname} \\
            --accept-routes
      MSG
    end
  end
end
