# frozen_string_literal: true
#
# T4-3 of the role split plan (phase 4, section 5.4): bin/lint-cookbooks check
# 18, the partition of cookbooks among roles. (1) A role that some recipe
# includes by a literal include_role (a bundle such as roles/core or
# roles/lxc-core) has no role.json: bundles are not assignable. (2) No cookbook
# is the top-level include of two assignable roles (roles/<name>/default.rb
# beside a role.json), or of two bundles. One of each may share a cookbook.
#
#   ruby test/fleet/partition_test.rb
require_relative "lint_tree"

ROLE_A = { "roles/role-a/role.json" => "{}\n", "roles/role-a/default.rb" => "include_cookbook \"cb-1\"\n" }.freeze
BODY_B = "roles/role-b/default.rb"

# The findings of check 18 on role-a (cb-1) and a second role.
def partition(body, json: true, **files)
  LintTree.synthetic(18, ROLE_A.merge(BODY_B => body).merge(json ? { "roles/role-b/role.json" => "{}\n" } : {}).merge(files.transform_keys(&:to_s)))
end

FleetTest.check("T4-3 the tree under test partitions its cookbooks among roles") do
  out, ok = LintTree.repository
  puts out unless ok
  ok
end
FleetTest.check("T4-3 the bundles included by include_role (lxc-core, core, ...) have no role.json") do
  %w[lxc-core core programming llm].none? { |b| File.exist?("#{FleetTest::ROOT}/roles/#{b}/role.json") }
end
FleetTest.check("T4-3 synthetic: one cookbook in two role bodies is reported at the second include") do
  partition("include_cookbook \"cb-2\"\ninclude_cookbook \"cb-1::linux\"\n") == ["#{BODY_B}:2"] &&
    partition("include_platform_cookbook(\"cb-1\")\n") == ["#{BODY_B}:1"] && partition("include_cookbook \"cb-2\"\n") == []
end
FleetTest.check("T4-3 synthetic: the message names the cookbook and its owner") do
  LintTree.messages(18, ROLE_A.merge(BODY_B => "include_cookbook \"cb-1\"\n", "roles/role-b/role.json" => "{}\n"))
          .first.include?("cookbook \"cb-1\" is already a top-level include of the assignable role \"role-a\"")
end
FleetTest.check("T4-3 synthetic: one role may include a cookbook twice") do
  partition("include_cookbook \"cb-2\"\ninclude_cookbook \"cb-2::linux\"\n") == []
end
FleetTest.check("T4-3 synthetic: an include inside a method body or a comment is not a top-level include") do
  partition("# include_cookbook \"cb-1\"\ndef helper\n  include_cookbook \"cb-1\"\nend\n") == [] &&
    partition("def helper\n  1\nend\ninclude_cookbook \"cb-1\"\n") == ["#{BODY_B}:4"]
end
FleetTest.check("T4-3 synthetic: a method on one line does not hide the includes after it") do
  ["def x; 1; end", "def x() 1 end # note", "def x = 1", "def x(a = 1) = a", "def self.x? = true"].all? do |d|
    partition("#{d}\ninclude_cookbook \"cb-1\"\n") == ["#{BODY_B}:2"]
  end
end
FleetTest.check("T4-3 synthetic: a longer method whose first line looks like one line still hides its body") do
  ["def x=(v)", "def x(a = 1)", "def x # to the end", "def ==(o)"].all? do |d|
    partition("#{d}\n  include_cookbook \"cb-1\"\nend\n") == []
  end && partition("def x = include_cookbook(\"cb-1\")\n") == []
end
FleetTest.check("T4-3 synthetic: a bundle and an assignable role may share a cookbook, two bundles may not") do
  bundle = "include_cookbook \"cb-1\"\n"
  partition(bundle, json: false) == [] && partition(bundle, json: false, "roles/role-c/default.rb": bundle) == ["roles/role-c/default.rb:1"]
end
FleetTest.check("T4-3 synthetic: a role.json on a bundle is reported at each include_role") do
  %w[pve/lxc-x.rb linux.rb claude-cloud.rb converge.rb cookbooks/cb-1/default.rb roles/role-a/default.rb].all? do |f|
    LintTree.synthetic(18, "roles/bundle-b/role.json" => "{}\n", "roles/bundle-b/default.rb" => "include_cookbook \"cb-2\"\n",
                           f => "# include_role \"bundle-b\"\ninclude_role \"bundle-b\"\n") == ["#{f}:2"]
  end
