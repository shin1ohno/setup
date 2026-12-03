# frozen_string_literal: true

# Claude Code is Anthropic's agentic coding tool for the terminal
# Installed via native installer (https://code.claude.com/docs/en/setup)

# mcp is a per-OS split cookbook (macOS also renders Claude Desktop's config);
# claude-code itself runs on both, so dispatch rather than naming one recipe.
include_platform_cookbook "mcp"

claude_path = "#{node[:setup][:home]}/.local/bin/claude"
profile_dir = "#{node[:setup][:root]}/profile.d"

# Remove legacy profile that aliases claude to mise shim
file "#{profile_dir}/50-claude-code.sh" do
  action :delete
end

# Remove claude-code from mise: global config, install tracking, and installs
mise_installs_toml = "#{node[:setup][:home]}/.local/share/mise/installs/.mise-installs.toml"
execute "remove claude-code from mise" do
  user node[:setup][:user]
  command <<~SH
    $HOME/.local/bin/mise unuse --global "npm:@anthropic-ai/claude-code@latest" 2>/dev/null
    $HOME/.local/bin/mise uninstall --all npm:@anthropic-ai/claude-code 2>/dev/null
    $HOME/.local/bin/mise uninstall --all claude 2>/dev/null
    rm -rf $HOME/.local/share/mise/installs/claude
    rm -rf $HOME/.local/share/mise/installs/npm-anthropic-ai-claude-code
    python3 -c "
import re
f = '#{mise_installs_toml}'
t = open(f).read()
t = re.sub(r'\\[claude\\]\\n(?:(?!\\[)[^\\n]*\\n)*\\n?', '', t)
t = re.sub(r'\\[npm-anthropic-ai-claude-code\\]\\n(?:(?!\\[)[^\\n]*\\n)*\\n?', '', t)
open(f,'w').write(t)
" 2>/dev/null
  SH
  only_if "grep -qE '^\\[claude\\]$|^\\[npm-anthropic-ai-claude-code\\]$' #{mise_installs_toml} 2>/dev/null || grep -q 'claude-code' $HOME/.config/mise/config.toml 2>/dev/null"
end

# Remove claude-code installed as npm global under mise-managed node
execute "remove claude-code from mise node globals" do
  user node[:setup][:user]
  command "find $HOME/.local/share/mise/installs/node -name claude -path '*/bin/claude' -delete 2>/dev/null; rm -rf $HOME/.local/share/mise/installs/node/*/lib/node_modules/@anthropic-ai/claude-code"
  only_if "find $HOME/.local/share/mise/installs/node -name claude -path '*/bin/claude' 2>/dev/null | grep -q claude"
end

# Remove claude-code from volta if previously installed
execute "remove claude-code from volta" do
  user node[:setup][:user]
  command "$HOME/.volta/bin/volta uninstall @anthropic-ai/claude-code 2>/dev/null; rm -f $HOME/.volta/bin/claude"
  only_if "test -f $HOME/.volta/bin/claude"
end

# Install Claude Code via native installer
execute "install claude-code via native installer" do
  user node[:setup][:user]
  command "curl -fsSL https://claude.ai/install.sh | bash"
  not_if "test -f #{claude_path}"
end

directory "#{node[:setup][:home]}/.claude" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

# Register official plugin marketplaces. Idempotent via not_if checking known_marketplaces.json.
# Marketplace registration must precede settings.json deploy so that enabledPlugins entries resolve.
known_marketplaces = "#{node[:setup][:home]}/.claude/plugins/known_marketplaces.json"

execute "register claude-plugins-official marketplace" do
  user node[:setup][:user]
  command "#{claude_path} plugin marketplace add anthropics/claude-plugins-official"
  not_if "test -f #{known_marketplaces} && grep -q claude-plugins-official #{known_marketplaces}"
end

execute "register anthropic-agent-skills marketplace" do
  user node[:setup][:user]
  command "#{claude_path} plugin marketplace add anthropics/skills"
  not_if "test -f #{known_marketplaces} && grep -q anthropic-agent-skills #{known_marketplaces}"
