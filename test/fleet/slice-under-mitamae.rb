# T4-6 (role split phase 4): computes the slice of every managed machine of
# an inventory body under mitamae's mruby, with lib/fleet/slice.rb loaded by
# eval as converge.rb will load it. Driven by test/fleet/slice_parity_test.rb
# through node[:fleet_slice] (-j): lib_dir, roles_dir, inventory, out. Writes
# one line per machine: "<key>\t<canonical JSON>" or "<key>\tERROR <message>".
t = node[:fleet_slice]
eval(File.read("#{t[:lib_dir]}/slice.rb"))
roles = Dir.glob("#{t[:roles_dir]}/*/role.json").sort.map { |f| JSON.parse(File.read(f)) }
body = JSON.parse(File.read(t[:inventory]))
lines = []
body["machines"].keys.sort.each do |key|
  next unless body["machines"][key]["managed"] == true
  begin
    s = ::Fleet::Resolver.slice(inventory: body, roles: roles, machine: key)
    lines << "#{key}\t#{::Fleet::Resolver.canonical_json(s)}"
  rescue ::Fleet::Resolver::Error => e
    lines << "#{key}\tERROR #{e.message}"
  end
end
File.open(t[:out], "w") { |f| f.write(lines.join("\n") + "\n") }
