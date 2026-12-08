# frozen_string_literal: true
#
# T4-3 of the role split plan (phase 4, section 5.4): the partition of
# cookbooks among assignable roles. (1) A roles/ directory that some recipe
# includes by a literal include_role (a bundle such as roles/core or
# roles/lxc-core) has no role.json: bundles are not assignable. (2) No
# cookbook is the top-level include of two assignable roles' bodies
# (roles/<name>/default.rb beside a role.json). bin/lint-cookbooks takes the
# rule over in step 4.7. A role whose entry is not converted yet (step 4.5)
# has no body, so rule (2) is also exercised on synthetic trees and by the
# positive controls.
#
#   ruby test/fleet/partition_test.rb
require_relative "helper"

# Top-level lines of a recipe: comments and method bodies are skipped, as
# bin/audit-cookbook-reachability skips them.
def top_level_lines(path)
  out = []
  depth = []
  File.foreach(path) do |raw|
    indent = raw[/\A */].length
    if raw =~ /\A\s*def\b/
      depth.push(indent)
      next
    end
    if raw =~ /\A\s*end\b/ && !depth.empty? && indent == depth.last
      depth.pop
      next
    end
    out << raw if depth.empty? && raw !~ /\A\s*#/
  end
  out
end

# [problems] for a tree.
def partition_problems(root)
  problems = []
  assignable = Dir.glob("#{root}/roles/*/role.json").map { |f| File.basename(File.dirname(f)) }.sort
  recipes = Dir.glob("#{root}/{*.rb,pve/*.rb,cookbooks/**/*.rb,roles/**/*.rb}").sort
  recipes.each do |path|
    File.foreach(path) do |line|
      next if line =~ /\A\s*#/
      line.scan(/\binclude_role\s+"([^"]+)"/) do |m|
        name = m[0].split("::").first
        problems << "roles/#{name} is included by #{path.sub("#{root}/", "")} (a bundle) but has a role.json" if assignable.include?(name)
      end
    end
  end
  owner = {}
  assignable.each do |role|
    body = "#{root}/roles/#{role}/default.rb"
    next unless File.file?(body)
    top_level_lines(body).each do |line|
      line.scan(/\binclude_cookbook\s+"([^"]+)"/) do |m|
        cb = m[0].split("::").first
        problems << "cookbook #{cb} is a top-level include of both #{owner[cb]} and #{role}" if owner[cb] && owner[cb] != role
        owner[cb] ||= role
      end
    end
  end
  problems.uniq
end

def write(dir, rel, text)
  FileUtils.mkdir_p(File.dirname("#{dir}/#{rel}"))
  File.write("#{dir}/#{rel}", text)
end

FleetTest.check("T4-3 the tree under test partitions its cookbooks among assignable roles") do
  p = partition_problems(FleetTest::ROOT)
  puts p.map { |x| "     #{x}" }.join("\n") unless p.empty?
  p.empty?
end
FleetTest.check("T4-3 the bundles included by include_role (lxc-core, core, ...) have no role.json") do
  %w[lxc-core core programming llm].none? { |b| File.exist?("#{FleetTest::ROOT}/roles/#{b}/role.json") }
end
FleetTest.check("T4-3 synthetic: one cookbook in two role bodies is reported") do
  Dir.mktmpdir("fleet-partition") do |d|
    %w[role-a role-b].each { |r| write(d, "roles/#{r}/role.json", "{}\n") }
    write(d, "roles/role-a/default.rb", "include_cookbook \"cb-1\"\n")
    write(d, "roles/role-b/default.rb", "include_cookbook \"cb-2\"\ninclude_cookbook \"cb-1::linux\"\n")
    partition_problems(d) == ["cookbook cb-1 is a top-level include of both role-a and role-b"]
  end
end
FleetTest.check("T4-3 synthetic: an include inside a method body or a comment is not a top-level include") do
  Dir.mktmpdir("fleet-partition") do |d|
    %w[role-a role-b].each { |r| write(d, "roles/#{r}/role.json", "{}\n") }
    write(d, "roles/role-a/default.rb", "include_cookbook \"cb-1\"\n")
    write(d, "roles/role-b/default.rb", "# include_cookbook \"cb-1\"\ndef helper\n  include_cookbook \"cb-1\"\nend\n")
    partition_problems(d).empty?
  end
end
FleetTest.check("T4-3 synthetic: a bundle with a role.json is reported") do
  Dir.mktmpdir("fleet-partition") do |d|
    write(d, "roles/bundle-b/role.json", "{}\n")
    write(d, "roles/bundle-b/default.rb", "include_cookbook \"cb-1\"\n")
    write(d, "pve/lxc-x.rb", "include_role \"bundle-b\"\n")
    partition_problems(d) == ["roles/bundle-b is included by pve/lxc-x.rb (a bundle) but has a role.json"]
  end
end

FleetTest.positive_controls(__FILE__, [
  ["add include_cookbook \"lxc-elasticsearch\" to roles/kibana/default.rb",
   [["roles/elasticsearch-node/default.rb", nil, "include_cookbook \"lxc-elasticsearch\"\n"],
    ["roles/kibana/default.rb", "include_cookbook \"lxc-kibana\"\n", "include_cookbook \"lxc-kibana\"\ninclude_cookbook \"lxc-elasticsearch\"\n"]]],
  ["give the lxc-core bundle a role.json", "roles/lxc-core/role.json", nil, "{}\n"],
  ["drop rule (2)", "test/fleet/partition_test.rb",
   "        problems << \"cookbook \#{cb} is a top-level include of both \#{owner[cb]} and \#{role}\" if owner[cb] && owner[cb] != role\n", ""],
  ["count includes inside method bodies", "test/fleet/partition_test.rb", "    out << raw if depth.empty? && raw !~ /\\A\\s*#/", "    out << raw"],
])
FleetTest.finish