end

execute "register saladdays-skills marketplace" do
  user node[:setup][:user]
  command "#{claude_path} plugin marketplace add saladdays/agent-skills"
  not_if "test -f #{known_marketplaces} && grep -q saladdays-skills #{known_marketplaces}"
end

execute "register openai-codex marketplace" do
  user node[:setup][:user]
  command "#{claude_path} plugin marketplace add openai/codex-plugin-cc"
  not_if "test -f #{known_marketplaces} && grep -q openai-codex #{known_marketplaces}"
end

# crit — local-first code review tool (crit.md). The `crit` binary is installed
# by the crit cookbook (mise ubi); this registers its Claude Code plugin, which
# is enabled via enabledPlugins in files/settings.json (crit@crit).
execute "register crit marketplace" do
  user node[:setup][:user]
  command "#{claude_path} plugin marketplace add tomasz-tomczyk/crit"
  not_if "test -f #{known_marketplaces} && grep -q '\"crit\"' #{known_marketplaces}"
end

# fractal — hierarchical agent loops (plasma.ai). The fractal/wiki CLIs are
# installed by the fractal cookbook (mise pipx); this registers the plasma
# marketplace, whose plugin is enabled via enabledPlugins (fractal@plasma).
execute "register plasma marketplace" do
  user node[:setup][:user]
  command "#{claude_path} plugin marketplace add plasma-ai/plugins"
  not_if "test -f #{known_marketplaces} && grep -q '\"plasma\"' #{known_marketplaces}"
end

remote_file "#{node[:setup][:home]}/.claude/CLAUDE.md" do
  source "files/CLAUDE.md"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  action :create
end

# Shared instruction layer read by both agents: CLAUDE.md imports it with
# `@~/.agents/AGENTS.md`, and the codex-cli cookbook links ~/.codex/AGENTS.md to it.
directory "#{node[:setup][:home]}/.agents" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

remote_file "#{node[:setup][:home]}/.agents/AGENTS.md" do
  source "files/AGENTS.md"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  action :create
end

# Status line: coralline (Powerlevel10k-inspired). Vendored + pinned to commit
# 04808390 (2026-06-14). Local-only renderer (jq + git), no network/API.
# Layout: statusline.sh + themes/<name>.conf under ~/.claude/coralline/, with the
# user config at ~/.claude/coralline.conf. The settings.json statusLine command
# is set below after the merge so the home path is correct per-host.
directory "#{node[:setup][:home]}/.claude/coralline" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

directory "#{node[:setup][:home]}/.claude/coralline/themes" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

remote_file "#{node[:setup][:home]}/.claude/coralline/statusline.sh" do
  source "files/coralline/statusline.sh"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

%w(claude-coral nord).each do |theme_name|
  remote_file "#{node[:setup][:home]}/.claude/coralline/themes/#{theme_name}.conf" do
    source "files/coralline/themes/#{theme_name}.conf"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

remote_file "#{node[:setup][:home]}/.claude/coralline.conf" do
  source "files/coralline/coralline.conf"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  action :create
end

# Remove the legacy custom statusline (superseded by coralline above).
file "#{node[:setup][:home]}/.claude/statusline-command.sh" do
  action :delete
end

# Merge managed keys into settings.json, preserving unmanaged keys (e.g. mcpServers)
# Deep-merges `permissions` so machine-specific allow/deny entries are preserved
#
# `model` is deliberately NOT in files/settings.json: the shallow merge below lets
# managed win on every top-level key, so pinning the model here rolls the live
# value back on each apply (2026-09-16: live claude-fable-5-1[1m] vs managed
# claude-fable-5[1m]). Model generation is owned by the live file; re-adding the
# key means chasing it in the cookbook every time the generation changes.
settings_path = "#{node[:setup][:home]}/.claude/settings.json"
managed_file  = File.join(File.dirname(__FILE__), "files", "settings.json")

managed  = JSON.parse(File.read(managed_file))
existing = File.exist?(settings_path) ? (JSON.parse(File.read(settings_path)) rescue {}) : {}

