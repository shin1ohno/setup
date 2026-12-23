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

# The same binding as shims (phase 4): what fleet_legacy_entry is called with
# on a converted machine. host-b and host-c take their address from
# node[:profile] and pass their own upgrade window, as an Elasticsearch shim does.
def es_shim(key, window)
  "es_ip = node[:profile][:ip]\nraise \"no ip for \#{node[:profile][:hostname]}\" unless es_ip\n" \
    "fleet_legacy_entry(\n  machine: \"#{key}\", roles: [\"elasticsearch-node\"], facts: { ip: es_ip },\n" \
    "  params: {\n    \"elasticsearch-node\" => { apt_upgrades_on_calendar: \"#{window}\" },\n" \
    "    \"elastic-agent\" => { tags: [\"lxc\", \"elasticsearch\", \"#{key}\"] },\n  },\n)\n"
end
SHIMS = {
  "lxc-host-a.rb" => "fleet_legacy_entry(\n  machine: \"host-a\",\n  roles: [\"dev-workstation\", \"self-heal-loops\"],\n" \
                     "  # a comment (inside the call)\n  params: { \"lxc-base\" => { journald_system_max_use: \"512M\" } },\n)\n",
  "lxc-host-b.rb" => es_shim("host-b", "*-*-* 01:00"),
  "lxc-host-c.rb" => es_shim("host-c", "*-*-* 02:30"),
  "hv.rb" => "fleet_legacy_entry(\n  machine: \"host-d\", roles: [\"dns-watchdog\"], facts: { kind: \"pve-host\" },\n" \
             "  params: {\n    \"pve-hypervisor\" => { service_nic: \"nic1\", data_mounts: [{ path: \"/srv/disk1\", " \
             "uuid: \"00000000-0000-4000-8000-000000000001\", fstype: \"ext4\", options: \"defaults,nofail\" }] },\n" \
             "    \"elastic-agent\" => { tags: [\"pve-host\", \"hypervisor\"] },\n  },\n)\n",
  "lxc-host-f.rb" => "fleet_legacy_entry(\n  machine: \"host-f\", roles: [\"hydra-server\"],\n  facts: { ip: \"198.51.100.15\", peers: {\n" \
                     "    \"consent-app\" => { key: \"host-g\", ip: \"198.51.100.16\" },\n" \
                     "    \"observability-stack\" => { key: \"host-h\", ip: \"198.51.100.17\" },\n  } },\n)\n",
  "lxc-host-g.rb" => "fleet_legacy_entry(machine: \"host-g\", roles: [\"consent-app\"])\n",
  "lxc-host-h.rb" => "fleet_legacy_entry(machine: \"host-h\", roles: [\"observability-stack\", \"fleet-orchestrator\", \"self-heal-observer\"])\n",
  "lxc-host-m.rb" => "fleet_legacy_entry(machine: \"host-m\", roles: [\"apm-server\"], baselines: false)\n",
}.freeze
# The table of cookbooks/host-profile, with each way it names a host.
PROFILE = <<~RUBY
  fleet = {
    "other" => {},
    "node-b" => { "hostname_override" => "HOST-B", "ip" => "198.51.100.12" }, # a comment
    "node-c" => { "aliases" => ["host-c"], "ip" => "198.51.100.13" },
  }
RUBY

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
# hash, the hosts.json rows and the cookbook texts (cb[:text], cb[:profile]);
# cb[:dir] set to a directory uses that cookbooks tree instead. Returns
# [success?, stdout].
def mirror
  Dir.mktmpdir("fleet-mirror") do |dir|
    body = JSON.parse(JSON.generate(BODY))
    entries = ENTRIES.dup
    rows = hosts_rows(body)
    cb = { text: COOKBOOK.dup, profile: PROFILE.dup, dir: nil }
    yield(body, entries, rows, cb) if block_given?
    FileUtils.mkdir_p(["#{dir}/pve", "#{dir}/cookbooks/hv-base", "#{dir}/cookbooks/host-profile"])
    File.write("#{dir}/cookbooks/host-profile/default.rb", cb[:profile])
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

# As mirror and reported, with every SHIMS entry converted first.
def shim_reported(expect)
  reported(expect) do |b, e, r, cb|
    e.merge!(SHIMS)
    yield(b, e, r, cb)
  end
end

FleetTest.check("check-mirror: the same binding written as #{SHIMS.size} shims beside unconverted entries passes with the same output") do
  ok, out = mirror { |_b, e| e.merge!(SHIMS) }
  puts out unless ok
  ok && out == mirror[1]
