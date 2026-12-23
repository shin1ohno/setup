# frozen_string_literal: true
#
# T5-6 of the role split plan: bin/fleet-plan compare-shim, the slice of the
# inventory against the slice a machine's shim passes. bin/fleet-pin runs it
# before every pin, and phase 5 runs it before a machine's hosts.json row goes.
# Synthetic shims mirror the synthetic inventory fixture and each negative case
# breaks one fact; the last cases read the repository's own Elasticsearch
# shims, which take their address from node[:profile] at run time. Positive
# controls at the end.
#
#   ruby test/fleet/compare_shim_test.rb
require_relative "helper"

FleetTest.load_lib
BODY = FleetTest.fixture("inventory-synthetic.json").freeze
ROLES = FleetTest.roles.freeze
PUSHED = Fleet::Inventory.push_set(BODY).freeze

def run_compare(dir, body, *keys, entries: "#{dir}/pve", cookbooks: "#{dir}/cookbooks", push_set: "#{dir}/cookbooks/auto-mitamae-orchestrator/files/hosts.json")
  File.write("#{dir}/inv.json", JSON.generate(body))
  out, err, st = FleetTest.run("bin/fleet-plan", "compare-shim", *keys, "--inventory", "#{dir}/inv.json",
                               "--push-set", push_set, "--entries-dir", entries, "--cookbooks-dir", cookbooks)
  [st.exitstatus, out + err]
end

# Runs compare-shim on a variant: the block may edit the body and the shim
# files, which mirror the unedited body. [exit status, output].
def compare(*keys)
  Dir.mktmpdir("fleet-compare") do |dir|
    body = JSON.parse(JSON.generate(BODY))
    files = FleetTest.shim_binding(BODY, ROLES)
    yield(body, files) if block_given?
    FleetTest.write_files(dir, files)
    run_compare(dir, body, *keys)
  end
end

# The variant is refused, with exactly these differences.
def differs(*expected, keys: [], &block)
  status, out = compare(*keys, &block)
  got = out.lines.grep(/^differs\t/).map { |l| l.chomp.split("\t", 2).last }
  puts out.lines.map { |l| "     | #{l}" }.join unless status == 1 && got == expected
  status == 1 && got == expected
end

def entry(body, key, role)
  body["machines"][key]["roles"].find { |e| e["role"] == role }
end

def edit(files, key, from, to)
  path = "pve/lxc-#{key}.rb"
  raise "#{from} is not in the shim of #{key}" unless files[path].include?(from)
  files[path] = files[path].sub(from) { to }
end

FleetTest.check("T5-6 equal slices exit 0, for every machine with a hosts.json row") do
  status, out = compare
  puts out unless status.zero?
  status.zero? && out.lines.grep(/^equal\t/).map { |l| l.split("\t")[1] } == PUSHED && out.include?("OK: #{PUSHED.size} machine(s)")
end
FleetTest.check("T5-6 one differing tag exits 1 (in the inventory, in the shim)") do
  differs("host-b\tparam elastic_agent.tags") { |b| entry(b, "host-b", "elastic-agent")["params"]["tags"][1] = "other" } &&
    differs("host-b\tparam elastic_agent.tags") { |_b, f| edit(f, "host-b", '"elasticsearch", "host-b"', '"elasticsearch"') }
end
FleetTest.check("T5-6 a missing derived address exits 1 (the shim gives no peer, the inventory has no holder)") do
  missing = "needs one active holder of consent-app, found 0"
  shim = differs("host-f\tlxc-host-f.rb: cannot read the shim: host-f: hydra-server.consent_ip #{missing}") do |_b, f|
    edit(f, "host-f", /"consent-app" => \{[^}]*\},? ?/.match(f["pve/lxc-host-f.rb"])[0], "")
  end
  shim && differs("host-f\tthe inventory gives no slice: host-f: hydra-server.consent_ip #{missing}", keys: ["host-f"]) { |b| b["machines"]["host-g"]["roles"] = [] }
