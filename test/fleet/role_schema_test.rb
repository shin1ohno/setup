# frozen_string_literal: true
#
# T4-1 and T4-2 of the role split plan (phase 4, section 5.4): the generated
# role catalogue and the role.json schema (bin/fleet-catalog). Every role of
# the repository must pass; each negative case edits one copy of a real role
# in memory and must be refused for the stated reason. Positive controls at
# the end mutate the role files and the validator.
#
#   ruby test/fleet/role_schema_test.rb
require_relative "helper"

ROOT = FleetTest::ROOT
load "#{ROOT}/bin/fleet-catalog"
C = Fleet::Catalog

roles, load_errors = C.load("#{ROOT}/roles")
names = roles.keys

FleetTest.check("T4-2 every roles/*/role.json passes the schema (#{roles.size} roles)") do
  puts load_errors.map { |e| "     #{e}" }.join("\n") unless load_errors.empty?
  load_errors.empty?
end
FleetTest.check("T4-2 the catalogue holds 27 assignable roles, 3 of them baselines") do
  roles.size == 27 && roles.values.count { |r| r.key?("baseline") } == 3
end
FleetTest.check("T4-2 the role bundles (roles/<x> without role.json) are not roles") do
  %w[core extras foundation llm lxc-core manage network programming server].none? { |b| roles.key?(b) }
end
# mac-block-tracker alone moves before phase 7 (owner decision 2026-12-20). The
# name is written out here: a second one has to change this test too.
FleetTest.check("T4-2 every explicit role but mac-block-tracker is movable: false and every baseline movable: true (until phase 7)") do
  movable = roles.select { |_, r| r["movable"] == true }.keys.sort
  baselines = roles.select { |_, r| r.key?("baseline") }.keys
  expected = (baselines + ["mac-block-tracker"]).sort
  puts "     movable: #{movable.inspect}, expected #{expected.inspect}" unless movable == expected
  movable == expected
end

# One negative case: a deep copy of role `name`, edited by the block, must be
# refused with an error that contains `expect`.
def refused(roles, names, name, expect)
  r = JSON.parse(JSON.generate(roles.fetch(name)))
  yield r
  errs = C.validate_role(name, r, names)
  puts "     errors: #{errs.inspect}" unless errs.any? { |e| e.include?(expect) }
  errs.any? { |e| e.include?(expect) }
end

FleetTest.check("T4-2 baseline.label (a key besides kind) is refused") do
  refused(roles, names, "lxc-base", "baseline allows only the key kind") { |r| r["baseline"]["label"] = "x" }
end
FleetTest.check("T4-2 a param without node is refused") do
  refused(roles, names, "lxc-base", "node must be a dotted node attribute path") { |r| r["params"]["journald_enabled"].delete("node") }
end
FleetTest.check("T4-2 integer cardinality 1 is refused") do
  refused(roles, names, "observability-stack", "cardinality must be the string") { |r| r["cardinality"] = 1 }
end
FleetTest.check("T4-2 baseline on a movable: false role is refused (B5)") do
  refused(roles, names, "elasticsearch-node", "a baseline role must be movable: true") { |r| r["baseline"] = { "kind" => ["lxc"] } }
end
FleetTest.check("T4-2 an unknown top-level key is refused (closed key set)") do
  refused(roles, names, "homebridge", "unknown key holders") { |r| r["holders"] = ["x"] }
end
FleetTest.check("T4-2 a platform outside the known kinds is refused") do
  refused(roles, names, "homebridge", "platforms must be") { |r| r["platforms"] = ["toaster"] }
end
FleetTest.check("T4-2 a baseline kind outside platforms is refused") do
  refused(roles, names, "lxc-base", "baseline.kind must be a non-empty subset of platforms") { |r| r["baseline"]["kind"] = ["macos"] }
end
FleetTest.check("T4-2 movable as a string is refused") do
  refused(roles, names, "homebridge", "movable must be true or false") { |r| r["movable"] = "false" }