end
FleetTest.check("check-mirror, shim: an explicit role missing from the shim or from the inventory is reported") do
  shim_reported("host-h: explicit roles fleet-orchestrator,observability-stack,self-heal-observer differ from lxc-host-h.rb's fleet-orchestrator,observability-stack\n") do |_b, e|
    e["lxc-host-h.rb"] = e["lxc-host-h.rb"].sub(", \"self-heal-observer\"", "")
  end && shim_reported("host-g: explicit roles consent-app,homebridge differ from lxc-host-g.rb's consent-app") { |b| b["machines"]["host-g"]["roles"] << { "role" => "homebridge" } }
end
FleetTest.check("check-mirror, shim: explicit roles are compared on a machine that is not pushed") do
  shim_reported("host-m: explicit roles apm-server differ from lxc-host-m.rb's kibana") { |_b, e| e["lxc-host-m.rb"] = e["lxc-host-m.rb"].sub("apm-server", "kibana") }
end
FleetTest.check("check-mirror, shim: a pushed machine whose shim opts out of the baselines is reported") do
  shim_reported("host-g: roles consent-app,lxc-base,elastic-agent differ from lxc-host-g.rb's consent-app\n") do |_b, e|
    e["lxc-host-g.rb"] = e["lxc-host-g.rb"].sub("])", "], baselines: false)")
  end
end
FleetTest.check("check-mirror, shim: a parameter that differs, or that only one side sets, is reported") do
  shim_reported("host-a: lxc_journald.system_max_use \"512M\" differs from lxc-host-a.rb's \"256M\"") { |_b, e| e["lxc-host-a.rb"] = e["lxc-host-a.rb"].sub("512M", "256M") } &&
    shim_reported("host-a: lxc_journald.system_max_use \"128M\" differs from lxc-host-a.rb's \"512M\"") { |b| b["machines"]["host-a"]["roles"].pop } &&
    shim_reported("host-b: elastic_agent.tags [\"lxc\", \"host-b\"] differs") { |b| b["machines"]["host-b"]["roles"][1]["params"]["tags"] = ["lxc", "host-b"] }
end
# The window is the one apt_upgrades value that differs between Elasticsearch
# nodes: two nodes in one window could restart together.
FleetTest.check("check-mirror, shim: an Elasticsearch node with another node's upgrade window is reported") do
  shim_reported("host-c: apt_upgrades.timer.on_calendar \"*-*-* 01:00\" differs from lxc-host-c.rb's \"*-*-* 02:30\"") do |b|
    b["machines"]["host-c"]["roles"][0]["params"] = b["machines"]["host-b"]["roles"][0]["params"]
  end
end
FleetTest.check("check-mirror, shim: an upgrade window the inventory lost is reported") do
  shim_reported("host-c: elasticsearch-node requires parameter apt_upgrades_on_calendar") { |b| b["machines"]["host-c"]["roles"][0].delete("params") }
end
# lxc-base's apt_upgrades_mode is optional and has no default: a machine that
# sets none leaves the mode to the cookbook, so the inventory must not set one.
MODE_ENTRIES = {
  "entry" => { "lxc-host-g.rb" => "node.reverse_merge!(apt_upgrades: { mode: \"auto\" })\n#{ENTRIES["lxc-host-g.rb"]}" },
  "shim" => { "lxc-host-g.rb" => SHIMS["lxc-host-g.rb"].sub("])", "], params: { \"lxc-base\" => { apt_upgrades_mode: \"auto\" } })") },
}.freeze
def set_mode(body, mode)
  body["machines"]["host-g"]["roles"] << { "role" => "lxc-base", "params" => { "apt_upgrades_mode" => mode } }
end
MODE_ENTRIES.each do |form, entry|
  FleetTest.check("check-mirror, #{form}: an optional parameter without a default that the inventory lost is reported") do
    reported("host-g: apt_upgrades.mode nil differs from lxc-host-g.rb's \"auto\"") { |_b, e| e.merge!(entry) }
  end
  FleetTest.check("check-mirror, #{form}: an optional parameter without a default passes when both sides set it alike") do
    ok, out = mirror do |b, e|
      e.merge!(entry)
      set_mode(b, "auto")
    end
    puts out unless ok
    ok
  end
