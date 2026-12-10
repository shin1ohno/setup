# frozen_string_literal: true
#
# Role split phase 5, job role-equivalence: test/fleet/expected-content-changes.json
# (owner decision 2026-12-10, S5 role-equivalence). `equivalence.sh compare
# <base.json> <head.json> <entry>` accepts a content change only as exactly a
# declared (entry, resource, base digest, head digest) pair. Synthetic dumps
# in the shape dump-node.rb writes; every negative case checks the reason the
# run gives, not only the exit status, so a run that fails for another reason
# (a missing ruby, a broken script) cannot pass for it. The cases run the real
# script. Mutants of the rules (expected_changes.rb) at the end must each be
# caught by the case named in front of them.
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

def dump(*resources) = { "resources" => resources, "node" => { "profile" => { "ip" => "198.51.100.9" } }, "uid_map" => "0 0 65536", "gates" => [] }

def decl(entry, resource, base, head, reason: "auto-mitamae-target converges from the pinned inventory; owner decision 2026-12-10, S5 role-equivalence")
  { "entry" => entry, "resource" => resource, "base" => hex(base), "head" => hex(head), "reason" => reason }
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

BASE = dump(runner(V0), sd(SD0))
GOOD = doc(decl("pve/lxc-a.rb", RUNNER, V0, V1))

FleetTest.check("control: equal dumps compare EQUAL without a declaration (the script runs here)") do
  status, out = compare(BASE, BASE, doc, entry: nil)
  puts out unless status.zero?
  status.zero? && out.include?("EQUAL")
end

FleetTest.check("without a declaration a changed content is a difference") do
  fails_with(compare(BASE, dump(runner(V1), sd(SD0)), doc), "DIFF (d) content #{RUNNER}: #{hex(V0)} 1 vs 0", "DIFF (d) content #{RUNNER}: #{hex(V1)} 0 vs 1", "DIFFERENT: 2")
end

FleetTest.check("declared pair passes") do
  status, out = compare(BASE, dump(runner(V1), sd(SD0)), GOOD)
  puts out unless status.zero?
  status.zero? && out.include?("NOTE declared content change #{RUNNER}: #{hex(V0)} -> #{hex(V1)}") && out.include?("EQUAL") && !out.include?("DIFF")
end

FleetTest.check("a changed head byte fails: the head digest is not the declared one") do
  fails_with(compare(BASE, dump(runner(V2), sd(SD0)), GOOD),
             "DIFF (d) stale declaration for pve/lxc-a.rb: #{RUNNER} #{hex(V0)} -> #{hex(V1)}", "the bytes changed since the declaration",
             "DIFF (d) content #{RUNNER}: #{hex(V2)} 0 vs 1", "DIFF (d) content #{RUNNER}: #{hex(V0)} 1 vs 0",
             absent: ["NOTE"])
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
  fails_with(compare(landed, landed, GOOD), "DIFF (d) stale declaration for pve/lxc-a.rb: #{RUNNER} #{hex(V0)} -> #{hex(V1)}",
             "the resource has no content difference in this entry", "DIFFERENT: 1", absent: ["NOTE", "DIFF (d) content"])
end

FleetTest.check("a stale declaration fails: the base digest is not the base's") do
  fails_with(compare(dump(runner(V2), sd(SD0)), dump(runner(V1), sd(SD0)), GOOD), "DIFF (d) stale declaration", "DIFF (d) content #{RUNNER}: #{hex(V2)} 1 vs 0", absent: ["NOTE"])
end

FleetTest.check("a declaration for another entry applies to nothing and is not stale there") do
  fails_with(compare(BASE, dump(runner(V1), sd(SD0)), doc(decl("pve/lxc-b.rb", RUNNER, V0, V1))),
             "DIFF (d) content #{RUNNER}: #{hex(V0)} 1 vs 0", absent: ["stale", "NOTE"])
end

FleetTest.check("* applies to every entry, and is stale in an entry that has no such change") do
  star = doc(decl("*", RUNNER, V0, V1))
  head = dump(runner(V1), sd(SD0))
  ok_a = compare(BASE, head, star, entry: "pve/lxc-a.rb")
  ok_b = compare(BASE, head, star, entry: "pve/lxc-b.rb")
  landed = dump(runner(V1))
  ok_a.first.zero? && ok_b.first.zero? && fails_with(compare(landed, landed, star, entry: "pve/lxc-c.rb"), "stale declaration for pve/lxc-c.rb")
end

FleetTest.check("without an entry (head against head, a negative control) no declaration is applied") do
  fails_with(compare(BASE, dump(runner(V1), sd(SD0)), GOOD, entry: nil), "DIFF (d) content #{RUNNER}", absent: ["NOTE", "stale"])
end

FleetTest.check("a declaration accepts one difference: a second copy of the changed resource is not covered") do
  head = dump(runner(V1), sd(SD0), runner(V1))
  fails_with(compare(BASE, head, GOOD), "DIFF (d) stale declaration", "DIFF (d) content #{RUNNER}: #{hex(V1)} 0 vs 2")
end