# Shallow merge for all top-level keys (managed wins)
merged = existing.merge(managed)

# Deep merge for permissions: union the allow and deny arrays
if existing.key?("permissions") && managed.key?("permissions")
  %w[allow deny].each do |key|
    existing_entries = existing.dig("permissions", key) || []
    managed_entries  = managed.dig("permissions", key) || []
    merged["permissions"][key] = (existing_entries | managed_entries)
  end
end

# Deep merge for enabledPlugins: preserve plugins enabled OUTSIDE the managed set
# (e.g. the work-overlay overlay's pjmem, or any manually-enabled plugin) instead
# of clobbering them. The shallow merge above replaces the whole enabledPlugins
# map with the managed one; re-merge so managed entries still win on conflict (the
# managed set stays enforced) while live-only entries survive. Same spirit as the
# permissions union: this map only grows — a plugin is not disabled by removing it
# from the managed set (disable it explicitly if needed).
if existing["enabledPlugins"].is_a?(Hash) && managed["enabledPlugins"].is_a?(Hash)
  merged["enabledPlugins"] = existing["enabledPlugins"].merge(managed["enabledPlugins"])
end

# Status line: force coralline with an absolute, per-host command. The static
# files/settings.json value cannot interpolate $HOME, so set it here so every
# platform resolves the correct home (a Linux path was previously hardcoded).
merged["statusLine"] = {
  "type" => "command",
  "command" => "bash #{node[:setup][:home]}/.claude/coralline/statusline.sh",
  "refreshInterval" => 10,
}

# sensitive: the content is the LIVE file re-merged, and the shallow merge above
# replaces `env` and `hooks` wholesale. A value added to the live `env` (an API
# key set through Claude Code's own settings, say) is therefore dropped on the
# next apply and printed as a `-` line of mitamae's INFO-level diff, and
# unmanaged keys such as mcpServers headers show up as context lines. On
# pro-dev that diff goes into the unattended auto-mitamae runner log
# (bin/lint-cookbooks check 15).
file settings_path do
  content JSON.pretty_generate(merged) + "\n"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  sensitive true
end

# Deploy hook scripts
directory "#{node[:setup][:home]}/.claude/hooks" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

# git-command.rb is not a hook: it is the Bash-command parser that
# pre-commit-test.rb and block-co-authored-by.rb load with require_relative, so
# it ships next to them (listed first, ahead of its users) and is not wired in
# settings.json.
%w(git-command.rb pre-commit-test.rb format-on-edit.rb block-co-authored-by.rb post-compact-remind.rb mcp-health-check.rb detect-prose-menu.rb warn-loop-repo-shared-tree.rb warn-untracked-before-pull.rb warn-background-launch-no-progress.rb session-ingest.rb cos-worker-stop-notify.rb cos-worker-state.rb recall-at-start.rb).each do |file_name|
  remote_file "#{node[:setup][:home]}/.claude/hooks/#{file_name}" do
    source "files/hooks/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
    action :create
  end
end

# format-on-edit.rb fixes what these two only reported; mitamae never prunes.
%w(check-trailing-newline.rb check-whitespace-lines.rb).each do |file_name|
  file "#{node[:setup][:home]}/.claude/hooks/#{file_name}" do
    action :delete
  end
end

include_recipe "mirror-hook.rb"

# PATH-priming shim invoked by every ruby hook in settings.json.
# Claude Code hooks run in a non-interactive shell that bypasses the
# rbenv lazy-load profile, so `ruby` would otherwise be unreachable.
remote_file "#{node[:setup][:home]}/.claude/hooks/ruby-shim" do
  source "files/hooks/ruby-shim"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

# Loop-repo registry consumed by the warn-loop-repo-shared-tree PreToolUse hook.
# Repos listed here share their working tree with an autonomous loop; the hook
# emits a soft reminder to use a worktree for git mutations against them.
remote_file "#{node[:setup][:home]}/.claude/loop-repos.json" do
  source "files/loop-repos.json"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  action :create
