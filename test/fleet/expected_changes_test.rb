# frozen_string_literal: true
#
# Role split phase 5, job role-equivalence: test/fleet/expected-content-changes.json
# (owner decisions 2026-12-10, S5 role-equivalence). `equivalence.sh compare
# <base.json> <head.json> <entry>` accepts a difference of check (a) resource
# copies, (d) content or (e) guards only as exactly a declared one. Synthetic
# dumps in the shape dump-node.rb writes; every negative case checks the reason
# the run gives, not only the exit status, so a run that fails for another
# reason (a missing ruby, a broken script) cannot pass for it. The cases run
# the real script. Mutants of the rules (expected_changes.rb, compare) at the
# end must each be caught by the case named in front of them.
#
#   ruby test/fleet/expected_changes_test.rb
require_relative "helper"
require "digest"

SCRIPT = "#{FleetTest::ROOT}/test/fleet/equivalence.sh"
RUNNER = "remote_file[/root/.setup_shin1ohno/auto-mitamae-target/mitamae-runner.sh]"
SD = "remote_file[/root/deploy/monitoring/alerts/fleet-sd.yml]"
V0 = "echo old runner\n"
V1 = "echo new runner\n"
V2 = "echo new runner, one byte more\n"
SD0 = "alert: old\n"
SD1 = "alert: new\n"

def hex(text) = Digest::SHA256.hexdigest(text)[0, 12]

def resource(path, content, extra = {})
  { "type" => "remote_file", "name" => path, "action" => ["create"], "recipe" => "cookbooks/x/default.rb", "meta" => {}, "content" => content }.merge(extra)
end

def runner(content) = resource("/root/.setup_shin1ohno/auto-mitamae-target/mitamae-runner.sh", content)
def sd(content) = resource("/root/deploy/monitoring/alerts/fleet-sd.yml", content)

# A resource with no content (a directory) and one with a guard (an execute).
def plain(type, name, meta = {}, action: ["create"]) = { "type" => type, "name" => name, "action" => action, "recipe" => "cookbooks/x/default.rb", "meta" => meta }
def dir(name = "/etc/fleet", meta = MODE) = plain("directory", name, meta)
def install(name, meta, cmd = "install -m 0755 a b") = plain("execute", name, meta, action: ["run"]).merge("content" => cmd)

def dump(*resources) = { "resources" => resources, "node" => { "profile" => { "ip" => "198.51.100.9" } }, "uid_map" => "0 0 65536", "gates" => [] }

MODE = { "mode" => "0755", "owner" => "root", "group" => "root" }.freeze
DIR = "directory[/etc/fleet]"
INST = "execute[install a]"
INST2 = "execute[install b]"
G0 = { "not_if" => "diff -q a b" }.freeze
G1 = { "not_if" => "diff -q a b && test -s c" }.freeze
G2 = { "not_if" => "diff -q a b && test -s d" }.freeze
LONG = "x" * 170 # a guard longer than the 160 bytes a (e) line prints
GL1 = { "not_if" => "#{LONG} one" }.freeze
GL2 = { "not_if" => "#{LONG} two" }.freeze
WHY = "auto-mitamae-target converges from the pinned inventory; owner decision 2026-12-10, S5 role-equivalence"

# (d): base and head are the texts whose digests are declared (nil: absent).
def decl(entry, resource, base, head, reason: WHY)
  { "entry" => entry, "kind" => "content", "resource" => resource, "base" => base && hex(base), "head" => head && hex(head), "reason" => reason }
end

# (a): base and head are copy counts.
def copies(entry, resource, action, base, head, reason: WHY)
  { "entry" => entry, "kind" => "resource", "resource" => resource, "action" => action, "base" => base, "head" => head, "reason" => reason }
end

# (e): base and head are the meta Hashes (nil: absent).
def guards(entry, resource, base, head, reason: WHY)
  { "entry" => entry, "kind" => "meta", "resource" => resource, "base" => base, "head" => head, "reason" => reason }
end

def doc(*decls) = { "comment" => "synthetic declarations of expected_changes_test.rb", "declarations" => decls }

# [exit status, output] of `equivalence.sh compare base head [entry]` with the
# declarations file `file` (a Hash, or the raw text of a file that is not JSON,
# or nil for no file at all).
def compare(base, head, file, entry: "pve/lxc-a.rb")
  Dir.mktmpdir("expected-changes") do |dir|
    File.write("#{dir}/base.json", JSON.generate(base))
    File.write("#{dir}/head.json", JSON.generate(head))
    expected = "#{dir}/expected.json"
    File.write(expected, file.is_a?(String) ? file : JSON.generate(file)) unless file.nil?
    args = [SCRIPT, "compare", "#{dir}/base.json", "#{dir}/head.json"]
    args << entry unless entry.nil?
    out, st = Open3.capture2e({ "FLEET_EQUIV_EXPECTED" => expected, "PATH" => "#{File.dirname(RbConfig.ruby)}:#{ENV["PATH"]}" }, "bash", *args)
    [st.exitstatus, out]
  end
end

def declarations(file, *entries)
  Dir.mktmpdir("expected-changes") do |dir|
    expected = "#{dir}/expected.json"
    File.write(expected, file.is_a?(String) ? file : JSON.generate(file))
    out, st = Open3.capture2e({ "FLEET_EQUIV_EXPECTED" => expected, "PATH" => "#{File.dirname(RbConfig.ruby)}:#{ENV["PATH"]}" }, "bash", SCRIPT, "declarations", *entries)
    [st.exitstatus, out]
  end
end

# The run failed (exit 1), printed each wanted fragment and none of the unwanted.
def fails_with(result, *wanted, absent: [])
  status, out = result
  ok = status == 1 && wanted.all? { |w| out.include?(w) } && absent.none? { |a| out.include?(a) } && !out.include?("EQUAL\n")
  puts out.lines.map { |l| "     | #{l}" }.join unless ok
  ok
end

# The run is EQUAL with a NOTE for each wanted fragment.
def passes_with(result, *notes)
  status, out = result
  ok = status.zero? && out.include?("EQUAL") && !out.include?("DIFF") && notes.all? { |n| out.include?("NOTE declared #{n}") }
  puts out.lines.map { |l| "     | #{l}" }.join unless ok
  ok
end

BASE = dump(runner(V0), sd(SD0))
GOOD = doc(decl("pve/lxc-a.rb", RUNNER, V0, V1))

# ---- control, kind content (d) -------------------------------------------------------------

FleetTest.check("control: equal dumps compare EQUAL without a declaration (the script runs here)") do
  status, out = compare(BASE, BASE, doc, entry: nil)
  puts out unless status.zero?
  status.zero? && out.include?("EQUAL")
