# frozen_string_literal: true
#
# sshd-hardening: key-only login and connection limits for OpenSSH's sshd, as
# one drop-in, /etc/ssh/sshd_config.d/10-setup-hardening.conf. lib/dropin.rb
# renders it and gives each setting's reason; files/install-dropin.sh puts it
# in place only once `sshd -t` accepts it alone and with the rest of the
# configuration and `sshd -T` reports its values, and reloads sshd (open
# sessions stay). When a check or the reload fails it puts the old file back,
# so the guard below lets the next converge try again.
#
# Linux only (the platform marker). It changes nothing for Tailscale SSH, which
# tailscaled serves itself to tailnet peers on a host with `tailscale set
# --ssh`; it governs what reaches sshd (the LAN, loopback, a forwarded port).
#
# Off switch for one host: delete the drop-in and reload sshd (it comes back
# on the next converge unless the cookbook is no longer included):
#   sudo rm /etc/ssh/sshd_config.d/10-setup-hardening.conf && sudo systemctl reload ssh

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

# The drop-in is 0644 in a 0755 directory, so the guard reads it without root.
execute "install #{dropin} and reload sshd" do
  command "sudo sh #{installer} #{staged} #{dropin} #{expected}"
  only_if "test -x /usr/sbin/sshd"
  not_if "diff -q #{staged} #{dropin} >/dev/null 2>&1"
end