end
FleetTest.check("T4-2 a non-integer order is refused") do
  refused(roles, names, "homebridge", "order must be an integer") { |r| r["order"] = "100" }
end
FleetTest.check("T4-2 a missing order is refused") do
  refused(roles, names, "homebridge", "missing key order") { |r| r.delete("order") }
end
FleetTest.check("T4-2 an unknown param type is refused") do
  refused(roles, names, "lxc-base", "type must be one of") { |r| r["params"]["journald_enabled"]["type"] = "boolean" }
end
FleetTest.check("T4-2 a default of the wrong type is refused") do
  refused(roles, names, "lxc-base", "default does not have type bool") { |r| r["params"]["journald_enabled"]["default"] = "yes" }
end
FleetTest.check("T4-2 needs keys outside nesting, privileged, mounts, tun are refused") do
  refused(roles, names, "weave", "needs keys must be a subset") { |r| r["needs"]["gpu"] = true }
end
FleetTest.check("T4-2 a consumes {role} entry naming an unknown role is refused") do
  refused(roles, names, "weave", "consumes names unknown role") { |r| r["consumes"] << { "role" => "no-such-role", "lines" => ["x"] } }
end
FleetTest.check("T4-2 a consumes {role} entry without lines is refused (B7 form)") do
  refused(roles, names, "weave", "consumes {role, lines}") { |r| r["consumes"] << { "role" => "kibana" } }
end
FleetTest.check("T4-2 a consumes {kind, lines} entry (an appliance) is accepted, an unknown kind refused") do
  C.validate_role("mac-block-tracker", roles["mac-block-tracker"], names).empty? &&
    roles["mac-block-tracker"]["consumes"] == [{ "kind" => "appliance", "lines" => ["cookbooks/mac-block-tracker/files/mac-block-tracker.sh:49"] }] &&
    refused(roles, names, "mac-block-tracker", "consumes {kind, lines} needs a known kind") { |r| r["consumes"] = [{ "kind" => "toaster", "lines" => ["x"] }] }
end
FleetTest.check("T4-2 a format: template with a placeholder other than <key> is refused (the slice replaces only <key>)") do
  refused(roles, names, "dev-workstation", "a format: template may use only <key>") { |r| r["params"]["tailscale_ssm_key"]["derive"] = "format:ct-<ct_id>" }
end
FleetTest.check("T4-2 the aws-billing names belong to observability-stack, not the elastic-agent baseline") do
  bill = ["/monitoring/elastic/aws-billing/access-key-id", "/monitoring/elastic/aws-billing/secret-access-key"]
  (roles["elastic-agent"]["secrets"]["fleet"] & bill).empty? && (roles["observability-stack"]["secrets"]["fleet"] & bill) == bill
end
FleetTest.check("T4-2 a secret name with an unknown placeholder is refused") do
  refused(roles, names, "dev-workstation", "unknown placeholder") { |r| r["secrets"]["fleet"] << "/tailscale/<host>-auth-key" }
end
FleetTest.check("T4-2 the <own ssm_prefix> placeholder is accepted (B6/B11)") do
  C.validate_role("pve-hypervisor", roles["pve-hypervisor"], names).empty? &&
    roles["pve-hypervisor"]["secrets"]["fleet"].include?("<own ssm_prefix>/private")
end
FleetTest.check("T4-2 a derived param with a default is refused") do
  refused(roles, names, "dev-workstation", "a derived param has no default") { |r| r["params"]["hostname"]["default"] = "x" }
end
FleetTest.check("T4-2 ip_of naming an unknown role is refused") do
  refused(roles, names, "hydra-server", "ip_of names an unknown role") { |r| r["params"]["consent_ip"]["derive"] = "ip_of:nobody" }
end
FleetTest.check("T4-2 an unknown observe.agent_inputs value is refused") do
  refused(roles, names, "observability-stack", "observe.agent_inputs") { |r| r["observe"]["agent_inputs"] << "telepathy" }