end

FleetTest.check("without a declaration a changed content is a difference") do
  fails_with(compare(BASE, dump(runner(V1), sd(SD0)), doc), "DIFF (d) content #{RUNNER}: #{hex(V0)} 1 vs 0", "DIFF (d) content #{RUNNER}: #{hex(V1)} 0 vs 1", "DIFFERENT: 2")
end

FleetTest.check("declared pair passes") do
  passes_with(compare(BASE, dump(runner(V1), sd(SD0)), GOOD), "content change #{RUNNER} #{hex(V0)} -> #{hex(V1)}")
end

FleetTest.check("a changed head byte fails: the head digest is not the declared one") do
  fails_with(compare(BASE, dump(runner(V2), sd(SD0)), GOOD),
             "DIFF (declared) stale declaration for pve/lxc-a.rb: #{RUNNER} #{hex(V0)} -> #{hex(V1)}", "the declared head value is not what the dump holds",
             "DIFF (d) content #{RUNNER}: #{hex(V2)} 0 vs 1", "DIFF (d) content #{RUNNER}: #{hex(V0)} 1 vs 0",
             absent: ["NOTE"])
end

FleetTest.check("a changed base byte fails: the base digest is not the declared one") do
  fails_with(compare(dump(runner(V2), sd(SD0)), dump(runner(V1), sd(SD0)), GOOD),
             "DIFF (declared) stale declaration", "the declared base value is not what the dump holds", "DIFF (d) content #{RUNNER}: #{hex(V2)} 1 vs 0", absent: ["NOTE"])
end

FleetTest.check("an extra undeclared difference fails and only that one is reported") do
  fails_with(compare(BASE, dump(runner(V1), sd(SD1)), GOOD),
             "NOTE declared content change #{RUNNER}", "DIFF (d) content #{SD}: #{hex(SD0)} 1 vs 0", "DIFF (d) content #{SD}: #{hex(SD1)} 0 vs 1", "DIFFERENT: 2",
             absent: ["DIFF (d) content #{RUNNER}", "stale"])
end

FleetTest.check("a declaration beside a difference of a different kind (guards) still fails") do
  head = dump(runner(V1).merge("meta" => { "mode" => "0755" }), sd(SD0))
  fails_with(compare(BASE, head, GOOD), "NOTE declared content change #{RUNNER}", "DIFF (e) guards/notifications/permissions", absent: ["DIFF (d)"])
end

FleetTest.check("a stale declaration fails: the change already landed in the base") do
  landed = dump(runner(V1), sd(SD0))
  fails_with(compare(landed, landed, GOOD), "DIFF (declared) stale declaration for pve/lxc-a.rb: #{RUNNER} #{hex(V0)} -> #{hex(V1)}",
             "the resource has no content difference in this entry", "DIFFERENT: 1", absent: ["NOTE", "DIFF (d) content"])
end

FleetTest.check("a declaration for another entry applies to nothing and is not stale there") do
  fails_with(compare(BASE, dump(runner(V1), sd(SD0)), doc(decl("pve/lxc-b.rb", RUNNER, V0, V1))),
             "DIFF (d) content #{RUNNER}: #{hex(V0)} 1 vs 0", absent: ["stale", "NOTE"])
end

FleetTest.check("a declaration accepts one difference: a second copy of the changed resource is not covered") do
  head = dump(runner(V1), sd(SD0), runner(V1))
  fails_with(compare(BASE, head, GOOD), "DIFF (declared) stale declaration", "DIFF (d) content #{RUNNER}: #{hex(V1)} 0 vs 2")
end

# ---- one copy, one declaration ------------------------------------------------------------

V0B = "echo old runner, variant\n"
M0 = { "mode" => "0644" }.freeze
M1 = { "mode" => "0640" }.freeze
M2 = { "mode" => "0600" }.freeze

def runner_m(content, meta) = resource("/root/.setup_shin1ohno/auto-mitamae-target/mitamae-runner.sh", content, "meta" => meta)

FleetTest.check("two declarations over two distinct base copies pass: a copy is consumed once each") do
  two = dump(runner(V0), runner(V0B), sd(SD0))
  passes_with(compare(two, dump(runner(V1), runner(V2), sd(SD0)), doc(decl("pve/lxc-a.rb", RUNNER, V0, V1), decl("pve/lxc-a.rb", RUNNER, V0B, V2))),
              "content change #{RUNNER} #{hex(V0)} -> #{hex(V1)}", "content change #{RUNNER} #{hex(V0B)} -> #{hex(V2)}")
end

FleetTest.check("a base copy is consumed by one declaration only: a second declaration of the same base copy is stale") do
  # base one copy (V0, M0); head two copies (V1, M1) and (V2, M2); (a) 1 -> 2, (d) V0 -> V1 and V0 -> V2, (e) M0 -> M1 and M0 -> M2.
  d = doc(copies("pve/lxc-a.rb", RUNNER, "create", 1, 2), decl("pve/lxc-a.rb", RUNNER, V0, V1), decl("pve/lxc-a.rb", RUNNER, V0, V2),
          guards("pve/lxc-a.rb", RUNNER, M0, M1), guards("pve/lxc-a.rb", RUNNER, M0, M2))
  fails_with(compare(dump(runner_m(V0, M0), sd(SD0)), dump(runner_m(V1, M1), runner_m(V2, M2), sd(SD0)), d),
             "NOTE declared content change #{RUNNER} #{hex(V0)} -> #{hex(V1)}", "NOTE declared meta change #{RUNNER} #{JSON.generate(M0)} -> #{JSON.generate(M1)}",
             "DIFF (declared) stale declaration for pve/lxc-a.rb: #{RUNNER} #{hex(V0)} -> #{hex(V2)}: the declared base value is not what the dump holds",
             "DIFF (declared) stale declaration for pve/lxc-a.rb: #{RUNNER} #{JSON.generate(M0)} -> #{JSON.generate(M2)}: the declared base value is not what the dump holds",
             "DIFF (d) content #{RUNNER}: #{hex(V2)} 0 vs 1", "DIFFERENT: 4")
end

