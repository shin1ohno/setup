# frozen_string_literal: true
#
# T10 and T14 of the phase 2 plan (Linear SH1-487) and T5-5 of the role split
# plan: Fleet::SdRender under CRuby in a temp directory. The render must never delete, empty or partly
# write the file_sd file, and must report every outcome in the textfile.
# Positive controls at the end: each mutant must fail a case.
#
#   ruby test/fleet/sd_render_test.rb
require_relative "helper"

FleetTest.load_lib
S = Fleet::SdRender
# The four machines of registry-synthetic.json and hosts-synthetic.json, plus a
# planned and a manual one that have an address.
inventory_text = File.read("#{FleetTest::FIXTURES}/inventory-scrape.json")
with_machines = lambda do |&edit|
  inv = JSON.parse(inventory_text)
  edit.call(inv["machines"])
  -> { JSON.generate(inv) }
end
no_push = with_machines.call { |ms| ms.each_value { |m| m["converge"] = { "mode" => "manual" } if m["managed"] } }
golden = File.read("#{FleetTest::ROOT}/test/fleet/golden/node-synthetic.json")
inputs = S.inputs(roles_dir: "#{FleetTest::ROOT}/roles",
                  alerts_dir: "#{FleetTest::FIXTURES}/alerts", prometheus_yml: "#{FleetTest::FIXTURES}/prometheus-synthetic.yml",
                  policy: "#{FleetTest::FIXTURES}/host-policy-synthetic.json")
groups = ->(n) { "[\n" + (1..n).map { |i| JSON.generate({ "targets" => ["198.51.100.#{100 + i}:9100"], "labels" => { "job" => "node-old-#{i}", "host" => "old-#{i}" } }) }.join(",\n") + "\n]\n" }

# Runs one render in a fresh directory whose file_sd file holds `current`.
def render(current:, fetch:, inputs:, allow_shrink: false, status_dir: nil)
  Dir.mktmpdir do |dir|
    sd = "#{dir}/node.json"
    File.open(sd, "w") { |f| f.write(current) } if current
    inode_before = current ? File.stat(sd).ino : nil
    status = "#{status_dir || dir}/fleet-sd.prom"
    result, meta = S.run(sd_path: sd, status_path: status, fetch: fetch, inputs: inputs, allow_shrink: allow_shrink, now: 1_700_000_000)
    after = File.exist?(sd) ? File.read(sd) : nil
    mode = File.exist?(sd) ? File.stat(sd).mode & 0o777 : nil
    { result: result, meta: meta, after: after, mode: mode, status: File.exist?(status) ? File.read(status) : "",
      inode_before: inode_before, inode: File.exist?(sd) ? File.stat(sd).ino : nil, leftovers: Dir.glob("#{dir}/*.tmp") }
  end
end
ok_fetch = -> { inventory_text }

# T5-5 — the inventory's push set
FleetTest.check("T5-5 the render of the inventory equals the golden file of T9 for the same machines") do
  render(current: nil, fetch: ok_fetch, inputs: inputs)[:after] == golden
end
FleetTest.check("T5-5 a planned and a manual machine are no targets and are not reported unscraped") do
  machines = JSON.parse(inventory_text)["machines"]
  r = render(current: nil, fetch: ok_fetch, inputs: inputs)
  hosts = JSON.parse(r[:after]).map { |g| g["labels"]["host"] }
  machines["host-e"]["state"] == "planned" && machines["host-f"]["converge"]["mode"] == "manual" &&
    [machines["host-e"], machines["host-f"]].all? { |m| m["ip"] } &&
    (hosts & %w[host-e host-f]).empty? && !r[:status].include?("fleet_sd_unscraped{")
end
FleetTest.check("T5-5 a planned machine becomes a target once it is active") do
  r = render(current: golden, fetch: with_machines.call { |ms| ms["host-e"]["state"] = "active" }, inputs: inputs)
  r[:result] == "ok" && JSON.parse(r[:after]).any? { |g| g["targets"] == ["198.51.100.14:9100"] && g["labels"]["job"] == "node-host-e" }
end
FleetTest.check("T5-5 a push-set machine whose kind has no node-metrics provider is reported unscraped") do
  r = render(current: golden, fetch: with_machines.call { |ms| ms["host-i"]["converge"] = { "mode" => "push", "user" => "root" } }, inputs: inputs)
  r[:result] == "ok" && r[:after] == golden && r[:status].include?("fleet_sd_unscraped{label=\"host-i\",reason=\"kind\"} 1")
