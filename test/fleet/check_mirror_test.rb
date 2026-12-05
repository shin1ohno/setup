# frozen_string_literal: true
#
# bin/fleet-plan check-mirror (role split plan, live check 3.3b): the
# inventory against today's binding. Synthetic entry recipes and a synthetic
# hosts.json, written into a temporary directory, mirror the synthetic
# inventory fixture; each negative case breaks one fact and must be reported.
#
#   ruby test/fleet/check_mirror_test.rb
require_relative "helper"

FIX = "#{FleetTest::FIXTURES}/inventory-synthetic.json"
BODY = JSON.parse(File.read(FIX)).freeze
HEAD = "include_recipe \"../cookbooks/functions/default\"\n"
ENTRIES = {
  "lxc-host-a.rb" => "node.reverse_merge!(\n  lxc_dev: { tailscale_tag: \"tag:dev-host\" },\n  lxc_journald: { system_max_use: \"512M\" },\n)\n" \
                     "include_cookbook \"lxc-dev-workstation\"\ninclude_cookbook \"self-heal-loops\"\n" \
                     "lxc_entry(tags: [\"lxc\", \"host-a\", \"dev-workstation\"])\n",
  "lxc-host-b.rb" => "include_cookbook \"lxc-elasticsearch\"\n# (a comment that ends in a parenthesis)\n" \
                     "lxc_entry(\n  tags: [\"lxc\", \"elasticsearch\", \"host-b\"],\n" \
                     "  # comment (inside the call)\n  elastic_agent_extra: { enable_es_node_monitoring_integration: true },\n)\n",
  "lxc-host-c.rb" => "include_cookbook \"lxc-elasticsearch\"\nlxc_entry(\n  tags: [\"lxc\", \"elasticsearch\", \"host-c\"],\n" \
                     "  elastic_agent_extra: { enable_es_node_monitoring_integration: true },\n)\n",
  "hv.rb" => "node.reverse_merge!(pve_host: { service_nic: \"nic1\" })\ninclude_cookbook \"pve-host\"\ninclude_cookbook \"ssh-keys\"\nlxc_entry(tags: [\"pve-host\", \"hypervisor\"])\n" \
             "include_cookbook \"unbound-watchdog\"\n",
  "lxc-host-e.rb" => "include_cookbook \"lxc-homebridge\"\nlxc_entry(tags: [\"lxc\", \"host-e\"])\n",
  "lxc-host-f.rb" => "include_cookbook \"lxc-hydra\"\nlxc_entry(tags: [\"lxc\", \"host-f\"])\n",
  "lxc-host-g.rb" => "include_cookbook \"lxc-consent\"\nlxc_entry(tags: [\"lxc\", \"host-g\"])\n",
  "lxc-host-h.rb" => "include_cookbook \"lxc-monitoring\"\nlxc_entry(tags: [\"lxc\", \"host-h\"], elastic_agent_extra: {\n" \
                     "  enable_prometheus_integration: true,\n  enable_synthetics_integration: true,\n" \
                     "  enable_stack_monitoring_integration: true,\n  enable_aws_billing_integration: true,\n})\n" \
                     "include_cookbook \"auto-mitamae-orchestrator\"\ninclude_cookbook \"self-heal-observer\"\n",
  "lxc-host-j.rb" => "include_cookbook \"lxc-es-memory\"\nnode.reverse_merge!(lxc_journald: { enabled: false })\n" \
                     "lxc_entry(tags: [\"lxc\", \"host-j\"])\n",
  "lxc-host-k.rb" => "include_cookbook \"lxc-roon\"\ninclude_cookbook \"lxc-systemd-hardening-fix\"\nlxc_entry(tags: [\"lxc\", \"host-k\", \"privileged\"])\n",
  "lxc-host-l.rb" => "include_cookbook \"lxc-pro-router\"\nlxc_entry(tags: [\"lxc\", \"host-l\", \"tailscale\"])\n",
  "lxc-host-m.rb" => "include_cookbook \"lxc-apm-server\"\ninclude_cookbook \"gate-report\"\n",
}.freeze

