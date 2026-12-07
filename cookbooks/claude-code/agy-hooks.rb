# frozen_string_literal: true

# Deploy Antigravity CLI (agy) lifecycle hooks (~/.gemini/config/hooks.json)
# for Chief of Staff controllers (Stop watch guard) and workers (state-<n>.json).
# Owned by claude-code (OQ8) because the hook scripts and ruby-shim live here.
#
# Guarded on ~/.gemini/config existing so hosts without agy stay untouched.
# A differing file not written by this recipe is moved aside with a timestamp,
# never overwritten (same pattern as cookbooks/antigravity-cli/default.rb).
gemini_config = "#{node[:setup][:home]}/.gemini/config"
hooks_path = "#{gemini_config}/hooks.json"
source_path = File.expand_path("files/agy/hooks.json", File.dirname(__FILE__))
managed_copy = "#{node[:setup][:root]}/agy-hooks.managed.json"

execute "preserve differing ~/.gemini/config/hooks.json" do
  command "mv #{hooks_path} #{hooks_path}.pre-cos-hooks.$(date +%Y%m%d%H%M%S)"
  only_if "test -d #{gemini_config} && (test -f #{hooks_path} || test -L #{hooks_path}) && " \
          "! cmp -s #{source_path} #{hooks_path} && " \
          "! cmp -s #{managed_copy} #{hooks_path} 2>/dev/null"
end

remote_file hooks_path do
  source "files/agy/hooks.json"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "600"
  only_if "test -d #{gemini_config}"
end

directory node[:setup][:root] do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  only_if "test -d #{gemini_config}"
end

remote_file managed_copy do
  source "files/agy/hooks.json"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "600"
  only_if "test -d #{gemini_config}"
end