end
FleetTest.check("T5-5 a registry body (no machines) keeps the file and reports fetch_failed") do
  r = render(current: golden, fetch: -> { File.read("#{FleetTest::FIXTURES}/registry-synthetic.json") }, inputs: inputs)
  r[:result] == "fetch_failed" && r[:after] == golden && r[:meta]["error"].include?("no machines")
end

# T10 — the jobs alert rules name
FleetTest.check("T10 alert_jobs on the real alert files equals every exact job=\"node-…\" they contain") do
  texts = Dir.glob("#{FleetTest::REPO}/cookbooks/lxc-monitoring/files/alerts/*.yml").map { |f| File.read(f) }
  independent = texts.join.scan(/job="(node-[^"]+)"/).flatten.uniq.sort
  jobs = Fleet::Resolver.alert_jobs(texts)
  !jobs.empty? && jobs == independent
end
FleetTest.check("T10 alert_jobs skips regex matchers and reads the synthetic rule") { inputs[:alert_jobs] == ["node-host-a"] }
FleetTest.check("T10 the render keeps a job an alert rule names") do
  r = render(current: nil, fetch: ok_fetch, inputs: inputs)
  r[:result] == "ok" && r[:after] == golden
end
FleetTest.check("T10 validation rejects a body without a job an alert rule names") do
  r = render(current: golden, fetch: ok_fetch, inputs: inputs.merge(alert_jobs: ["node-host-a", "node-host-q"]))
  r[:result] == "validation_failed" && r[:after] == golden && r[:meta]["error"].include?("node-host-q")
end

# T14 — keep-last-good
FleetTest.check("T14 (1) a fetch that raises keeps the file and reports fetch_failed") do
  r = render(current: groups.call(4), fetch: -> { raise IOError, "ssm unreachable" }, inputs: inputs)
  r[:result] == "fetch_failed" && r[:after] == groups.call(4) && r[:status].include?("fleet_sd_render_status{result=\"fetch_failed\"} 1")
end
FleetTest.check("T14 (1b) a fetch that returns garbage keeps the file and reports fetch_failed") do
  r = render(current: groups.call(4), fetch: -> { "An error occurred (AccessDenied)" }, inputs: inputs)
  r[:result] == "fetch_failed" && r[:after] == groups.call(4)
end
FleetTest.check("T14 (2) an inventory with no target keeps the file and reports validation_failed") do
  r = render(current: groups.call(4), fetch: no_push, inputs: inputs)
  r[:result] == "validation_failed" && r[:after] == groups.call(4)
end
FleetTest.check("T14 (2b) no file and no target: nothing is written, not even an empty list") do
  r = render(current: nil, fetch: no_push, inputs: inputs)
  r[:result] == "validation_failed" && r[:after].nil?
end
FleetTest.check("T14 (3) a resolver error keeps the file, reports resolver_error and the unscraped host, and raises nothing") do
  no_ip = with_machines.call { |ms| ms["host-f"] = ms["host-b"].reject { |k, _| k == "ip" } }
  r = render(current: groups.call(4), fetch: no_ip, inputs: inputs)
  r[:result] == "resolver_error" && r[:after] == groups.call(4) &&
    r[:status].include?("fleet_sd_render_status{result=\"resolver_error\"} 1") &&
    r[:status].include?("fleet_sd_unscraped{label=\"host-f\",reason=\"no_ip\"} 1")
end
FleetTest.check("T14 (3b) a resolver raising NotImplementedError (a ScriptError) is contained too") do
  original = Fleet::Resolver.method(:file_sd)
  Fleet::Resolver.define_singleton_method(:file_sd) { |*_| raise NotImplementedError, "not in mruby" }
  begin
    r = render(current: groups.call(4), fetch: ok_fetch, inputs: inputs)
    r[:result] == "resolver_error" && r[:after] == groups.call(4)
  ensure
    Fleet::Resolver.define_singleton_method(:file_sd, original)
  end
end
FleetTest.check("T14 (3c) a failure outside the render (status dir missing) raises nothing") do
  r = render(current: groups.call(4), fetch: ok_fetch, inputs: inputs, status_dir: "/nonexistent/fleet-test")
  r[:result] == "resolver_error"
end
FleetTest.check("T14 (4) a successful render leaves mode 0644 under umask 077") do
  old = File.umask(0o077)
  begin
    r = render(current: nil, fetch: ok_fetch, inputs: inputs)
    r[:result] == "ok" && r[:mode] == 0o644 && r[:status].include?("fleet_sd_targets 4")
  ensure
    File.umask(old)
  end