FleetTest.check("a head copy is consumed by one declaration only: a second declaration of the same head copy is stale") do
  d = doc(copies("pve/lxc-a.rb", RUNNER, "create", 2, 1), decl("pve/lxc-a.rb", RUNNER, V0, V1), decl("pve/lxc-a.rb", RUNNER, V0B, V1),
          guards("pve/lxc-a.rb", RUNNER, M0, M2), guards("pve/lxc-a.rb", RUNNER, M1, M2))
  fails_with(compare(dump(runner_m(V0, M0), runner_m(V0B, M1), sd(SD0)), dump(runner_m(V1, M2), sd(SD0)), d),
             "NOTE declared content change #{RUNNER} #{hex(V0)} -> #{hex(V1)}",
             "DIFF (declared) stale declaration for pve/lxc-a.rb: #{RUNNER} #{hex(V0B)} -> #{hex(V1)}: the declared head value is not what the dump holds",
             "DIFF (declared) stale declaration for pve/lxc-a.rb: #{RUNNER} #{JSON.generate(M1)} -> #{JSON.generate(M2)}: the declared head value is not what the dump holds",
             "DIFF (d) content #{RUNNER}: #{hex(V0B)} 1 vs 0", "DIFFERENT: 4")
end

FleetTest.check("a declared digest is a prefix of the real one: a 12-digit slice from inside it is stale") do
  slice = ->(text) { Digest::SHA256.hexdigest(text)[1, 12] }
  next false if slice.(V0) == hex(V0) || slice.(V1) == hex(V1) # the control needs a slice that is not the prefix
  head = dump(runner(V1), sd(SD0))
  on_head = fails_with(compare(BASE, head, doc(decl("pve/lxc-a.rb", RUNNER, V0, V1).merge("head" => slice.(V1)))),
                       "DIFF (declared) stale declaration for pve/lxc-a.rb: #{RUNNER} #{hex(V0)} -> #{slice.(V1)}: the declared head value is not what the dump holds",
                       "DIFF (d) content #{RUNNER}: #{hex(V1)} 0 vs 1", absent: ["NOTE"])
  on_head && fails_with(compare(BASE, head, doc(decl("pve/lxc-a.rb", RUNNER, V0, V1).merge("base" => slice.(V0)))),
                        "DIFF (declared) stale declaration for pve/lxc-a.rb: #{RUNNER} #{slice.(V0)} -> #{hex(V1)}: the declared base value is not what the dump holds",
                        "DIFF (d) content #{RUNNER}: #{hex(V0)} 1 vs 0", absent: ["NOTE"])
end

FleetTest.check("a stale content declaration names each differing copy as the (d) line does: 12 hex digits") do
  fails_with(compare(BASE, dump(runner(V2), sd(SD0)), GOOD), "this resource differs as #{hex(V0)} 1 vs 0; #{hex(V2)} 0 vs 1; fix or delete it")
end

# ---- kind content, one side only ----------------------------------------------------------

# The shape of a file that a role split deletes: content on the base, none on the head.
FILE_BASE = plain("file", "/usr/local/bin/tool", MODE).merge("content" => "tool v1\n")
FILE_GONE = plain("file", "/usr/local/bin/tool", {}, action: ["delete"])
FILE = "file[/usr/local/bin/tool]"

FleetTest.check("a one-sided content declaration (head none) passes beside its (a) and (e) declarations") do
  d = doc(copies("pve/lxc-a.rb", FILE, "create", 1, 0), copies("pve/lxc-a.rb", FILE, "delete", 0, 1), guards("pve/lxc-a.rb", FILE, MODE, {}),
          { "entry" => "pve/lxc-a.rb", "kind" => "content", "resource" => FILE, "base" => hex("tool v1\n"), "head" => nil, "reason" => WHY })
  passes_with(compare(dump(FILE_BASE), dump(FILE_GONE), d), "content change #{FILE} #{hex("tool v1\n")} -> absent", "resource change #{FILE} create: 1 -> 0 copies", "meta change #{FILE}")
end

FleetTest.check("a one-sided content declaration (base none) passes: a new remote_file") do
  head = dump(runner(V0), sd(SD0), resource("/root/new.yml", "new\n"))
  d = doc(copies("pve/lxc-a.rb", "remote_file[/root/new.yml]", "create", 0, 1), guards("pve/lxc-a.rb", "remote_file[/root/new.yml]", nil, {}),
          decl("pve/lxc-a.rb", "remote_file[/root/new.yml]", nil, "new\n"))
  passes_with(compare(BASE, head, d), "content change remote_file[/root/new.yml] absent -> #{hex("new\n")}")
end

FleetTest.check("a content declaration with a null base is stale when the base holds the resource with another digest") do
  head = dump(runner(V1), sd(SD0))
  fails_with(compare(BASE, head, doc(decl("pve/lxc-a.rb", RUNNER, nil, V1))), "DIFF (declared) stale declaration", "the declared base value is not what the dump holds",
             "DIFF (d) content #{RUNNER}: #{hex(V0)} 1 vs 0", absent: ["NOTE"])
end

FleetTest.check("a content declaration with a null head is stale when the head holds the resource with another digest") do
  head = dump(runner(V1), sd(SD0))
  fails_with(compare(BASE, head, doc(decl("pve/lxc-a.rb", RUNNER, V0, nil))), "DIFF (declared) stale declaration", "the declared head value is not what the dump holds",
             "DIFF (d) content #{RUNNER}: #{hex(V1)} 0 vs 1", absent: ["NOTE"])
end

# ---- kind resource (a) --------------------------------------------------------------------

A_BASE = dump(runner(V0), sd(SD0))
A_HEAD = dump(runner(V0), sd(SD0), dir) # one directory is new
A_COPY = copies("pve/lxc-a.rb", DIR, "create", 0, 1)
A_MODE = guards("pve/lxc-a.rb", DIR, nil, MODE)

FleetTest.check("without a declaration a new resource is a difference of (a) and (e)") do
  fails_with(compare(A_BASE, A_HEAD, doc), "DIFF (a) resource #{DIR} create: 0 vs 1", "DIFF (e) guards/notifications/permissions #{DIR}: #{JSON.generate(MODE)} 0 vs 1", "DIFFERENT: 2")
end

FleetTest.check("a declared resource count passes with its guards declared") do
  passes_with(compare(A_BASE, A_HEAD, doc(A_COPY, A_MODE)), "resource change #{DIR} create: 0 -> 1 copies", "meta change #{DIR} absent -> #{JSON.generate(MODE)}")
end

FleetTest.check("a declared resource count does not declare its guards") do
  fails_with(compare(A_BASE, A_HEAD, doc(A_COPY)), "NOTE declared resource change #{DIR}", "DIFF (e) guards/notifications/permissions #{DIR}", absent: ["DIFF (a)"])
end

