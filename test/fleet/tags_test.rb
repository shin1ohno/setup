# frozen_string_literal: true
#
# T4-5 (tags part) of the role split plan (phase 4, section 5.4): the
# elastic-agent tags and inputs the slice derives equal the lxc_entry(tags:,
# elastic_agent_extra:) literals of every entry recipe in pve/ of the tree
# under test. It reads each entry recipe, maps its top-level cookbooks to roles
# (cookbook names only), takes the key from the recipe's file name, gives every
# machine a synthetic address and a frame that satisfies its roles' needs, and
# slices.
#
# A shim (an entry that calls fleet_legacy_entry) has no such literals left. Its
# roles and parameters are the ones it passes, and the expected tags and inputs
# are the literals its last lxc_entry call had, kept in
# golden/converted-entry-tags.json. The PR that converts an entry adds its row.
#
# Holders of the two roles whose tags are explicit in home-monitor
# (elasticsearch-node: ["lxc", "elasticsearch", <key>]; pve-hypervisor:
# ["pve-host", "hypervisor"]; plan section 2.2 row 3) have instance `tags`: what
# the shim passes, or the literal of an unconverted entry. Every other machine's
# tags must be derived.
#
#   ruby test/fleet/tags_test.rb
require_relative "helper"

FleetTest.load_lib
ROOT = FleetTest::ROOT
ROLES = FleetTest.roles
IDX = Fleet::Resolver.role_index(ROLES)
EXPLICIT_TAG_ROLES = %w[elasticsearch-node pve-hypervisor].freeze
# Stand-ins for the required parameters of an unconverted entry, which sets them
# as node attributes or leaves them to its cookbook.
REQUIRED_PARAMS = {
  "elasticsearch-node" => { "apt_upgrades_on_calendar" => "*-*-* 01:00" },
  "pve-hypervisor" => { "service_nic" => "nic1", "data_mounts" => [] },
}.freeze
COOKBOOK_ROLE = {
  "lxc-monitoring" => "observability-stack", "auto-mitamae-orchestrator" => "fleet-orchestrator",
  "self-heal-observer" => "self-heal-observer", "lxc-elasticsearch" => "elasticsearch-node", "lxc-kibana" => "kibana",
  "lxc-apm-server" => "apm-server", "lxc-es-memory" => "memory-store", "lxc-hydra" => "hydra-server",
  "lxc-consent" => "consent-app", "lxc-weave" => "weave", "lxc-roon-mcp" => "roon-mcp", "lxc-roon" => "roon-server",
  "lxc-samba" => "samba-server", "s3-backup" => "s3-backup", "obsidian_file_sync" => "obsidian-sync",
  "lxc-homebridge" => "homebridge", "unbound" => "dns-resolver", "unbound-watchdog" => "dns-watchdog",
  "lxc-pro-router" => "subnet-router", "lxc-dev-workstation" => "dev-workstation", "self-heal-loops" => "self-heal-loops",
  "memory-mirror" => "memory-mirror-client", "mac-block-tracker" => "mac-block-tracker", "pve-host" => "pve-hypervisor",
}.freeze

GOLDEN = JSON.parse(File.read("#{ROOT}/test/fleet/golden/converted-entry-tags.json"))

entries = {}
shims = []
Dir.glob("#{ROOT}/pve/*.rb").sort.each do |path|
  # Comment lines go first: a comment inside the call may end in ")".
  text = File.read(path).lines.reject { |l| l =~ /\A\s*#/ }.join
  if text =~ /^fleet_legacy_entry\(/
    args = FleetTest.shim_args(path)
    next if args[:baselines] == false # CT 116 holds no elastic-agent
    key = args[:machine]
    shims << key
    want = GOLDEN[key] || { "tags" => [], "inputs" => [] }
    entries[key] = { roles: args[:roles], params: JSON.parse(JSON.generate(args[:params] || {})),
                     tags: want["tags"], inputs: want["inputs"], kind: (args[:facts] || {})[:kind] || "lxc" }
    next
  end
  call = text[/^lxc_entry\((.*?)\)\s*$/m, 1]
  next unless call
  roles = []
  text.each_line do |l|
    next if l =~ /\A\s*#/
    l.scan(/\binclude_cookbook\s+"([^"]+)"/) { |m| (r = COOKBOOK_ROLE[m[0].split("::").first]) && !roles.include?(r) && roles << r }
  end
  tags = call[/tags:\s*\[([^\]]*)\]/, 1].scan(/"([^"]+)"/).flatten
  inputs = call.scan(/enable_([a-z_]+)_integration:\s*true/).flatten.sort
  key = File.basename(path, ".rb").sub(/\Alxc-/, "")
  params = REQUIRED_PARAMS.slice(*roles)
  params["elastic-agent"] = { "tags" => tags } if roles.any? { |r| EXPLICIT_TAG_ROLES.include?(r) }
  entries[key] = { roles: roles, params: params, tags: tags, inputs: inputs, kind: tags.first }
