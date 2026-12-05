# frozen_string_literal: true

# Google Workspace CLI (gws)
# https://github.com/googleworkspace/cli

include_cookbook "nodejs"

mise_tool "@googleworkspace/cli" do
  backend "npm"
end

# gws stores its OAuth token via a keyring backend. On SSH sessions the macOS
# Keychain backend fails ("User interaction is not allowed" — non-Aqua session),
# so pin the `file` backend (age/rops-encrypted token on disk under ~/.config/gws).
# Must live in .zshenv (not .zshrc) so non-interactive shells that run the
# generated gws-* skills also read it back.
execute "persist gws file keyring backend in .zshenv" do
  command "echo 'export GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND=file' >> #{node[:setup][:home]}/.zshenv"
  user node[:setup][:user]
  not_if "fgrep -q 'GOOGLE_WORKSPACE_CLI_KEYRING_BACKEND' #{node[:setup][:home]}/.zshenv"
end

# Agent Skills: generate from the installed gws binary into ~/.agents/skills
# (the directory Codex reads) and link each into ~/.claude/skills (Claude Code
# does not read ~/.agents/skills). Generated rather than vendored so the
# skills always match the installed gws version — a mise bump regenerates them
# on the next apply. The skills live with gws (not in cookbooks/claude-code)
# because the tool produces them and pins their version.
#
# Only the skills sessions actually used are deployed: a 2026-12 audit of every
# host (bin/skill-usage) found 6 of the 95 generated skills in use, and each
# deployed skill costs a line in every session's skill listing. gws-shared is
# the auth / global-flag reference the others point to. The helpers that
# gws-gmail and gws-events link to (+send, +triage, +subscribe, ...) are not
# deployed; `gws <service> +<helper> --help` documents each one.
gws_skills = %w(gws-shared gws-gmail gws-gmail-reply gws-gmail-watch gws-events gws-tasks)

home        = node[:setup][:home]
gws_bin     = "#{home}/.local/share/mise/shims/gws"
agents_dir  = "#{home}/.agents/skills"
claude_dir  = "#{home}/.claude/skills"
sentinel    = "#{agents_dir}/.gws-skills-version"
sync_script = "#{node[:setup][:root]}/gws/sync-skills.sh"

directory node[:setup][:root] do
  mode "755"
end

directory "#{node[:setup][:root]}/gws" do
  mode "755"
end

remote_file sync_script do
  source "files/sync-skills.sh"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
end

# Re-run when the installed gws version or the requested skill list differs
# from the last sync (the sentinel records both), or when the number of
# gws-managed links under ~/.claude/skills no longer matches the number of
# skills under ~/.agents/skills (an auto-update that deletes symlinks leaves the
# sentinel intact and would otherwise go unnoticed).
gws_count = ->(dir, type) {
  "$(find #{dir} -mindepth 1 -maxdepth 1 -type #{type} " \
    "\\( -name 'gws-*' -o -name 'persona-*' -o -name 'recipe-*' \\) | wc -l | tr -d ' ')"
}
execute "generate + sync gws agent skills" do
  command "bash #{sync_script} #{agents_dir} #{claude_dir} #{gws_skills.join(" ")}"
  user node[:setup][:user]
  not_if [
    %{test "$(cat #{sentinel} 2>/dev/null)" = "$(#{gws_bin} --version 2>/dev/null | awk 'NR==1{print $2}') skills=#{gws_skills.join(" ")}"},
    %{test #{gws_count.call(claude_dir, "l")} = #{gws_count.call(agents_dir, "d")}},
  ].join(" && ")
end
