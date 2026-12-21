# frozen_string_literal: true
#
# The converge engine (role split phase 4, plan section 5.1 C2, C3, C5):
# lib/fleet/converge.rb, converge.rb and fleet_legacy_entry
# (cookbooks/functions). The library cases run under CRuby on the synthetic
# inventory. The recipe cases run converge.rb and a shim under mitamae's mruby
# (--dry-run) in a temporary tree with synthetic roles, and read what compiled
# through test/fleet/dump-node.rb. The record cases run converge.rb for real,
# with roles that declare nothing. Positive controls at the end.
#
#   ruby test/fleet/converge_test.rb   # MITAMAE=<binary>, default bin/mitamae (./bin/setup)
require "digest"
require_relative "helper"

ENV["MITAMAE"] ||= "#{FleetTest::REPO}/bin/mitamae"
ROOT = FleetTest::ROOT
FleetTest.load_lib
load "#{ROOT}/lib/fleet/converge.rb"
R = Fleet::Resolver
C = Fleet::Converge
BODY = FleetTest.fixture("inventory-synthetic.json")
ROLES = FleetTest.roles

def raises(expect)
  yield
  puts "     no error raised"
  false
rescue R::Error => e
  puts "     message: #{e.message}" unless e.message.include?(expect)
  e.message.include?(expect)
end

def legacy(machine, roles, **opts)
  C.legacy_slice(role_files: ROLES, machine: machine, roles: roles, **opts)
end

# --- library, CRuby ---------------------------------------------------------

FleetTest.check("attributes: dotted node paths of any depth become nested hashes") do
  C.attributes({ "a.b" => 1, "a.c.d" => ["x"], "a.c.e" => false, "f" => "g" }) ==
    { "a" => { "b" => 1, "c" => { "d" => ["x"], "e" => false } }, "f" => "g" }
end
FleetTest.check("sequence: gate-report runs after order 300 and before order 400") do
  C.sequence(R.slice(inventory: BODY, roles: ROLES, machine: "host-h")) ==
    [%w[role observability-stack], %w[role lxc-base], %w[role elastic-agent], %w[cookbook gate-report],
     %w[role fleet-orchestrator], %w[role self-heal-observer]]
end
FleetTest.check("sequence: gate-report is last on a machine without a role after 350") do
  C.sequence(R.slice(inventory: BODY, roles: ROLES, machine: "host-g")).last == %w[cookbook gate-report]
end

# Records what apply does to a recipe context, in order.
class RecordingContext
  attr_reader :events

  def initialize
    @events = []
  end

  def node
    self
  end

  def reverse_merge!(attrs)
    @events << [:node, attrs]
  end

  def include_role(name)
    @events << [:role, name]
  end

  def include_cookbook(name)
    @events << [:cookbook, name]
  end
end
FleetTest.check("apply: every node attribute is set, once, before the first role compiles") do
  ctx = RecordingContext.new
  slice = R.slice(inventory: BODY, roles: ROLES, machine: "host-a")
  C.apply(ctx, slice)
  ctx.events.first == [:node, C.attributes(slice["params"])] && ctx.events.count { |e| e[0] == :node } == 1 &&
    ctx.events.drop(1).map { |t, n| [t.to_s, n] } == C.sequence(slice)
end

# A shim's arguments for a machine of the fixture: its explicit roles, the
# instance parameters with symbol keys as a recipe writes them, and as facts
# what the resolver reads from the machine's and its peers' entries.
def shim_args(key)
  m = BODY["machines"][key]
  slice = R.slice(inventory: BODY, roles: ROLES, machine: key)
  base = R.baselines(R.role_index(ROLES), m["kind"])
  entries = m["roles"] || []
  params = entries.select { |e| e["params"] }.to_h { |e| [e["role"], e["params"].transform_keys(&:to_sym)] }
  peers = slice["facts"]["peers"].transform_values { |v| { key: v[0]["key"], ip: v[0]["ip"] } }
  { roles: entries.map { |e| e["role"] } - base, params: params,
    facts: { kind: m["kind"], ip: m["ip"], ct_id: m["ct_id"], peers: peers } }