end
FleetTest.check("T5-6 a peer with another address, or another machine at the same address, exits 1") do
  differs("host-f\tparam hydra_server.consent_ip", "host-f\tfact peers", keys: ["host-f"]) { |b| b["machines"]["host-g"]["ip"] = "198.51.100.99" } &&
    differs("host-f\tfact peers") { |_b, f| edit(f, "host-f", '"host-g"', '"host-z"') }
end
FleetTest.check("T5-6 an extra role exits 1 (in the inventory, in the shim)") do
  differs("host-g\troles") { |b| b["machines"]["host-g"]["roles"] << { "role" => "kibana" } } &&
    differs("host-g\troles") { |_b, f| edit(f, "host-g", '["consent-app"]', '["consent-app", "kibana"]') }
end
FleetTest.check("T5-6 a shim without the baselines exits 1") do
  status, out = compare("host-g") { |_b, f| edit(f, "host-g", "fleet_legacy_entry(\n", "fleet_legacy_entry(\n  baselines: false,\n") }
  status == 1 && out.include?("differs\thost-g\troles\n") && out.include?("differs\thost-g\tparam elastic_agent.tags\n")
end
# Revision 1: what the offline pin check cannot see.
FleetTest.check("T5-6 an Elasticsearch node with another node's upgrade window exits 1") do
  differs("host-c\tparam apt_upgrades.timer.on_calendar") do |b|
    entry(b, "host-c", "elasticsearch-node")["params"] = entry(b, "host-b", "elasticsearch-node")["params"]
  end
end
FleetTest.check("T5-6 an Elasticsearch node that lost its upgrade window exits 1") do
  differs("host-c\tthe inventory gives no slice: host-c: elasticsearch-node requires parameter apt_upgrades_on_calendar") do |b|
    entry(b, "host-c", "elasticsearch-node").delete("params")
  end
end
FleetTest.check("T5-6 an upgrade mode the inventory sets on the PVE host exits 1") do
  differs("host-d\tparam apt_upgrades.mode") { |b| entry(b, "host-d", "pve-hypervisor")["params"]["apt_upgrades_mode"] = "auto" }
end
FleetTest.check("T5-6 an optional value the inventory lost exits 1") do
  differs("host-g\tparam apt_upgrades.mode") { |_b, f| edit(f, "host-g", "params: {}", 'params: { "lxc-base" => { "apt_upgrades_mode" => "auto" } }') } &&
    differs("host-a\tparam lxc_journald.system_max_use") { |b| b["machines"]["host-a"]["roles"].pop }
end
FleetTest.check("T5-6 a fact the shim gives is compared even when no parameter derives from it") do
  differs("host-g\tfact ip") { |_b, f| edit(f, "host-g", "facts: {  }", 'facts: { ip: "198.51.100.99" }') } &&
    differs("host-g\tfact ct_id") { |_b, f| edit(f, "host-g", "facts: {  }", "facts: { ct_id: 999 }") }
end
FleetTest.check("T5-6 an address from host-profile's table is compared") do
  differs("host-b\tparam elasticsearch.transport_host", "host-b\tfact ip") do |_b, f|
    f["cookbooks/host-profile/default.rb"] = f["cookbooks/host-profile/default.rb"].sub("198.51.100.12", "198.51.100.98")
  end
end
FleetTest.check("T5-6 named keys only: a difference on another machine is not reported, a key without a row is") do
  broken = ->(b, _f) { b["machines"]["host-g"]["roles"] << { "role" => "kibana" } }
  compare("host-a", "host-b", &broken)[0].zero? && differs("host-g\troles", keys: ["host-g"], &broken) && differs("host-m\tno hosts.json row", keys: ["host-m"])
end
FleetTest.check("T5-6 a machine whose row is gone is no longer compared") do
  hosts = "cookbooks/auto-mitamae-orchestrator/files/hosts.json"
  status, out = compare do |b, f|
    b["machines"]["host-g"]["roles"] << { "role" => "kibana" }
    f[hosts] = JSON.generate(JSON.parse(f[hosts]).reject { |r| r["label"] == "host-g" })
  end
  status.zero? && !out.include?("host-g") && out.include?("OK: #{PUSHED.size - 1} machine(s)")
