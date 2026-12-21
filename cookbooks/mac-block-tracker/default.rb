# frozen_string_literal: true
#
# mac-block-tracker — keeps ann's Mac inside the rtx-hnd MAC block when macOS
# rotates its Private Wi-Fi Address (2026-09-30: the MAC changed and the block
# silently stopped matching for two nights).
#
# A systemd timer runs files/mac-block-tracker.sh every 5 minutes. It finds the
# Mac by its AirPlay `psi` over unicast mDNS, and when the Mac's MAC differs
# from the SSM slot /home-monitor/mac-blocks/ann/slot it rewrites rtx-hnd
# filters 17/18, reads them back, updates the slot and mails
# home-monitoring-alerts. home-monitor (mac-block-tracker.tf) declares the
# slot, the filters and the IAM user this job runs as.
#
# housekeeping ONLY (hostname-guarded): one machine may rewrite the router, and
# the script's lock is a file on that machine, so a second holder would write
# unseen by the first. Any other machine that runs this recipe loses what an
# earlier converge installed (uninstall.rb).
#
# Credential: the mac-block-tracker IAM user can read the router's admin
# password. housekeeping's own fleet user (profile pve-bootstrap-ssm) may read
# this user's key pair and the psi, three names and no other machine's user, so
# the unattended converge delivers a new value by itself: /etc/mac-block-tracker/
# aws.env and psi.env, 0640 root:mac-block-tracker. Reading them is the normal
# case there. When SSM cannot be read, the files stay as they are and the gate
# records auth_unavailable (MitamaeGateNeedsAttention); the tracker may then run
# with a key that no longer exists.
#
# The psi is a lasting identifier of a family member's device and this
# repository is public, so its value must stay out of code, tests and commit
# messages.

detected_hostname = run_command("hostname -s", error: false).stdout.strip
# Without a name the holder cannot be told from the others, and the other
# branch deletes.
raise "mac-block-tracker: hostname -s printed nothing" if detected_hostname.empty?
unless detected_hostname == "housekeeping"
  include_recipe "uninstall"
  return
end

# Puts /usr/local/bin on the PATH at compile time: this role (order 130)
# compiles before elastic-agent (300), which does it for later roles, and
# without it the gates below would skip as tool_missing.
include_cookbook "awscli::linux"

# The profile and region every fleet machine reads SSM with (cookbooks/ssh-keys).
ssh_keys_config = JSON.parse(File.read(File.join(File.dirname(__FILE__), "..", "ssh-keys", "files", "aws-config.json")))
aws_profile = ssh_keys_config["aws_profile"]
aws_region  = ssh_keys_config["aws_region"]

tracker_user = "mac-block-tracker"
libexec_dir  = "/usr/local/libexec/mac-block-tracker"
etc_dir      = "/etc/mac-block-tracker"
env_path     = "#{etc_dir}/aws.env"
psi_path     = "#{etc_dir}/psi.env"
textfile_dir = "/var/lib/node_exporter/textfile"
staging_dir  = "#{node[:setup][:root]}/mac-block-tracker"

install_package "dnsutils" do
  ubuntu "bind9-dnsutils"
end

execute "create #{tracker_user} system user" do
  command "sudo useradd --system --no-create-home --shell /usr/sbin/nologin #{tracker_user}"
  not_if "id -u #{tracker_user} >/dev/null 2>&1"
end

directory node[:setup][:root] do
  mode "755"
end

directory staging_dir do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
end

# #{etc_dir} is 0751: other users may traverse it but not list it, so an
# operator-user apply can `diff` the 0644 known_hosts inside (the install
# guard below) while aws.env and psi.env stay 0640 root:#{tracker_user}. 0750
# made that guard fail as non-root and re-install on every operator apply.
execute "create #{libexec_dir} and #{etc_dir}" do
  command "sudo install -d -m 0755 -o root -g root #{libexec_dir} && " \
          "sudo install -d -m 0751 -o root -g #{tracker_user} #{etc_dir}"
  not_if "test -d #{libexec_dir} && test -d #{etc_dir}"
end

execute "set #{etc_dir} mode 0751" do
  command "sudo chmod 0751 #{etc_dir}"
  not_if "test \"$(stat -c %a #{etc_dir})\" = 751"
end

# --- values from SSM ------------------------------------------------------------