FleetTest.check("a wrong head count fails: two copies where one is declared") do
  head = dump(runner(V0), sd(SD0), dir, dir)
  fails_with(compare(A_BASE, head, doc(A_COPY, A_MODE)), "DIFF (a) resource #{DIR} create: 0 vs 2", "DIFF (declared) stale declaration for pve/lxc-a.rb: #{DIR} create: 0 -> 1 copies",
             "the copies are 0 on the base and 2 on the head, not 0 and 1", absent: ["NOTE declared resource"])
end

FleetTest.check("a wrong base count fails: the base holds two copies") do
  fails_with(compare(dump(runner(V0), sd(SD0), dir, dir), dump(runner(V0), sd(SD0), dir), doc(A_COPY)),
             "DIFF (a) resource #{DIR} create: 2 vs 1", "the copies are 2 on the base and 1 on the head, not 0 and 1", absent: ["NOTE declared resource"])
end

FleetTest.check("a declared resource count does not hide the same resource under another action") do
  head = dump(runner(V0), sd(SD0), dir, plain("directory", "/etc/fleet", { "mode" => "0700" }, action: ["delete"]))
  fails_with(compare(A_BASE, head, doc(A_COPY, A_MODE)), "NOTE declared resource change #{DIR} create", "DIFF (a) resource #{DIR} delete: 0 vs 1", absent: ["stale"])
end

FleetTest.check("a stale resource declaration fails: the resource landed in the base") do
  landed = dump(runner(V0), sd(SD0), dir)
  fails_with(compare(landed, landed, doc(A_COPY)), "DIFF (declared) stale declaration for pve/lxc-a.rb: #{DIR} create: 0 -> 1 copies", "the copies are 1 on the base and 1 on the head", absent: ["NOTE"])
end

FleetTest.check("a resource declaration of a count that never occurs is stale") do
  fails_with(compare(A_BASE, A_BASE, doc(A_COPY)), "DIFF (declared) stale declaration for pve/lxc-a.rb: #{DIR} create: 0 -> 1 copies", "no such action on either side", absent: ["NOTE"])
end

FleetTest.check("a declared (a) difference does not hide a changed order of the other resources") do
  head = dump(sd(SD0), runner(V0), dir)
  fails_with(compare(A_BASE, head, doc(A_COPY, A_MODE)), "NOTE declared resource change #{DIR}", "DIFF (b) order differs at position 0", absent: ["(a)"])
end

FleetTest.check("the position of a declared resource is not compared") do
  passes_with(compare(A_BASE, dump(dir, runner(V0), sd(SD0)), doc(A_COPY, A_MODE)), "resource change #{DIR}")
end

# order-exceptions.json lets "execute[install bootstrap deps]" move across the directories functions declares.
FleetTest.check("a declared resource ahead of an order exception is not counted as a crossing") do
  boot = plain("execute", "install bootstrap deps", {}, action: ["run"]).merge("content" => "apt-get install x")
  fails = compare(dump(boot, sd(SD0)), dump(dir, boot, sd(SD0)), doc(A_COPY, A_MODE))
  passes_with(fails, "resource change #{DIR}")
end

FleetTest.check("a resource declared absent on the head passes beside its guards") do
  d = doc(copies("pve/lxc-a.rb", DIR, "create", 1, 0), guards("pve/lxc-a.rb", DIR, MODE, nil))
  passes_with(compare(A_HEAD, A_BASE, d), "resource change #{DIR} create: 1 -> 0 copies", "meta change #{DIR} #{JSON.generate(MODE)} -> absent")
end

# ---- (b) the crossing an order exception allows -------------------------------------------

BOOT = "execute[install bootstrap deps]"
FUNCTIONS = "cookbooks/functions/default.rb"
ONLY = "(only directory resources of #{FUNCTIONS} are allowed)"

def boot = plain("execute", "install bootstrap deps", {}, action: ["run"]).merge("content" => "apt-get install x")
def fdir(name = "/etc/fleet") = dir(name).merge("recipe" => FUNCTIONS)

FleetTest.check("an order exception may cross the directories functions declares, in either direction") do
  passes_with(compare(dump(boot, fdir, sd(SD0)), dump(fdir, boot, sd(SD0)), doc)) && passes_with(compare(dump(fdir, boot, sd(SD0)), dump(boot, fdir, sd(SD0)), doc))
end

FleetTest.check("an order exception may not cross a resource of another type, in either direction") do
  fails_with(compare(dump(boot, runner(V0), sd(SD0)), dump(runner(V0), boot, sd(SD0)), doc), "DIFF (b) #{BOOT} run moved across #{RUNNER} create #{ONLY}", "DIFFERENT: 1") &&
    fails_with(compare(dump(runner(V0), boot, sd(SD0)), dump(boot, runner(V0), sd(SD0)), doc), "DIFF (b) #{BOOT} run moved across #{RUNNER} create #{ONLY}", "DIFFERENT: 1")
end

FleetTest.check("an order exception may not cross a directory of another recipe, in either direction") do
  fails_with(compare(dump(boot, dir, sd(SD0)), dump(dir, boot, sd(SD0)), doc), "DIFF (b) #{BOOT} run moved across #{DIR} create #{ONLY}", "DIFFERENT: 1") &&
    fails_with(compare(dump(dir, boot, sd(SD0)), dump(boot, dir, sd(SD0)), doc), "DIFF (b) #{BOOT} run moved across #{DIR} create #{ONLY}", "DIFFERENT: 1")
end

FleetTest.check("an order exception may not cross a resource of the functions recipe that is not a directory") do
  held = resource("/root/held.yml", "held\n", "recipe" => FUNCTIONS)
  fails_with(compare(dump(boot, held, sd(SD0)), dump(held, boot, sd(SD0)), doc), "DIFF (b) #{BOOT} run moved across remote_file[/root/held.yml] create #{ONLY}", "DIFFERENT: 1")
end

FleetTest.check("a crossing is reported only when no (a) difference is: the count difference comes first") do
  fails_with(compare(dump(boot, runner(V0), sd(SD0)), dump(runner(V0), boot, sd(SD0), dir), doc), "DIFF (a) resource #{DIR} create: 0 vs 1", absent: ["moved across"])
end

FleetTest.check("a declared one-sided order exception is not compared across: the side that lacks it has nothing to cross") do
  d = ->(base, head, content_base, content_head) { doc(copies("pve/lxc-a.rb", BOOT, "run", base, head), guards("pve/lxc-a.rb", BOOT, base.zero? ? nil : {}, head.zero? ? nil : {}), decl("pve/lxc-a.rb", BOOT, content_base, content_head)) }
  with = dump(runner(V0), boot, sd(SD0))
  without = dump(runner(V0), sd(SD0))
  passes_with(compare(without, with, d.(0, 1, nil, "apt-get install x")), "resource change #{BOOT} run: 0 -> 1 copies") &&
    passes_with(compare(with, without, d.(1, 0, "apt-get install x", nil)), "resource change #{BOOT} run: 1 -> 0 copies")