end

directory "#{node[:setup][:home]}/.claude/worker-floor" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

%w(impl.json docs.json).each do |file_name|
  remote_file "#{node[:setup][:home]}/.claude/worker-floor/#{file_name}" do
    source "files/worker-floor/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Deploy global rules
directory "#{node[:setup][:home]}/.claude/rules" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

%w(ask-user-question.md sub-agents.md git-commit.md debugging.md planning.md adversarial-review.md).each do |file_name|
  remote_file "#{node[:setup][:home]}/.claude/rules/#{file_name}" do
    source "files/rules/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Deploy path-scoped rules: hand-maintained files with `paths:` frontmatter in
# files/rules-scoped/ (bin/build-instructions does not generate them). A
# user-level scoped rule loads after a Read or Edit of a matching file under
# the session working directory (canary 2026-12-03, Claude Code 2.1.334), so
# each one keeps an always-loaded pointer in CLAUDE.md.
%w(rule-placement.md mcp-config.md).each do |file_name|
  remote_file "#{node[:setup][:home]}/.claude/rules/#{file_name}" do
    source "files/rules-scoped/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Deploy docs (detail files referenced by CLAUDE.md and the rules/ files)
directory "#{node[:setup][:home]}/.claude/docs" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

%w(knowledge-persistence.md debugging-detail.md infrastructure-detail.md claude-cli-headless.md elasticsearch.md mcp-deployment.md neovim.md release-plz.md tailscale.md weave-protocol.md frontend-dev.md cookbook-prs.md mise-migration.md kibana-lens.md ios-build.md data-collection.md ruby-detail.md git-commit-detail.md shell-detail.md sub-agents-detail.md planning-detail.md aws-iam.md domain-writing.md rule-placement-detail.md pve-lxc-detail.md docker-compose-detail.md ffi-audit.md claude-code-plugins.md adversarial-review-detail.md negative-search-detail.md todo-management.md rust.md docker-compose.md fractal-nodes.md gpg-key-distribution.md codex-skills-probe.md claude-md-detail.md agents-md-detail.md knowledge-persistence-detail.md ask-user-question-detail.md coding.md github-actions.md readme.md).each do |file_name|
  remote_file "#{node[:setup][:home]}/.claude/docs/#{file_name}" do
    source "files/docs/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Deploy workflows (multi-agent orchestration scripts, loaded by name via the Workflow tool)
directory "#{node[:setup][:home]}/.claude/workflows" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

%w(claude-md-audit.js).each do |file_name|
  remote_file "#{node[:setup][:home]}/.claude/workflows/#{file_name}" do
    source "files/workflows/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Deploy agents
directory "#{node[:setup][:home]}/.claude/agents" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

%w(mitamae-validator.md researcher.md session-retrospective.md claude-docs-researcher.md domain-researcher.md service-health-monitor.md infra-investigator.md).each do |file_name|
  remote_file "#{node[:setup][:home]}/.claude/agents/#{file_name}" do
    source "files/agents/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Deploy skills. Shared skills keep their real files in ~/.agents/skills (the
# directory Codex reads) and are linked into ~/.claude/skills once their helper
# files are in place (agents_skill_link below). Claude-only skills depend on
# Claude Code's own state or tools and stay in ~/.claude/skills.
%w(.agents .agents/skills).each do |dir_name|
  directory "#{node[:setup][:home]}/#{dir_name}" do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
    action :create
  end
end

shared_skills = %w(writing interview verify research research-domains load-test check-services security-review feature-parity verify-mise-backend pr-ci-medic morning-triage self-heal-create self-heal-resolve network-log-audit web-crawl setup-release-plz session-search)

shared_skills.each do |skill_name|
  directory "#{node[:setup][:home]}/.agents/skills/#{skill_name}" do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
    action :create
  end

  remote_file "#{node[:setup][:home]}/.agents/skills/#{skill_name}/SKILL.md" do
    source "files/skills/#{skill_name}/SKILL.md"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

