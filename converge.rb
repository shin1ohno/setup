# frozen_string_literal: true
#
# Converges one machine from the fleet inventory (role split phase 4, plan
# section 5.1 C3):
#
#   FLEET_INVENTORY=<inventory body, JSON> FLEET_MACHINE=<key> \
#     ./bin/mitamae local converge.rb
#
# The roles and their parameters come from the machine's entry in the
# inventory and roles/*/role.json (lib/fleet/slice.rb); lib/fleet/converge.rb
# sets the node attributes and includes the roles in order.
#
# This recipe does not verify the inventory file: mitamae cannot hash. Every
# caller checks the file's digest, schema and the machine's identity first.
# Until role split phase 5 nothing on the fleet calls it; the machines still
# converge through pve/*.rb.
include_recipe "cookbooks/functions/default"

fleet_inventory = ENV["FLEET_INVENTORY"].to_s
fleet_machine = ENV["FLEET_MACHINE"].to_s
if fleet_inventory.empty? || fleet_machine.empty?
  raise "converge.rb: set FLEET_INVENTORY (inventory body file) and FLEET_MACHINE (machine key)"
end

fleet_root = File.expand_path(File.dirname(__FILE__))
%w[slice converge].each do |f|
  path = "#{fleet_root}/lib/fleet/#{f}.rb"
  eval(File.read(path), nil, path)
end

fleet_slice = ::Fleet::Resolver.slice(
  inventory: JSON.parse(File.read(fleet_inventory)),
  roles: ::Fleet::Converge.load_roles("#{fleet_root}/roles"),
  machine: fleet_machine,
)
raise "converge.rb: #{fleet_machine} is planned in the inventory and gets no roles yet" unless fleet_slice

::Fleet::Converge.apply(self, fleet_slice)