end

# ---- kind meta (e) ------------------------------------------------------------------------

E_BASE = dump(install("install a", G0), install("install b", G0), sd(SD0))
E_HEAD = dump(install("install a", G1), install("install b", G0), sd(SD0))
E_GOOD = doc(guards("pve/lxc-a.rb", INST, G0, G1))

FleetTest.check("without a declaration a changed guard is a difference") do
  fails_with(compare(E_BASE, E_HEAD, doc), "DIFF (e) guards/notifications/permissions #{INST}: #{JSON.generate(G0)} 1 vs 0", "DIFF (e) guards/notifications/permissions #{INST}: #{JSON.generate(G1)} 0 vs 1", "DIFFERENT: 2")
end

FleetTest.check("a declared guard change passes") do
  passes_with(compare(E_BASE, E_HEAD, E_GOOD), "meta change #{INST} #{JSON.generate(G0)} -> #{JSON.generate(G1)}")
end

FleetTest.check("a changed head guard fails: a different guard string is not masked") do
  fails_with(compare(E_BASE, dump(install("install a", G2), install("install b", G0), sd(SD0)), E_GOOD),
             "DIFF (declared) stale declaration for pve/lxc-a.rb: #{INST}", "the declared head value is not what the dump holds",
             "DIFF (e) guards/notifications/permissions #{INST}: #{JSON.generate(G2)} 0 vs 1", "DIFF (e) guards/notifications/permissions #{INST}: #{JSON.generate(G0)} 1 vs 0", absent: ["NOTE"])
end

FleetTest.check("a changed base guard fails") do
  fails_with(compare(dump(install("install a", G2), install("install b", G0), sd(SD0)), E_HEAD, E_GOOD),
             "DIFF (declared) stale declaration", "the declared base value is not what the dump holds", "DIFF (e) guards/notifications/permissions #{INST}: #{JSON.generate(G2)} 1 vs 0", absent: ["NOTE"])
end

FleetTest.check("a declared guard change does not hide the guard of another resource") do
  head = dump(install("install a", G1), install("install b", G1), sd(SD0))
  fails_with(compare(E_BASE, head, E_GOOD), "NOTE declared meta change #{INST} ", "DIFF (e) guards/notifications/permissions #{INST2}: #{JSON.generate(G0)} 1 vs 0",
             "DIFF (e) guards/notifications/permissions #{INST2}: #{JSON.generate(G1)} 0 vs 1", "DIFFERENT: 2", absent: ["stale"])
end

FleetTest.check("a declared guard change does not hide a changed content of the same resource") do
  head = dump(install("install a", G1, "install -m 0644 a b"), install("install b", G0), sd(SD0))
  fails_with(compare(E_BASE, head, E_GOOD), "NOTE declared meta change #{INST} ", "DIFF (d) content #{INST}", absent: ["DIFF (e)"])
end

FleetTest.check("a guard declared with its keys in another order fails: byte for byte") do
  swapped = { "owner" => "root", "mode" => "0755", "group" => "root" }
  fails_with(compare(dump(dir), dump(dir("/etc/fleet", swapped)), doc(guards("pve/lxc-a.rb", DIR, MODE, swapped).merge("head" => MODE.to_a.reverse.to_h))),
             "DIFF (declared) stale declaration", "DIFF (e) guards/notifications/permissions #{DIR}", absent: ["NOTE"])
end

FleetTest.check("a guard longer than the 160 printed bytes is compared in full") do
  decl_gl1 = doc(guards("pve/lxc-a.rb", INST, G0, GL1))
  ok = passes_with(compare(dump(install("install a", G0)), dump(install("install a", GL1)), decl_gl1), "meta change #{INST}")
  ok && fails_with(compare(dump(install("install a", G0)), dump(install("install a", GL2)), decl_gl1), "DIFF (declared) stale declaration", absent: ["NOTE"])
end

FleetTest.check("a stale guard declaration names each differing copy as the (e) line does: the first 160 bytes of a long guard") do
  out = compare(dump(install("install a", G0)), dump(install("install a", GL1)), doc(guards("pve/lxc-a.rb", INST, G0, GL2)))
  fails_with(out, "this resource differs as #{JSON.generate(G0)} 1 vs 0; #{JSON.generate(GL1)[0, 160]} 0 vs 1; fix or delete it", absent: ["#{JSON.generate(GL1)[0, 161]} 0 vs 1"])
end

FleetTest.check("a wrong guard count fails: two copies of the resource carry the new guard") do
  head = dump(install("install a", G1), install("install a", G1), install("install b", G0), sd(SD0))
  fails_with(compare(E_BASE, head, E_GOOD), "DIFF (e) guards/notifications/permissions #{INST}: #{JSON.generate(G1)} 0 vs 2", "DIFF (declared) stale declaration", absent: ["NOTE"])
end

FleetTest.check("a null base guard fails when the base holds the resource") do
  fails_with(compare(E_BASE, E_HEAD, doc(guards("pve/lxc-a.rb", INST, nil, G1))), "DIFF (declared) stale declaration", "the declared base value is not what the dump holds",
             "DIFF (e) guards/notifications/permissions #{INST}: #{JSON.generate(G1)} 0 vs 1", absent: ["NOTE"])
end

FleetTest.check("a null head guard fails when the head holds the resource") do
  fails_with(compare(E_BASE, E_HEAD, doc(guards("pve/lxc-a.rb", INST, G0, nil))), "DIFF (declared) stale declaration", "the declared head value is not what the dump holds", absent: ["NOTE"])
end

FleetTest.check("a stale guard declaration fails: the change already landed in the base") do
  fails_with(compare(E_HEAD, E_HEAD, E_GOOD), "DIFF (declared) stale declaration for pve/lxc-a.rb: #{INST}", "the resource has no meta difference in this entry", absent: ["NOTE"])
end

FleetTest.check("a guard declaration for another entry applies to nothing") do
  fails_with(compare(E_BASE, E_HEAD, doc(guards("pve/lxc-b.rb", INST, G0, G1))), "DIFF (e) guards/notifications/permissions #{INST}", absent: ["stale", "NOTE"])
end

# ---- entry * and head against head --------------------------------------------------------