end
SLICED = BODY["machines"].keys.sort.select do |k|
  BODY["machines"][k]["managed"] == true && BODY["machines"][k]["state"] != "planned"
end
FleetTest.check("legacy_slice: a shim's arguments give the slice the inventory gives, for all #{SLICED.size} synthetic machines") do
  kinds = SLICED.map { |k| BODY["machines"][k]["kind"] }.uniq
  bad = SLICED.reject do |k|
    a = shim_args(k)
    legacy(k, a[:roles], params: a[:params], facts: a[:facts]) == R.slice(inventory: BODY, roles: ROLES, machine: k)
  end
  puts "     differ: #{bad.join(", ")}" unless bad.empty?
  bad.empty? && SLICED.size > 5 && kinds.include?("pve-host") && SLICED.any? { |k| !shim_args(k)[:facts][:peers].empty? }
end
FleetTest.check("legacy_slice: kind defaults to lxc") do
  legacy("host-g", ["consent-app"])["roles"].map { |r| r["name"] } == %w[consent-app lxc-base elastic-agent]
end
FleetTest.check("legacy_slice: baselines: false leaves only the explicit roles and their parameters") do
  s = legacy("host-x", ["apm-server"], baselines: false)
  s["roles"].map { |r| r["name"] } == ["apm-server"] && s["params"].empty?
end
FleetTest.check("legacy_slice: an unknown fact is refused") do
  raises("host-g: unknown fact ipv4") { legacy("host-g", ["consent-app"], facts: { ipv4: "198.51.100.16" }) }
end
FleetTest.check("legacy_slice: params for a role the machine does not hold are refused, not added as a role") do
  raises("host-g: params for homebridge, which it does not hold") { legacy("host-g", ["consent-app"], params: { "homebridge" => {} }) } &&
    raises("params for lxc-base, which it does not hold") { legacy("host-x", ["apm-server"], params: { "lxc-base" => {} }, baselines: false) }
end
FleetTest.check("legacy_slice: the resolver's checks apply to a shim (unknown role, undeclared, mistyped, derived and missing parameters)") do
  window = { "elasticsearch-node" => { apt_upgrades_on_calendar: "*-*-* 01:00" } }
  raises("unknown role no-such-role") { legacy("host-g", ["no-such-role"]) } &&
    raises("lxc-base declares no parameter colour") { legacy("host-g", ["consent-app"], params: { "lxc-base" => { colour: "red" } }) } &&
    raises("lxc-base.journald_enabled must have type bool") { legacy("host-g", ["consent-app"], params: { "lxc-base" => { journald_enabled: "no" } }) } &&
    raises("is derived (key) and cannot be set") { legacy("host-a", ["dev-workstation"], params: { "dev-workstation" => { hostname: "x" } }) } &&
    raises("elasticsearch-node requires parameter apt_upgrades_on_calendar") { legacy("host-b", ["elasticsearch-node"], facts: { ip: "198.51.100.12" }) } &&
    raises("derives the ip, which the entry lacks") { legacy("host-b", ["elasticsearch-node"], params: window, facts: { ip: nil }) }
end

# --- converge.rb and a shim, under mitamae -----------------------------------

def write(dir, rel, text)
  FileUtils.mkdir_p(File.dirname("#{dir}/#{rel}"))
  File.write("#{dir}/#{rel}", text)
end

def role(dir, name, order, body, extra = {})
  json = { "name" => name, "platforms" => ["lxc"], "cardinality" => "n", "movable" => true, "order" => order, "params" => {} }.merge(extra)
  write(dir, "roles/#{name}/role.json", JSON.generate(json))
  write(dir, "roles/#{name}/default.rb", body)
end