# A recipe whose fallback holds the hypervisor's data mounts, as the real
# pve-host cookbook keeps them until phase 7 (symbol keys, a comment, a
# trailing comma).
COOKBOOK = <<~RUBY
  service_nic = node.dig(:pve_host, :service_nic) || "eth9"
  data_mounts = node.dig(:pve_host, :data_mounts) || [
    {
      path: "/srv/disk1",
      uuid: "00000000-0000-4000-8000-000000000001", # the synthetic disk
      fstype: "ext4",
      options: "defaults,nofail",
    },
  ]
RUBY

def hosts_rows(body)
  Fleet::Inventory.push_set(body).map do |k|
    m = body["machines"][k]
    file = k == "host-d" ? "hv.rb" : "lxc-#{k}.rb"
    row = { "host" => m["ip"], "user" => "root", "role" => "pve/#{file}", "label" => k }
    row["ct_id"] = m["ct_id"] if m["ct_id"]
    row["canary"] = true if m["ring"] == "canary"
    row
  end
end

FleetTest.load_lib

# Runs check-mirror on a variant: the block may edit the body, the entries
# hash, the hosts.json rows and the cookbook text (cb[:text]); cb[:dir] set
# to a directory uses that cookbooks tree instead. Returns [success?, stdout].
def mirror
  Dir.mktmpdir("fleet-mirror") do |dir|
    body = JSON.parse(JSON.generate(BODY))
    entries = ENTRIES.dup
    rows = hosts_rows(body)
    cb = { text: COOKBOOK.dup, dir: nil }
    yield(body, entries, rows, cb) if block_given?
    FileUtils.mkdir_p(["#{dir}/pve", "#{dir}/cookbooks/hv-base"])
    File.write("#{dir}/cookbooks/hv-base/default.rb", cb[:text])
    entries.each { |f, text| File.write("#{dir}/pve/#{f}", HEAD + text) }
    File.write("#{dir}/hosts.json", JSON.generate(rows))
    File.write("#{dir}/inv.json", JSON.generate(body))
    out, err, st = FleetTest.run("bin/fleet-plan", "check-mirror", "--inventory", "#{dir}/inv.json",
                                 "--push-set", "#{dir}/hosts.json", "--entries-dir", "#{dir}/pve",
                                 "--cookbooks-dir", cb[:dir] || "#{dir}/cookbooks")
    [st.success?, out + err]
  end
end

def reported(expect, &block)
  ok, out = mirror(&block)
  puts out.lines.map { |l| "     | #{l}" }.join unless !ok && out.include?(expect)
  !ok && out.include?(expect)
end

FleetTest.check("check-mirror: the mirrored synthetic binding passes") do
  ok, out = mirror
  puts out unless ok
  ok && out.include?("OK: push set (10)")
end
FleetTest.check("check-mirror: a push machine missing from hosts.json is reported") do
  reported("differs from the hosts.json labels") { |_b, _e, rows| rows.reject! { |r| r["label"] == "host-k" } }
end
FleetTest.check("check-mirror: an ip that differs from hosts.json is reported") do
  reported("host-f: ip \"198.51.100.15\" differs from hosts.json \"198.51.100.99\"") do |_b, _e, rows|
    rows.find { |r| r["label"] == "host-f" }["host"] = "198.51.100.99"
  end
end
FleetTest.check("check-mirror: a ct_id that differs from hosts.json is reported") do
  reported("host-g: ct_id 906 differs from hosts.json 999") { |_b, _e, rows| rows.find { |r| r["label"] == "host-g" }["ct_id"] = 999 }
end
FleetTest.check("check-mirror: a canary that differs from hosts.json is reported") do
  reported("canary host-a differs from hosts.json host-b") do |_b, _e, rows|
    rows.each { |r| r.delete("canary") }
    rows.find { |r| r["label"] == "host-b" }["canary"] = true
  end