FleetTest.check("* applies to every entry, and is stale in an entry that has no such change") do
  star = doc(decl("*", RUNNER, V0, V1))
  head = dump(runner(V1), sd(SD0))
  ok_a = compare(BASE, head, star, entry: "pve/lxc-a.rb")
  ok_b = compare(BASE, head, star, entry: "pve/lxc-b.rb")
  landed = dump(runner(V1))
  ok_a.first.zero? && ok_b.first.zero? && fails_with(compare(landed, landed, star, entry: "pve/lxc-c.rb"), "stale declaration for pve/lxc-c.rb")
end

FleetTest.check("* of the resource and guard kinds is stale in an entry that shows no such change") do
  star = doc(copies("*", DIR, "create", 0, 1), guards("*", DIR, nil, MODE))
  ok = compare(A_BASE, A_HEAD, star, entry: "pve/lxc-a.rb").first.zero?
  ok && fails_with(compare(A_BASE, A_BASE, star, entry: "pve/lxc-c.rb"), "stale declaration for pve/lxc-c.rb: #{DIR} create", "stale declaration for pve/lxc-c.rb: #{DIR} absent")
end

FleetTest.check("without an entry (head against head, a negative control) no declaration is applied") do
  fails_with(compare(BASE, dump(runner(V1), sd(SD0)), GOOD, entry: nil), "DIFF (d) content #{RUNNER}", absent: ["NOTE", "stale"])
end

FleetTest.check("without an entry no resource declaration is applied") do
  fails_with(compare(A_BASE, A_HEAD, doc(A_COPY, A_MODE), entry: nil), "DIFF (a) resource #{DIR} create: 0 vs 1", "DIFF (e) guards/notifications/permissions #{DIR}", absent: ["NOTE", "stale"])
end

FleetTest.check("without an entry no guard declaration is applied") do
  fails_with(compare(E_BASE, E_HEAD, E_GOOD, entry: nil), "DIFF (e) guards/notifications/permissions #{INST}: #{JSON.generate(G1)} 0 vs 1", absent: ["NOTE", "stale"])
end

# ---- the file -----------------------------------------------------------------------------

def bad(**over) = JSON.generate(doc(decl("*", RUNNER, V0, V1).merge(over.transform_keys(&:to_s))))

MALFORMED = {
  "text that is not JSON" => ["{\"comment\": \"c\", \"declarations\": [", "not JSON"],
  "a missing file" => [nil, "does not exist"],
  "an array at the top" => ["[]", "the top level is not an object"],
  "an unknown top-level key" => [JSON.generate(doc.merge("extra" => 1)), "unknown top-level key \"extra\""],
  "no comment" => [JSON.generate("declarations" => []), "\"comment\" is not a non-empty string"],
  "declarations that is not an array" => [JSON.generate("comment" => "c", "declarations" => {}), "\"declarations\" is not an array"],
  "a declaration without a reason" => [JSON.generate(doc(decl("*", RUNNER, V0, V1).tap { |d| d.delete("reason") })), "declarations[0] has keys"],
  "a declaration without a kind" => [JSON.generate(doc(decl("*", RUNNER, V0, V1).tap { |d| d.delete("kind") })), "kind nil is not one of"],
  "an unknown kind" => [bad(kind: "order"), "kind \"order\" is not one of content, meta, resource"],
  "a declaration with an extra key" => [JSON.generate(doc(decl("*", RUNNER, V0, V1).merge("note" => "x"))), "declarations[0] has keys"],
  "an action on a content declaration" => [JSON.generate(doc(decl("*", RUNNER, V0, V1).merge("action" => "create"))), "declarations[0] has keys"],
  "a resource declaration without an action" => [JSON.generate(doc(copies("*", DIR, "create", 0, 1).tap { |d| d.delete("action") })), "declarations[0] has keys"],
  "a digest that is not 12 hex digits" => [bad(head: hex(V1)[0, 8]), "is not 12 lowercase hex digits or null"],
  "an upper-case digest" => [bad(head: hex(V1).upcase), "is not 12 lowercase hex digits or null"],
  "the same digest on both sides" => [bad(head: hex(V0)), "base and head are the same"],
  "a content declaration with both sides null" => [bad(base: nil, head: nil), "base and head are both null"],
  "a reason without the owner-decision pointer" => [bad(reason: "needed"), "does not point at an owner decision"],
  "a reason on several lines" => [bad(reason: "a\nowner decision 2026-12-10"), "single-line"],
  "an entry that is neither * nor a pve recipe" => [bad(entry: "lxc-a"), "is neither * nor pve/<name>.rb"],
  "a resource that is not type[name]" => [bad(resource: "mitamae-runner.sh"), "is not type[name]"],
  "the same declaration twice" => [JSON.generate(doc(decl("*", RUNNER, V0, V1), decl("*", RUNNER, V0, V1))), "declared twice"],
  "a copy count that is not an integer" => [JSON.generate(doc(copies("*", DIR, "create", "0", 1))), "is not a copy count"],
  "a negative copy count" => [JSON.generate(doc(copies("*", DIR, "create", -1, 1))), "is not a copy count"],
  "a null copy count" => [JSON.generate(doc(copies("*", DIR, "create", nil, 1))), "is not a copy count"],
  "the same copy count on both sides" => [JSON.generate(doc(copies("*", DIR, "create", 1, 1))), "base and head are the same"],
  "an action that is not an action list" => [JSON.generate(doc(copies("*", DIR, "create now", 0, 1))), "is not an action list"],
  "a guard that is not an object" => [JSON.generate(doc(guards("*", DIR, "mode 0755", MODE))), "is not a JSON object or null"],
  "a guard declared absent on both sides" => [JSON.generate(doc(guards("*", DIR, nil, nil))), "base and head are both null"],
  "the same guard on both sides" => [JSON.generate(doc(guards("*", DIR, MODE, MODE))), "base and head are the same"],
  "a declaration that is a string" => [JSON.generate(doc("x")), "declarations[0] is not an object"],
  "a declaration that is null" => [JSON.generate(doc(nil)), "declarations[0] is not an object"],
  "a declaration that is an array" => [JSON.generate(doc([])), "declarations[0] is not an object"],
  "a content base that is an integer" => [bad(base: 1), "declarations[0].base 1 is not 12 lowercase hex digits or null"],
  "a content head that is true" => [bad(head: true), "declarations[0].head true is not 12 lowercase hex digits or null"],
  "a content base that is an array" => [bad(base: [hex(V0)]), "is not 12 lowercase hex digits or null"],
}.freeze

MALFORMED.each do |name, (text, why)|
  FleetTest.check("malformed: #{name} fails the run") do
    # Even a run with no difference at all must refuse the file.
    fails_with(compare(BASE, BASE, text), "DIFF (declared) expected-content-changes.json is malformed: ", why, "DIFFERENT: 1")
  end
