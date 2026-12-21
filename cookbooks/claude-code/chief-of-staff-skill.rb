# frozen_string_literal: true

%w(.agents .agents/skills .agents/skills/chief-of-staff .agents/skills/chief-of-staff/agents .agents/skills/chief-of-staff/references .agents/skills/chief-of-staff/scripts).each do |dir_name|
  directory "#{node[:setup][:home]}/#{dir_name}" do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
  end
end

# SITE FILES (plan-v2 3.1): the owner's values the chief-of-staff tree no longer carries, written before the
# scripts so a converge never deploys scripts that look for them in vain. ~/.config/deskstack/ holds them:
#   site.json        (0600) read by scripts/site.py only: the legacy controller session, the repository root,
#                    the setup checkout and the Linear team keys
#   site.md          (0644) the owner's values the references point to
#   skills-site.md   (0644) the owner and synced skill rows; skill_triggers.py reads it (--site-reference)
# The work-host overlay in the same directory is written by cookbooks/cos-ledger-client (decision 22).
deskstack_site_dir = "#{node[:setup][:home]}/.config/deskstack"
directory "#{node[:setup][:home]}/.config" do
  owner node[:setup][:user]
  group node[:setup][:group]
end
directory deskstack_site_dir do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
end

deskstack_site = {
  "schema" => 1,
  "legacy_session" => "pro-dev",
  "repo_root" => "#{node[:setup][:home]}/ManagedProjects",
  "setup_checkout" => "#{node[:setup][:home]}/ManagedProjects/setup",
  "linear" => { "team_keys" => %w[SH1] },
}
file "#{deskstack_site_dir}/site.json" do
  content JSON.pretty_generate(deskstack_site) + "\n"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "600"
end

file "#{deskstack_site_dir}/site.md" do
  content <<~MD
    # Site values for the chief-of-staff skill

    This host's owner values, written by setup (cookbooks/claude-code/chief-of-staff-skill.rb). The skill's
    references name the value; this file gives it.

    - Legacy controller session (owns unqualified controller ids): `#{deskstack_site["legacy_session"]}`
    - Repository root: `#{deskstack_site["repo_root"]}`
    - setup checkout: `#{deskstack_site["setup_checkout"]}`
    - Linear team keys: #{deskstack_site["linear"]["team_keys"].map { |key| "`#{key}`" }.join(", ")}
    - Memory stores the retro skill writes to: `memory-work` on work hosts, the personal store elsewhere
  MD
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
end

file "#{deskstack_site_dir}/skills-site.md" do
  content <<~'MD'
    # Owner and synced skill rows (site reference of scripts/skill_triggers.py)

    ## Owner skills

    | Skill | Class | Events | Desc | Note |
    |---|---|---|---|---|
    | check-services | situational | systemd-health | c901e66be4a9 | - |
    | chief-of-staff | never | - | e6c05a3268d4 | controller only; every brief says do not activate chief-of-staff |
    | feature-parity | situational | spec-compare | 1cb7980dc348 | - |
    | gws-events | owner | - | fd742d2bb299 | acts on the owner's Google account; briefs forbid third-party messages unless authorized |
    | gws-gmail | owner | - | 1351545d5807 | acts on the owner's Google account |
    | gws-gmail-reply | owner | - | 53b443e18927 | sends replies from the owner's account |
    | gws-gmail-watch | owner | - | 946b822f0970 | streams the owner's mail |
    | gws-shared | owner | - | d7bdebe6346a | auth and flag reference for the other gws skills; read with them |
    | gws-tasks | owner | - | f6941238767d | acts on the owner's Google Tasks |
    | herdr | owner | - | 17951e6f7f11 | - |
    | herdr-core | situational | hc-terminal | ecc585d5c12c | - |
    | linear-resolve | never | - | 6c0dc01e4803 | polling loop that opens PRs and comments on Linear; the worker floor denies gh pr create |
    | mcp-auth | never | - | 223818f45cd8 | re-authentication needs the owner's browser; workers report blocked |
    | morning-triage | owner | - | 08bda6feaec4 | owner phrases trigger it; orchestrator over all of the owner's PRs and issues |
    | network-log-audit | situational | home-network | 9315e48b240a | - |
    | notion | owner | - | 8f3b1b825b8b | writes to the owner's Notion; Claude Code only (SKILL.md:9) |
    | pr-ci-medic | owner | - | 61cf6375cd8f | loop over all of the owner's PRs; a brief names one target |
    | research | situational | web-research | 54338b29e21c | - |
    | retro | owner | - | 9ed5e38cb738 | reviews a session on the owner's request |
    | security-review | situational | trust-boundary | 99012032bc93 | - |
    | self-heal-create | owner | - | 8d4ff3a13d23 | sync loop the runner owns; mutates GitHub issues |
    | self-heal-resolve | never | - | 5c418a3e5cfc | merges PRs and applies; Worker rules forbid merging |
    | session-search | situational | prior-session | ef147e836d54 | - |
    | todo-approve | never | - | 3493e203e588 | needs AskUserQuestion, which workers never call |
    | todo-collect | owner | - | e75b250e31b9 | daily loop writing memory stores |
    | todo-reconcile | owner | - | 88a745f9f05c | weekly TODO inventory loop |
    | verify | situational | before-commit | 0de950815fc1 | - |
    | verify-mise-backend | situational | mise-tool | 3b832b025315 | - |
    | writing | situational | prose-for-owner | b8516527e05e | - |

    ## Synced skills

    | Skill | Class | Events | Desc | Note |
    |---|---|---|---|---|
    | built-in-browser | never | - | b9eee8289b95 | drives the desktop app's browser pane; workers run without one |
    | chrome-browser | never | - | dd1d2d5bc2f0 | drives the owner's Chrome through the extension; external actions in the owner's browser |
    | computer-use | never | - | f3a5e39b7cb2 | controls the owner's desktop apps; no brief grants it |
    | deep-research | situational | web-research | 0b09c139b2c0 | - |
    | docs | never | - | aa08ade3d962 | creates and publishes Claude Docs; workers do not publish |
    | docx | situational | docx-file | fa06848eb3e3 | - |
    | google-workspace | never | - | bc34252bfcad | connector calls on the owner's Drive; workers have no connector grant |
    | import-memory | owner | - | 901023d53646 | imports a memory export when the owner asks |
    | morning | owner | - | 209bb075ea52 | renders the owner's morning brief artifact |
    | my-writing-style | situational | ghostwrite-for-owner | b9e839b06c79 | - |
    | pdf | situational | pdf-file | d1906e2fc005 | - |
    | pptx | situational | pptx-file | 897e8328dbb8 | - |
    | skill-creator | owner | - | dc3522ad3e3e | its loop shows eval results to the user and rewrites from the user's feedback (SKILL.md:17-18); 38455 bytes |
    | xlsx | situational | xlsx-file | 911696c397e3 | - |
  MD
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
end

