# frozen_string_literal: true
#
# restic-backup: a daily backup of one machine to its own S3 bucket. home-monitor
# backups.tf creates the bucket, the password and the grant of fleet/<machine>;
# restore steps are in its docs/runbooks/machine-backup-restore.md.
# lxc-base params set node[:restic_backup]: machine, sources (paths) and fresh
# (directories that must hold a file newer than three days).
machine = node[:restic_backup][:machine]
sources = node[:restic_backup][:sources]
fresh = node[:restic_backup][:fresh] || []
stage = "#{node[:setup][:root]}/restic-backup"

package "restic" do
  user "root"
end

directory node[:setup][:root] do
  mode "755"
end

directory stage do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
end

file "#{stage}/restic-backup.conf" do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  content <<~CONF
    MACHINE="#{machine}"
    SOURCES="#{sources.join(' ')}"
    FRESH="#{fresh.join(' ')}"
  CONF
end

%w[restic-backup.sh excludes restic-backup.service restic-backup.timer].each do |name|
  remote_file "#{stage}/#{name}" do
    source "files/#{name}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
  end
end

{
  "restic-backup.sh" => ["/usr/local/sbin/restic-backup", "755"],
  "restic-backup.conf" => ["/etc/restic-backup/config", "644"],
  "excludes" => ["/etc/restic-backup/excludes", "644"],
  "restic-backup.service" => ["/etc/systemd/system/restic-backup.service", "644"],
  "restic-backup.timer" => ["/etc/systemd/system/restic-backup.timer", "644"],
}.each do |name, (target, mode)|
  execute "install #{target}" do
    command "sudo install -D -m #{mode} -o root -g root #{stage}/#{name} #{target}"
    not_if "cmp -s #{stage}/#{name} #{target}"
    notifies :run, "execute[enable restic-backup timer]"
  end
end

execute "enable restic-backup timer" do
  command "sudo systemctl daemon-reload && sudo systemctl enable restic-backup.timer && " \
          "sudo systemctl restart restic-backup.timer"
  action :nothing
end
