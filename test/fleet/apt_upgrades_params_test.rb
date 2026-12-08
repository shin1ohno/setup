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
  declared.size >= 2 && unknown.empty?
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
  shims.size >= 14 && bad.empty?
end

BASE = "roles/lxc-base/role.json"
HOMEBRIDGE = "roles/homebridge/role.json"
SHIM = "pve/lxc-homebridge.rb"
FleetTest.positive_controls(__FILE__, [
  ["misspell the mode's path", BASE, "\"apt_upgrades.mode\"", "\"apt_upgrades.mod\""],
  ["misspell the blacklist's path", HOMEBRIDGE, "\"apt_upgrades.package_blacklist\"", "\"apt_upgrades.blacklist\""],
  ["empty the blacklist", HOMEBRIDGE, "\"default\": [\n        \"homebridge\"\n      ]", "\"default\": []"],
  ["give lxc-base a default mode", BASE, "\"node\": \"apt_upgrades.mode\",\n      \"required\": false", "\"node\": \"apt_upgrades.mode\",\n      \"required\": false,\n      \"default\": \"observe\""],
  ["a shim that merges a node attribute", SHIM, "\nfleet_legacy_entry(", "\nnode.reverse_merge!(apt_upgrades: { mode: \"auto\" })\nfleet_legacy_entry("],
  ["a shim that assigns a node attribute", SHIM, "\nfleet_legacy_entry(", "\nnode[:apt_upgrades] = { mode: \"auto\" }\nfleet_legacy_entry("],
])
FleetTest.finish