end
FleetTest.check("T4-2 two roles writing one node path are refused") do
  Dir.mktmpdir("fleet-roles") do |dir|
    FileUtils.cp_r(Dir.glob("#{ROOT}/roles/*"), dir)
    r = JSON.parse(File.read("#{dir}/kibana/role.json"))
    r["params"] = { "x" => { "type" => "bool", "node" => "lxc_journald.enabled" } }
    File.write("#{dir}/kibana/role.json", JSON.generate(r))
    _, errs = C.load(dir)
    errs.any? { |e| e.include?("node path lxc_journald.enabled is also written by") }
  end
end
# The errors about node path "x.y" when roles role-a, role-b, ... with these
# platforms all write it.
def shared_path(*platforms)
  Dir.mktmpdir("fleet-roles") do |dir|
    platforms.each_with_index do |kinds, i|
      name = "role-#{("a".ord + i).chr}"
      FileUtils.mkdir_p("#{dir}/#{name}")
      File.write("#{dir}/#{name}/role.json", JSON.generate(
        "name" => name, "platforms" => kinds, "cardinality" => "n", "movable" => false, "order" => 100,
        "params" => { "p" => { "type" => "bool", "node" => "x.y", "required" => false } }
      ))
    end
    _, errs = C.load(dir)
    other = errs.reject { |e| e.include?("node path x.y") }
    raise "unexpected errors: #{other.inspect}" unless other.empty?
    errs.map { |e| e.sub("/role.json: node path x.y is also written by", "").sub("roles/", "") }
  end
end
FleetTest.check("T4-2 roles whose platforms have no kind in common may write one node path (revision 1, M1)") do
  shared_path(["lxc"], ["pve-host"]).empty? && shared_path(["lxc"], ["pve-host"], ["macos"]).empty?
end
FleetTest.check("T4-2 roles that share one of several platforms may not write one node path") do
  shared_path(%w[lxc pve-host], ["pve-host"]) == ["role-b role-a"] &&
    # every earlier writer counts, not only the first
    shared_path(["lxc"], ["pve-host"], %w[macos pve-host]) == ["role-c role-b"]
end

# T4-1: the committed catalogue equals the generated bytes.
FleetTest.check("T4-1 bin/fleet-catalog --check passes on the committed roles/catalog.json") do
  out, err, st = FleetTest.run("bin/fleet-catalog", "--check")
  puts "     #{err.strip}" unless st.success?
  st.success? && out.include?("27 roles")
end
FleetTest.check("T4-1 a role.json edited without regenerating fails --check") do
  Dir.mktmpdir("fleet-catalog") do |dir|
    FileUtils.cp_r(Dir.glob("#{ROOT}/roles/*"), dir)
    r = JSON.parse(File.read("#{dir}/homebridge/role.json"))
    r["needs"] = { "nesting" => true }
    File.write("#{dir}/homebridge/role.json", JSON.pretty_generate(r) + "\n")
    _, err, st = FleetTest.run("bin/fleet-catalog", "--check", "--roles-dir", dir, "--catalog", "#{dir}/catalog.json")
    !st.success? && err.include?("differs from the generated bytes")
  end
end
FleetTest.check("T4-1 the catalogue exports inventory_schemas = ACCEPTED_SCHEMAS and no node paths, secrets or order") do
  cat = JSON.parse(File.read("#{ROOT}/roles/catalog.json"))
  text = File.read("#{ROOT}/roles/catalog.json")
  cat["catalog_schema"] == 1 && cat["inventory_schemas"] == Fleet::Inventory::ACCEPTED_SCHEMAS &&
    !text.include?("\"node\"") && !text.include?("\"secrets\"") && !text.include?("\"order\"") &&
    !cat["roles"]["dev-workstation"]["params"].key?("hostname") && cat["roles"]["elastic-agent"]["params"].key?("tags")
