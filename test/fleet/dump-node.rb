# Role split phase 4, job role-equivalence (test/fleet/equivalence.sh):
#   FLEET_EQUIV_ENTRY=pve/<x>.rb FLEET_EQUIV_OUT=<file> \
#     mitamae local --dry-run --log-level debug test/fleet/dump-node.rb
# includes the entry recipe, then, still at compile time, walks every
# resource the entry compiled (depth first, in compile order; mitamae sets
# RecipeRoot#children only after every top-level recipe has loaded, so the
# entry is included from here rather than passed beside this file) and
# writes one JSON document to $FLEET_EQUIV_OUT:
#   resources  [{type, name, action, content?}] in compile order; content is
#              what a file, template or remote_file resource would write
#              (file: the content attribute; template: the source bytes and
#              the variables; remote_file: the source bytes), and for an
#              execute resource its command
#   node       the compiled node attributes
#   gates      $gate_events, the ledger every require_external_auth gate
#              appends to (cookbooks/functions/default.rb)
# equivalence.sh hashes the contents and compares two runs.
out_path = ENV["FLEET_EQUIV_OUT"]
entry = ENV["FLEET_EQUIV_ENTRY"]
raise "dump-node.rb: set FLEET_EQUIV_OUT and FLEET_EQUIV_ENTRY" if out_path.to_s.empty? || entry.to_s.empty?
include_recipe File.expand_path(entry)

# Lambdas, not methods: a `def` in a recipe is not callable from the same
# recipe under mitamae's instance_eval.
fleet_equiv_plain = nil
fleet_equiv_plain = lambda do |v|
  if v.is_a?(Hash)
    h = {}
    v.each { |k, x| h[k.to_s] = fleet_equiv_plain.call(x) }
    h
  elsif v.is_a?(Array)
    v.map { |x| fleet_equiv_plain.call(x) }
  elsif v.is_a?(Symbol)
    v.to_s
  elsif v.nil? || v == true || v == false || v.is_a?(String) || v.is_a?(Integer) || v.is_a?(Float)
    v
  else
    v.to_s
  end
end

fleet_equiv_find = lambda do |recipe, src|
  if src.is_a?(String)
    [src, File.join(recipe.dir, src), File.join(recipe.dir, "files", src), File.join(recipe.dir, "templates", src)].find { |p| File.file?(p) }
  end
end
fleet_equiv_read = lambda do |recipe, src|
  found = fleet_equiv_find.call(recipe, src)
  found ? File.read(found) : "unreadable source #{src}"
end

# Depth first over this recipe's tree.
fleet_equiv_walk = nil
fleet_equiv_walk = lambda do |n, acc|
  if n.is_a?(MItamae::Resource::Base)
    acc << n
  elsif n.respond_to?(:children) && n.children.is_a?(Array)
    n.children.each { |c| fleet_equiv_walk.call(c, acc) }
  end
  acc
end

resources = []
fleet_equiv_walk.call(@recipe, []).each do |r|
  a = r.attributes
  e = { "type" => r.resource_type, "name" => r.resource_name.to_s, "action" => [a[:action]].flatten.map { |x| x.to_s } }
  case r.resource_type
  when "file"
    e["content"] = a[:content].to_s if a[:content]
    e["mode"] = a[:mode].to_s if a[:mode]
    e["owner"] = a[:owner].to_s if a[:owner]
  when "template"
    e["source"] = a[:source].to_s if a[:source]
    e["content"] = "source:" + fleet_equiv_read.call(r.recipe, a[:source]).to_s + "\nvariables:" + JSON.generate(fleet_equiv_plain.call(a[:variables] || {}))
    e["mode"] = a[:mode].to_s if a[:mode]
  when "remote_file"
    e["source"] = a[:source].to_s if a[:source]
    e["source_path"] = fleet_equiv_find.call(r.recipe, a[:source]).to_s
    e["content"] = fleet_equiv_read.call(r.recipe, a[:source]).to_s
    e["mode"] = a[:mode].to_s if a[:mode]
  when "execute"
    e["content"] = a[:command].to_s
  end
  resources << e
end

File.open(out_path, "w") do |f|
  f.write(JSON.generate({ "resources" => resources, "node" => fleet_equiv_plain.call(node.mash),
                          "gates" => fleet_equiv_plain.call($gate_events || []) }))
end
MItamae.logger.info("dump-node.rb: #{resources.size} resources, #{($gate_events || []).size} gate events -> #{out_path}")
