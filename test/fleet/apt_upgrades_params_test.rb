# frozen_string_literal: true
#
# T4-14 of the role split plan (revision 1, section 6): the apt_upgrades
# parameters the roles declare reach cookbooks/apt-upgrades and render what
# they are for, and a shim passes them through its call only. Uses the
# synthetic inventory, the repository's role files and the cookbook's own
# renderer. Positive controls at the end.
#
#   ruby test/fleet/apt_upgrades_params_test.rb
require_relative "helper"

FleetTest.load_lib
load "#{FleetTest::ROOT}/lib/fleet/converge.rb"
load "#{FleetTest::ROOT}/cookbooks/apt-upgrades/lib/render.rb"

RENDER = AptUpgrades::Render
ROLES = FleetTest.roles

# The apt_upgrades node attributes a machine's slice sets; the block may edit
# the inventory first.
def attributes(key)
  body = FleetTest.fixture("inventory-synthetic.json")
  yield body if block_given?
  slice = Fleet::Resolver.slice(inventory: body, roles: ROLES, machine: key)
  Fleet::Converge.attributes(slice["params"])["apt_upgrades"] || {}
end

def leaves(hash, prefix)
  hash.flat_map { |k, v| v.is_a?(Hash) ? leaves(v, "#{prefix}.#{k}") : ["#{prefix}.#{k}"] }
end

FleetTest.check("T4-14 every declared apt_upgrades.* path is one the cookbook reads") do
  declared = ROLES.flat_map { |r| r["params"].values.map { |pd| pd["node"] } }.grep(/\Aapt_upgrades\./)
  unknown = declared - leaves(RENDER.defaults, "apt_upgrades")
  puts "     declared: #{declared.sort.join(", ")}; unknown: #{unknown.inspect}"
  declared.size >= 9 && unknown.empty?
end
FleetTest.check("T4-14 an Elasticsearch node checks the cluster before a run and upgrades in its own window, with a delay of up to 15 minutes") do
  { "host-b" => "*-*-* 01:00", "host-c" => "*-*-* 02:30" }.all? do |key, window|
    dropins = RENDER.dropins(RENDER.config(attributes(key).merge("mode" => "auto")))
    dropins[RENDER::DROPIN_UPGRADE_SERVICE].include?("ExecCondition=#{RENDER::GATE} --es\n") &&
      dropins[RENDER::DROPIN_DAILY_SERVICE].include?("ExecCondition=#{RENDER::GATE} --es --refresh\n") &&
      dropins[RENDER::DROPIN_UPGRADE_TIMER].end_with?("[Timer]\nOnCalendar=\nOnCalendar=#{window}\nRandomizedDelaySec=15m\n")
  end
end
FleetTest.check("T4-14 an Elasticsearch node without a window is refused") do
  attributes("host-b") { |b| b["machines"]["host-b"]["roles"][0].delete("params") }
  false
rescue Fleet::Resolver::Error => e
  e.message == "host-b: elasticsearch-node requires parameter apt_upgrades_on_calendar"
end
FleetTest.check("T4-14 the homebridge holder never upgrades or restarts the homebridge package unattended") do
  attrs = attributes("host-e") { |b| b["machines"]["host-e"]["state"] = "active" }
  config = RENDER.config(attrs.merge("mode" => "auto"))
  RENDER.unattended_upgrades(config).match?(/Package-Blacklist \{\n\s+"homebridge";\n\};/) &&
    RENDER.needrestart(config).include?("qr(^homebridge) => 0")
end
FleetTest.check("T4-14 lxc-base sets no mode of its own, so the cookbook default decides") do
  !attributes("host-g").key?("mode") && RENDER.config(attributes("host-g"))["mode"] == RENDER.defaults["mode"]
end
FleetTest.check("T4-14 a mode the machine's entry sets wins over the cookbook default") do
  RENDER::MODES.all? do |mode|
    attrs = attributes("host-g") { |b| b["machines"]["host-g"]["roles"] << { "role" => "lxc-base", "params" => { "apt_upgrades_mode" => mode } } }
    RENDER.config(attrs)["mode"] == mode
  end
end
# The four values are the role's own, so that the host does not follow a changed
# cookbook default (owner decision Q2 a of the package updates).
FleetTest.check("T4-14 a hypervisor is observe only, by its role's values: no list refresh, no package, no drop-in") do
  attrs = attributes("host-d")
  puts "     #{attrs.inspect}"
  config = RENDER.config(attrs)
  attrs == { "mode" => "observe", "update_lists" => false, "needrestart" => false, "unattended_upgrades" => false } &&
    RENDER.auto_upgrades(config).include?("Update-Package-Lists \"0\";\nAPT::Periodic::Unattended-Upgrade \"0\";\n") &&
    !config["unattended_upgrades"] && !config["needrestart"] && RENDER.dropins(config).empty?
