# frozen_string_literal: true
#
# Role split phase 5, job role-equivalence: the declared differences of
# test/fleet/expected-content-changes.json (owner decisions 2026-12-10, S5
# role-equivalence). equivalence.sh compare has no allowance for a deliberate
# change: every difference of check (a), (d) or (e) fails the job. A pull
# request that makes such a change on purpose declares it here, and compare
# then accepts EXACTLY the declared difference and nothing else. Three kinds,
# one per check, each naming the entry it applies to, the resource (type[name]
# of the dump), the values before (base) and after (head), and a reason:
#
#   "resource" (a)  the multiset of `type[name] action`: action, and the
#                   number of copies on the base and on the head (integers).
#   "content"  (d)  the 12-hex digest prefix of the content of the resource
#                   on the base and on the head; null when the resource has
#                   no content on that side (it exists on one side only, or
#                   the action carries no content).
#   "meta"     (e)  the guards, notifications and permissions of the
#                   resource as a JSON object, byte for byte as dump-node.rb
#                   wrote them (key order included); null when the resource
#                   is absent on that side.
#
# A declaration is accepted only when both sides match it exactly. Rules:
#
#   * a difference that no declaration names stays a difference. Declared
#     values are keys, not wildcards: another digest, another guard string,
#     another count of the same resource is another difference and fails;
#   * a content or meta declaration consumes exactly one copy on each side
#     (base count - 1, head count + 1); a resource declaration needs the
#     counts to be exactly the declared two. A null side needs the resource
#     to have no entry of that check on that side at all;
#   * limit of (d) and (e): they declare only the swap of ONE distinct copy
#     for ONE distinct copy (the count of a (type, name, content or guard)
#     changes by exactly 1 on each side, and a copy is consumed by one
#     declaration only). Two or more identical copies changing at once, or
#     one copy replaced by several, cannot be declared in (d) or (e) although
#     (a) counts them. This fails closed (the difference stays reported); a
#     pull request that needs it extends this mechanism;
#   * a declaration that is not matched (the bytes changed after it was
#     written, the change landed in the base, it was never needed) is stale
#     and fails, so a declaration neither hides drift nor outlives its pull
#     request: the first run after the change landed fails until it is deleted;
#   * "*" as entry applies to every compared entry, and is stale in every
#     entry that does not show the difference (it never exempts an entry);
#   * a file that is not exactly the documented shape fails the run (unknown
#     key, duplicate, missing reason, a reason without "owner decision
#     YYYY-MM-DD", a digest that is not 12 hex digits, equal base and head);
#   * a declared (a) difference is also taken out of the order check (b): the
#     declared resource's own position is not compared, the order of every
#     other resource still is;
#   * differences of the node attributes (c) and of the order of other
#     resources (b) cannot be declared; head against head ignores the file.
#
# Values are copied from a failing run: (a) and (d) lines print them as they
# are, (e) lines print the first 160 bytes (the full value is
# `jq -c '.resources[] | select(.type == "T" and .name == "N") | .meta'`).
# compare tallies a 10-digit number that starts with 1 (a Unix time) as
# <epoch>, so when a (e) value holds one inside a string, copy the value as the
# DIFF or NOTE line prints it, not the jq output (a bare number of that shape
# cannot be declared).
#
#   ruby test/fleet/expected_changes.rb check <file> <entry>...
#       the file is well formed, and every declaration naming one entry names
#       one of the entries this run compared (a declaration for an entry that
#       was not compared would never be found stale). Exit 1 otherwise.
require "json"