end
FleetTest.check("check-mirror: an explicit role the entry recipe does not include is reported") do
  reported("host-g: explicit roles consent-app,homebridge differ") { |b, _e, _r| b["machines"]["host-g"]["roles"] << { "role" => "homebridge" } }
end
FleetTest.check("check-mirror: tags that differ from the lxc_entry literal are reported") do
  reported("host-b: elastic-agent tags") { |b, _e, _r| b["machines"]["host-b"]["roles"][1]["params"]["tags"] = ["lxc", "host-b"] }
end
FleetTest.check("check-mirror: a baseline-role instance parameter the inventory lacks is reported (journald opt-out)") do
  reported("host-j: lxc_journald.enabled true differs from lxc-host-j.rb's false") { |b, _e, _r| b["machines"]["host-j"]["roles"].pop }
end
FleetTest.check("check-mirror: a baseline-role instance parameter the inventory lacks is reported (journald cap)") do
  reported("host-a: lxc_journald.system_max_use \"128M\" differs from lxc-host-a.rb's \"512M\"") { |b, _e, _r| b["machines"]["host-a"]["roles"].pop }
end
FleetTest.check("check-mirror: an instance parameter the entry does not set must be the role default") do
  reported("host-g: lxc_journald.system_max_use \"256M\" differs from lxc-host-g.rb's \"128M\"") do |b, _e, _r|
    b["machines"]["host-g"]["roles"] << { "role" => "lxc-base", "params" => { "journald_system_max_use" => "256M" } }
  end
end
FleetTest.check("check-mirror: data_mounts with another UUID than the cookbook's fallback are reported") do
  reported("host-d: pve_host.data_mounts") do |b, _e, _r|
    b["machines"]["host-d"]["roles"][0]["params"]["data_mounts"][0]["uuid"] = "00000000-0000-4000-8000-000000000009"
  end
end
FleetTest.check("check-mirror: a data mount missing from the inventory is reported") do
  reported("host-d: pve_host.data_mounts [] differs") { |b, _e, _r| b["machines"]["host-d"]["roles"][0]["params"]["data_mounts"] = [] }
end
FleetTest.check("check-mirror: data_mounts that differ from the fallback only in path, options or fstype are reported") do
  %w[path options fstype].all? do |field|
    reported("host-d: pve_host.data_mounts") do |b, _e, _r|
      b["machines"]["host-d"]["roles"][0]["params"]["data_mounts"][0][field] += "x"
    end
  end
end
FleetTest.check("check-mirror: a fallback the reader cannot parse is reported, not skipped (constant extracted)") do
  reported("host-d: cannot read the cookbook fallback of pve_host.data_mounts") do |_b, _e, _r, cb|
    cb[:text] = cb[:text].sub("data_mounts = node.dig(:pve_host, :data_mounts) || [", "DATA_MOUNTS = [")
                         .sub(/\]\n\z/, "]\ndata_mounts = node.dig(:pve_host, :data_mounts) || DATA_MOUNTS\n")
  end
end
FleetTest.check("check-mirror: a fallback with hash-rocket keys is reported, not skipped") do
  reported("host-d: cannot read the cookbook fallback of pve_host.data_mounts") do |_b, _e, _r, cb|
    cb[:text] = cb[:text].gsub(/^(\s+)(path|uuid|fstype|options): /) { "#{Regexp.last_match(1)}#{Regexp.last_match(2)} => " }
  end
end
FleetTest.check("check-mirror: an entry override of data_mounts that is not a scalar is reported, not ignored") do
  reported("host-d: cannot read the entry's pve_host.data_mounts") do |_b, e, _r|
    e["hv.rb"] = e["hv.rb"].sub("service_nic: \"nic1\" }", "service_nic: \"nic1\", data_mounts: [{ path: \"/srv/disk1\" }] }")
  end