# Writes an EnvironmentFile from SSM and keeps it equal to SSM. fields is
# [[variable, parameter below /mac-block-tracker/, ERE the value must match], ...].
# Values go through shell variables and printf, a builtin, so they never appear
# in a process argument or in the log.
deliver_env = lambda do |path, fields|
  params = fields.map { |_, param, _| "/mac-block-tracker/#{param}" }
  render = fields.zip(params).map do |(var, _, _), param|
    "V=$(aws ssm get-parameter --name #{param} --with-decryption --query Parameter.Value --output text " \
      "--profile #{aws_profile} --region #{aws_region}) && printf '#{var}=%s\\n' \"$V\""
  end.join(" && ")
  valid = fields.map { |var, _, re| "grep -Eqx '#{var}=#{re}' \"$tmp\"" }.join(" && ")

  # Satisfied only by a file that equals SSM. An SSM that cannot be read is not
  # "satisfied": the gate's own check then fails too, the file stays, and the
  # gate records auth_unavailable.
  current = lambda do
    run_command("sudo -n test -s #{path} && { #{render}; } 2>/dev/null | sudo -n cmp -s - #{path}", error: false).exit_status == 0
  end

  require_external_auth(
    tool_name: "AWS SSM access for #{params.join(" and ")} (profile=#{aws_profile}, region=#{aws_region})",
    check_command: "for p in #{params.join(" ")}; do aws ssm get-parameter --name \"$p\" --with-decryption " \
                   "--query Parameter.Name --output text --profile #{aws_profile} --region #{aws_region} >/dev/null 2>&1 || exit; done",
    instructions: "The #{aws_profile} profile of this machine must be able to read #{params.join(" and ")} " \
                  "(home-monitor fleet-principals.tf). #{path} is left unchanged. Then press Enter to retry.",
    skip_if: current,
  ) do
    # No `user`: mitamae would wrap it in `sudo -H -u`, whose env_reset drops the
    # AWS config resolution.
    execute "generate #{path}" do
      command <<~SH
        set -e
        umask 077
        tmp=$(mktemp)
        trap 'rm -f "$tmp"' EXIT
        { #{render}; } >"$tmp" || { echo "cannot read #{params.join(" and ")}" >&2; exit 1; }
        { #{valid} && test "$(wc -l <"$tmp")" = #{fields.size}; } || { echo "#{params.join(" and ")}: unexpected form" >&2; exit 1; }
        sudo install -m 0640 -o root -g #{tracker_user} "$tmp" #{path}
      SH
    end
  end
end

# Before the script, so that a script that needs a new variable never runs
# without it.
deliver_env.call(psi_path, [["TRACKER_PSI", "psi", "[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}"]])
deliver_env.call(env_path, [["AWS_ACCESS_KEY_ID", "access-key-id", "[A-Z0-9]+"],
                            ["AWS_SECRET_ACCESS_KEY", "secret-access-key", "[A-Za-z0-9/+=]+"]])

# --- script ---------------------------------------------------------------------

# success-metric.sh runs after each successful pass (ExecStartPost) and records
# its time for the stopped-tracker alert (cookbooks/lxc-monitoring).
%w[mac-block-tracker.sh success-metric.sh].each do |name|
  staged = "#{staging_dir}/#{name}"
  remote_file staged do
    source "files/#{name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
  end

  execute "install #{name}" do
    command "sudo install -m 0755 -o root -g root #{staged} #{libexec_dir}/#{name}"
    not_if "diff -q #{staged} #{libexec_dir}/#{name} 2>/dev/null"
  end
end

# lxc-core creates it too, but at order 200, after the timer below has started.
execute "create #{textfile_dir} for mac-block-tracker" do
  command "sudo install -d -m 0755 -o root -g root #{textfile_dir}"
  not_if "test -d #{textfile_dir}"
end

# --- router host key ------------------------------------------------------------

# The tracker connects with StrictHostKeyChecking=yes against this file only,
# so a first connection cannot be steered to an impostor. The key is the RSA
# host key whose fingerprint home-monitor's rtx_sshd_host_key.main records in
# state (SHA256:IG5wh++ETKZvhr6PgG3yYoJM89ks24ppHdTC5D1uhaI, checked
# 2026-10-02). If the router's host key is ever regenerated, the tracker fails
# and mails until this file is updated.
known_hosts_staged = "#{staging_dir}/rtx-hnd.known_hosts"
remote_file known_hosts_staged do
  source "files/rtx-hnd.known_hosts"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
end

execute "install #{etc_dir}/known_hosts" do
  command "sudo install -m 0644 -o root -g root #{known_hosts_staged} #{etc_dir}/known_hosts"
  not_if "diff -q #{known_hosts_staged} #{etc_dir}/known_hosts 2>/dev/null"
end

# --- systemd --------------------------------------------------------------------

service_staged = "#{staging_dir}/mac-block-tracker.service"
remote_file service_staged do
  source "files/mac-block-tracker.service"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
end

timer_staged = "#{staging_dir}/mac-block-tracker.timer"
remote_file timer_staged do
  source "files/mac-block-tracker.timer"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
end

systemd_unit "mac-block-tracker.service" do
  staging_path service_staged
  start false
end

systemd_unit "mac-block-tracker.timer" do
  staging_path timer_staged
  companion_unit "mac-block-tracker.service"
end