end

machines = {}
entries.keys.sort.each_with_index do |key, i|
  e = entries[key]
  roles = (e[:roles] | e[:params].keys).map { |r| { "role" => r, "params" => e[:params][r] } }
  needs = e[:roles].map { |r| IDX[r] ? IDX[r]["needs"] || {} : {} }
  frame = { "nesting" => needs.any? { |n| n["nesting"] }, "unprivileged" => needs.none? { |n| n["privileged"] },
            "mounts" => needs.map { |n| n["mounts"] || [] }.flatten.uniq }
  m = { "kind" => e[:kind], "ip" => "198.51.100.#{100 + i}", "managed" => true, "state" => "active", "ring" => "default",
        "hostnames" => [key], "converge" => { "mode" => "push", "user" => "root" }, "roles" => roles }
  if e[:kind] == "lxc"
    m["ct_id"] = 900 + i
    m["frame"] = frame
  end
  machines[key] = m
end
body = { "schema" => 3, "machines" => machines }

FleetTest.check("tags: 18 entry recipes hold elastic-agent: #{entries.size - shims.size} call lxc_entry, #{shims.size} are shims") { entries.size == 18 }
FleetTest.check("tags: the golden file has one row for each shim and no other (#{GOLDEN.keys.join(", ")})") { GOLDEN.keys.sort == shims.sort }
derived = 0
entries.keys.sort.each do |key|
  e = entries[key]
  FleetTest.check("tags: #{File.basename(key)} slice tags and inputs equal its #{shims.include?(key) ? "golden" : "lxc_entry"} literals") do
    s = Fleet::Resolver.slice(inventory: body, roles: ROLES, machine: key)
    tags = s["params"]["elastic_agent.tags"]
    inputs = s["params"].keys.grep(/\Aelastic_agent\.enable_(.+)_integration\z/) { Regexp.last_match(1) }.sort
    puts "     tags #{tags.inspect} vs #{e[:tags].inspect}; inputs #{inputs.inspect} vs #{e[:inputs].inspect}" unless tags == e[:tags] && inputs == e[:inputs]
    derived += 1 unless (e[:params]["elastic-agent"] || {}).key?("tags")
    tags == e[:tags] && inputs == e[:inputs]
  end
end
FleetTest.check("tags: 14 of the 18 lists are derived, 4 explicit (plan section 2.2 row 3)") { derived == 14 }

FleetTest.positive_controls(__FILE__, [
  ["drop agent_tags", "lib/fleet/slice.rb", "(ob[\"agent_tags\"] || []).each { |t| tags << t }", "nil"],
  ["drop dev-workstation's agent_tags", "roles/dev-workstation/role.json",
   "  \"observe\": {\n    \"agent_tags\": [\n      \"dev-workstation\"\n    ]\n  },\n", ""],
  ["drop roon-server's privileged tag", "roles/roon-server/role.json", "      \"privileged\"\n    ]\n  }", "    ]\n  }"],
  ["an Elasticsearch shim passes another tag", "pve/lxc-es-0.rb", "tags: [\"lxc\", \"elasticsearch\", \"es-0\"]", "tags: [\"lxc\", \"elasticsearch\", \"es-9\"]"],
  ["an Elasticsearch shim passes no tags", "pve/lxc-es-0.rb", "    \"elastic-agent\" => { tags: [\"lxc\", \"elasticsearch\", \"es-0\"] },\n", ""],
  ["derive [key, kind] instead of [kind, key]", "lib/fleet/slice.rb", "tags = [kind, machine]", "tags = [machine, kind]"],
  ["drop observability-stack's agent inputs", "roles/observability-stack/role.json", "      \"aws_billing\"\n", "      \"prometheus\"\n"],
])
FleetTest.finish