# evals/ (the `claude plugin eval` suite and its fixtures) is repo-only and
# intentionally excluded from this deploy list.
%w(SKILL.md agents/openai.yaml references/agy.md references/brief.md references/dispatch.md references/hc-route.md references/herdr1-route.md references/ledger.md references/linear.md references/procedures.md references/profiles.md references/remote.md references/report.md references/skills.md references/supervision-handoff.md scripts/agy.py scripts/aws_creds.py scripts/cosl scripts/board.rb scripts/brief.py scripts/inbox.py scripts/item_store.py scripts/lambda_handler.py scripts/ledger_client.py scripts/ledger_conservation.py scripts/ledger_core.py scripts/ledger_export.py scripts/ledger_import.py scripts/ledger_import_unknown.py scripts/ledger_model.py scripts/ledger_store.py scripts/ledger_store.rb scripts/placement.py scripts/pr_gate.py scripts/prune.py scripts/quota.py scripts/reconcile-scan.py scripts/remote_store.py scripts/m9_suites.py scripts/m9-suite-exemptions.json scripts/retire-worker.sh scripts/sigv4.py scripts/site.py scripts/skill_triggers.py scripts/sqlite_store.py scripts/takeover.py scripts/tasks_impl.py scripts/tasks.py scripts/watch.py).each do |file_name|
  remote_file "#{node[:setup][:home]}/.agents/skills/chief-of-staff/#{file_name}" do
    source "files/skills/chief-of-staff/#{file_name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
  end
end

agents_skill_link "chief-of-staff"

# scripts/board.rb (the Agent Board) runs under the `ruby` on PATH, the rbenv
# global version, and needs WEBrick, which left the default gems in Ruby 3.0.
# roles/programming sets node[:rbenv] before roles/llm reaches this recipe;
# the cloud entry (claude-cloud.rb) has no rbenv and distributes files only.
if node[:rbenv] && node[:rbenv][:root]
  rbenv_root = node[:rbenv][:root]
  rbenv_bin = "#{rbenv_root}/bin/rbenv"
  execute "gem install webrick (rbenv global, chief-of-staff board)" do
    command "env RBENV_ROOT=#{rbenv_root} #{rbenv_bin} exec gem install --no-document webrick"
    user node[:setup][:user]
    only_if "test -x #{rbenv_bin}"
    not_if "env RBENV_ROOT=#{rbenv_root} #{rbenv_bin} exec ruby -e 'require \"webrick\"'"
  end
end