MALFORMED = {
  "text that is not JSON" => ["{\"comment\": \"c\", \"declarations\": [", "not JSON"],
  "a missing file" => [nil, "does not exist"],
  "an array at the top" => ["[]", "the top level is not an object"],
  "an unknown top-level key" => [JSON.generate(doc.merge("extra" => 1)), "unknown top-level key \"extra\""],
  "no comment" => [JSON.generate("declarations" => []), "\"comment\" is not a non-empty string"],
  "declarations that is not an array" => [JSON.generate("comment" => "c", "declarations" => {}), "\"declarations\" is not an array"],
  "a declaration without a reason" => [JSON.generate(doc(decl("*", RUNNER, V0, V1).tap { |d| d.delete("reason") })), "declarations[0] has keys"],
  "a declaration with an extra key" => [JSON.generate(doc(decl("*", RUNNER, V0, V1).merge("note" => "x"))), "declarations[0] has keys"],
  "a digest that is not 12 hex digits" => [JSON.generate(doc(decl("*", RUNNER, V0, V1).merge("head" => hex(V1)[0, 8]))), "is not 12 lowercase hex digits"],
  "an upper-case digest" => [JSON.generate(doc(decl("*", RUNNER, V0, V1).merge("head" => hex(V1).upcase))), "is not 12 lowercase hex digits"],
  "the same digest on both sides" => [JSON.generate(doc(decl("*", RUNNER, V0, V1).merge("head" => hex(V0)))), "base and head digests are the same"],
  "a reason without the owner-decision pointer" => [JSON.generate(doc(decl("*", RUNNER, V0, V1, reason: "needed"))), "does not point at an owner decision"],
  "a reason on several lines" => [JSON.generate(doc(decl("*", RUNNER, V0, V1, reason: "a\nowner decision 2026-12-10"))), "single-line"],
  "an entry that is neither * nor a pve recipe" => [JSON.generate(doc(decl("lxc-a", RUNNER, V0, V1))), "is neither * nor pve/<name>.rb"],
  "a resource that is not type[name]" => [JSON.generate(doc(decl("*", "mitamae-runner.sh", V0, V1))), "is not type[name]"],
  "the same declaration twice" => [JSON.generate(doc(decl("*", RUNNER, V0, V1), decl("*", RUNNER, V0, V1))), "declared twice"],
}.freeze

MALFORMED.each do |name, (text, why)|
  FleetTest.check("malformed: #{name} fails the run") do
    file = text
    # Even a run with no difference at all must refuse the file.
    fails_with(compare(BASE, BASE, file), "DIFF (d) expected-content-changes.json is malformed: ", why, "DIFFERENT: 1")
  end
end

FleetTest.check("declarations: well formed, every named entry compared, passes") do
  status, out = declarations(doc(decl("*", RUNNER, V0, V1), decl("pve/lxc-a.rb", SD, SD0, SD1)), "pve/lxc-a.rb", "pve/lxc-b.rb")
  puts out unless status.zero?
  status.zero? && out.include?("OK (2 declaration(s))")
end

FleetTest.check("declarations: an empty list is well formed (no pull request declares anything)") do
  status, out = declarations(doc, "pve/lxc-a.rb")
  puts out unless status.zero?
  status.zero? && out.include?("OK (0 declaration(s))") && !out.include?("DIFF")
end

FleetTest.check("declarations: an entry that was not compared is stale") do
  fails_with(declarations(doc(decl("pve/lxc-z.rb", SD, SD0, SD1)), "pve/lxc-a.rb"), "DIFF stale declaration: pve/lxc-z.rb #{SD} names an entry this run did not compare", "FAIL", absent: ["OK ("])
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

RULES = "test/fleet/expected_changes.rb"
APPLY = "test/fleet/equivalence.sh"
FleetTest.positive_controls(__FILE__, [
  ["declared pair passes", "accept nothing", RULES, "accepted[kb] = accepted[kh] = true", "nil"],
  ["a declaration accepts one difference", "accept a head digest held more than once", RULES, " && count.(db, k) - count.(da, k) == 1 }", " }"],
  ["an extra undeclared difference", "accept every difference of a declared resource", APPLY, "unless da[k] == db[k] || accepted[k] }", "unless da[k] == db[k] || accepted.empty? }"],
  ["a changed head byte fails", "match the base digest only", RULES, "kh = mine.find { |k| k[1].start_with?(d[\"head\"]) && ", "kh = mine.find { |k| "],
  ["a stale declaration fails: the change already", "report no stale declaration", RULES, "stale << \"stale declaration for", "seen << \"stale declaration for"],
  ["a stale declaration fails: the change already", "do not apply the declarations", APPLY, "stale.each { |m| diffs << \"(d) \#{m}\" }", "nil"],
  ["malformed: text that is not JSON", "swallow the parse error", RULES, "raise Malformed, \"not JSON: ", "return [] if true; raise Malformed, \"not JSON: "],
  ["malformed: a missing file", "take a missing file for no declarations", RULES, "raise Malformed, \"\#{path} does not exist\" unless File.file?(path)", "return [] unless File.file?(path)"],
  ["malformed: a digest that is not 12", "accept any digest", RULES, "d[k] =~ DIGEST }", "d[k] }"],
  ["malformed: a reason without", "do not require the pointer", RULES, "unless d[\"reason\"] =~ POINTER", "if false"],
  ["malformed: the same declaration twice", "accept a duplicate", RULES, "raise Malformed, \"declared twice: \#{dup.join(\" \")}\" if dup", "nil"],
  ["malformed: a declaration with an extra key", "ignore extra keys", RULES, "unless d.keys.sort == KEYS.sort", "unless (KEYS - d.keys).empty?"],
  ["a declaration for another entry", "apply every declaration to every entry", RULES, "decl[\"entry\"] == \"*\" || decl[\"entry\"] == entry", "true"],
  ["without an entry", "apply the declarations without an entry", APPLY, "unless entry.empty?\n  require ARGV[5]", "if true\n  entry = \"pve/lxc-a.rb\"\n  require ARGV[5]"],
  ["declarations: an entry that was not compared", "ignore the compared entries", RULES, "entries.include?(d[\"entry\"])", "true"],
], focus: true)
FleetTest.finish
