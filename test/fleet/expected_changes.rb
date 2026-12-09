# frozen_string_literal: true
#
# Role split phase 5, job role-equivalence: the declared content changes of
# test/fleet/expected-content-changes.json (owner decision 2026-12-10, S5
# role-equivalence). equivalence.sh compare has no allowance for a deliberate
# edit of a file a recipe installs: check (d) counts every changed content
# digest as a difference. A pull request that edits such a file declares it
# here, and compare then accepts EXACTLY the declared pair
# (entry, resource, base digest, head digest) and nothing else:
#
#   * a difference that no declaration names stays a difference;
#   * a declaration whose head digest is not the actual head's (the bytes
#     changed after the declaration was written) accepts nothing;
#   * a declaration that matches no difference of an entry it applies to is
#     stale and fails (the change already landed in the base, or it was never
#     there), so a declaration neither hides drift nor outlives its pull
#     request: the first run after the change landed fails until the entry
#     is deleted;
#   * a file that is not exactly the documented shape fails the run.
#
# Digests are the 12-hex prefix equivalence.sh prints in its `(d) content`
# lines, so an entry is copied from a failing run.
#
#   ruby test/fleet/expected_changes.rb check <file> <entry>...
#       the file is well formed, and every declaration naming one entry names
#       one of the entries this run compared (a declaration for an entry that
#       was not compared would never be found stale). Exit 1 otherwise.
require "json"

module ExpectedChanges
  class Malformed < StandardError; end

  KEYS = %w[entry resource base head reason].freeze
  DIGEST = /\A[0-9a-f]{12}\z/.freeze
  ENTRY = %r{\A(\*|pve/[A-Za-z0-9_.-]+\.rb)\z}.freeze
  POINTER = /owner decision \d{4}-\d{2}-\d{2}/.freeze

  # The declarations of the file, each a Hash with the KEYS. Raises Malformed.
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
    ids = list.map { |d| d.values_at("entry", "resource", "base", "head") }
    dup = ids.find { |k| ids.count(k) > 1 }
    raise Malformed, "declared twice: #{dup.join(" ")}" if dup
    list
  end

  def self.validate(d, i)
    at = "declarations[#{i}]"
    raise Malformed, "#{at} is not an object" unless d.is_a?(Hash)
    raise Malformed, "#{at} has keys #{d.keys.sort.inspect}, want #{KEYS.sort.inspect}" unless d.keys.sort == KEYS.sort
    KEYS.each { |k| raise Malformed, "#{at}.#{k} is not a non-empty single-line string" unless d[k].is_a?(String) && !d[k].strip.empty? && !d[k].include?("\n") }
    raise Malformed, "#{at}.entry #{d["entry"].inspect} is neither * nor pve/<name>.rb" unless d["entry"] =~ ENTRY
    raise Malformed, "#{at}.resource #{d["resource"].inspect} is not type[name]" unless d["resource"] =~ /\A[a-z_]+\[.+\]\z/
    %w[base head].each { |k| raise Malformed, "#{at}.#{k} #{d[k].inspect} is not 12 lowercase hex digits" unless d[k] =~ DIGEST }
    raise Malformed, "#{at}: base and head digests are the same" if d["base"] == d["head"]
    raise Malformed, "#{at}.reason does not point at an owner decision (\"owner decision YYYY-MM-DD\")" unless d["reason"] =~ POINTER
  end

  def self.applies?(decl, entry)
    decl["entry"] == "*" || decl["entry"] == entry
  end

  # da, db: {[name, sha256 hex] => count} of the base and the head dump. Returns
  # [accepted, notes, stale]: the keys of the differences the declarations
  # cover, one line per accepted declaration, and one line per stale one.
  def self.apply(decls, entry, da, db)
    count = ->(h, k) { h[k] || 0 }
    changed = (da.keys | db.keys).reject { |k| count.(da, k) == count.(db, k) }
    accepted = {}
    notes = []
    stale = []
    decls.select { |d| applies?(d, entry) }.each do |d|
      mine = changed.select { |k| k[0] == d["resource"] && !accepted[k] }
      kb = mine.find { |k| k[1].start_with?(d["base"]) && count.(da, k) - count.(db, k) == 1 }
      kh = mine.find { |k| k[1].start_with?(d["head"]) && count.(db, k) - count.(da, k) == 1 }
      if kb && kh
        accepted[kb] = accepted[kh] = true
        notes << "declared content change #{d["resource"]}: #{d["base"]} -> #{d["head"]} (#{d["reason"]})"
      else
        seen = mine.map { |k| "#{k[1][0, 12]} #{count.(da, k)} vs #{count.(db, k)}" }
        why = if kb then "the base digest matches but the head holds #{mine.map { |k| k[1][0, 12] }.join(", ")} (the bytes changed since the declaration)"
              elsif mine.empty? then "the resource has no content difference in this entry (the change already landed in the base, or this declaration was never needed)"
              else "no difference with these digests; this resource differs as #{seen.join("; ")}"
              end
        stale << "stale declaration for #{entry}: #{d["resource"]} #{d["base"]} -> #{d["head"]}: #{why}; fix or delete it in test/fleet/expected-content-changes.json"
      end
    end
    [accepted, notes, stale]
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
