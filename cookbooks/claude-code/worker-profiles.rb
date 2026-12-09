# frozen_string_literal: true

# Included by default.rb on every host that applies claude-code: no login and
# no permission changes. The one credential link is each Codex home's
# auth.json, a symlink to the file-store ~/.codex/auth.json so a profile home
# shares the existing login without copying it. On a host without a Codex
# login the link dangles, which Codex reads as "Not logged in" (its file store
# maps the open's NotFound to no auth), so the link is left unguarded.
profiles = %w(common dev cos writing)
codex_homes = "#{node[:setup][:home]}/.agents/codex-homes"

%w(.agents .agents/profiles .agents/kits .claude .claude/agents).each do |name|
  directory "#{node[:setup][:home]}/#{name}" do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
  end
end

# Render and check every profile at compile time, before any profile resource
# is declared: an oversized profile aborts the run before anything converges.
contents = {}
profiles.each do |profile|
  layers = profile == "common" ? %w(common) : ["common", profile]
  contents[profile] = {}
  %w(claude codex).each do |harness|
    contents[profile][harness] = layers.map do |layer|
      File.read(File.join(File.dirname(__FILE__), "files/instructions/generated/#{layer}.#{harness}.md"))
    end.join("\n")
  end
  raise "Codex #{profile} profile exceeds 32768 bytes" if contents[profile]["codex"].bytesize > 32768
end

# The minimal-load floor and kits (SH1-608), rendered by bin/build-instructions:
# floor.<harness>.md is the worker floor, kits/<kit>.<harness>.md one kit each.
generated = File.join(File.dirname(__FILE__), "files/instructions/generated")
floor = %w(claude codex).to_h { |harness| [harness, File.read(File.join(generated, "floor.#{harness}.md"))] }
raise "Codex floor exceeds 32768 bytes" if floor["codex"].bytesize > 32768
kit_files = Dir.glob(File.join(generated, "kits", "*.md")).sort.to_h { |path| [File.basename(path), File.read(path)] }
raise "no generated kit files; run bin/build-instructions" if kit_files.empty?

# Read the same defaults and user preamble as the main Codex config generator.
# claude-code runs before codex-cli, so reading ~/.codex/config.toml would use
# stale policy (or fail on first apply). This mode emits only the two root keys.
policy_generator = File.expand_path("../codex-cli/files/generate_config.sh", File.dirname(__FILE__))
policy_home = "'#{node[:setup][:home].gsub("'", "'\"'\"'")}'"
policy_script = "'#{policy_generator.gsub("'", "'\"'\"'")}'"
permission_policy = run_command("env -u CODEX_CONFIG_PREAMBLE HOME=#{policy_home} bash #{policy_script} --permission-policy").stdout
project_trust = run_command("env -u CODEX_CONFIG_PREAMBLE HOME=#{policy_home} bash #{policy_script} --project-trust").stdout

directory codex_homes do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "700"
end

profiles.each do |profile|
  contents[profile].each do |harness, content|
    file "#{node[:setup][:home]}/.agents/profiles/#{profile}.#{harness}.md" do
      content content
      owner node[:setup][:user]
      group node[:setup][:group]
      mode "644"
    end
  end

  file "#{node[:setup][:home]}/.claude/agents/profile-#{profile}.md" do
    content "---\nname: profile-#{profile}\ndescription: Explicit #{profile} worker profile\nomitClaudeMd: true\n---\n\n#{contents[profile]["claude"]}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
  end

  # One fixed CODEX_HOME per profile: the profile is the home's AGENTS.md,
  # project docs are off so a repository AGENTS.md cannot stack on top, and
  # auth stays in the shared file store.
  home = "#{codex_homes}/#{profile}"
  directory home do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "700"
  end

  file "#{home}/AGENTS.md" do
    content contents[profile]["codex"]
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
  end

  file "#{home}/config.toml" do
    # Workers must not wait for an interactive update choice. The owner's
    # normal Codex home retains its own update policy.
    content "check_for_update_on_startup = false\nproject_doc_max_bytes = 0\ncli_auth_credentials_store = \"file\"\n#{permission_policy}#{project_trust}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "600"
  end

  # No force: without -f, ln -s does not replace an existing auth.json.
  link "#{home}/auth.json" do
    to "#{node[:setup][:home]}/.codex/auth.json"
  end
end

floor.each do |harness, content|
  file "#{node[:setup][:home]}/.agents/profiles/floor.#{harness}.md" do
    content content
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
  end
end

kit_files.each do |name, content|
  file "#{node[:setup][:home]}/.agents/kits/#{name}" do
    content content
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
  end
end

# The Agent route cannot pass --settings, so profile-floor applies the
# worker-floor Bash deny list with the PreToolUse hook guard.rb (it reads
# impl.json); default.rb deploys it with the other worker-floor files.
# The hook fails closed: Claude Code runs the command when a PreToolUse hook
# times out (default 600 s), cannot start or exits other than 0/2, unless the
# entry sets onFailure: block. The 30 s timeout is far above the guard's run
# time (it scans its 64 KiB command cap in under a second).

# The minimal-load Agent-route worker: the floor only, no CLAUDE.md, no Agent
# tool, and the guard hook. Its kits are read from the plan's kits.md, which the
# trigger index names. Used only once ("claude", "agent") is in
# KIT_CANARIED (bin/worker-profile); the profile-* agents stay as they are.
file "#{node[:setup][:home]}/.claude/agents/profile-floor.md" do
  content "---\nname: profile-floor\ndescription: Minimal-load worker (floor only; reads the kits its brief's trigger index names)\n" \
          "omitClaudeMd: true\ndisallowedTools: Agent\nhooks:\n  PreToolUse:\n    - matcher: Bash\n      hooks:\n" \
          "        - type: command\n          command: \"~/.claude/hooks/ruby-shim ~/.claude/worker-floor/guard.rb\"\n" \
          "          timeout: 30\n          onFailure: block\n" \
          "---\n\n#{floor["claude"]}"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
end

# The minimal-load Codex worker home: AGENTS.md is the neutral floor; each
# launch passes its kits as -c developer_instructions (bin/worker-profile).
worker_home = "#{codex_homes}/worker"
directory worker_home do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "700"
end

file "#{worker_home}/AGENTS.md" do
  content floor["codex"]
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
end

file "#{worker_home}/config.toml" do
  content "check_for_update_on_startup = false\nproject_doc_max_bytes = 0\ncli_auth_credentials_store = \"file\"\n#{permission_policy}#{project_trust}"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "600"
end

link "#{worker_home}/auth.json" do
  to "#{node[:setup][:home]}/.codex/auth.json"
end