include_recipe "chief-of-staff-skill.rb"

%w(retro bootstrap-docs-hub mcp-auth todo-reconcile todo-collect todo-approve linear-resolve).each do |skill_name|
  directory "#{node[:setup][:home]}/.claude/skills/#{skill_name}" do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
    action :create
  end

  remote_file "#{node[:setup][:home]}/.claude/skills/#{skill_name}/SKILL.md" do
    source "files/skills/#{skill_name}/SKILL.md"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# linear-resolve helpers. The SKILL.md describes the loop; these two files are
# the parts that must NOT be a model's judgement.
#
# linear_queue.py decides which issue the loop may work and whether an operator
# comment counts as approval. It is pure and testable precisely so that decision
# is reviewable without reading a transcript — and because the bot writes with
# the operator's own personal API key, author id cannot separate the loop from
# the human, so the marker match it implements is the whole of the identity
# check. test_linear_queue.py is test-only and intentionally excluded, same as
# the todo-collect helpers above.
remote_file "#{node[:setup][:home]}/.claude/skills/linear-resolve/linear_queue.py" do
  source "files/skills/linear-resolve/linear_queue.py"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

# probe.sh is the loop's ONLY route to observing production, and it exists
# because a tool deny-list is decorative against a `claude -p` worker that has
# Bash: anything reachable with a credential in the environment is reachable
# with curl or ssh. The credential lives in this script instead, the worker gets
# none, and the set of subcommands IS the set of things the loop may observe.
# It fails closed — the default AWS profile name does not exist until the
# dedicated read-only principal is provisioned, so an unconfigured deployment
# errors rather than quietly borrowing an admin profile.
remote_file "#{node[:setup][:home]}/.claude/skills/linear-resolve/probe.sh" do
  source "files/skills/linear-resolve/probe.sh"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

# Deploy network-log-audit references. The SKILL.md is deliberately thin (entry
# point + the comparison discipline); the bulk — ES catalog, retention limits,
# read-only device probes, known traps — lives here so it is loaded only when a
# network investigation actually needs it.
directory "#{node[:setup][:home]}/.agents/skills/network-log-audit/references" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

%w(es-catalog.md retention.md probes.md pitfalls.md).each do |file_name|
  remote_file "#{node[:setup][:home]}/.agents/skills/network-log-audit/references/#{file_name}" do
    source "files/skills/network-log-audit/references/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Deploy writing skill templates
directory "#{node[:setup][:home]}/.agents/skills/writing/templates" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

%w(dvq.md rfc.md).each do |file_name|
  remote_file "#{node[:setup][:home]}/.agents/skills/writing/templates/#{file_name}" do
    source "files/skills/writing/templates/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Deploy writing skill personas
directory "#{node[:setup][:home]}/.agents/skills/writing/personas" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

%w(document-writer.md marginal-utility-editor.md).each do |file_name|
  remote_file "#{node[:setup][:home]}/.agents/skills/writing/personas/#{file_name}" do
    source "files/skills/writing/personas/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Deploy writing skill references (Japanese AI-slop removal)
# Only the 3 reference files ship; references/fixtures/ is test-only and intentionally excluded.
directory "#{node[:setup][:home]}/.agents/skills/writing/references" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

%w(phrases.md structures.md examples.md).each do |file_name|
  remote_file "#{node[:setup][:home]}/.agents/skills/writing/references/#{file_name}" do
    source "files/skills/writing/references/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Deploy writing skill scripts (SKILL.md Step 3b runs both). content_diff.py
# flags numbers a rewrite added or changed; slop_scan.py is the advisory scan for
# the three pathologies and shells out to vendor/yomiyasu_lint.py, which is an
# unmodified upstream copy (MIT; see vendor/README.md) shipped with its LICENSE.
# test_content_diff.py and test_slop_scan.py are repo-only and intentionally
# excluded, same as writing/references/fixtures/ above.
%w(scripts scripts/vendor).each do |dir_name|
  directory "#{node[:setup][:home]}/.agents/skills/writing/#{dir_name}" do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
    action :create
  end
