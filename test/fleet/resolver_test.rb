# frozen_string_literal: true
#
# T7, T9 and T12 of the phase 2 plan (Linear SH1-487): Fleet::Resolver and
# bin/fleet-plan on synthetic data only (keys host-*, addresses in
# 198.51.100.0/24, every registry kind plus appliance, inserted out of key
# order). Positive controls at the end: each mutant must fail a case.
#
#   ruby test/fleet/resolver_test.rb
require_relative "helper"

FleetTest.load_lib
R = Fleet::Resolver
registry = FleetTest.fixture("registry-synthetic.json")
push_set = FleetTest.fixture("hosts-synthetic.json")
roles = FleetTest.roles
golden = File.read("#{FleetTest::ROOT}/test/fleet/golden/node-synthetic.json")
plan = ->(reg = registry, push = push_set, strict: true) { R.plan(registry: reg, roles: roles, push_set: push, strict: strict) }
with = lambda do |key, attrs|
  copy = JSON.parse(JSON.generate(registry))
  copy["devices"][key] = copy["devices"][key].merge(attrs)
  copy
end

# T7 — resolver
FleetTest.check("T7 baseline roles come from the kind") do
  roles_by_key = plan.call["machines"].to_h { |m| [m["key"], m["roles"]] }
  roles_by_key == { "host-a" => ["elastic-agent", "lxc-base"], "host-b" => ["elastic-agent", "lxc-base"],
                    "host-c" => ["elastic-agent", "lxc-base"], "host-d" => ["elastic-agent", "pve-hypervisor"] }
end
FleetTest.check("T7 an lxc outside the push set is not a target") do
  plan.call["providers"]["node-metrics"].none? { |p| p["key"] == "host-e" }
end
FleetTest.check("T7 appliance and ip-less lxc outside the push set leave the output equal to the golden file") do
  R.file_sd(plan.call, "node-metrics") == golden
end
FleetTest.check("T7 output is sorted by key although the fixture is not") do
  keys = plan.call["providers"]["node-metrics"].map { |p| p["key"] }
  registry["devices"].keys != registry["devices"].keys.sort && keys == keys.sort
end
FleetTest.check("T7 every entry that is not a target is counted as ignored") do
  plan.call["ignored"] == registry["devices"].size - 4
end
FleetTest.check("T7 a target without ip raises") do
  push = push_set + [{ "host" => "198.51.100.16", "label" => "host-f" }]
  begin
    plan.call(registry, push)
    false
  rescue R::Error => e
    e.message.include?("host-f")
  end
end
FleetTest.check("T7 two targets with one ip raise") do
  begin
    plan.call(with.call("host-b", "ip" => "198.51.100.11"))
    false
  rescue R::Error => e
    e.message.include?("share ip")
  end
end
FleetTest.check("T7 a non-target entry sharing a target's ip (host-e = host-a) does not raise") do
  registry["devices"]["host-e"]["ip"] == registry["devices"]["host-a"]["ip"] && R.file_sd(plan.call, "node-metrics") == golden
end
FleetTest.check("T7 strict: a push-set host whose kind has no role (appliance) is ignored, not raised") do
  R.file_sd(plan.call(registry, push_set + [{ "host" => "198.51.100.20", "label" => "host-g" }]), "node-metrics") == golden
end
FleetTest.check("T12 static_node_jobs reads the host labels of static node-* jobs only") do
  R.static_node_jobs(YAML.load(File.read("#{FleetTest::FIXTURES}/prometheus-synthetic.yml"))) == ["host-z"]
end
FleetTest.check("T7 consumers: observability-stack consumes node-metrics, which only baseline roles provide") do
  consumer = roles.find { |r| r["name"] == "observability-stack" }
  consumer["consumes"].map { |c| c["service"] }.include?("node-metrics") &&
    plan.call["provider_kinds"]["node-metrics"].sort == %w[lxc pve-host]
end

# T9 — golden
FleetTest.check("T9 bin/fleet-plan targets --file-sd on the fixtures equals the golden file") do
  out, err, st = Open3.capture3(RbConfig.ruby, "#{FleetTest::ROOT}/bin/fleet-plan", "targets", "node-metrics", "--file-sd",
                                "--registry", "#{FleetTest::FIXTURES}/registry-synthetic.json",
                                "--push-set", "#{FleetTest::FIXTURES}/hosts-synthetic.json")
  st.success? && out == golden && err.include?("8 registry entries ignored")
end