# A tree with the engine of the tree under test and four synthetic roles. Each
# role declares one file whose content shows the node as the role compiled.
# svc-a compiles first and reads a value that only the last role declares.
def tree
  Dir.mktmpdir("fleet-converge") do |dir|
    %w[converge.rb lib/fleet cookbooks/functions cookbooks/host-profile cookbooks/gate-report test/fleet/dump-node.rb].each do |rel|
      FileUtils.mkdir_p(File.dirname("#{dir}/#{rel}"))
      FileUtils.cp_r("#{ROOT}/#{rel}", "#{dir}/#{rel}")
    end
    role(dir, "svc-a", 100, <<~'RUBY', "params" => { "disks" => { "type" => "object-list", "node" => "svc.deep.disks", "required" => true } })
      file "/fleet-test/svc-a" do
        content "disk=#{node[:svc][:deep][:disks][0][:uuid]} late=#{node[:late][:level]} tags=#{node[:agent][:tags].join(",")}"
      end
    RUBY
    role(dir, "svc-b", 100, "file \"/fleet-test/svc-b\"\n", "observe" => { "agent_tags" => ["tag-b"] })
    role(dir, "agent", 300, "file \"/fleet-test/agent\"\n", "baseline" => { "kind" => ["lxc"] },
         "params" => { "tags" => { "type" => "string-list", "node" => "agent.tags", "required" => false, "derive" => "agent_tags" } })
    # CT 111 loads the phase 2 resolver (cookbooks/lxc-monitoring/fleet_sd.rb)
    # in the same process, after the engine.
    role(dir, "late", 400, <<~'RUBY', "params" => { "level" => { "type" => "string", "node" => "late.level", "required" => false, "default" => "low" } })
      eval(File.read(File.expand_path("../../lib/fleet/resolver.rb", File.dirname(__FILE__))))
      file "/fleet-test/late" do
        content "slice=#{::Fleet::Resolver.respond_to?(:slice)} plan=#{::Fleet::Resolver.respond_to?(:plan)}"
      end
    RUBY
    machine = { "kind" => "lxc", "ip" => "198.51.100.20", "ct_id" => 920, "managed" => true, "state" => "active",
                "roles" => [{ "role" => "late" }, { "role" => "svc-b" }, { "role" => "svc-a", "params" => { "disks" => [{ "uuid" => "u-1" }] } }] }
    body = { "schema" => 3, "machines" => { "host-x" => machine, "host-p" => machine.merge("state" => "planned"), "host-bad" => { "kind" => 7 } } }
    write(dir, "inventory.json", JSON.generate(body))
    write(dir, "pve/lxc-host-x.rb", <<~'RUBY')
      include_recipe "../cookbooks/functions/default"
      fleet_legacy_entry(machine: "host-x", roles: ["late", "svc-b", "svc-a"], params: { "svc-a" => { disks: [{ uuid: "u-1" }] } })
    RUBY
    yield dir
  end
end

# [exit ok, log, dump] of a dry run of entry in dir.
def dry_run(dir, entry, env = {}, attrs = nil)
  File.write("#{dir}/attrs.json", JSON.generate(attrs || {}))
  out = "#{dir}/#{File.basename(entry, ".rb")}.json"
  base = { "FLEET_EQUIV_ENTRY" => entry, "FLEET_EQUIV_OUT" => out, "FLEET_INVENTORY" => nil, "FLEET_MACHINE" => nil }
  log, st = Open3.capture2e(base.merge(env), ENV["MITAMAE"], "local", "--dry-run", "-j", "#{dir}/attrs.json", "test/fleet/dump-node.rb",
                            chdir: dir, stdin_data: "")
  [st.success?, log, File.exist?(out) ? JSON.parse(File.read(out)) : nil]
end

def inventory_env(dir, machine)
  { "FLEET_INVENTORY" => "#{dir}/inventory.json", "FLEET_MACHINE" => machine }
end

# What the roles and gate-report declared, in compile order.
def compiled(dump)
  dump["resources"].map do |r|
    if r["name"].start_with?("/fleet-test/") then r["name"].sub("/fleet-test/", "")
    elsif r["name"] == "mitamae gate report" then "gate-report"
    end
  end.compact
end

def content(dump, name)
  dump["resources"].find { |r| r["name"] == "/fleet-test/#{name}" }["content"]