end
FleetTest.check("check-mirror: a scalar beside a nested hash in the entry is still read") do
  ok, out = mirror { |_b, e, _r| e["hv.rb"] = e["hv.rb"].sub("service_nic: \"nic1\" }", "service_nic: \"nic1\", extra: { a: 1 } }") }
  puts out unless ok
  ok
end
FleetTest.check("check-mirror: the repository's pve-host cookbook fallback is readable (a mismatch, not 'cannot read')") do
  ok, out = mirror { |_b, _e, _r, cb| cb[:dir] = "#{FleetTest::REPO}/cookbooks" }
  puts out.lines.grep(/host-d/).map { |l| "     | #{l[0, 160]}" }.join unless !ok && out.include?("host-d: pve_host.data_mounts") && !out.include?("cannot read")
  !ok && out.include?("host-d: pve_host.data_mounts") && !out.include?("cannot read")
end
FleetTest.check("check-mirror: without the entry's literal the cookbook fallback is expected (eth9, not the inventory's nic1)") do
  reported("host-d: pve_host.service_nic \"nic1\" differs from hv.rb's \"eth9\"") do |_b, e, _r|
    e["hv.rb"] = e["hv.rb"].sub("node.reverse_merge!(pve_host: { service_nic: \"nic1\" })\n", "")
  end
end
FleetTest.check("check-mirror: an elastic-agent input the entry does not enable is reported") do
  reported("host-h: elastic-agent inputs") { |_b, e, _r| e["lxc-host-h.rb"] = e["lxc-host-h.rb"].sub("  enable_aws_billing_integration: true,\n", "") }
end
FleetTest.check("check-mirror: a cookbook that maps to no role is reported, not guessed") do
  reported("cookbook mystery maps to no role") { |_b, e, _r| e["lxc-host-l.rb"] = "include_cookbook \"mystery\"\n" + e["lxc-host-l.rb"] }
end
FleetTest.check("check-mirror: a managed lxc without an entry recipe is reported") do
  reported("host-j: managed lxc entry has no entry recipe") { |_b, e, _r| e.delete("lxc-host-j.rb") }
end

FleetTest.positive_controls(__FILE__, [
  ["skip the ip comparison", "bin/fleet-plan", "unless m[\"ip\"] == r[\"host\"]", "if false"],
  ["skip the tags comparison", "bin/fleet-plan", "unless tags == bind[:tags]", "if false"],
  ["skip the instance-parameter comparison", "bin/fleet-plan", "unless want_v == have_v", "if false"],
  ["skip the cookbook fallbacks", "bin/fleet-plan", "               if fallback.equal?(NO_DEFAULT)\n", "               next\n               if fallback.equal?(NO_DEFAULT)\n"],
  ["skip an unreadable fallback silently (fail open)", "bin/fleet-plan", "in cookbooks/)\" unless pd[\"derive\"]", "in cookbooks/)\" if false"],
  ["ignore a non-scalar entry override", "bin/fleet-plan",
   "      return [nil, \"cannot read the entry's \#{hash}.\#{key} (not a string, boolean or integer literal)\"]",
   "      return [nil, nil]"],
  ["compare lists of objects by uuid only", "bin/fleet-plan", "unless want_v == have_v",
   "unless (want_v.is_a?(Array) ? want_v.map { |x| x[\"uuid\"] } : want_v) == (have_v.is_a?(Array) ? have_v.map { |x| x[\"uuid\"] } : have_v)"],
  ["compare only parameters the entry sets (no role-default fallback)", "bin/fleet-plan", "elsif pd.key?(\"default\") then pd[\"default\"]\n", ""],
  ["keep comment lines in the entry recipe", "bin/fleet-plan", "text = File.read(path).lines.reject { |l| l =~ /\\A\\s*#/ }.join", "text = File.read(path)"],
])
FleetTest.finish
