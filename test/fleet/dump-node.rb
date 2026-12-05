# Role split phase 4, job role-equivalence (test/fleet/equivalence.sh):
#   FLEET_EQUIV_ENTRY=pve/<x>.rb FLEET_EQUIV_OUT=<file> \
#     mitamae local --dry-run --log-level debug test/fleet/dump-node.rb
# includes the entry recipe, then, still at compile time, walks every
# resource the entry compiled (depth first, in compile order; mitamae sets
# RecipeRoot#children only after every top-level recipe has loaded, so the
# entry is included from here rather than passed beside this file) and
# writes one JSON document to $FLEET_EQUIV_OUT:
#   resources  [{type, name, action, recipe, meta, content?}] in compile
#              order; recipe is the declaring recipe's path under the tree;
#              meta holds the guards (only_if, not_if: the command, or
#              "<block>"), the notifications and subscriptions ([action,
#              target, timing]) and mode, owner, group, user and cwd where
#              set; content is what a file, template or remote_file resource
#              would write (file: the content attribute; template: the source
#              bytes and the variables; remote_file: the source bytes; a
#              `source :auto` is resolved the way mitamae does), and for an
#              execute resource its command
#   uid_map    /proc/self/uid_map as the recipes saw it (the privileged-CT
#              branch of lxc-mask-unsupported-units keys off it)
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

# The source file mitamae would read (resource_executor/remote_file.rb
# find_source_file): an explicit source relative to the recipe, or for
# `source :auto` the resource path's suffixes under files/ (remote_file) or
# templates/ with .erb first (template).
fleet_equiv_find = lambda do |recipe, src, type, path|
  if src.is_a?(String)
    [File.expand_path(src, recipe.dir), File.join(recipe.dir, "files", src), File.join(recipe.dir, "templates", src)].find { |p| File.file?(p) }
  elsif src.nil? || src.to_s == "auto"
    dirs = path.to_s.split("/")
    dirs.shift if dirs.first == ""
    sub = type == "template" ? "templates" : "files"
    exts = type == "template" ? [".erb", ""] : [""]
    found = nil
    dirs.size.times do |i|
      exts.each do |ext|
        c = File.join(recipe.dir, sub, "#{dirs[i..-1].join("/")}#{ext}")
        if found.nil? && File.file?(c)
          found = c
        end
      end
    end
    found
  end
end
fleet_equiv_read = lambda do |recipe, src, type, path|
  found = fleet_equiv_find.call(recipe, src, type, path)
  found ? File.read(found) : "unreadable source #{src}"
end
fleet_equiv_guard = lambda do |g|
  if g.nil? then nil
  elsif g.is_a?(String) then g
  else "<block>"
  end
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
  e["recipe"] = if r.recipe.respond_to?(:path) then r.recipe.path.to_s.sub(%r{\A/src/}, "")
                elsif r.recipe.respond_to?(:resource_type) then "define #{r.recipe.resource_type}"
                else ""
                end
  meta = {}
  og = fleet_equiv_guard.call(r.only_if_command)
  ng = fleet_equiv_guard.call(r.not_if_command)
  meta["only_if"] = og if og
  meta["not_if"] = ng if ng
  meta["notifies"] = r.notifications.map { |n| [n.action.to_s, n.target_resource_desc.to_s, n.timing.to_s] } unless r.notifications.empty?
  meta["subscribes"] = r.subscriptions.map { |n| [n.action.to_s, n.target_resource_desc.to_s, n.timing.to_s] } unless r.subscriptions.empty?
  [:mode, :owner, :group, :user, :cwd].each { |k| meta[k.to_s] = a[k].to_s if a[k] }
  e["meta"] = meta
  path = a[:path] || r.resource_name
  case r.resource_type
  when "file"
    e["content"] = a[:content].to_s if a[:content]
  when "template"
    e["source"] = a[:source].to_s
    body = a[:content] ? "content:" + a[:content].to_s : "source:" + fleet_equiv_read.call(r.recipe, a[:source], "template", path).to_s
    e["content"] = body + "\nvariables:" + JSON.generate(fleet_equiv_plain.call(a[:variables] || {}))
  when "remote_file"
    e["source"] = a[:source].to_s
    e["source_path"] = fleet_equiv_find.call(r.recipe, a[:source], "remote_file", path).to_s
    e["content"] = fleet_equiv_read.call(r.recipe, a[:source], "remote_file", path).to_s
  when "execute"
    e["content"] = a[:command].to_s
  end
  resources << e
end

File.open(out_path, "w") do |f|
  f.write(JSON.generate({ "resources" => resources, "node" => fleet_equiv_plain.call(node.mash),
                          "gates" => fleet_equiv_plain.call($gate_events || []),
                          "uid_map" => (File.exist?("/proc/self/uid_map") ? File.read("/proc/self/uid_map").split.join(" ") : "") }))
end
MItamae.logger.info("dump-node.rb: #{resources.size} resources, #{($gate_events || []).size} gate events -> #{out_path}")