end

FleetTest.check("declarations: well formed, every named entry compared, passes") do
  status, out = declarations(doc(decl("*", RUNNER, V0, V1), decl("pve/lxc-a.rb", SD, SD0, SD1), copies("pve/lxc-b.rb", DIR, "create", 0, 1), guards("pve/lxc-b.rb", DIR, nil, MODE)), "pve/lxc-a.rb", "pve/lxc-b.rb")
  puts out unless status.zero?
  status.zero? && out.include?("OK (4 declaration(s))")
end

FleetTest.check("declarations: an empty list is well formed (no pull request declares anything)") do
  status, out = declarations(doc, "pve/lxc-a.rb")
  puts out unless status.zero?
  status.zero? && out.include?("OK (0 declaration(s))") && !out.include?("DIFF")
end

FleetTest.check("declarations: an entry that was not compared is stale") do
  fails_with(declarations(doc(decl("pve/lxc-z.rb", SD, SD0, SD1)), "pve/lxc-a.rb"), "DIFF stale declaration: pve/lxc-z.rb #{SD} names an entry this run did not compare", "FAIL", absent: ["OK ("])
end

FleetTest.check("declarations: a content digest that is not a string is malformed, not a crash") do
  [{ "base" => 1 }, { "head" => true }, { "base" => [hex(V0)] }].all? do |over|
    fails_with(declarations(doc(decl("*", RUNNER, V0, V1).merge(over)), "pve/lxc-a.rb"),
               "DIFF expected-content-changes.json is malformed: declarations[0].#{over.keys.first} #{over.values.first.inspect} is not 12 lowercase hex digits or null", absent: ["NoMethodError", "OK ("])
  end
end

FleetTest.check("declarations: a malformed file fails") do
  fails_with(declarations("not json", "pve/lxc-a.rb"), "DIFF expected-content-changes.json is malformed: not JSON")
end

FleetTest.check("the repository's own declarations file is well formed") do
  own = "#{FleetTest::ROOT}/test/fleet/expected-content-changes.json"
  named = JSON.parse(File.read(own))["declarations"].map { |d| d["entry"] }.uniq
  out, status = Open3.capture2e(RbConfig.ruby, "#{FleetTest::ROOT}/test/fleet/expected_changes.rb", "check", own, "pve/lxc-es-0.rb", *named.reject { |e| e == "*" })
  puts out unless status.success?
  status.success?
end

# ---- mutants: each must be caught by the case named in front of it ------------------------