end

%w(content_diff.py slop_scan.py).each do |file_name|
  remote_file "#{node[:setup][:home]}/.agents/skills/writing/scripts/#{file_name}" do
    source "files/skills/writing/scripts/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
    action :create
  end
end

%w(yomiyasu_lint.py).each do |file_name|
  remote_file "#{node[:setup][:home]}/.agents/skills/writing/scripts/vendor/#{file_name}" do
    source "files/skills/writing/scripts/vendor/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
    action :create
  end
end

%w(LICENSE-yomiyasu README.md).each do |file_name|
  remote_file "#{node[:setup][:home]}/.agents/skills/writing/scripts/vendor/#{file_name}" do
    source "files/skills/writing/scripts/vendor/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Claude Code does not read ~/.agents/skills, so each shared skill gets a symlink
# in ~/.claude/skills. Runs after every helper file above is in place.
shared_skills.each do |skill_name|
  agents_skill_link skill_name
end

# Deploy bootstrap-docs-hub skill templates
%w(
  templates
  templates/rules
  templates/skills
  templates/skills/sync-bundled-tools
).each do |dir_name|
  directory "#{node[:setup][:home]}/.claude/skills/bootstrap-docs-hub/#{dir_name}" do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
    action :create
  end
end

%w(
  templates/README.md.tmpl
  templates/CLAUDE.md.tmpl
  templates/gitignore.tmpl
  templates/rules/communication-style.md
  templates/rules/work-discipline.md
  templates/rules/external-tools.md
  templates/rules/content-freshness.md
  templates/rules/parallel-execution.md
  templates/skills/sync-bundled-tools/SKILL.md
).each do |file_name|
  remote_file "#{node[:setup][:home]}/.claude/skills/bootstrap-docs-hub/#{file_name}" do
    source "files/skills/bootstrap-docs-hub/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# Deploy the todo-collect helper script. The skills loop above ships SKILL.md
# and nothing else, but /todo-collect Step 6 shells out to this file
# (`ruby remind_sync.rb --config ... --apply`) — so SKILL.md alone leaves the
# Apple Reminders mirror sync unrunnable on every host. Its sibling
# test_remind_sync.rb is test-only and intentionally excluded, same as
# writing/references/fixtures/ above.
remote_file "#{node[:setup][:home]}/.claude/skills/todo-collect/remind_sync.rb" do
  source "files/skills/todo-collect/remind_sync.rb"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

# Deploy the todo-collect queue helper (docs/todo-management.md "Queue").
# /todo-collect Step 0a/4/5, /todo-reconcile and /todo-approve all shell out to
# it, and the headless runner on the work box regenerates summary.txt with it on
# every path — so SKILL.md alone leaves the approval queue unbuildable. It is
# python3 (stdlib only), not Ruby like remind_sync.rb: the systemd user PATH the
# runner inherits resolves /usr/bin/python3 and no rbenv shim. test_todo_queue.py
# is test-only and intentionally excluded, same as test_remind_sync.rb above.
remote_file "#{node[:setup][:home]}/.claude/skills/todo-collect/todo_queue.py" do
  source "files/skills/todo-collect/todo_queue.py"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

# mw_client.py — the one place that speaks MCP streamable-HTTP to a memory store and
# composes the todo / todo-disposition record grammar. Until now only a model session
# could write those records, because only a model held an MCP client; every
# deterministic surface (an approval UI, a sync script, a cron job) needs the same
# session dance, the same grammar and the same same-decision guard, and
# re-implementing the grammar per surface is how a record ends up unreadable by
# todo_queue.py's parser. Importable as a module and usable as a CLI; python3 stdlib
# only, for the same PATH reason as todo_queue.py above.
# test_mw_client.py is test-only and intentionally excluded, same as above.
remote_file "#{node[:setup][:home]}/.claude/skills/todo-collect/mw_client.py" do
  source "files/skills/todo-collect/mw_client.py"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
  action :create
end

