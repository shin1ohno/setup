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
# caller runs bin/fleet-verify first (digest, length, schema, identity):
# mitamae-runner, with its cached copy of the body, for a machine without a
# hosts.json row. A machine with a row still converges through pve/*.rb.
#
# The last resource records what was applied, in /var/lib/fleet/applied.json
# and as textfile metrics. mitamae runs delayed notifications (service restarts)
# after it, so the record does not prove that those succeeded; mitamae's exit
# status does.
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

# applied.json:
#   sha        the commit of this checkout
#   inventory  SHA-256 of the inventory body
#   machine    the machine key
#   roles      the roles of the slice, in converge order
#   slice      SHA-256 of what `bin/fleet-plan slice <key>` prints for it
#   time       Unix time
#   residue    roles an earlier converge applied and this slice lacks. Nothing
#              removes a role's files yet, so a role stays listed until the
#              machine holds it again.
# Metrics: fleet_applied_info{sha,inventory,machine} and fleet_role_residue{role}.
#
# A converge that cannot write applied.json fails. The metrics are skipped where
# node_exporter's textfile directory does not exist.
#
# node[:fleet_record] overrides the two directories; only test/fleet uses it.
fleet_record = { "dir" => "/var/lib/fleet", "textfile_dir" => "/var/lib/node_exporter/textfile" }
(node[:fleet_record] || {}).each { |k, v| fleet_record[k.to_s] = v }

local_ruby_block "record the applied slice" do
  block do
    first_word = lambda do |*command|
      out, err, status = Open3.capture3(*command)
      raise "converge.rb: #{command.join(" ")}: #{err.strip}" unless status.success?
      out.split[0]
    end
    write = lambda do |path, text|
      File.open("#{path}.tmp", "w") { |f| f.write(text) }
      File.chmod(0644, "#{path}.tmp")
      File.rename("#{path}.tmp", path)
    end
    dir = fleet_record["dir"]
    Dir.mkdir(dir) unless File.directory?(dir)
    path = "#{dir}/applied.json"
    previous = begin
      File.exist?(path) ? JSON.parse(File.read(path)) : {}
    rescue StandardError => e
      MItamae.logger.warn("converge.rb: #{path} is unreadable, so earlier roles are unknown: #{e.message}")
      {}
    end
    previous = {} unless previous.is_a?(Hash)
    roles = fleet_slice["roles"].map { |r| r["name"] }
    # mitamae cannot hash or feed a command's stdin, so sha256sum reads a file.
    write.call("#{dir}/slice.json", ::Fleet::Resolver.canonical_json(fleet_slice) + "\n")
    applied = {
      "sha" => first_word.call("git", "-C", fleet_root, "rev-parse", "HEAD"),
      "inventory" => first_word.call("sha256sum", fleet_inventory),
      "machine" => fleet_machine,
      "roles" => roles,
      "slice" => first_word.call("sha256sum", "#{dir}/slice.json"),
      "time" => Time.now.to_i,
      "residue" => (((previous["roles"] || []) + (previous["residue"] || [])).uniq - roles).sort,
    }
    write.call(path, JSON.generate(applied) + "\n")

    if File.directory?(fleet_record["textfile_dir"])
      lines = ["# HELP fleet_applied_info 1 for the setup commit, inventory digest and machine key of the last completed converge.rb.",
               "# TYPE fleet_applied_info gauge",
               "fleet_applied_info{sha=\"#{applied["sha"]}\",inventory=\"#{applied["inventory"]}\",machine=\"#{fleet_machine}\"} 1"]
      unless applied["residue"].empty?
        lines.push("# HELP fleet_role_residue 1 for a role applied here earlier that the machine no longer holds.",
                   "# TYPE fleet_role_residue gauge")
        applied["residue"].each { |r| lines << "fleet_role_residue{role=\"#{r}\"} 1" }
      end
      write.call("#{fleet_record["textfile_dir"]}/fleet-applied.prom", lines.join("\n") + "\n")
    end
  end
end