end

LINT = "bin/lint-cookbooks"
FleetTest.positive_controls(__FILE__, [
  ["the tree under test", "add include_cookbook \"lxc-elasticsearch\" to roles/kibana/default.rb",
   "roles/kibana/default.rb", "include_cookbook \"lxc-kibana\"\n", "include_cookbook \"lxc-kibana\"\ninclude_cookbook \"lxc-elasticsearch\"\n"],
  ["the tree under test", "give the lxc-core bundle a role.json", "roles/lxc-core/role.json", nil, "{}\n"],
  ["the bundles", "give the lxc-core bundle a role.json", "roles/lxc-core/role.json", nil, "{}\n"],
  ["one cookbook in two", "drop rule (2)", LINT, "  next if owner == role\n", "  next\n"],
  ["one cookbook in two", "keep ::recipe in the name", LINT, "[i + 1, name.split(\"::\").first]", "[i + 1, name]"],
  ["one cookbook in two", "skip include_platform_cookbook", LINT, "\"include_cookbook|include_platform_cookbook\"", "\"include_cookbook\""],
  ["one cookbook in two", "read no include(...) call", LINT, "(?:\#{methods})[ (]+", "(?:\#{methods})[ ]+"],
  ["one cookbook in two", "look at bundles only", LINT, "Dir[\"roles/*/default.rb\"].sort.each do |body|\n", "Dir[\"roles/*/default.rb\"].sort.each do |body|\n  next if File.file?(body.sub(\"default.rb\", \"role.json\"))\n"],
  ["one role may", "report a second include in one role", LINT, "  next if owner == role\n", ""],
  ["inside a method body", "count includes inside method bodies", LINT, "next [] if !defs.empty? || raw", "next [] if raw"],
  ["inside a method body", "count commented includes", LINT, "next [] if !defs.empty? || raw =~ /\\A\\s*#/", "next [] unless defs.empty?"],
  ["inside a method body", "never leave a method body", LINT, "      defs.pop\n", "      nil\n"],
  ["a method on one line", "open a body at every def", LINT, "    next [] if raw =~ ONE_LINE_DEF\n", ""],
  ["a method on one line", "know no def ... end line", LINT, "ONE_LINE_DEF = /\\A\\s*def\\b[^#]*\\bend\\s*(?:#|$)|", "ONE_LINE_DEF = /"],
  ["a method on one line", "know no endless def", LINT, "|\\A\\s*def\\s+[\\w.]+[?!]?(?:\\s*\\(.*\\)\\s*|\\s+)=(?![=~>])/", "/"],
  ["a longer method", "take a setter for an endless def", LINT, "(?:\\s*\\(.*\\)\\s*|\\s+)=(?![=~>])", "(?:\\s*\\(.*\\)\\s*|\\s*)=(?![=~>])"],
  ["a longer method", "find end in a comment", LINT, "def\\b[^#]*\\bend", "def\\b.*\\bend"],
  ["a longer method", "scan the def line", LINT, "    next [] if raw =~ ONE_LINE_DEF\n\n    if raw =~ /\\A\\s*def\\b/\n", "    if raw =~ /\\A\\s*def\\b/ && raw !~ ONE_LINE_DEF\n"],
  ["may share a cookbook", "put bundles and assignable roles in one group", LINT, "group = assignable.include?(role) ? \"assignable role\" : \"bundle\"", "group = \"role\""],
  ["may share a cookbook", "look at assignable roles only", LINT, "Dir[\"roles/*/default.rb\"].sort.each do |body|\n", "Dir[\"roles/*/default.rb\"].sort.each do |body|\n  next unless File.file?(body.sub(\"default.rb\", \"role.json\"))\n"],
  ["a role.json on a bundle", "drop rule (1)", LINT, "      next unless assignable.include?(role)\n", "      next\n"],
  ["a role.json on a bundle", "skip converge.rb", LINT, "[\"claude-cloud.rb\", \"converge.rb\"]", "[\"claude-cloud.rb\"]"],
  ["a role.json on a bundle", "skip claude-cloud.rb", LINT, "[\"claude-cloud.rb\", \"converge.rb\"]", "[\"converge.rb\"]"],
], focus: true)
FleetTest.finish