module ExpectedChanges
  class Malformed < StandardError; end

  COMMON = %w[entry kind resource base head reason].freeze
  KEYS = { "content" => COMMON, "meta" => COMMON, "resource" => (COMMON + ["action"]).freeze }.freeze
  DIGEST = /\A[0-9a-f]{12}\z/.freeze
  ENTRY = %r{\A(\*|pve/[A-Za-z0-9_.-]+\.rb)\z}.freeze
  POINTER = /owner decision \d{4}-\d{2}-\d{2}/.freeze

  # The declarations of the file, each a Hash with the keys of its kind.
  # Raises Malformed.
  def self.load(path)
    raise Malformed, "#{path} does not exist" unless File.file?(path)
    doc = begin
      JSON.parse(File.read(path))
    rescue JSON::ParserError => e
      raise Malformed, "not JSON: #{e.message.lines.first.to_s.strip}"
    end
    raise Malformed, "the top level is not an object" unless doc.is_a?(Hash)
    extra = doc.keys - %w[comment declarations]
    raise Malformed, "unknown top-level key #{extra.first.inspect}" unless extra.empty?
    raise Malformed, "\"comment\" is not a non-empty string" unless doc["comment"].is_a?(String) && !doc["comment"].strip.empty?
    list = doc["declarations"]
    raise Malformed, "\"declarations\" is not an array" unless list.is_a?(Array)
    list.each_with_index { |d, i| validate(d, i) }
    ids = list.map { |d| d.values_at(*KEYS[d["kind"]].reject { |k| k == "reason" }) }
    dup = ids.find { |k| ids.count(k) > 1 }
    raise Malformed, "declared twice: #{dup.map(&:inspect).join(" ")}" if dup
    list
  end

  def self.validate(d, i)
    at = "declarations[#{i}]"
    raise Malformed, "#{at} is not an object" unless d.is_a?(Hash)
    kind = d["kind"]
    raise Malformed, "#{at}.kind #{kind.inspect} is not one of #{KEYS.keys.join(", ")}" unless KEYS.key?(kind)
    raise Malformed, "#{at} has keys #{d.keys.sort.inspect}, want #{KEYS[kind].sort.inspect}" unless d.keys.sort == KEYS[kind].sort
    (%w[entry kind resource reason] + (kind == "resource" ? ["action"] : [])).each do |k|
      raise Malformed, "#{at}.#{k} is not a non-empty single-line string" unless d[k].is_a?(String) && !d[k].strip.empty? && !d[k].include?("\n")
    end
    raise Malformed, "#{at}.entry #{d["entry"].inspect} is neither * nor pve/<name>.rb" unless d["entry"] =~ ENTRY
    raise Malformed, "#{at}.resource #{d["resource"].inspect} is not type[name]" unless d["resource"] =~ /\A[a-z_]+\[.+\]\z/
    raise Malformed, "#{at}.reason does not point at an owner decision (\"owner decision YYYY-MM-DD\")" unless d["reason"] =~ POINTER
    base, head = d["base"], d["head"]
    case kind
    when "content"
      [["base", base], ["head", head]].each { |k, v| raise Malformed, "#{at}.#{k} #{v.inspect} is not 12 lowercase hex digits or null" unless v.nil? || (v.is_a?(String) && v.match?(DIGEST)) }
    when "resource"
      raise Malformed, "#{at}.action #{d["action"].inspect} is not an action list like create or create,delete" unless d["action"] =~ /\A[a-z_]+(,[a-z_]+)*\z/
      [["base", base], ["head", head]].each { |k, v| raise Malformed, "#{at}.#{k} #{v.inspect} is not a copy count (an integer, 0 or more)" unless v.is_a?(Integer) && v >= 0 }
    when "meta"
      [["base", base], ["head", head]].each { |k, v| raise Malformed, "#{at}.#{k} is not a JSON object or null" unless v.nil? || v.is_a?(Hash) }
    end
    raise Malformed, "#{at}: base and head are both null" if base.nil? && head.nil?
    raise Malformed, "#{at}: base and head are the same" if JSON.generate(base) == JSON.generate(head)
  end

  def self.applies?(decl, entry)
    decl["entry"] == "*" || decl["entry"] == entry
  end

  def self.show(v)
    v.nil? ? "absent" : (v.is_a?(Hash) ? JSON.generate(v) : v.to_s)
  end

  # What the declaration says, for notes and stale lines.
  def self.describe(d)
    case d["kind"]
    when "resource" then "#{d["resource"]} #{d["action"]}: #{d["base"]} -> #{d["head"]} copies"
    else "#{d["resource"]} #{show(d["base"])} -> #{show(d["head"])}"
    end
  end

  # t[kind] = [base, head]: the tallies compare computes. "resource": {"type[name] action" => copies};
  # "content" and "meta": {[type[name], sha256 hex or guard JSON] => copies}.
  # Returns [accepted, notes, stale]: accepted[kind] is the set of tally keys
  # the declarations cover, one note per accepted declaration, one line per stale one.
  def self.apply(decls, entry, t)
    accepted = { "resource" => {}, "content" => {}, "meta" => {} }
    notes = []
    stale = []
    decls.select { |d| applies?(d, entry) }.each do |d|
      keys, why = d["kind"] == "resource" ? match_count(d, *t["resource"]) : match_pair(d, *t[d["kind"]], accepted[d["kind"]])
      if keys
        keys.each { |k| accepted[d["kind"]][k] = true }
        notes << "declared #{d["kind"]} change #{describe(d)} (#{d["reason"]})"
      else
        stale << "stale declaration for #{entry}: #{describe(d)}: #{why}; fix or delete it in test/fleet/expected-content-changes.json"
      end
    end
    [accepted, notes, stale]
  end

  # (a): exactly the declared number of copies on each side.
  def self.match_count(d, ca, cb)
    key = "#{d["resource"]} #{d["action"]}"
    na, nb = ca[key] || 0, cb[key] || 0
    return [[key], nil] if na == d["base"] && nb == d["head"]
    [nil, na == nb && na.zero? ? "the resource has no such action on either side (the change already landed in the base, or this declaration was never needed)" \
          : "the copies are #{na} on the base and #{nb} on the head, not #{d["base"]} and #{d["head"]}"]
  end

  # (d) and (e): one copy leaves the base, one arrives on the head. A null
  # side needs the resource to have no entry of this check on that side.
  def self.match_pair(d, ta, tb, taken)
    mine = ->(t) { t.select { |k, _| k[0] == d["resource"] } }
    ra, rb = mine.(ta), mine.(tb)
    n = ->(t, k) { t[k] || 0 }
    changed = (ra.keys | rb.keys).reject { |k| n.(ra, k) == n.(rb, k) }
    same = ->(k, want) { d["kind"] == "content" ? k[1].start_with?(want) : k[1] == JSON.generate(want) }
    pick = lambda do |side, want, delta|
      next(side.empty? ? :absent : nil) if want.nil?
      changed.find { |k| same.(k, want) && !taken[k] && n.(ra, k) - n.(rb, k) == delta }
    end
    kb = pick.(ra, d["base"], 1)
    kh = pick.(rb, d["head"], -1)
    return [[kb, kh].reject { |k| k == :absent }, nil] if kb && kh
    seen = changed.map { |k| "#{k[1][0, d["kind"] == "content" ? 12 : 160]} #{n.(ra, k)} vs #{n.(rb, k)}" }
    return [nil, "the resource has no #{d["kind"]} difference in this entry (the change already landed in the base, or this declaration was never needed)"] if changed.empty?
    bad = [kb ? nil : "base", kh ? nil : "head"].compact.join(" and ")
    [nil, "the declared #{bad} value is not what the dump holds (it changed since the declaration, or a copy count differs); this resource differs as #{seen.join("; ")}"]
  end

  def self.check(path, entries)
    decls = load(path)
    missing = decls.reject { |d| d["entry"] == "*" || entries.include?(d["entry"]) }
    missing.map { |d| "stale declaration: #{d["entry"]} #{d["resource"]} names an entry this run did not compare" }
  end
end

if $PROGRAM_NAME == __FILE__
  abort "usage: expected_changes.rb check <file> <entry>..." unless ARGV.first == "check" && ARGV.size >= 3
  begin
    problems = ExpectedChanges.check(ARGV[1], ARGV[2..])
    problems.each { |p| puts "DIFF #{p}" }
    puts(problems.empty? ? "expected-content-changes: OK (#{ExpectedChanges.load(ARGV[1]).size} declaration(s))" : "expected-content-changes: FAIL")
    exit(problems.empty? ? 0 : 1)
  rescue ExpectedChanges::Malformed => e
    puts "DIFF expected-content-changes.json is malformed: #{e.message}"
    exit 1
  end
end