end

FleetTest.check("mitamae binary present (#{ENV["MITAMAE"]})") { File.executable?(ENV["MITAMAE"]) }
tree do |dir|
  ok, log, dump = dry_run(dir, "converge.rb", inventory_env(dir, "host-x"))
  FleetTest.check("converge.rb compiles the machine's roles in (order, name) order with gate-report at 350") do
    puts log.lines.last(5).map { |l| "     | #{l}" }.join unless ok
    ok && compiled(dump) == %w[svc-a svc-b agent gate-report late]
  end
  FleetTest.check("converge.rb: the first role sees every attribute at compile time, also inside a list of objects") do
    content(dump, "svc-a") == "disk=u-1 late=low tags=lxc,host-x,tag-b"
  end
  FleetTest.check("converge.rb: the phase 2 resolver still loads after the engine in one process") do
    content(dump, "late") == "slice=true plan=true"
  end
  FleetTest.check("a shim (fleet_legacy_entry) compiles the same resources, node and gates as converge.rb, except its last one, the record") do
    sok, slog, shim = dry_run(dir, "pve/lxc-host-x.rb")
    puts slog.lines.last(5).map { |l| "     | #{l}" }.join unless sok
    *roles, record = dump["resources"]
    sok && shim["resources"] == roles && shim["node"] == dump["node"] && shim["gates"] == dump["gates"] &&
      [record["type"], record["name"]] == ["local_ruby_block", "record the applied slice"]
  end
  FleetTest.check("a shim with baselines: false compiles no baseline role, and gate-report still") do
    write(dir, "pve/lxc-bare.rb", "include_recipe \"../cookbooks/functions/default\"\n" \
                                  "fleet_legacy_entry(machine: \"host-x\", roles: [\"svc-b\"], baselines: false)\n")
    bok, _, d = dry_run(dir, "pve/lxc-bare.rb")
    bok && compiled(d) == %w[svc-b gate-report] && !d["node"].key?("agent")
  end
  FleetTest.check("a value the node already has wins over the slice") do
    iok, _, d = dry_run(dir, "converge.rb", inventory_env(dir, "host-x"), { "late" => { "level" => "high" } })
    iok && d["node"]["late"]["level"] == "high" && content(d, "svc-a").include?("late=high")
  end
  FleetTest.check("converge.rb refuses to run without FLEET_INVENTORY or FLEET_MACHINE") do
    full = inventory_env(dir, "host-x")
    full.keys.all? do |k|
      rok, rlog, = dry_run(dir, "converge.rb", full.merge(k => nil))
      !rok && rlog.include?("converge.rb: set FLEET_INVENTORY")
    end
  end
  FleetTest.check("converge.rb refuses a planned machine") do
    pok, plog, = dry_run(dir, "converge.rb", inventory_env(dir, "host-p"))
    !pok && plog.include?("converge.rb: host-p is planned in the inventory")
  end
end

# A tree converge.rb can converge for real on any machine: the functions and
# gate-report cookbooks and every role are stubs without resources, and the tree
# is a git repository with one commit.
def record_tree
  tree do |dir|
    write(dir, "cookbooks/functions/default.rb", <<~'RUBY')
      module RecipeHelper
        def include_role(name)
          include_recipe File.expand_path("../../roles/#{name}/default.rb", File.dirname(__FILE__))
        end

        def include_cookbook(_name); end
      end
      MItamae::RecipeContext.send(:include, RecipeHelper)
    RUBY
    Dir.glob("#{dir}/roles/*/default.rb").each { |f| File.write(f, "# stub\n") }
    git = ["git", "-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"]
    [%w[init -q], %w[add -A], %w[commit -q -m one]].each { |a| system(*git, *a, exception: true) }
    FileUtils.mkdir_p("#{dir}/textfile")
    yield dir, Open3.capture2(*git, "rev-parse", "HEAD").first.strip
  end
end