end
FleetTest.check("check-mirror: an optional parameter without a default that only the inventory sets is reported (entry and shim)") do
  [ENTRIES, SHIMS].all? do |form|
    reported("host-g: apt_upgrades.mode \"auto\" differs from lxc-host-g.rb's nil") do |b, e|
      e.merge!(form)
      set_mode(b, "auto")
    end
  end
end
FleetTest.check("check-mirror: an optional parameter without a default passes when neither side sets it (entry and shim)") do
  declared = FleetTest.roles.find { |r| r["name"] == "lxc-base" }["params"]["apt_upgrades_mode"]
  declared["required"] == false && !declared.key?("default") && [ENTRIES, SHIMS].all? { |form| mirror { |_b, e| e.merge!(form) }[0] }
end
# The entry's mode is the role default here, so the inventory's override is the
# only difference.
FleetTest.check("check-mirror: a hypervisor whose upgrade mode only the inventory overrides is reported (entry and shim)") do
  [ENTRIES, SHIMS].all? do |form|
    reported("host-d: apt_upgrades.mode \"auto\" differs from hv.rb's \"observe\"") do |b, e|
      e.merge!(form)
      b["machines"]["host-d"]["roles"][0]["params"]["apt_upgrades_mode"] = "auto"
    end
  end
end
FleetTest.check("check-mirror, shim: a peer address that differs is reported") do
  shim_reported("host-f: hydra_server.consent_ip \"198.51.100.16\" differs from lxc-host-f.rb's \"198.51.100.99\"") { |_b, e| e["lxc-host-f.rb"] = e["lxc-host-f.rb"].sub("198.51.100.16", "198.51.100.99") }
end
FleetTest.check("check-mirror, shim: an address the shim takes from host-profile's table is compared") do
  shim_reported("host-b: elasticsearch.transport_host \"198.51.100.12\" differs from lxc-host-b.rb's \"198.51.100.98\"") { |_b, _e, _r, cb| cb[:profile] = cb[:profile].sub("100.12", "100.98") }
end
FleetTest.check("check-mirror, shim: what the reader cannot evaluate is reported, not skipped") do
  shim_reported("host-b: lxc-host-b.rb: cannot read the shim: no ip for host-b") { |_b, _e, _r, cb| cb[:profile] = cb[:profile].sub("HOST-B", "host-z") } &&
    shim_reported("host-g: lxc-host-g.rb: cannot read the shim: undefined method 'include_cookbook'") { |_b, e| e["lxc-host-g.rb"] = "include_cookbook \"extra\"\n" + e["lxc-host-g.rb"] } &&
    shim_reported("host-g: lxc-host-g.rb: cannot read the shim: host-g: unknown fact") { |_b, e| e["lxc-host-g.rb"] = e["lxc-host-g.rb"].sub("])", "], facts: { colour: 1 })") } &&
    shim_reported("cannot read the shim: no fleet table") { |_b, _e, _r, cb| cb[:profile] = "HOSTS = {}\n" }
end
FleetTest.check("check-mirror, shim: two calls, or another machine's name, are reported") do
  shim_reported("host-g: lxc-host-g.rb: 2 fleet_legacy_entry calls instead of 1") { |_b, e| e["lxc-host-g.rb"] *= 2 } &&
    shim_reported("host-g: lxc-host-g.rb: machine \"host-z\" instead of \"host-g\"") { |_b, e| e["lxc-host-g.rb"] = e["lxc-host-g.rb"].sub("host-g", "host-z") }
end
FleetTest.check("check-mirror, shim: the repository's host-profile table is readable") do
  shim_reported("host-b: lxc-host-b.rb: cannot read the shim: no ip for host-b") { |_b, _e, _r, cb| cb[:dir] = "#{FleetTest::REPO}/cookbooks" }
end

