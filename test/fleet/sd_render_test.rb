# frozen_string_literal: true
#
# T10 and T14 of the phase 2 plan (Linear SH1-487): Fleet::SdRender under
# CRuby in a temp directory. The render must never delete, empty or partly
# write the file_sd file, and must report every outcome in the textfile.
# Positive controls at the end: each mutant must fail a case.
#
#   ruby test/fleet/sd_render_test.rb
require_relative "helper"

FleetTest.load_lib
S = Fleet::SdRender
registry_text = File.read("#{FleetTest::FIXTURES}/registry-synthetic.json")
push_set = FleetTest.fixture("hosts-synthetic.json")
golden = File.read("#{FleetTest::ROOT}/test/fleet/golden/node-synthetic.json")
inputs = S.inputs(roles_dir: "#{FleetTest::ROOT}/roles", push_set: "#{FleetTest::FIXTURES}/hosts-synthetic.json",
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
ok_fetch = -> { registry_text }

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
FleetTest.check("T14 (2) a registry with no target keeps the file and reports validation_failed") do
  r = render(current: groups.call(4), fetch: ok_fetch, inputs: inputs.merge(push_set: []))
  r[:result] == "validation_failed" && r[:after] == groups.call(4)
end
FleetTest.check("T14 (2b) no file and no target: nothing is written, not even an empty list") do
  r = render(current: nil, fetch: ok_fetch, inputs: inputs.merge(push_set: []))
  r[:result] == "validation_failed" && r[:after].nil?
end
FleetTest.check("T14 (3) a resolver error keeps the file, reports resolver_error and the unscraped host, and raises nothing") do
  push = push_set + [{ "host" => "198.51.100.16", "label" => "host-f" }]
  r = render(current: groups.call(4), fetch: ok_fetch, inputs: inputs.merge(push_set: push))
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
  r = render(current: nil, fetch: ok_fetch, inputs: inputs.merge(push_set: [], alert_jobs: []))
  r[:result] == "validation_failed" && r[:after].nil? && r[:meta]["error"].include?("no targets")
end
FleetTest.check("T14 (5c) a push-set host gone from the registry: one target fewer is written and reported missing") do
  reg = JSON.parse(registry_text)
  reg["devices"].delete("host-c")
  r = render(current: golden, fetch: -> { JSON.generate(reg) }, inputs: inputs)
  r[:result] == "ok" && JSON.parse(r[:after]).size == 3 && !r[:after].include?("host-c") &&
    r[:status].include?("fleet_sd_unscraped{label=\"host-c\",reason=\"missing\"} 1") && r[:status].include?("fleet_sd_targets 3")
end
FleetTest.check("T14 (6) the file is replaced by tmp + rename (new inode, no .tmp left)") do
  r = render(current: groups.call(5), fetch: ok_fetch, inputs: inputs)
  r[:result] == "ok" && r[:inode] != r[:inode_before] && r[:leftovers].empty?
end
FleetTest.check("T14 status: ok series, timestamp, ignored count; no unscraped series when clean") do
  s = render(current: nil, fetch: ok_fetch, inputs: inputs)[:status]
  S::RESULTS.all? { |res| s.include?("fleet_sd_render_status{result=\"#{res}\"} #{res == "ok" ? 1 : 0}") } &&
    s.include?("fleet_sd_render_timestamp_seconds 1700000000") && s.include?("fleet_sd_ignored_entries 8") &&
    !s.include?("fleet_sd_unscraped{")
end

FleetTest.positive_controls(__FILE__, [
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
