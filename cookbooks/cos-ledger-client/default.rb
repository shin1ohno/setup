# frozen_string_literal: true
#
# cos-ledger-client — the ledger client config and the M5 shadow-import loop
# (design 5898e407e00a4d22 sections 4.4, 11.1 and 13) on personal Linux hosts.
#
# Places, for the workstation user:
#   ~/.config/cos-ledger/config.json   (0600) boundary personal, the backend,
#       the function URLs, role ARNs and region from SSM /cos-ledger/client-config
#       (Terraform in home-monitor writes it; not secret), the base profile and
#       the role session name. The backend is "files" unless the host is listed
#       in dual_hosts below (design 13, M6): "dual" makes tasks.py mirror every
#       task write to the control function after the files write, which stays
#       authoritative (ledger_client.py). An existing config gets the backend
#       set in place, without an AWS call, whenever the list changes.
#   ~/.local/state/cos-ledger/         (0700) role credential cache, manifest,
#       last receipt (ledger_import.py remote mode)
#   ~/.config/systemd/user/cos-ledger-import.{service,timer}: a user timer that
#       runs ledger_import.py in remote loop mode 5 minutes after each run ends
#       (quiescent terminal tasks only; see the unit's comments).
#
# Session name: the deployed controller trust allows user/fleet/<key> only with
# RoleSessionName = ${aws:username} (home-monitor cos-ledger.tf), and a fleet
# user is named after its machine, so the session name is the host name
# ("pro-dev"), not a purpose-specific name such as "import.pro-dev".
#
# Work hosts (work-pro, sh1-cloud) and air are skipped: work data never goes to
# the personal account (design 9.7). ledger_import.py refuses the work
# boundary and the work host names again at run time.
#
# Target user: an unattended converge runs as root, so the workstation user is
# resolved as memory-mirror does. The AWS gate pins the fleet profile from
# ssh-keys/files/aws-config.json (pve-bootstrap-ssm), which may read
# /cos-ledger/client-config; the generator runs without `user` so the profile
# environment is not dropped by sudo, and its output is a temp file that a
# remote_file places with the user's owner.
#
# Verify after apply: `systemctl --user list-timers cos-ledger-import.timer`
# shows a NEXT time, and ~/.local/state/cos-ledger/import-receipt.json has
# "complete": true after the first full run.

excluded_labels = %w[air work-pro sh1-cloud]
client_user = "shin1ohno"
# Hosts (short host names) whose tasks.py mirrors task writes to the ledger
# service (backend "dual", design 13 M6); every other host runs "files". The
# controller adds a host here after the M6 gates pass; rollback is removing it.
# pro-dev was enabled after its M6 gates passed: home-monitor PR 213 re-vendored
# the ledger kernel into the Lambda and was applied, and `ledger_client.py
# doctor` on pro-dev reports ok. cookbooks/cos-ledger-client/test/
# test-dual-hosts.rb pins this list.
dual_hosts = %w[pro-dev]

label = node[:profile][:label]
hostname = node[:profile][:hostname]
backend = dual_hosts.include?(hostname) ? "dual" : "files"

if excluded_labels.include?(label)
  MItamae.logger.warn("cos-ledger-client: host '#{hostname}' (label=#{label}) is outside the personal ledger — skipping.")
  return
end

if run_command("id -u", error: false).stdout.strip == "0"
  target_user = client_user
  target_home = run_command("sh -c 'printf %s ~#{client_user}'", error: false).stdout.strip
  target_group = run_command("id -gn #{client_user}", error: false).stdout.strip
  if target_home.empty? || target_home.start_with?("~") || target_group.empty?
    MItamae.logger.warn(
      "cos-ledger-client: running as root but user #{client_user} could not be resolved " \
      "(home=#{target_home.inspect} group=#{target_group.inspect}) — skipping.",
    )
    return
  end
else
  target_user = node[:setup][:user]
  target_home = node[:setup][:home]
  target_group = node[:setup][:group]
end

aws_config = JSON.parse(File.read(File.join(File.dirname(__FILE__), "..", "ssh-keys", "files", "aws-config.json")))
aws_profile = aws_config["aws_profile"]
aws_region = aws_config["aws_region"]

config_dir = "#{target_home}/.config/cos-ledger"
config_path = "#{config_dir}/config.json"
state_dir = "#{target_home}/.local/state/cos-ledger"
unit_dir = "#{target_home}/.config/systemd/user"
config_temp_path = "#{node[:setup][:root]}/cos-ledger-client-config.json"

directory node[:setup][:root] do
  mode "755"
end

["#{target_home}/.config", "#{target_home}/.local", "#{target_home}/.local/state",
 "#{target_home}/.config/systemd", unit_dir].each do |dir|
  directory dir do
    owner target_user
    group target_group
  end
