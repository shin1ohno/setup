# frozen_string_literal: true
#
# Role split phase 4, job role-equivalence, for a converted entry (a pve/*.rb
# shim that calls fleet_legacy_entry): the mutations of plan section 5.4 that
# T4-7, T4-8 and T4-13 name. equivalence.sh `entry` has compared base and head
# before and left its dumps in <outdir>; here each mutation is made in a copy of
# the head tree and must be reported, by the check and with the difference it is
# meant for. equivalence.sh `control` does this for an unconverted entry, whose
# literals a shim no longer has.
#
#   ruby test/fleet/shim_controls.rb <head-tree> <entry> <outdir>
#
# This file only calls equivalence.sh (run, compare, gates), so the comparison
# a shim must pass does not depend on it. FLEET_EQUIV_HARNESS names another
# program with the same three subcommands, for a run without docker.
require_relative "helper"

HARNESS = ENV["FLEET_EQUIV_HARNESS"] || "#{__dir__}/equivalence.sh"
tree, ENTRY, OUT = ARGV
abort "usage: shim_controls.rb <head-tree> <entry> <outdir>" unless OUT
HEAD = File.expand_path(tree)
ARGS = FleetTest.shim_args("#{HEAD}/#{ENTRY}")
COPY = "#{Dir.mktmpdir("shim-controls", OUT)}/tree"
LXC_CORE = "roles/lxc-core/default.rb"
BASELINES = ARGS[:baselines] != false

def harness(*args)
  out, status = Open3.capture2e(HARNESS, *args)
  puts out.lines.first(12).map { |l| "     | #{l[0, 200]}" }
  [status.success?, out]
end

def dump(label)
  JSON.parse(File.read("#{OUT}/#{label}.json"))
end

# Edits files of the copy ({path => new text}), dry-runs the entry there and
# restores them. Returns whether the run completed.
def mutated(label, edits, *opts)
  edits.each { |rel, text| File.write("#{COPY}/#{rel}", text) }
  harness("run", COPY, ENTRY, OUT, label, *opts)[0]
ensure
  edits.each_key { |rel| FileUtils.cp("#{HEAD}/#{rel}", "#{COPY}/#{rel}") }
end

# The mutation must compile, and compare must report a difference of this class.
def reported(label, kind, edits)
  return false unless mutated(label, edits)
  equal, out = harness("compare", "#{OUT}/head.json", "#{OUT}/#{label}.json")
  !equal && out.lines.any? { |l| l.start_with?("DIFF #{kind}") }
end

def edit(rel, from, to)
  text = File.read("#{HEAD}/#{rel}")
  raise "#{rel}: no #{from.inspect}" unless text.match?(from)
  { rel => text.sub(from) { to.respond_to?(:call) ? to.call(Regexp.last_match) : to } }
end

