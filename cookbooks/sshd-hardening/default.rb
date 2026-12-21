# frozen_string_literal: true
#
# sshd-hardening: key-only login and connection limits for OpenSSH's sshd, as
# one drop-in, /etc/ssh/sshd_config.d/10-setup-hardening.conf. lib/dropin.rb
# renders it and gives each setting's reason; files/install-dropin.sh puts it
# in place only once `sshd -t` accepts it alone and with the rest of the
# configuration and `sshd -T` reports its values. Then it restarts ssh.service
# where ssh.socket is active (pro-dev; a reload stops a socket-activated sshd)
# and reloads sshd elsewhere; open sessions stay either way. When a check
# fails it puts the old file back and leaves sshd alone; when the restart or
# the reload fails it also restarts sshd on the old file. Only a run that got
# sshd to take the file records it as applied, so the guard below lets the
# next converge try again after a failure or an interrupted run, and skips
# once it has worked.
#
# Linux only (the platform marker). It changes nothing for Tailscale SSH, which
# tailscaled serves itself to tailnet peers on a host with `tailscale set
# --ssh`; it governs what reaches sshd (the LAN, loopback, a forwarded port).
#
# Off switch for one host: delete the drop-in and restart sshd (it comes back
# on the next converge unless the cookbook is no longer included). Restart,
# not reload: a reload stops pro-dev's socket-activated sshd.
#   sudo rm /etc/ssh/sshd_config.d/10-setup-hardening.conf && sudo systemctl restart ssh

# mitamae has no require; the file is this cookbook's own code, loaded the way
# eternal-terminal loads lib/port_guard.rb.
eval(File.read(File.join(File.dirname(__FILE__), "lib", "dropin.rb")))

# The account lxc-shared-user provisions, with its lookup and default, so the
# two never disagree about who logs in.
login_user = node.dig(:lxc_shared_user, :name) || "shin1ohno"
staging_dir = "#{node[:setup][:root]}/sshd-hardening"
staged = "#{staging_dir}/10-setup-hardening.conf"
dropin = "/etc/ssh/sshd_config.d/10-setup-hardening.conf"
installer = File.join(File.dirname(__FILE__), "files", "install-dropin.sh")
expected = SshdHardening.expected(login_user).map { |line| line.shellescape }.join(" ")

directory node[:setup][:root] do
  mode "755"
end

directory staging_dir do
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "755"
end

file staged do
  content SshdHardening.dropin(login_user)
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "0644"
end

# --check compares the staged file with the drop-in and with the installer's
# record of the last time sshd took it; all three are 0644, so the guard reads
# them without root.
execute "install #{dropin} and have sshd use it" do
  command "sudo sh #{installer} #{staged} #{dropin} #{expected}"
  only_if "test -x /usr/sbin/sshd"
  not_if "sh #{installer} --check #{staged} #{dropin}"
end