end

[config_dir, state_dir].each do |dir|
  directory dir do
    owner target_user
    group target_group
    mode "700"
  end
end

# The SSM value is {"functions": {control, read, work}, "region", "roles": {...}};
# the client config renames functions to urls (design 4.4) and adds the boundary,
# backend, base profile and session name.
render_config = <<~PY.strip
  import json, sys
  s = json.load(sys.stdin)
  json.dump({"schema": 1, "boundary": "personal", "backend": sys.argv[3], "region": s["region"],
             "urls": s["functions"], "roles": s["roles"], "source_profile": sys.argv[1],
             "session_name": sys.argv[2]}, sys.stdout, indent=2, sort_keys=True)
  print()
PY

require_external_auth(
  tool_name: "AWS SSM access for /cos-ledger/client-config (profile=#{aws_profile}, region=#{aws_region})",
  check_command: "aws ssm get-parameter --name /cos-ledger/client-config --query Parameter.Name " \
                 "--output text --profile #{aws_profile} --region #{aws_region} >/dev/null 2>&1",
  instructions: "Profile #{aws_profile} needs ssm:GetParameter on /cos-ledger/client-config, which " \
                "home-monitor cos-ledger.tf grants to the fleet user of each ledger host. Then press Enter to retry.",
  skip_if: -> { file_has_all?(config_path, ['"urls"', '"session_name": "' + hostname + '"', '"source_profile"']) },
) do
  execute "generate cos-ledger client config" do
    command <<~SH
      set -e
      umask 077
      aws ssm get-parameter --name /cos-ledger/client-config --query Parameter.Value --output text \\
        --profile #{aws_profile} --region #{aws_region} \\
        | python3 -I -c '#{render_config}' #{aws_profile} #{hostname} #{backend} > #{config_temp_path}
      test -s #{config_temp_path}
    SH
  end
end

# The config holds no secret (URLs, role ARNs, a profile name), but it is
# produced at converge time; `sensitive` keeps its diff out of the runner log
# all the same (lint-cookbooks check 15).
remote_file config_path do
  source config_temp_path
  owner target_user
  group target_group
  mode "600"
  sensitive true
  only_if "test -s #{config_temp_path}"
end

file config_temp_path do
  action :delete
  only_if "test -f #{config_temp_path}"
end

# The generator above is skipped once a config exists, so the backend of an
# existing config is set here, locally and atomically (0600 kept), whenever it
# differs from the host's entry in dual_hosts.
set_backend = <<~PY.strip
  import json, os, sys, tempfile
  path, backend = sys.argv[1], sys.argv[2]
  config = json.load(open(path))
  config["backend"] = backend
  fd, tmp = tempfile.mkstemp(prefix=".config-", dir=os.path.dirname(path))
  with os.fdopen(fd, "w") as out:
      os.fchmod(out.fileno(), 0o600)
      json.dump(config, out, indent=2, sort_keys=True)
      print(file=out)
  os.replace(tmp, path)
PY

execute "set cos-ledger client backend #{backend}" do
  command "python3 -I -c '#{set_backend}' #{config_path} #{backend}"
  user target_user
  only_if "test -f #{config_path}"
  not_if "python3 -I -c 'import json,sys; sys.exit(json.load(open(sys.argv[1])).get(\"backend\") != sys.argv[2])' " \
         "#{config_path} #{backend}"
end

%w[cos-ledger-import.service cos-ledger-import.timer].each do |unit|
  remote_file "#{unit_dir}/#{unit}" do
    source "files/systemd/#{unit}"
    owner target_user
    group target_group
    mode "644"
    notifies :run, "execute[reload cos-ledger-import timer]"
  end
end

activate = <<~SH.strip
  sh -c '
    XDG_RUNTIME_DIR=/run/user/$(id -u)
    export XDG_RUNTIME_DIR
    if [ ! -S "$XDG_RUNTIME_DIR/bus" ]; then
      echo "WARN: no systemd user bus for $(id -un); cos-ledger-import.timer not activated (log in or enable linger, then re-apply)" >&2
      exit 0
    fi
    systemctl --user daemon-reload &&
      systemctl --user enable cos-ledger-import.timer &&
      systemctl --user restart cos-ledger-import.timer
  '
SH

# First activation; the enable symlink is the durable marker. The import does
# not start here: the timer's first run comes OnActiveSec after activation.
execute "activate cos-ledger-import timer" do
  command activate
  user target_user
  only_if "test -f #{config_path}"
  not_if "test -L #{unit_dir}/timers.target.wants/cos-ledger-import.timer"
end

execute "reload cos-ledger-import timer" do
  command activate
  user target_user
  action :nothing
  only_if "test -f #{config_path}"
end