# One elastic-agent tag changed: in the shim's literal, or as a parameter the
# shim does not pass yet. A machine without baselines has no such parameter, so
# the node attribute is set beside the call.
def one_tag
  return edit(ENTRY, /tags: \[\s*"/, ->(m) { "#{m[0]}control-" }) if File.read("#{HEAD}/#{ENTRY}").match?(/tags: \[\s*"/)
  return edit(ENTRY, /^fleet_legacy_entry\(/, "node.reverse_merge!(elastic_agent: { tags: [\"control\"] })\nfleet_legacy_entry(") unless BASELINES
  tag = "\"elastic-agent\" => { tags: [\"control\"] },"
  return edit(ENTRY, /^(\s*)params: \{/, ->(m) { "#{m[0]} #{tag}" }) if ARGS[:params]
  edit(ENTRY, /^fleet_legacy_entry\(/, "fleet_legacy_entry(params: { #{tag} }, ")
end

# One byte of the first heredoc of the entry or of a role body it names; a
# machine whose bodies have none gets a byte appended to its first remote_file
# source.
def one_byte
  [ENTRY, *ARGS[:roles].map { |r| "roles/#{r}/default.rb" }].each do |rel|
    lines = File.read("#{HEAD}/#{rel}").lines
    i = lines.index { |l| l =~ /<<[~-]?['"]?[A-Z_]+['"]?\s*$/ && l !~ /\A\s*#/ }
    next unless i
    lines[i + 1] = lines[i + 1].sub(/(\S)/) { "#{Regexp.last_match(1)}#" }
    puts "     heredoc line #{rel}:#{i + 2}"
    return { rel => lines.join }
  end
  source = dump("head")["resources"].find { |r| r["type"] == "remote_file" && r["source_path"].to_s.start_with?("/src/") }
  raise "no heredoc and no remote_file source" unless source
  rel = source["source_path"].delete_prefix("/src/")
  puts "     remote_file source #{rel}"
  { rel => "#{File.read("#{HEAD}/#{rel}")}\n" }
end

# The last role, with the parameters the shim passes it: those would be refused
# without the role.
def one_role_less
  role = ARGS[:roles].last
  name = Regexp.escape(role)
  edits = edit(ENTRY, /(?:, )?"#{name}"(?=[^\[\]]*\])/, "")
  return edits.tap { puts "     without #{role}" } unless (ARGS[:params] || {}).key?(role)
  puts "     without #{role} and its parameters"
  params = /"#{name}" => \{[^{}]*\},?/
  raise "#{ENTRY}: cannot find the parameters of #{role}" unless edits[ENTRY].match?(params)
  { ENTRY => edits[ENTRY].sub(params, "") }
end

# Every apt_upgrades value the machine's roles set, as [node path, edits that
# change this value alone]: in the shim when it passes the value, else in the
# role default. A parameter with neither sets nothing.
def apt_upgrades_changes
  kind = (ARGS[:facts] || {})[:kind] || "lxc"
  roles = Dir.glob("#{HEAD}/roles/*/role.json").sort.map { |f| JSON.parse(File.read(f)) }
  held = roles.select { |r| ARGS[:roles].include?(r["name"]) || (BASELINES && ((r["baseline"] || {})["kind"] || []).include?(kind)) }
  held.flat_map do |r|
    r["params"].select { |_, pd| pd["node"].start_with?("apt_upgrades.") }.filter_map do |name, pd|
      passed = ((ARGS[:params] || {})[r["name"]] || {})[name.to_sym]
      next if passed.nil? && !pd.key?("default")
      next [pd["node"], edit(ENTRY, /\b#{name}: #{Regexp.escape(passed.inspect)}/, "#{name}: #{other_value(pd, passed).inspect}")] unless passed.nil?
      value = other_value(pd, pd["default"])
      params = r["params"].merge(name => pd.merge("default" => value))
      # The cookbook refuses auto without its package, which such a role leaves out.
      params = params.transform_values { |q| q["node"] == "apt_upgrades.unattended_upgrades" ? q.merge("default" => true) : q } if value == "auto"
      [pd["node"], { "roles/#{r["name"]}/role.json" => "#{JSON.pretty_generate(r.merge("params" => params))}\n" }]
    end
  end
end

# [mount point, edits that change the last digit of its disk's UUID] for the last
# of the data_mounts the shim passes.
def one_disk(mounts)
  uuid = mounts.last[:uuid]
  [mounts.last[:path], edit(ENTRY, /#{Regexp.escape(uuid)}/, uuid.sub(/.\z/) { |c| c == "0" ? "1" : "0" })]
end

# Another value the cookbook accepts, so that compare has to report it.
def other_value(param, value)
  case value
  when true, false then !value
  when Array then value + ["control"]
  else param["node"] == "apt_upgrades.mode" ? (%w[auto observe] - [value]).first : "#{value}0"
  end
end

# gate-report to the other end: last, or first where it is last already.
def gate_report_moved
  names = dump("head")["resources"].map { |r| r["recipe"].to_s }
  last = names.reject { |r| r.end_with?("test/fleet/dump-node.rb") }.last
  edit("lib/fleet/converge.rb", /GATE_REPORT_ORDER = 350$/, "GATE_REPORT_ORDER = #{last.end_with?("cookbooks/gate-report/default.rb") ? 0 : 999}")
end

# T4-8: lxc-base installs jq.
def jq?(label)
  dump(label)["resources"].any? { |r| r["type"] == "package" && r["name"] == "jq" && r["recipe"].end_with?(LXC_CORE) }
end

FileUtils.mkdir_p(COPY)
Open3.pipeline(["tar", "-C", HEAD, "--exclude=./.git", "-cf", "-", "."], ["tar", "-x", "-C", COPY]).all?(&:success?) || abort("FAIL: cannot copy #{HEAD}")

puts "== #{ENTRY} (#{ARGS[:machine]})"
FleetTest.check("T4-7 one tag changed is a node difference") { reported("shim-tag", "(c) node elastic_agent.tags", one_tag) }
apt_upgrades_changes.each do |path, edits|
  FleetTest.check("T4-7 #{path} changed is a node difference") { reported("shim-apt", "(c) node #{path}:", edits) }
end
# The node attribute would differ also if cookbooks/pve-host had compiled
# nothing (no /etc/pve in the container), so the fstab line has to differ.
mounts = ((ARGS[:params] || {})["pve-hypervisor"] || {})[:data_mounts]
if mounts
  path, edits = one_disk(mounts)
  FleetTest.check("T4-7 another disk in data_mounts changes the fstab line of #{path}") do
    reported("shim-disk", "(d) content execute[add #{path} to /etc/fstab]", edits)
  end
end
FleetTest.check("T4-7 one byte of moved content changed is a content difference") { reported("shim-byte", "(d)", one_byte) }
FleetTest.check("T4-7 a role dropped from the shim is a resource difference") { reported("shim-role", "(a)", one_role_less) }
FleetTest.check("T4-7 gate-report moved is an undeclared order difference") { reported("shim-order", "(b)", gate_report_moved) }
FleetTest.check("T4-7 a run whose stub aws is gone fails the gate check") do
  ok, out = harness("gates", "#{OUT}/head-no-aws.json", "with-aws")
  !ok && out.include?("tool_missing")
end
FleetTest.check("T4-13 a run that still has an aws fails the first-converge gate check") do
  ok, out = harness("gates", "#{OUT}/head.json", "no-aws")
  !ok && out.include?("\"ok\"")
end
FleetTest.check("T4-13 a role body that needs aws at compile time fails the run without aws") do
  rel = "roles/#{ARGS[:roles].first}/default.rb"
  text = "raise \"control: this role needs aws\" unless system(\"command -v aws >/dev/null\")\n#{File.read("#{HEAD}/#{rel}")}"
  !mutated("shim-needs-aws", { rel => text }, "--no-aws") && File.read("#{OUT}/shim-needs-aws.log").include?("control: this role needs aws")
end
if BASELINES
  FleetTest.check("T4-8 lxc-base installs package[jq]") { jq?("head") }
  FleetTest.check("T4-8 lxc-base without package[jq] is noticed") do
    mutated("shim-no-jq", edit(LXC_CORE, /^  package "jq"\n/, "")) && !jq?("shim-no-jq")
  end
end
FleetTest.finish