# Deploy TODO pipeline config (docs/todo-management.md). sources.yaml is the
# managed PERSONAL-source list for /todo-collect; work sources live in the
# unmanaged ~/.claude/todo/sources.local.yaml, merged at runtime by the skill.
# runs/ holds the write-once per-run logs and tmp/ the per-run sweep / config
# hand-off files; `todo_queue.py init` creates them too, but a path the loops
# write into is declared defensively (rules/ruby.md).
%w(todo todo/runs todo/tmp).each do |dir_name|
  directory "#{node[:setup][:home]}/.claude/#{dir_name}" do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
    action :create
  end
end

remote_file "#{node[:setup][:home]}/.claude/todo/sources.yaml" do
  source "files/todo/sources.yaml"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  action :create
end

# Clean up deprecated custom items replaced by official plugins.
# - audit-claudemd skill → claude-md-management@claude-plugins-official
# - code-reviewer agent → pr-review-toolkit@claude-plugins-official
# - security-reviewer agent → pr-review-toolkit@claude-plugins-official
file "#{node[:setup][:home]}/.claude/agents/code-reviewer.md" do
  action :delete
end

file "#{node[:setup][:home]}/.claude/agents/security-reviewer.md" do
  action :delete
end

file "#{node[:setup][:home]}/.claude/skills/audit-claudemd/SKILL.md" do
  action :delete
end

directory "#{node[:setup][:home]}/.claude/skills/audit-claudemd" do
  action :delete
end

# Clean up rules/ files moved to docs/ (or inlined into CLAUDE.md) by #638/#639,
# the rules-diet round 2 (ffi-audit / claude-code-plugins / pve-lxc demoted to
# docs/), and round 3 (rust / docker-compose demoted — 2026-07 claude-md-audit:
# 1/240 sessions fired rust.md; frontmatter globs never gated loading), plus
# japanese-output.md (body now in the shared ~/.agents/AGENTS.md) and the
# claude-cli-headless.md / elasticsearch.md copies deployed earlier. mitamae
# only creates files from the deploy lists above — it never prunes entries
# removed from those lists, so every deployed host keeps loading the stale
# rules/ copies until they are deleted explicitly.
# editing.md: both of its sections were deleted (2026-12), so the file is no
# longer generated or deployed.
%w(
  architecture.md
  aws-iam.md
  claude-cli-headless.md
  claude-code-plugins.md
  cookbook-prs.md
  data-collection.md
  docker-compose.md
  editing.md
  elasticsearch.md
  ffi-audit.md
  frontend-dev.md
  infrastructure.md
  ios-build.md
  japanese-output.md
  kibana-lens.md
  mise-migration.md
  pve-lxc.md
  remote-trigger.md
  ruby.md
  rust.md
  shell.md
  tailscale.md
  weave-protocol.md
  writing.md
).each do |file_name|
  file "#{node[:setup][:home]}/.claude/rules/#{file_name}" do
    action :delete
  end
end

# Clean up docs/ detail files whose content was merged into a sibling doc by
# the rules-diet round 2: claude-code-plugins-detail.md → merged into its parent
# (now docs/claude-code-plugins.md); rust-detail.md → merged into
# docs/release-plz.md#crates-io-token-scopes; aws-iam-detail.md → merged into
# docs/aws-iam.md. Same non-pruning caveat as above.
%w(
  aws-iam-detail.md
  claude-code-plugins-detail.md
  remote-trigger.md
  rust-detail.md
).each do |file_name|
  file "#{node[:setup][:home]}/.claude/docs/#{file_name}" do
    action :delete
  end
end

# Clean up the retired knowledge-drain skill. Its only backend (Cognee) was
# retired in #656, which removed the skill source but left the deployed copy
# behind on every host (mitamae never prunes). Its TODO-drain role is
# superseded by the todo-collect / todo-reconcile loops (docs/todo-management.md).
file "#{node[:setup][:home]}/.claude/skills/knowledge-drain/SKILL.md" do
  action :delete
end

directory "#{node[:setup][:home]}/.claude/skills/knowledge-drain" do
  action :delete
end