end
FleetTest.check("T5-6 a row whose entry is missing, is no shim, or cannot be read exits 1") do
  differs("host-g\tno entry recipe lxc-host-g.rb") { |_b, f| f.delete("pve/lxc-host-g.rb") } &&
    differs("host-g\tlxc-host-g.rb is not a shim") { |_b, f| f["pve/lxc-host-g.rb"] = "include_cookbook \"lxc-consent\"\n" } &&
    differs("host-g\tlxc-host-g.rb: 2 fleet_legacy_entry calls instead of 1") { |_b, f| f["pve/lxc-host-g.rb"] *= 2 }
end
FleetTest.check("T5-6 a machine that is planned or missing in the inventory exits 1") do
  differs("host-k\tplanned in the inventory, so it has no slice") { |b| b["machines"]["host-k"]["state"] = "planned" } &&
    differs("host-k\tthe inventory gives no slice: host-k: no such machine in the inventory") { |b| b["machines"].delete("host-k") }
end
FleetTest.check("T5-6 prints names, not values") do
  _, out = compare do |b|
    entry(b, "host-b", "elastic-agent")["params"]["tags"][1] = "some-value"
    b["machines"]["host-g"]["ip"] = "198.51.100.99"
  end
  out.include?("differs\thost-b") && !out.include?("198.51.100") && !out.include?("some-value")
end

# The repository's own Elasticsearch shims (acceptance note B14): they hold no
# address, so a reader of literals alone would compare nothing. The inventory
# takes the address from the row and the rest from the shim. The rows are fixed
# here, not read from hosts.json: each phase 5 cutover deletes one of them from
# hosts.json, and the case must keep comparing all three shims after that.
ES = {
  "es-0" => { "host" => "192.168.1.77", "user" => "root", "role" => "pve/lxc-es-0.rb", "label" => "es-0", "ct_id" => 112 },
  "es-1" => { "host" => "192.168.1.78", "user" => "root", "role" => "pve/lxc-es-1.rb", "label" => "es-1", "ct_id" => 113 },
  "es-2" => { "host" => "192.168.1.79", "user" => "root", "role" => "pve/lxc-es-2.rb", "label" => "es-2", "ct_id" => 114 },
}.each_value(&:freeze).freeze

def real_es
  Dir.mktmpdir("fleet-compare-es") do |dir|
    needs = ROLES.find { |r| r["name"] == "elasticsearch-node" }["needs"]
    machines = ES.to_h do |key, row|
      args = JSON.parse(JSON.generate(FleetTest.shim_args("#{FleetTest::ROOT}/#{row["role"]}")))
      roles = (args["roles"] | args["params"].keys).map { |n| { "role" => n, "params" => args["params"][n] || {} } }
      [key, { "kind" => "lxc", "managed" => true, "state" => "active", "ip" => row["host"], "ct_id" => row["ct_id"], "roles" => roles,
              "frame" => { "nesting" => true, "unprivileged" => true, "mounts" => needs["mounts"] } }]
    end
    FileUtils.mkdir_p("#{dir}/cookbooks")
    FileUtils.cp_r("#{FleetTest::ROOT}/cookbooks/host-profile", "#{dir}/cookbooks/host-profile")
    yield(machines, "#{dir}/cookbooks/host-profile/default.rb") if block_given?
    File.write("#{dir}/es-rows.json", JSON.generate(ES.values))
    run_compare(dir, { "schema" => 3, "machines" => machines }, *ES.keys, entries: "#{FleetTest::ROOT}/pve",
                push_set: "#{dir}/es-rows.json")
  end
end