# Converges host-x with the given explicit roles: [exit ok, log, applied.json, metrics].
def record(dir, roles, textfile: "textfile", flags: [])
  body = JSON.parse(File.read("#{dir}/inventory.json"))
  entries = body["machines"]["host-x"]["roles"]
  body["machines"] = { "host-x" => body["machines"]["host-x"].merge("roles" => entries.select { |e| roles.include?(e["role"]) }) }
  File.write("#{dir}/body.json", JSON.generate(body))
  File.write("#{dir}/attrs.json", JSON.generate("fleet_record" => { "dir" => "#{dir}/state", "textfile_dir" => "#{dir}/#{textfile}" }))
  log, st = Open3.capture2e({ "FLEET_INVENTORY" => "#{dir}/body.json", "FLEET_MACHINE" => "host-x" }, ENV["MITAMAE"], "local", *flags,
                            "-j", "#{dir}/attrs.json", "converge.rb", chdir: dir, stdin_data: "")
  applied = "#{dir}/state/applied.json"
  prom = "#{dir}/#{textfile}/fleet-applied.prom"
  [st.success?, log, File.exist?(applied) ? JSON.parse(File.read(applied)) : nil, File.exist?(prom) ? File.read(prom) : nil]
end
ALL = %w[svc-a svc-b late].freeze

record_tree do |dir, head|
  FleetTest.check("record: a dry run writes nothing") do
    ok, _, applied, prom = record(dir, ALL, flags: ["--dry-run"])
    ok && applied.nil? && prom.nil? && !File.exist?("#{dir}/state")
  end
  FleetTest.check("record: applied.json names the commit, the body's digest, the key, the roles in order and the slice's digest") do
    before = Time.now.to_i
    ok, log, applied, = record(dir, ALL)
    puts log.lines.last(5).map { |l| "     | #{l}" }.join unless ok
    body = File.read("#{dir}/body.json")
    tree_roles = Dir.glob("#{dir}/roles/*/role.json").map { |f| JSON.parse(File.read(f)) }
    slice = R.slice(inventory: JSON.parse(body), roles: tree_roles, machine: "host-x")
    time = applied.delete("time")
    ok && time.between?(before, Time.now.to_i) &&
      applied == { "sha" => head, "inventory" => Digest::SHA256.hexdigest(body), "machine" => "host-x",
                   "roles" => %w[svc-a svc-b agent late], "slice" => Digest::SHA256.hexdigest("#{R.canonical_json(slice)}\n"), "residue" => [] }
  end
  FleetTest.check("record: the metrics carry the same labels, with no residue series, readable and without a temp file") do
    _, _, applied, prom = record(dir, ALL)
    prom.include?("\nfleet_applied_info{sha=\"#{head}\",inventory=\"#{applied["inventory"]}\",machine=\"host-x\"} 1\n") &&
      !prom.include?("fleet_role_residue") && File.stat("#{dir}/textfile/fleet-applied.prom").mode & 0o777 == 0o644 &&
      Dir.glob("#{dir}/{state,textfile}/*.tmp").empty?
  end
  FleetTest.check("record: a role the slice lost is residue, and stays so on the next converge") do
    first, second = Array.new(2) { record(dir, %w[svc-a late]) }
    [first, second].all? { |ok, _, applied, prom| ok && applied["residue"] == ["svc-b"] && prom.include?("\nfleet_role_residue{role=\"svc-b\"} 1\n") }
  end
  FleetTest.check("record: a role the machine holds again is no residue") do
    ok, _, applied, prom = record(dir, ALL)
    ok && applied["residue"] == [] && !prom.include?("fleet_role_residue")
  end
  FleetTest.check("record: an unreadable applied.json is replaced, not fatal") do
    ["{", "[]"].all? do |text|
      File.write("#{dir}/state/applied.json", text)
      ok, _, applied, = record(dir, ALL)
      ok && applied["machine"] == "host-x" && applied["residue"] == []
    end
  end
  FleetTest.check("record: without a textfile directory applied.json is still written") do
    File.delete("#{dir}/state/applied.json")
    ok, _, applied, prom = record(dir, ALL, textfile: "absent")
    ok && applied["sha"] == head && prom.nil?
  end
  FleetTest.check("record: a converge that cannot name its commit fails and keeps the last record") do
    kept = File.read("#{dir}/state/applied.json")
    FileUtils.mv("#{dir}/.git", "#{dir}/no-git")
    ok, log, = record(dir, %w[svc-a late])
    !ok && log.include?("converge.rb: git -C") && File.read("#{dir}/state/applied.json") == kept
  end