RULES = "test/fleet/expected_changes.rb"
APPLY = "test/fleet/equivalence.sh"
FleetTest.positive_controls(__FILE__, [
  # kind content (d)
  ["declared pair passes", "accept nothing", RULES, "keys.each { |k| accepted[d[\"kind\"]][k] = true }", "nil"],
  ["a declaration accepts one difference", "accept a head digest held more than once", RULES, "n.(ra, k) - n.(rb, k) == delta", "n.(ra, k) != n.(rb, k)"],
  ["an extra undeclared difference", "accept every content difference once one is declared", APPLY, "|| accepted[\"content\"][k] }", "|| !accepted[\"content\"].empty? }"],
  ["a changed head byte fails", "match the base digest only", RULES, "kh = pick.(rb, d[\"head\"], -1)", "kh = :absent"],
  ["a changed base byte fails", "match the head digest only", RULES, "kb = pick.(ra, d[\"base\"], 1)", "kb = :absent"],
  ["a content declaration with a null base is stale", "take a null side for a match whatever the side holds", RULES, "next(side.empty? ? :absent : nil) if want.nil?", "next(:absent) if want.nil?"],
  ["a stale declaration fails: the change already", "report no stale declaration", RULES, "stale << \"stale declaration for", "notes << \"stale declaration for"],
  ["a stale declaration fails: the change already", "do not report the stale declarations", APPLY, "stale.each { |m| diffs << \"(declared) \#{m}\" }", "nil"],
  # one copy, one declaration
  ["a base copy is consumed by one declaration only", "let a copy be consumed by any number of declarations", RULES, "same.(k, want) && !taken[k] &&", "same.(k, want) &&"],
  ["a head copy is consumed by one declaration only", "let a copy be consumed by any number of declarations", RULES, "same.(k, want) && !taken[k] &&", "same.(k, want) &&"],
  ["two declarations over two distinct base copies pass", "let one declaration per kind consume a copy", RULES, "same.(k, want) && !taken[k] &&", "same.(k, want) && taken.empty? &&"],
  ["a declared digest is a prefix of the real one", "find a declared digest anywhere in the real one", RULES, "k[1].start_with?(want)", "k[1].include?(want)"],
  ["a stale content declaration names each differing copy", "print the whole digest of a differing copy", RULES, "k[1][0, d[\"kind\"] == \"content\" ? 12 : 160]", "k[1][0, 160]"],
  ["a stale content declaration names each differing copy", "print the first differing copy only", RULES, "seen = changed.map {", "seen = changed.first(1).map {"],
  ["a stale guard declaration names each differing copy", "print 12 bytes of a guard", RULES, "k[1][0, d[\"kind\"] == \"content\" ? 12 : 160]", "k[1][0, 12]"],
  ["a stale guard declaration names each differing copy", "print the whole guard", RULES, "k[1][0, d[\"kind\"] == \"content\" ? 12 : 160]", "k[1]"],
  # (b) the crossing an order exception allows
  ["an order exception may cross the directories", "allow a crossing of every resource but the named type", APPLY, "t == cross[\"type\"] && rec == cross[\"recipe\"]", "t != cross[\"type\"] && rec == cross[\"recipe\"]"],
  ["an order exception may cross the directories", "report the resources the crossing may cross", APPLY, "bad = moved.reject {", "bad = moved.select {"],
  ["an order exception may cross the directories", "name no crossing as allowed", APPLY, "cross = e[\"may_cross\"] || {}", "cross = {}"],
  ["an order exception may not cross a directory of another recipe", "allow a crossing of the named type or the named recipe", APPLY, "t == cross[\"type\"] && rec == cross[\"recipe\"]", "t == cross[\"type\"] || rec == cross[\"recipe\"]"],
  ["an order exception may not cross a resource of the functions recipe", "allow a crossing of the named type or the named recipe", APPLY, "t == cross[\"type\"] && rec == cross[\"recipe\"]", "t == cross[\"type\"] || rec == cross[\"recipe\"]"],
  ["an order exception may not cross a resource of another type", "see only what the base has before the resource", APPLY, "moved = (pa - pb) + (pb - pa)", "moved = pa - pb"],
  ["an order exception may not cross a resource of another type", "see only what the head has before the resource", APPLY, "moved = (pa - pb) + (pb - pa)", "moved = pb - pa"],
  ["a crossing is reported only when no (a) difference is", "check the crossing beside other differences", APPLY, "if diffs.empty?\n  exc.each", "if true\n  exc.each"],
  ["a declared one-sided order exception", "skip the resource only when both sides lack it", APPLY, "next if pa.nil? || pb.nil?", "next if pa.nil? && pb.nil?"],
  ["a declared one-sided order exception", "skip the resource only when the base lacks it", APPLY, "next if pa.nil? || pb.nil?", "next if pa.nil?"],
  ["a declared one-sided order exception", "skip the resource only when the head lacks it", APPLY, "next if pa.nil? || pb.nil?", "next if pb.nil?"],
  # kind resource (a)
  ["a wrong head count fails", "ignore the head count", RULES, "if na == d[\"base\"] && nb == d[\"head\"]", "if na == d[\"base\"]"],
  ["a wrong base count fails", "ignore the base count", RULES, "if na == d[\"base\"] && nb == d[\"head\"]", "if nb == d[\"head\"]"],
  ["a declared resource count does not hide the same resource under another action", "accept every resource difference once one is declared", APPLY,
   "|| accepted[\"resource\"][k]\nend", "|| !accepted[\"resource\"].empty?\nend"],
  ["a declared (a) difference does not hide a changed order", "skip the order check when a resource is declared", APPLY, "if diffs.empty? && oa != ob", "if diffs.empty? && oa != ob && declared.empty?"],
  ["the position of a declared resource is not compared", "compare the order with the declared resources in it", APPLY, "oa, ob = ia - skip - declared, ib - skip - declared", "oa, ob = ia - skip, ib - skip"],
  ["a declared resource ahead of an order exception", "count a declared resource as a crossing", APPLY, ".reject { |x| declared.include?(x[0]) } : nil", " : nil"],
  # kind meta (e)
  ["a declared guard change passes", "never accept a guard", RULES, "k[1] == JSON.generate(want)", "false"],
  ["a changed head guard fails", "accept a guard that starts as the declared one", RULES, "k[1] == JSON.generate(want)", "k[1].start_with?(JSON.generate(want)[0, 30])"],
  ["a guard longer than the 160 printed bytes", "compare only the printed 160 bytes", RULES, "k[1] == JSON.generate(want)", "k[1][0, 160] == JSON.generate(want)[0, 160]"],
  ["a guard declared with its keys in another order", "compare guards as parsed objects", RULES, "k[1] == JSON.generate(want)", "JSON.parse(k[1]) == want"],
  ["a declared guard change does not hide the guard of another resource", "accept every guard difference once one is declared", APPLY, "|| accepted[\"meta\"][k] }", "|| !accepted[\"meta\"].empty? }"],
  ["a wrong guard count fails", "accept any count of the declared guard", RULES, "n.(ra, k) - n.(rb, k) == delta", "(n.(ra, k) - n.(rb, k)) * delta >= 1"],
  ["a null head guard fails", "take an absent side for a match whatever the side holds", RULES, "next(side.empty? ? :absent : nil) if want.nil?", "next(:absent) if want.nil?"],
  # entry and head against head
  ["a declaration for another entry", "apply every declaration to every entry", RULES, "decl[\"entry\"] == \"*\" || decl[\"entry\"] == entry", "true"],
  ["* of the resource and guard kinds is stale", "never report a stale * declaration", RULES, "stale << \"stale declaration for", "notes << \"stale declaration for"],
  ["without an entry (head against head", "apply the declarations without an entry", APPLY, "unless entry.empty?\n  require ARGV[5]", "if true\n  entry = \"pve/lxc-a.rb\"\n  require ARGV[5]"],
  ["without an entry no resource declaration", "apply the declarations without an entry", APPLY, "unless entry.empty?\n  require ARGV[5]", "if true\n  entry = \"pve/lxc-a.rb\"\n  require ARGV[5]"],
  ["without an entry no guard declaration", "apply the declarations without an entry", APPLY, "unless entry.empty?\n  require ARGV[5]", "if true\n  entry = \"pve/lxc-a.rb\"\n  require ARGV[5]"],
  # the file
  ["malformed: text that is not JSON", "swallow the parse error", RULES, "raise Malformed, \"not JSON: ", "return [] if true; raise Malformed, \"not JSON: "],
  ["malformed: a missing file", "take a missing file for no declarations", RULES, "raise Malformed, \"\#{path} does not exist\" unless File.file?(path)", "return [] unless File.file?(path)"],
  ["malformed: a digest that is not 12", "accept any digest", RULES, "unless v.nil? || (v.is_a?(String) && v.match?(DIGEST)) }", "unless true }"],
  ["malformed: a content base that is an integer", "match a digest without checking it is a string", RULES, "(v.is_a?(String) && v.match?(DIGEST))", "v =~ DIGEST"],
  ["malformed: a content head that is true", "match a digest without checking it is a string", RULES, "(v.is_a?(String) && v.match?(DIGEST))", "v =~ DIGEST"],
  ["declarations: a content digest that is not a string", "match a digest without checking it is a string", RULES, "(v.is_a?(String) && v.match?(DIGEST))", "v =~ DIGEST"],
  ["malformed: a declaration that is", "accept a declaration that is not an object", RULES, "unless d.is_a?(Hash)", "if false"],
  ["malformed: a reason without", "do not require the pointer", RULES, "unless d[\"reason\"] =~ POINTER", "if false"],
  ["malformed: the same declaration twice", "accept a duplicate", RULES, ".join(\" \")}\" if dup", ".join(\" \")}\" if false"],
  ["malformed: a declaration with an extra key", "ignore extra keys", RULES, "unless d.keys.sort == KEYS[kind].sort", "unless (KEYS[kind] - d.keys).empty?"],
  ["malformed: an unknown kind", "take any kind for content", RULES, "unless KEYS.key?(kind)", "if false"],
  ["malformed: a negative copy count", "accept a negative count", RULES, "v.is_a?(Integer) && v >= 0", "v.is_a?(Integer)"],
  ["malformed: the same guard on both sides", "accept equal sides", RULES, "if JSON.generate(base) == JSON.generate(head)", "if false"],
  ["declarations: an entry that was not compared", "ignore the compared entries", RULES, "entries.include?(d[\"entry\"])", "true"],
], focus: true)
FleetTest.finish