end
FleetTest.check("T14 (5) one target fewer is written") do
  r = render(current: groups.call(5), fetch: ok_fetch, inputs: inputs)
  r[:result] == "ok" && r[:after] == golden
end
FleetTest.check("T14 (5) two targets fewer are kept without the shrink override") do
  r = render(current: groups.call(6), fetch: ok_fetch, inputs: inputs)
  r[:result] == "validation_failed" && r[:after] == groups.call(6)
end
FleetTest.check("T14 (5) two targets fewer are written with the shrink override") do
  r = render(current: groups.call(6), fetch: ok_fetch, inputs: inputs, allow_shrink: true)
  r[:result] == "ok" && r[:after] == golden
end
FleetTest.check("T14 (2c) an empty body is rejected even when no alert rule names a job") do
  r = render(current: nil, fetch: no_push, inputs: inputs.merge(alert_jobs: []))
  r[:result] == "validation_failed" && r[:after].nil? && r[:meta]["error"].include?("no targets")
end
FleetTest.check("T14 (5c) a host gone from the inventory: one target fewer is written, and nothing is unscraped") do
  r = render(current: golden, fetch: with_machines.call { |ms| ms.delete("host-c") }, inputs: inputs)
  r[:result] == "ok" && JSON.parse(r[:after]).size == 3 && !r[:after].include?("host-c") &&
    !r[:status].include?("fleet_sd_unscraped{") && r[:status].include?("fleet_sd_targets 3")
end
FleetTest.check("T14 (6) the file is replaced by tmp + rename (new inode, no .tmp left)") do
  r = render(current: groups.call(5), fetch: ok_fetch, inputs: inputs)
  r[:result] == "ok" && r[:inode] != r[:inode_before] && r[:leftovers].empty?
end
FleetTest.check("T14 status: ok series, timestamp, ignored count; no unscraped series when clean") do
  s = render(current: nil, fetch: ok_fetch, inputs: inputs)[:status]
  S::RESULTS.all? { |res| s.include?("fleet_sd_render_status{result=\"#{res}\"} #{res == "ok" ? 1 : 0}") } &&
    s.include?("fleet_sd_render_timestamp_seconds 1700000000") && s.include?("fleet_sd_ignored_entries 5") &&
    !s.include?("fleet_sd_unscraped{")
end

FleetTest.positive_controls(__FILE__, [
  ["take a machine without an ip for scraped", "lib/fleet/sd_render.rb", "machines[k][\"ip\"].to_s }", "machines[k][\"ip\"] }"],
  ["use every managed machine instead of the push set", "lib/fleet/sd_render.rb",
   "Inventory.push_set(inventory).map", "machines.keys.sort.select { |k| machines[k][\"managed\"] }.map"],
  ["write unconditionally", "lib/fleet/sd_render.rb", "if action == :write", "if true"],
  ["drop the count guard", "lib/fleet/sd_render.rb", "if before && groups.size < before - MAX_SHRINK && !allow_shrink", "if false"],
  ["let the resolver exception escape the render", "lib/fleet/sd_render.rb",
   "      rescue Exception => e\n        return [:keep, \"resolver_error\"", "      rescue NoMemoryError => e\n        return [:keep, \"resolver_error\""],
  ["let any exception escape run", "lib/fleet/sd_render.rb",
   "    rescue Exception => e\n      begin\n", "    rescue NoMemoryError => e\n      begin\n"],
  ["drop the chmod", "lib/fleet/sd_render.rb", "File.chmod(0644, tmp)", "nil"],
  ["ignore the shrink override", "lib/fleet/sd_render.rb", " && !allow_shrink\n", "\n"],
  ["change the label template to node_<key>", "lib/fleet/resolver.rb", "\"job\" => \"node-\#{p[\"key\"]}\"", "\"job\" => \"node_\#{p[\"key\"]}\""],
  ["drop the empty-body check", "lib/fleet/sd_render.rb", "      return \"body has no targets\" if groups.empty?\n", ""],
  ["forget the unscraped report on a write", "lib/fleet/sd_render.rb",
   "        write_atomic(sd_path, detail) unless detail == current\n",
   "        write_atomic(sd_path, detail) unless detail == current\n        meta[\"unscraped\"] = []\n"],
  ["write the file in place", "lib/fleet/sd_render.rb", "      tmp = \"\#{path}.tmp\"\n", "      tmp = path\n"],
  ["drop the job check", "lib/fleet/sd_render.rb", "missing = alert_jobs.reject { |j| jobs.include?(j) }", "missing = []"],
])
FleetTest.finish