# T12 — unscraped
t12_push = push_set.map { |h| h["label"] == "host-b" ? h.merge("host" => "198.51.100.99") : h } + [
  { "host" => "198.51.100.30", "label" => "host-x" },  # missing from the registry
  { "host" => "198.51.100.20", "label" => "host-g" },  # kind appliance has no node-metrics provider
  { "host" => "198.51.100.16", "label" => "host-f" },  # lxc without ip
  { "host" => "198.51.100.31", "label" => "host-y" },  # missing, but opted out
  { "host" => "198.51.100.32", "label" => "host-z" },  # covered by a static node-* job
]
expected = [%w[host-b ip_mismatch], %w[host-f no_ip], %w[host-g kind], %w[host-x missing]]
got = lambda do
  R.unscraped(plan.call(registry, t12_push, strict: false), push_set: t12_push,
                                                             static_jobs: %w[host-z host-b], opt_out: ["host-y"]).map { |u| [u["label"], u["reason"]] }
end
FleetTest.check("T12 unscraped reports missing, kind, no_ip and ip_mismatch with the reason") { got.call == expected }
FleetTest.check("T12 a host in unmonitored_by_node_exporter is not reported") { got.call.none? { |l, _| l == "host-y" } }
FleetTest.check("T12 a static job covers only a label the render does not produce") do
  got.call.none? { |l, _| l == "host-z" } && got.call.include?(%w[host-b ip_mismatch])
end
FleetTest.check("T12 the clean fixture has nothing unscraped") do
  R.unscraped(plan.call, push_set: push_set, static_jobs: [], opt_out: []).empty?
end
Dir.mktmpdir do |dir|
  File.open("#{dir}/hosts.json", "w") { |f| f.write(JSON.generate(t12_push)) }
  File.open("#{dir}/policy.json", "w") { |f| f.write(JSON.generate("unmonitored_by_node_exporter" => { "host-y" => "test" })) }
  run = lambda do |push|
    Open3.capture3(RbConfig.ruby, "#{FleetTest::ROOT}/bin/fleet-plan", "check-scrape",
                   "--registry", "#{FleetTest::FIXTURES}/registry-synthetic.json", "--push-set", push,
                   "--prometheus", "#{FleetTest::FIXTURES}/prometheus-synthetic.yml", "--policy", "#{dir}/policy.json",
                   "--alerts-dir", "#{FleetTest::FIXTURES}/alerts")
  end
  FleetTest.check("T12 fleet-plan check-scrape exits non-zero and names the four hosts") do
    out, _err, st = run.call("#{dir}/hosts.json")
    !st.success? && expected.all? { |l, r| out.include?("unscraped\t#{l}\t#{r}") } && !out.include?("host-y") &&
      !out.include?("host-z")
  end
  FleetTest.check("T12 fleet-plan check-scrape exits 0 on the clean fixture") do
    run.call("#{FleetTest::FIXTURES}/hosts-synthetic.json")[2].success?
  end
end

FleetTest.positive_controls(__FILE__, [
  ["remove the push-set filter", "lib/fleet/resolver.rb",
   "next unless baseline && labels.include?(key)", "next unless baseline"],
  ["remove the sort", "lib/fleet/resolver.rb", "devices.keys.sort.each", "devices.keys.each"],
  ["validate the whole registry", "lib/fleet/resolver.rb",
   "        baseline = by_kind[d[\"kind\"]]\n",
   "        raise Error, \"entry has no ip\" if strict && d[\"ip\"].nil?\n        baseline = by_kind[d[\"kind\"]]\n"],
  ["remove the duplicate-ip check", "lib/fleet/resolver.rb", "elsif seen_ip[d[\"ip\"]]", "elsif false"],
  ["change one ip in the fixture", "test/fleet/fixtures/registry-synthetic.json", "198.51.100.12\"", "198.51.100.42\""],
  ["compare labels only", "lib/fleet/resolver.rb",
   "next if rendered[label] == h[\"host\"]", "next if plan[\"entries\"].key?(label)"],
  ["ignore the opt-out", "lib/fleet/resolver.rb", "next if opt_out.include?(label)", "nil"],
  ["widen the duplicate-ip check to every entry", "lib/fleet/resolver.rb",
   "        baseline = by_kind[d[\"kind\"]]\n",
   "        raise Error, \"shared ip\" if strict && d[\"ip\"] && devices.any? { |k2, d2| k2 != key && d2[\"ip\"] == d[\"ip\"] }\n        baseline = by_kind[d[\"kind\"]]\n"],
  ["raise for a push-set host whose kind has no role", "lib/fleet/resolver.rb",
   "        next unless baseline && labels.include?(key)\n",
   "        raise Error, \"no role\" if strict && labels.include?(key) && !baseline\n        next unless baseline && labels.include?(key)\n"],
  ["static_node_jobs reads nothing", "lib/fleet/resolver.rb",
   "next [] unless sc[\"job_name\"].to_s.start_with?(\"node-\")", "next []"],
])
FleetTest.finish