end

# The role body of the tree under test, compiled for another key.
FleetTest.check("dev-workstation builds its resource names and notify targets from the machine key") do
  tree do |dir|
    FileUtils.cp_r("#{ROOT}/roles/dev-workstation", "#{dir}/roles/dev-workstation")
    write(dir, "cookbooks/lxc-dev-workstation/default.rb", "# stub\n")
    write(dir, "cookbooks/sshd-hardening/default.rb", "# stub\n")
    write(dir, "pve/lxc-host-x.rb", "include_recipe \"../cookbooks/functions/default\"\n" \
                                    "fleet_legacy_entry(machine: \"host-x\", roles: [\"dev-workstation\"], baselines: false)\n")
    ok, log, dump = dry_run(dir, "pve/lxc-host-x.rb")
    puts log.lines.last(5).map { |l| "     | #{l}" }.join unless ok
    next false unless ok
    own = dump["resources"].select { |r| r["recipe"].end_with?("roles/dev-workstation/default.rb") && r["type"] != "directory" }
    files = own.select { |r| r["type"] == "file" }.map { |r| File.basename(r["name"]) }
    ids = own.map { |r| "#{r["type"]}[#{r["name"]}]" }
    targets = own.flat_map { |r| (r["meta"]["notifies"] || []).map { |n| n[1] } }
    want = %w[tailnet-routes ipv6-defrtr-guard].flat_map { |u| %w[sh service timer].map { |x| "lxc-host-x-#{u}.#{x}" } }
    files == want && own.size == 14 && own.all? { |r| r["name"].include?("host-x") } && targets.size == 4 && (targets - ids).empty? &&
      own.select { |r| r["type"] == "execute" }.all? { |r| r["content"].scan(/lxc-.+?-(?=tailnet-routes|ipv6-defrtr-guard)/).uniq == ["lxc-host-x-"] }
  end
end