FleetTest.check("T5-6 real Elasticsearch shims: the address they take from node[:profile] equals the inventory's") do
  status, out = real_es
  puts out unless status.zero?
  literal = ES.values.any? { |r| File.read("#{FleetTest::ROOT}/#{r["role"]}").lines.grep_v(/^\s*#/).join.include?(r["host"]) }
  status.zero? && ES.size >= 3 && out.include?("OK: #{ES.size} machine(s)") && !literal
end
FleetTest.check("T5-6 real Elasticsearch shims: another address in host-profile's table, or in the inventory, exits 1") do
  key, row = ES.first
  expected = "differs\t#{key}\tparam elasticsearch.transport_host\n"
  table = real_es { |_m, profile| File.write(profile, File.read(profile).sub(%("#{row["host"]}"), '"198.51.100.98"')) }
  inventory = real_es { |m, _p| m[key]["ip"] = "198.51.100.98" }
  [table, inventory].all? { |status, out| status == 1 && out.include?(expected) }
end
FleetTest.check("T5-6 real Elasticsearch shims: a node with another node's upgrade window exits 1") do
  first, second = ES.keys
  status, out = real_es { |m, _p| m[second]["roles"][0] = m[first]["roles"][0] }
  status == 1 && out.lines.grep(/^differs/) == ["differs\t#{second}\tparam apt_upgrades.timer.on_calendar\n"]
end

PLAN = "bin/fleet-plan"
FleetTest.positive_controls(__FILE__, [
  ["one differing tag", "compare roles only", PLAN, "  param_differences(passed, s).each { |node_path, _a, _b| out << \"param \#{node_path}\" }\n", ""],
  ["from host-profile's table is compared", "skip facts not given as literals: leave node[:profile] empty", PLAN, "ip: spec && spec[\"ip\"] }", "ip: nil }"],
  ["from host-profile's table is compared", "skip facts not given as literals: drop the value derived from one", PLAN, "(passed[\"params\"].keys | s[\"params\"].keys).sort.each",
   "((passed[\"params\"].keys | s[\"params\"].keys) - [\"elasticsearch.transport_host\"]).sort.each"],
  ["an extra role", "skip the roles", PLAN, "  out << \"roles\" unless passed[\"roles\"] == s[\"roles\"]\n", ""],
  ["a fact the shim gives is compared", "skip the ip and ct_id a shim gives", PLAN, "  %w[ip ct_id].each { |f|", "  [].each { |f|"],
  ["a peer with another address", "skip the peers", PLAN, "  out << \"fact peers\" unless passed[\"facts\"][\"peers\"] == s[\"facts\"][\"peers\"]\n", ""],
  ["an optional value the inventory lost", "compare only parameters the shim sets", PLAN, "(passed[\"params\"].keys | s[\"params\"].keys).sort.each", "passed[\"params\"].keys.reject { |k| s[\"params\"][k].nil? }.sort.each"],
  ["one differing tag", "exit 0 on a difference", PLAN, "    if different.zero?\n", "    if true\n"],
  ["named keys only", "take a machine without a row as equal", PLAN, "[[\"no hosts.json row\"]]", "[[], { \"roles\" => [], \"params\" => {} }]"],
  ["a row whose entry is missing", "take a missing entry as equal", PLAN, "return [[\"no entry recipe \#{File.basename(path)}\"]] unless File.file?(path)",
   "return [[], { \"roles\" => [], \"params\" => {} }] unless File.file?(path)"],
  ["a row whose entry is missing", "take an unconverted entry as equal", PLAN, "return [[\"\#{File.basename(path)} is not a shim\"]] unless shim?(path)",
   "return [[], { \"roles\" => [], \"params\" => {} }] unless shim?(path)"],
  ["a row whose entry is missing", "take an unreadable shim as equal", PLAN, "return [[\"\#{File.basename(path)}: \#{problem}\"]] if problem", "return [[], { \"roles\" => [], \"params\" => {} }] if problem"],
  ["a machine that is planned or missing", "take a machine without a slice as equal", PLAN, "  [[\"the inventory gives no slice: \#{e.message}\"]]\n", "  [[], { \"roles\" => [], \"params\" => {} }]\n"],
  ["named keys only", "ignore the keys given", PLAN, "keys = args.empty? ? rows.map { |r| r[\"label\"] } : args", "keys = rows.map { |r| r[\"label\"] }"],
  ["prints names, not values", "print the values", PLAN, "{ |node_path, _a, _b| out << \"param \#{node_path}\" }", "{ |node_path, _a, _b| out << \"param \#{node_path} \#{_a} \#{_b}\" }"],
], focus: true)
FleetTest.finish
