# frozen_string_literal: true

# pstack: a pinned, read-only copy of part of the upstream pstack documents
# (MIT) plus the worker adapter cos/WORKER.md and cos/CONTROLLER.md, the
# overlay that classifies each vendored skill and playbook for the
# controller's scripts/skill_triggers.py. Workers read these files by path;
# nothing here is a skill, a plugin or a command, and no upstream script is
# vendored. files/VENDOR.md is the only record of the pin: this recipe
# derives the version directory and the file list from it at compile time,
# and bin/test-claude-distribution checks every vendored byte against it.
pstack_vendor_md = File.read(File.join(File.dirname(__FILE__), "files", "VENDOR.md"))

pstack_commit = nil
pstack_revision = nil
pstack_retired = []
pstack_files = []
pstack_vendor_md.split("\n").each do |line|
  if line =~ /\ACommit: ([0-9a-f]{40})\z/
    pstack_commit = $1
  elsif line =~ /\AAdapter revision: (r[0-9]+)\z/
    pstack_revision = $1
  elsif line =~ /\ARetired: ([0-9a-f]{12}-r[0-9]+)\z/
    pstack_retired << $1
  elsif line.start_with?("Retired:")
    raise "pstack VENDOR.md line #{line.inspect} is not Retired: <12 hex>-r<n>"
  elsif line =~ /\A100644 blob [0-9a-f]{40} +[0-9]+\tpstack\/([A-Za-z0-9._\/-]+)\z/
    pstack_files << $1
  end
end
raise "pstack VENDOR.md must name one Commit (40 hex)" if pstack_commit.nil?
raise "pstack VENDOR.md must name an Adapter revision (r<n>)" if pstack_revision.nil?
raise "pstack VENDOR.md lists no vendored file" if pstack_files.empty?
pstack_files.each do |path|
  raise "pstack VENDOR.md path #{path} leaves the version directory" if path.split("/").include?("..")
end

pstack_version = "#{pstack_commit[0, 12]}-#{pstack_revision}"
raise "pstack #{pstack_version} is the current version and cannot be retired" if pstack_retired.include?(pstack_version)

pstack_root = "#{node[:setup][:home]}/.agents/pstack"
pstack_dir = "#{pstack_root}/#{pstack_version}"

# [path under the version directory, source under files/ in this cookbook]
pstack_placements = pstack_files.map { |path| [path, "upstream/#{path}"] }
pstack_placements << ["cos/WORKER.md", "cos/WORKER.md"]
pstack_placements << ["cos/CONTROLLER.md", "cos/CONTROLLER.md"]

pstack_dirs = ["#{node[:setup][:home]}/.agents", pstack_root, pstack_dir]
pstack_placements.each do |path, _src|
  parts = path.split("/")
  parts.pop
  prefix = pstack_dir
  parts.each do |part|
    prefix = "#{prefix}/#{part}"
    pstack_dirs << prefix
  end
end

pstack_dirs.uniq.each do |dir|
  directory dir do
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "755"
    action :create
  end
end

# The literal files/ prefix marks each source as a committed asset for
# bin/lint-cookbooks check 15, so the content diff shows only the git blob.
pstack_placements.each do |path, src|
  remote_file "#{pstack_dir}/#{path}" do
    source "files/#{src}"
    owner node[:setup][:user]
    group node[:setup][:group]
    mode "644"
    action :create
  end
end

# CURRENT goes last, so a reader that follows it finds every file in place.
file "#{pstack_root}/CURRENT" do
  content "#{pstack_version}\n"
  owner node[:setup][:user]
  group node[:setup][:group]
  mode "644"
  action :create
end

# A retired version directory is removed whole (mitamae never prunes). Retire
# a version only after no brief or running task names it.
pstack_retired.each do |version|
  directory "#{pstack_root}/#{version}" do
    action :delete
  end
end