FleetTest.positive_controls(__FILE__, [
  ["move gate-report to the end", "lib/fleet/converge.rb", "GATE_REPORT_ORDER = 350", "GATE_REPORT_ORDER = 999"],
  ["append gate-report without sorting", "lib/fleet/converge.rb", "steps.sort.map", "steps.map"],
  ["include the roles before the node attributes are set",
   [["lib/fleet/converge.rb", "      context.node.reverse_merge!(attributes(slice[\"params\"]))\n", ""],
    ["lib/fleet/converge.rb", "context.include_role(name) : context.include_cookbook(name)\n      end\n",
     "context.include_role(name) : context.include_cookbook(name)\n      end\n      context.node.reverse_merge!(attributes(slice[\"params\"]))\n"]]],
  ["flatten node paths after the first level", "lib/fleet/converge.rb", "keys = path.split(\".\")", "keys = path.split(\".\", 2)"],
  ["accept an unknown fact", "lib/fleet/converge.rb", "unless unknown.empty?", "if false"],
  ["turn params for an unheld role into a role", "lib/fleet/converge.rb", "unless stray.empty?", "if false"],
  ["ignore baselines: false", "lib/fleet/converge.rb", "r.delete(\"baseline\") unless baselines", "nil"],
  ["keep the needs of a machine without a frame", "lib/fleet/converge.rb", "        r.delete(\"needs\")\n", ""],
  ["accept a shim without a required parameter", "lib/fleet/slice.rb", "next unless decl[pn][\"required\"] == true", "next"],
  ["drop the peers", "lib/fleet/converge.rb", "(given[\"peers\"] || {}).each", "{}.each"],
  ["keep a shim's symbol keys", "lib/fleet/converge.rb", "args = JSON.parse(JSON.generate({ \"roles\" => roles, \"params\" => params, \"facts\" => facts }))",
   "args = { \"roles\" => roles, \"params\" => params, \"facts\" => facts }"],
  ["fleet_legacy_entry drops the params", "cookbooks/functions/default.rb", "roles: roles, params: params, facts: facts", "roles: roles, facts: facts"],
  ["fleet_legacy_entry drops baselines", "cookbooks/functions/default.rb", "facts: facts, baselines: baselines", "facts: facts"],
  ["converge.rb without its environment check", "converge.rb", "if fleet_inventory.empty? || fleet_machine.empty?", "if false"],
  ["converge.rb checks only FLEET_INVENTORY", "converge.rb", "fleet_inventory.empty? || fleet_machine.empty?", "fleet_inventory.empty?"],
  ["converge.rb without its planned check", "converge.rb", "unless fleet_slice", "if false"],
  ["record: forget the residue of earlier converges", "converge.rb", "((previous[\"roles\"] || []) + (previous[\"residue\"] || []))", "(previous[\"roles\"] || [])"],
  ["record: keep a role held again as residue", "converge.rb", ".uniq - roles).sort", ".uniq).sort"],
  ["record: hash the role list instead of the slice", "converge.rb", "canonical_json(fleet_slice)", "canonical_json(roles)"],
  ["record: hash another file as the inventory", "converge.rb", "first_word.call(\"sha256sum\", fleet_inventory)", "first_word.call(\"sha256sum\", \"\#{dir}/slice.json\")"],
  ["record: ignore a failed command", "converge.rb", "unless status.success?", "if false"],
  ["record: require a readable applied.json", "converge.rb", "rescue StandardError => e", "rescue NoMemoryError => e"],
  ["record: take any JSON as the last record", "converge.rb", "previous = {} unless previous.is_a?(Hash)", "nil"],
  ["record: drop the chmod", "converge.rb", "File.chmod(0644, \"\#{path}.tmp\")", "File.chmod(0600, \"\#{path}.tmp\")"],
  ["record: require the textfile directory", "converge.rb", "if File.directory?(fleet_record[\"textfile_dir\"])", "if true"],
  ["record: converge the roles after the record", [["converge.rb", "::Fleet::Converge.apply(self, fleet_slice)\n", ""],
                                                   ["converge.rb", /\z/, "::Fleet::Converge.apply(self, fleet_slice)\n"]]],
  ["use a CRuby-only method in the engine", "lib/fleet/converge.rb", "steps.sort.map { |s| [s[2], s[1]] }", "steps.sort.map { |s| [s[2], s[1]].first([1, 1].sum) }"],
  ["dev-workstation: take the key from a literal", "roles/dev-workstation/default.rb", "key = node[:lxc_dev][:hostname]", "key = \"pro-dev\""],
  ["dev-workstation: spell a machine name in one resource name", "roles/dev-workstation/default.rb",
   "execute \"install \#{key} tailnet-routes script\" do", "execute \"install pro-dev tailnet-routes script\" do"],
  ["dev-workstation: spell a machine name in one notify target", "roles/dev-workstation/default.rb",
   "not_if \"diff -q \#{node[:setup][:root]}/lxc-\#{key}-tailnet-routes.timer /etc/systemd/system/lxc-\#{key}-tailnet-routes.timer 2>/dev/null\"\n  notifies :run, \"execute[reload + enable \#{key} ",
   "not_if \"diff -q \#{node[:setup][:root]}/lxc-\#{key}-tailnet-routes.timer /etc/systemd/system/lxc-\#{key}-tailnet-routes.timer 2>/dev/null\"\n  notifies :run, \"execute[reload + enable pro-dev "],
  ["dev-workstation: spell a machine name in one command", "roles/dev-workstation/default.rb",
   "\"sudo systemctl enable lxc-\#{key}-tailnet-routes.timer && \"", "\"sudo systemctl enable lxc-pro-dev-tailnet-routes.timer && \""],
])
FleetTest.finish
