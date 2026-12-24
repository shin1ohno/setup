# frozen_string_literal: true
#
# awscli (Linux): the official v2 zip installer. The staging directory and the
# /usr/local/bin PATH prepend are shared with darwin.rb — see common.rb.
#
# No arch arm: the pre-split `case` raised on anything but ubuntu/darwin, and
# no arch host exists in this fleet. An arch host now resolves to this recipe
# and still fails loudly — install_package raises on a platform it has no
# package name for — rather than converging with the CLI missing.

include_recipe "common"

archive_path = "#{node[:setup][:root]}/awscli/awscliv2.zip"
signature_path = "#{archive_path}.sig"
key_path = "#{node[:setup][:root]}/awscli/aws-cli-team.asc"
keyring_path = "#{node[:setup][:root]}/awscli/aws-cli-team.gpg"
installed = "test -d /usr/local/aws-cli/v2/current"

install_package "unzip" do
  ubuntu "unzip"
end

# Debian 13 no longer pulls gpgv in through apt.
install_package "gpgv" do
  ubuntu "gpgv"
end

# AWS CLI Team key, fingerprint FB5D B77F D5C1 18B8 0511 ADA8 A631 0ACC 4672
# 475C, from the AWS CLI install guide. It expires 2027-07-01.
remote_file key_path do
  source "files/aws-cli-team.asc"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
end

# gpgv reads only a binary keyring: strip the armor headers and checksum.
dearmor = "sed -n '/^$/,/^=/{/^=/!p}' #{key_path.shellescape} | base64 -d > #{keyring_path.shellescape}"

verify = lambda do |zip, sig|
  "gpgv --keyring #{keyring_path.shellescape} #{sig.shellescape} #{zip.shellescape}"
end

# Publish the archive only after its PGP signature checks out, so a truncated
# or altered download never reaches unzip. A machine that already has the CLI
# downloads nothing.
execute "download awscli v2 installer" do
  command <<~SH.strip
    set -eu
    #{dearmor}
    curl --silent --fail --show-error \\
      https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip \\
      -o #{archive_path.shellescape}.part
    curl --silent --fail --show-error \\
      https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip.sig \\
      -o #{signature_path.shellescape}
    #{verify.call("#{archive_path}.part", signature_path)}
    mv #{archive_path.shellescape}.part #{archive_path.shellescape}
  SH
  not_if "#{installed} || #{verify.call(archive_path, signature_path)} 2>/dev/null"
end

# -o: an extraction left by an earlier, unverified archive is overwritten.
execute "unzip -qo #{archive_path.shellescape} -d #{node[:setup][:root]}/awscli" do
  not_if installed
end

execute "sudo -p 'Enter your password to install awscli: ' #{node[:setup][:root]}/awscli/aws/install" do
  # Direct filesystem check — `which aws` was failing under mitamae's
  # specinfra wrapper PATH and re-firing the installer, which then
  # errored with "Found preexisting AWS CLI installation".
  not_if installed
end