end

# A shim on a node it cannot write: node[:x] = ..., node.reverse_merge! and any
# call beside include_recipe and fleet_legacy_entry raise.
class ReadOnlyShim < FleetTest::ShimArgs
  def node
    super.each_value(&:freeze).freeze
  end
end
FleetTest.check("T4-14 a shim writes no node attribute beside its fleet_legacy_entry call") do
  shims = Dir.glob("#{FleetTest::ROOT}/pve/*.rb").sort.select { |f| File.read(f).match?(/^fleet_legacy_entry\(/) }
  bad = shims.filter_map do |f|
    shim = ReadOnlyShim.new
    shim.instance_eval(File.read(f), f)
    "#{File.basename(f)}: no call" unless shim.args
  rescue StandardError => e
    "#{File.basename(f)}: #{e.class}: #{e.message.lines.first.strip[0, 100]}"
  end
  puts "     #{shims.size} shims"
  bad.each { |b| puts "     #{b}" }
  shims.size >= 17 && bad.empty?
end

BASE = "roles/lxc-base/role.json"
ES = "roles/elasticsearch-node/role.json"
HOMEBRIDGE = "roles/homebridge/role.json"
HYPERVISOR = "roles/pve-hypervisor/role.json"
SHIM = "pve/lxc-homebridge.rb"
# The declaration of one of the hypervisor's parameters, as role.json writes it.
def hypervisor_param(name, type, default)
  ",\n    \"apt_upgrades_#{name}\": {\n      \"type\": \"#{type}\",\n      \"node\": \"apt_upgrades.#{name}\",\n" \
    "      \"required\": false,\n      \"default\": #{default}\n    }"
end
FLAGS = %w[update_lists needrestart unattended_upgrades].freeze
FleetTest.positive_controls(__FILE__, [
  ["misspell the mode's path", BASE, "\"apt_upgrades.mode\"", "\"apt_upgrades.mod\""],
  ["misspell the blacklist's path", HOMEBRIDGE, "\"apt_upgrades.package_blacklist\"", "\"apt_upgrades.blacklist\""],
  ["misspell the gate's path", ES, "\"apt_upgrades.es_gate\"", "\"apt_upgrades.esgate\""],
  ["misspell the window's path", ES, "\"apt_upgrades.timer.on_calendar\"", "\"apt_upgrades.on_calendar\""],
  ["misspell the delay's path", ES, "\"apt_upgrades.timer.randomized_delay\"", "\"apt_upgrades.timer.delay\""],
  ["turn the cluster gate off", ES, "\"default\": true", "\"default\": false"],
  ["another delay", ES, "\"default\": \"15m\"", "\"default\": \"30m\""],
  ["make the window optional", ES, "\"required\": true", "\"required\": false"],
  ["empty the blacklist", HOMEBRIDGE, "\"default\": [\n        \"homebridge\"\n      ]", "\"default\": []"],
  ["give lxc-base a default mode", BASE, "\"node\": \"apt_upgrades.mode\",\n      \"required\": false", "\"node\": \"apt_upgrades.mode\",\n      \"required\": false,\n      \"default\": \"observe\""],
  ["drop the gate's declaration", ES, ",\n    \"apt_upgrades_es_gate\": {\n      \"type\": \"bool\",\n      \"node\": \"apt_upgrades.es_gate\",\n      \"required\": false,\n      \"default\": true\n    }", ""],
  ["set the hypervisor's mode to auto", HYPERVISOR, "\"default\": \"observe\"", "\"default\": \"auto\""],
  ["drop the hypervisor's mode", HYPERVISOR, hypervisor_param("mode", "string", "\"observe\""), ""],
  ["misspell the hypervisor's mode path", HYPERVISOR, "\"apt_upgrades.mode\"", "\"apt_upgrades.mod\""],
  *FLAGS.map { |f| ["turn the hypervisor's #{f} on", HYPERVISOR, hypervisor_param(f, "bool", false), hypervisor_param(f, "bool", true)] },
  *FLAGS.map { |f| ["drop the hypervisor's #{f}", HYPERVISOR, hypervisor_param(f, "bool", false), ""] },
  ["a shim that merges a node attribute", SHIM, "\nfleet_legacy_entry(", "\nnode.reverse_merge!(apt_upgrades: { mode: \"auto\" })\nfleet_legacy_entry("],
  ["a shim that assigns a node attribute", SHIM, "\nfleet_legacy_entry(", "\nnode[:apt_upgrades] = { mode: \"auto\" }\nfleet_legacy_entry("],
])
FleetTest.finish
