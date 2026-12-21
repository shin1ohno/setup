# frozen_string_literal: true

%w(.agents .agents/skills .agents/skills/chief-of-staff .agents/skills/chief-of-staff/agents .agents/skills/chief-of-staff/references .agents/skills/chief-of-staff/scripts).each do |dir_name|
  directory "#{node[:setup][:home]}/#{dir_name}" do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
  end
end

# evals/ (the `claude plugin eval` suite and its fixtures) is repo-only and
# intentionally excluded from this deploy list.
%w(SKILL.md agents/openai.yaml references/agy.md references/brief.md references/dispatch.md references/hc-route.md references/herdr1-route.md references/ledger.md references/linear.md references/procedures.md references/profiles.md references/remote.md references/report.md references/skills.md references/supervision-handoff.md scripts/agy.py scripts/aws_creds.py scripts/cosl scripts/board.rb scripts/brief.py scripts/inbox.py scripts/item_store.py scripts/lambda_handler.py scripts/ledger_client.py scripts/ledger_conservation.py scripts/ledger_core.py scripts/ledger_export.py scripts/ledger_import.py scripts/ledger_import_unknown.py scripts/ledger_model.py scripts/ledger_store.py scripts/ledger_store.rb scripts/placement.py scripts/pr_gate.py scripts/procid.py scripts/prune.py scripts/quota.py scripts/reconcile-scan.py scripts/remote_store.py scripts/m9_suites.py scripts/m9-suite-exemptions.json scripts/retire-worker.sh scripts/sigv4.py scripts/skill_triggers.py scripts/sqlite_store.py scripts/takeover.py scripts/tasks_impl.py scripts/tasks.py scripts/watch.py).each do |file_name|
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