FleetTest.positive_controls(__FILE__, [
  ["shim: a parameter that differs", "shim: compare roles only", "bin/fleet-plan", "unless a == b", "if false"],
  ["shim: an upgrade window the inventory lost", "shim: skip a machine whose slice the resolver refuses", "bin/fleet-plan", "\n          next problems << \"\#{key}: \#{e.message}\"\n", "\n          next\n"],
  ["another node's upgrade window", "shim: skip the upgrade window", "bin/fleet-plan", "(passed[\"params\"].keys | s[\"params\"].keys).sort.each",
   "((passed[\"params\"].keys | s[\"params\"].keys) - [\"apt_upgrades.timer.on_calendar\"]).sort.each"],
  ["shim: an upgrade window the inventory lost", "make the upgrade window optional", "roles/elasticsearch-node/role.json", "\"node\": \"apt_upgrades.timer.on_calendar\",\n      \"required\": true",
   "\"node\": \"apt_upgrades.timer.on_calendar\",\n      \"required\": false"],
  ["a hypervisor whose upgrade mode", "shim: skip the upgrade mode", "bin/fleet-plan", "(passed[\"params\"].keys | s[\"params\"].keys).sort.each",
   "((passed[\"params\"].keys | s[\"params\"].keys) - [\"apt_upgrades.mode\"]).sort.each"],
  ["a hypervisor whose upgrade mode", "drop the hypervisor's default mode", "roles/pve-hypervisor/role.json", ",\n      \"default\": \"observe\"", ""],
  ["an explicit role missing from the shim", "shim: skip the explicit roles", "bin/fleet-plan", "unless shim_roles == inv_roles", "if false"],
  ["opts out of the baselines", "shim: skip the baselines", "bin/fleet-plan", "if in_shim != in_inventory && shim_roles == inv_roles", "if false"],
  ["from host-profile's table is compared", "shim: skip facts not given as literals", "bin/fleet-plan", "ip: spec && spec[\"ip\"] }", "ip: nil }"],
  ["from host-profile's table is compared", "shim: match host-profile's table by key only", "bin/fleet-plan", "[e[\"hostname_override\"] || k, *e[\"aliases\"]]", "[k]"],
  ["two calls, or another machine's name", "shim: take the first of several calls", "bin/fleet-plan", "unless recorder.calls.size == 1", "if recorder.calls.empty?"],
  ["two calls, or another machine's name", "shim: ignore the machine name", "bin/fleet-plan", "unless args[:machine] == key", "if false"],
  ["what the reader cannot evaluate", "shim: skip an unreadable shim silently", "bin/fleet-plan", "next problems << \"\#{key}: \#{file}: \#{problem}\" if problem", "next if problem"],
  ["the same binding written as", "shim: read a shim as an unconverted entry", "bin/fleet-plan", "      if shim?(path)\n", "      if false\n"],
  ["an ip that differs from hosts.json", "skip the ip comparison", "bin/fleet-plan", "unless m[\"ip\"] == r[\"host\"]", "if false"],
  ["tags that differ from the lxc_entry literal", "skip the tags comparison", "bin/fleet-plan", "unless tags == bind[:tags]", "if false"],
  ["lacks is reported (journald cap)", "skip the instance-parameter comparison", "bin/fleet-plan", "unless want_v == have_v", "if false"],
  ["another UUID than the cookbook's fallback", "skip the cookbook fallbacks", "bin/fleet-plan", "               if fallback.equal?(NO_DEFAULT)\n", "               next\n               if fallback.equal?(NO_DEFAULT)\n"],
  ["a fallback the reader cannot parse", "skip an unreadable fallback silently (fail open)", "bin/fleet-plan", "in cookbooks/)\" unless pd[\"derive\"]", "in cookbooks/)\" if false"],
  ["an entry override of data_mounts", "ignore a non-scalar entry override", "bin/fleet-plan",
   "      return [nil, \"cannot read the entry's \#{hash}.\#{key} (not a string, boolean or integer literal)\"]",
   "      return [nil, nil]"],
  ["only in path, options or fstype", "compare lists of objects by uuid only", "bin/fleet-plan", "unless want_v == have_v",
   "unless (want_v.is_a?(Array) ? want_v.map { |x| x[\"uuid\"] } : want_v) == (have_v.is_a?(Array) ? have_v.map { |x| x[\"uuid\"] } : have_v)"],
  ["the entry does not set must be the role default", "compare only parameters the entry sets (no role-default fallback)", "bin/fleet-plan", "elsif pd.key?(\"default\") then pd[\"default\"]\n", ""],
  ["the mirrored synthetic binding passes", "read a cookbook fallback for an optional parameter too", "bin/fleet-plan", "             elsif pd[\"required\"] != true && !pd[\"derive\"] then nil", ""],
  ["a fallback the reader cannot parse", "expect a required parameter to be absent too", "bin/fleet-plan", "elsif pd[\"required\"] != true && !pd[\"derive\"] then nil", "elsif !pd[\"derive\"] then nil"],
  ["the mirrored synthetic binding passes", "keep comment lines in the entry recipe", "bin/fleet-plan", "text = File.read(path).lines.reject { |l| l =~ /\\A\\s*#/ }.join", "text = File.read(path)"],
], focus: true)
FleetTest.finish