end
FleetTest.check("T4-1 the catalogue is key-sorted with one trailing newline") do
  text = File.read("#{ROOT}/roles/catalog.json")
  text.end_with?("}\n") && !text.end_with?("\n\n") && text == JSON.pretty_generate(C.sorted(JSON.parse(text))) + "\n"
end

fc = "bin/fleet-catalog"
FleetTest.positive_controls(__FILE__, [
  ["edit one role.json without regenerating", "roles/homebridge/role.json", "\"cardinality\": \"1\"", "\"cardinality\": \"n\""],
  ["add baseline.label", "roles/lxc-base/role.json", "\"kind\": [\n      \"lxc\"\n    ]\n  },",
   "\"kind\": [\n      \"lxc\"\n    ],\n    \"label\": \"x\"\n  },"],
  ["omit node on a param", "roles/hydra-server/role.json", "      \"node\": \"hydra_server.admin_bind_host\",\n", ""],
  ["write \"cardinality\": 1", "roles/observability-stack/role.json", "\"cardinality\": \"1\"", "\"cardinality\": 1"],
  ["add baseline to a movable:false role (B5)", [["roles/elasticsearch-node/role.json", "\"cardinality\": \"n\",",
                                                   "\"baseline\": {\"kind\": [\"lxc\"]},\n  \"cardinality\": \"n\","],
                                                  ["roles/catalog.json", "\"elasticsearch-node\": {\n",
                                                   "\"elasticsearch-node\": {\n      \"baseline\": {\n        \"kind\": [\n          \"lxc\"\n        ]\n      },\n"]]],
  ["make another explicit role movable", [["roles/roon-server/role.json", "\"movable\": false", "\"movable\": true"],
                                          ["roles/catalog.json", "\"roon-server\": {\n      \"cardinality\": \"1\",\n      \"movable\": false",
                                           "\"roon-server\": {\n      \"cardinality\": \"1\",\n      \"movable\": true"]]],
  ["drop the baseline-needs-movable rule", fc, "        errs << \"\#{where}: a baseline role must be movable: true\" unless r[\"movable\"] == true\n", ""],
  ["accept any baseline key", fc, "if !b.is_a?(Hash) || b.keys != [\"kind\"]", "if !b.is_a?(Hash)"],
  ["accept an integer cardinality", fc, "unless %w[1 n].include?(r[\"cardinality\"])", "unless [1, \"1\", \"n\"].include?(r[\"cardinality\"])"],
  ["stop requiring node", fc, "unless pd[\"node\"].is_a?(String) && pd[\"node\"].match?(NODE_PATH)", "if false"],
  ["generate without sorting keys", fc, "JSON.pretty_generate(sorted(cat))", "JSON.pretty_generate(cat)"],
  ["accept any placeholder in a format: template", fc, "!(d.scan(/<[^>]*>/) - [\"<key>\"]).empty?", "false"],
  ["refuse a shared node path whatever the platforms (the rule before M1)", fc, "o == dir || (Array(parsed[o][\"platforms\"]) & Array(r[\"platforms\"])).empty?", "o == dir"],
  ["put a hypervisor role on LXCs, where lxc-base writes the same node path", "roles/pve-hypervisor/role.json",
   "\"platforms\": [\n    \"pve-host\"\n  ]", "\"platforms\": [\n    \"pve-host\",\n    \"lxc\"\n  ]"],
  ["drop the node path rule", fc, "            errs << \"roles/\#{dir}/role.json: node path \#{pd[\"node\"]} is also written by \#{o}\"\n", ""],
  ["compare only with the first writer of a node path", fc, "          others << dir\n", "          others << dir if others.empty?\n"],
  ["share a node path unless the platforms are equal", fc, "(Array(parsed[o][\"platforms\"]) & Array(r[\"platforms\"])).empty?", "parsed[o][\"platforms\"] != r[\"platforms\"]"],
  ["accept any kind in a consumes {kind} entry", fc, " && KINDS.include?(c[\"kind\"])\n", "\n"],
])
FleetTest.finish
