# frozen_string_literal: true
#
# T4-4 of the role split plan (phase 4, section 5.4): bin/lint-cookbooks check
# 17, no host literal in roles/, converge.rb, lib/fleet/ and fleet/ outside
# config/host-leak-baseline.json. Most cases run the linter on a synthetic tree
# and compare the reported "file:line" list; three run it on the repository.
# Each positive control names the one case that must see it.
#
#   ruby test/fleet/host_free_test.rb
require_relative "lint_tree"

BODY = "roles/role-a/default.rb"
JSON_ROLE = "roles/role-a/role.json"
BASELINE = "config/host-leak-baseline.json"

# Cookbook directories that the include exemption looks up.
COOKBOOKS = %w[pve-host lxc-pro-router].to_h { |c| ["cookbooks/#{c}/default.rb", "# #{c}\n"] }.freeze

def leaks(files)
  LintTree.synthetic(17, COOKBOOKS.merge(files))
end

# The linter reports exactly these lines of a role body (nil: none).
def body_reports?(text, *lines)
  got = leaks(BODY => text)
  want = lines.map { |n| "#{BODY}:#{n}" }.sort
  puts "     got #{got.inspect}, want #{want.inspect}" unless got == want
  got == want
end

# Every line of `lines` is reported (all: true) or none is.
def each_line?(lines, all:)
  body_reports?(lines.join("\n") + "\n", *(all ? (1..lines.size).to_a : []))
end

def baseline(file: BODY, removed_by: "phase 8", reason: "predates the check", lines: { "x = \"es-0\"" => 1 })
  JSON.pretty_generate("leaks" => [{ "file" => file, "removed_by" => removed_by, "reason" => reason, "lines" => lines }]) + "\n"
end

LEAK = "x = \"es-0\"\n"

# --- the repository ---------------------------------------------------------

FleetTest.check("repository passes against its baseline") do
  out, ok = LintTree.repository
  puts out unless ok
  ok && out.include?("OK: no violations.")
end
FleetTest.check("repository with a planted address, host name and CT id fails and names each line") do
  planted = { "roles/elasticsearch-node/default.rb" => "\"es-0\"", "roles/kibana/default.rb" => "\"192.168.1.80\"",
              "roles/samba-server/default.rb" => "{ ct_id: 101 }" }
  lines = {}
  out, ok = LintTree.repository do |d|
    planted.each do |f, literal|
      LintTree.append("#{d}/#{f}", "planted = #{literal}\n")
      lines[f] = File.readlines("#{d}/#{f}").size
    end
  end
  !ok && out.include?("FAIL: 3 violation(s)") && lines.all? { |f, n| out.include?("#{f}:#{n}: host literal") }
end
FleetTest.check("repository fails without any one group of its baseline") do
  groups = JSON.parse(File.read("#{FleetTest::ROOT}/#{BASELINE}"))["leaks"]
  groups.size == 3 && groups.all? do |g|
    out, ok = LintTree.repository do |d|
      File.write("#{d}/#{BASELINE}", JSON.generate("leaks" => groups - [g]))
    end
    !ok && out.include?("FAIL: #{g["lines"].values.sum} violation(s)") && out.include?("  #{g["file"]}:")
  end
end

# --- what is denied ---------------------------------------------------------

FleetTest.check("host keys: each one is denied by its full name, alone and inside a longer name") do
  keys = %w[es-0 es-1 es-2 pro-dev pro pve-host mini neo work-pro nrt sh1-cloud]
  ["%s", "/tailscale/%s-auth-key", "lxc-%s.service"].all? do |form|
    found = LintTree.messages(17, BODY => keys.map { |k| "x = \"#{form.sub("%s", k)}\"\n" }.join)
    found.size == keys.size && keys.each_with_index.all? { |k, i| found.any? { |m| m.start_with?("#{BODY}:#{i + 1}: host literal \"#{k}\" in") } }
  end
end
FleetTest.check("host keys: a word that only contains one passes") do
  each_line?(["x = \"process\"", "x = \"macpro\"", "x = \"yes-0\"", "x = \"es-01\"", "x = \"minimal\"", "x = \"neon\"", "x = \"weave\""], all: false)
end
FleetTest.check("pro-router: the service name passes, a longer word does not hide pro") do
  each_line?(["x = \"pro-router\"", "x = \"lxc-pro-router.service\""], all: false) && each_line?(["x = \"pro-routers\""], all: true)
end
FleetTest.check("address: 192.168. is denied") do
  body_reports?("a = \"192.168.1.64\"\nb = \"198.51.100.1\"\nc = \"192x168y1\"\n", 1)
end
FleetTest.check("domain: .home.local is denied") do
  body_reports?("a = \"https://kibana.home.local:5601\"\nb = \"home.local\"\nc = \"xhomeylocal\"\n", 1)
end
FleetTest.check("hostname: a hostname -s read is denied, with or without a comparison") do
  each_line?(["h = run_command(\"hostname -s\").stdout.strip", "only_if \"test $(hostname  -s) = x\""], all: true) &&
    each_line?(["h = node[:hostname]", "x = \"hostname -f\""], all: false)
end
FleetTest.check("CT id field: ct_id, ctid, vmid and their list with a number are denied") do
  each_line?(["x = { ct_id: 104 }", "x = { \"ct_id\" => 104 }", "tun_ctids = [102]", "x = \"CTID=104\"", "x[:vmid] = 104"], all: true)
end
FleetTest.check("CT name: CT 104 is denied") do
  each_line?(["x = \"on CT 104\"", "x = \"CT104\""], all: true)
end
FleetTest.check("pct: a pct command with an id is denied") do
  each_line?(["x = \"pct exec 104 -- true\"", "x = \"pct config 104\""], all: true)
end
FleetTest.check("numbers: a number that is no CT id passes") do
  each_line?(["order = 104", "x = { ct_id: key }", "port = 9100", "x = \"ct_id: 1040\"", "x = \"CT 1040\"", "x = \"pct exec 1040\""], all: false)
end

# --- what is scanned --------------------------------------------------------

FleetTest.check("comments: Ruby comments are not scanned, code before one is") do
  body_reports?("# es-0\nx = 1 # es-0\n=begin\nes-0\n=end\ny = \"es-1\" # see\nz = \"# es-2\"\n", 6, 7)
end
FleetTest.check("heredoc: its # lines are file content and are scanned") do
  body_reports?("content <<~SH\n  # Managed for pro-dev\n  ok\nSH\n# pro-dev\n", 2)
end
FleetTest.check("multibyte: a comment after multibyte text is masked at the right place") do
  body_reports?("a = \"日本語\" # es-0\nb = \"日本語 es-0\" # ok\n# 日本語 es-0\n", 2)
end
FleetTest.check("__END__: the data after it is scanned") do
  body_reports?("x = 1\n__END__\nes-0\n", 3)
end
FleetTest.check("scope: roles/, converge.rb, lib/fleet/ and fleet/ are scanned, cookbooks/ and pve/ are not") do
  scanned = [BODY, "roles/role-a/templates/profile", "roles/role-a/files/.hidden", "converge.rb", "lib/fleet/x.rb", "fleet/notes.txt"]
  files = (scanned + ["cookbooks/pve-host/other.rb", "pve/x.rb"]).to_h { |f| [f, LEAK] }
  leaks(files) == scanned.map { |f| "#{f}:1" }.sort
end
FleetTest.check("other files: # lines are comments") do
  leaks("roles/role-a/templates/profile" => "# es-0\n  # es-0\nexport A=es-0\n") == ["roles/role-a/templates/profile:3"]
end
FleetTest.check("binary: bytes that are no UTF-8 do not stop the scan") do
  leaks("roles/role-a/files/blob" => "\xFF\xFE\nes-0 \xFF\n") == ["roles/role-a/files/blob:2"]
end
FleetTest.check("shim: the same rule reports pve/lxc-es-0.rb") do
  text = File.read("#{FleetTest::ROOT}/pve/lxc-es-0.rb")
  want = text.lines.each_index.select { |i| text.lines[i] =~ /es-0/ && text.lines[i] !~ /\A\s*#/ }.map { |i| "#{BODY}:#{i + 1}" }
  !want.empty? && (want - leaks(BODY => text)).empty?
end

# --- structural exemptions --------------------------------------------------

FleetTest.check("include: an existing cookbook's name passes as the literal argument") do
  each_line?(["include_cookbook \"pve-host\"", "include_cookbook(\"pve-host::linux\")", "include_platform_cookbook \"pve-host\""], all: false)
end
FleetTest.check("include: the same name in another position fails") do
  each_line?(["x = \"pve-host\"", "log \"pve-host\"", "include_cookbook \"pve-host\" if x == \"pve-host\"",
              "include_cookbook x, \"pve-host\""], all: true)
end
FleetTest.check("include: a name with no such cookbook or role fails") do
  each_line?(["include_cookbook \"es-0\"", "include_role \"pve-host\""], all: true)
end
FleetTest.check("role.json: kind fields pass, other fields fail at their line") do
  leaks(JSON_ROLE => <<~JSON) == ["#{JSON_ROLE}:5", "#{JSON_ROLE}:6", "#{JSON_ROLE}:7"]
    {
      "platforms": ["lxc", "pve-host"],
      "baseline": {"kind": ["pve-host"]},
      "params": {"a": {"default": ["x"]}},
      "kind": "pve-host",
      "params2": {"platforms": ["pve-host"]},
      "pve-host": 1
    }
  JSON
end
FleetTest.check("role.json: a host key that is no kind fails in a kind field") do
  leaks(JSON_ROLE => "{\"platforms\":\n[\"es-0\"]}\n") == ["#{JSON_ROLE}:2"]
end
FleetTest.check("role.json: a literal secret name fails, the templated one passes") do
  leaks(JSON_ROLE => <<~JSON) == ["#{JSON_ROLE}:2"]
    {"secrets": {"fleet": [
      "/tailscale/pro-dev-auth-key",
      "/tailscale/<key>-auth-key",
      "<own ssm_prefix>/private"]}}
  JSON
end
FleetTest.check("consumes: an existing cookbook's path passes, the rest of the value is scanned") do
  leaks(JSON_ROLE => <<~JSON) == ["#{JSON_ROLE}:3", "#{JSON_ROLE}:4"]
    {"consumes": [{"lines": [
      "cookbooks/pve-host/default.rb:228",
      "cookbooks/pve-host/files/es-0.conf:1",
      "x/cookbooks/pve-host/default.rb:1"]}]}
  JSON
end
FleetTest.check("consumes: a cookbook path that does not exist fails") do
  leaks(JSON_ROLE => "{\"consumes\": [{\"lines\": [\"cookbooks/es-0/default.rb:1\"]}]}\n") == ["#{JSON_ROLE}:1"]
end
FleetTest.check("consumes: a cookbook path in another field fails") do
  leaks(JSON_ROLE => "{\"lines\": [\"cookbooks/pve-host/default.rb:1\"]}\n") == ["#{JSON_ROLE}:1"]
end
FleetTest.check("catalog: its kind fields pass, other fields fail") do
  leaks("roles/catalog.json" => <<~JSON) == ["roles/catalog.json:2", "roles/catalog.json:3"]
    {"roles": {"a": {"platforms": ["pve-host"], "baseline": {"kind": ["pve-host"]},
      "x": "pve-host"}},
      "platforms": ["pve-host"]}
  JSON
end
FleetTest.check("pinned-roles: its kind keys pass, other keys and values fail") do
  leaks("fleet/pinned-roles.json" => <<~JSON) == ["fleet/pinned-roles.json:3", "fleet/pinned-roles.json:4"]
    {"machines_by_kind": {"lxc": {"active": 1}, "pve-host": {"active": 1}},
     "roles": {"a": {"pve-host": {"active": 1, "params": {}}},
       "pve-host": {"lxc": {}},
       "b": {"lxc": {"params": {"pve-host": 1}}}}}
  JSON
end
FleetTest.check("JSON: escaped quotes do not shift the fields, broken JSON has no exemption") do
  leaks(JSON_ROLE => "{\"a\": \"q\\\"{[\", \"platforms\": [\"pve-host\"]}\n") == [] &&
    leaks(JSON_ROLE => "{\"platforms\": [\"pve-host\"]\n") == ["#{JSON_ROLE}:1"]
end

# --- the baseline -----------------------------------------------------------

FleetTest.check("baseline: a listed leak passes, at any line and indentation") do
  leaks(BODY => "\n\n  #{LEAK}", BASELINE => baseline) == []
end
FleetTest.check("baseline: one more copy of a listed leak fails") do
  leaks(BODY => LEAK * 2, BASELINE => baseline) == ["#{BODY}:1", "#{BODY}:2"]
end
FleetTest.check("baseline: another leak, or the same one in another file, fails") do
  leaks(BODY => "#{LEAK}y = \"es-1\"\n", "converge.rb" => LEAK, BASELINE => baseline) == ["converge.rb:1", "#{BODY}:2"].sort
end
FleetTest.check("baseline: a count above the number of leaks fails at its line") do
  text = baseline(lines: { "x = \"es-0\"" => 2 })
  n = text.lines.index { |l| l.include?("es-0") } + 1
  leaks(BODY => LEAK, BASELINE => text) == ["#{BASELINE}:#{n}"]
end
FleetTest.check("baseline: an entry whose leak is gone fails") do
  leaks(BODY => "x = 1\n", BASELINE => baseline).size == 1
end
FleetTest.check("baseline: a group without file, removed_by, reason or a positive count fails") do
  [{ removed_by: nil }, { reason: " " }, { file: nil }, { lines: {} }, { lines: { "x = \"es-0\"" => 0 } },
   { lines: ["x = \"es-0\""] }].all? do |bad|
    LintTree.messages(17, BODY => LEAK, BASELINE => baseline(**bad)).any? { |m| m.include?("needs file, removed_by, reason and lines") }
  end
end
FleetTest.check("baseline: a generated file cannot be listed") do
  json = "{\"x\": \"es-0\"}"
  %w[roles/catalog.json fleet/pinned-roles.json fleet/pin.json].all? do |f|
    leaks(f => "#{json}\n", BASELINE => baseline(file: f, lines: { json => 1 })) == ["#{BASELINE}:1"]
  end
end
FleetTest.check("baseline: a missing or broken file fails") do
  [nil, "{", "{}"].all? { |text| leaks(BASELINE => text) == ["#{BASELINE}:1"] }
end

# --- positive controls ------------------------------------------------------

LINT = "bin/lint-cookbooks"
KEY_LINE = "HOST_KEYS = %w[es-0 es-1 es-2 pro-dev pro pve-host mini neo work-pro nrt sh1-cloud].freeze"
KEY_MUTANTS = %w[es-0 es-1 es-2 pro-dev pro pve-host mini neo work-pro nrt sh1-cloud].map do |k|
  ["host keys: each one", "allow #{k}", LINT, KEY_LINE, KEY_LINE.sub(/(?<=[\[ ])#{k}(?=[ \]]) ?/, "")]
end
FleetTest.positive_controls(__FILE__, KEY_MUTANTS + [
  ["repository with a planted", "report nothing", LINT, "  next if found.length <= allowed\n", "  next\n"],
  ["repository passes", "put \"es-0\" in roles/elasticsearch-node/default.rb", "roles/elasticsearch-node/default.rb",
   "include_cookbook \"lxc-elasticsearch\"\n", "include_cookbook \"lxc-elasticsearch\"\nx = \"es-0\"\n"],
  ["repository passes", "raise a baseline count", BASELINE, "Do not edit by hand.\": 2", "Do not edit by hand.\": 3"],
  ["repository passes", "lower a baseline count", BASELINE, "Do not edit by hand.\": 2", "Do not edit by hand.\": 1"],
  ["repository passes", "drop the include exemption", LINT, "    blank(out, arg[0], arg[2].bytesize) if File.directory?", "    next if File.directory?"],
  ["repository passes", "drop the kind fields of role.json", LINT, "[[:value, \"platforms\", \"*\"], [:value, \"baseline\", \"kind\", \"*\"]]", "[]"],
  ["repository passes", "drop the consumes exemption", LINT, "      blank(out, offset, dir.bytesize) if dir && File.directory?(dir)\n", ""],
  ["repository with a planted", "exempt every quoted string", LINT, "  tokens.reject { |t| %i[on_sp on_lparen]",
   "  tokens.each { |o, t, s| blank(out, o, s.chomp.bytesize) if t == :on_tstring_content && !s.include?(\"\\n\") }\n  tokens.reject { |t| %i[on_sp on_lparen]"],
  ["host keys: each one", "a key must end its word at a hyphen", LINT, ".join(\"|\")})(?![A-Za-z0-9])", ".join(\"|\")})(?![A-Za-z0-9-])"],
  ["host keys: each one", "a key must start its word at a hyphen", LINT, "  (?<![A-Za-z0-9])(?!pro-router", "  (?<![A-Za-z0-9-])(?!pro-router"],
  ["host keys: a word", "a key may start inside a word", LINT, "  (?<![A-Za-z0-9])(?!pro-router", "  (?!pro-router"],
  ["host keys: a word", "a key may end inside a word", LINT, ".join(\"|\")})(?![A-Za-z0-9])", ".join(\"|\")})"],
  ["pro-router", "deny pro-router", LINT, "(?!pro-router(?![A-Za-z0-9]))", ""],
  ["pro-router", "allow every word that starts with pro-router", LINT, "(?!pro-router(?![A-Za-z0-9]))", "(?!pro-router)"],
  ["address", "allow 192.168.", LINT, "  | 192\\.168\\.\n", ""],
  ["address", "unescaped dots in the address", LINT, "  | 192\\.168\\.\n", "  | 192.168.\n"],
  ["domain", "allow .home.local", LINT, "  | \\.home\\.local\n", ""],
  ["domain", "unescaped dots in the domain", LINT, "  | \\.home\\.local\n", "  | .home.local\n"],
  ["hostname", "allow hostname -s", LINT, "  | hostname\\s+-s\\b\n", ""],
  ["hostname", "deny only a hostname -s comparison", LINT, "  | hostname\\s+-s\\b\n", "  | hostname\\s+-s\\b.*==\n"],
  ["CT id field", "allow ct_id numbers", LINT, "  | (?<![A-Za-z0-9])(?i:ct_?ids?|vmid)\\b\\W{1,6}[1-9]\\d{2}\\b\n", ""],
  ["CT id field", "allow vmid", LINT, "(?i:ct_?ids?|vmid)", "(?i:ct_?ids?)"],
  ["CT id field", "allow the plural", LINT, "(?i:ct_?ids?|vmid)", "(?i:ct_?id|vmid)"],
  ["CT id field", "match the case of ct_id", LINT, "(?i:ct_?ids?|vmid)", "(?:ct_?ids?|vmid)"],
  ["CT name", "allow CT 104", LINT, "  | \\bCT[ ]?[1-9]\\d{2}\\b\n", ""],
  ["pct", "allow pct exec 104", LINT, "  | \\bpct\\s+[a-z]+\\s+[1-9]\\d{2}\\b\n", ""],
  ["numbers", "a ct_id may be longer", LINT, "\\b\\W{1,6}[1-9]\\d{2}\\b", "\\b\\W{1,6}[1-9]\\d{2}"],
  ["numbers", "a CT number may be longer", LINT, "\\bCT[ ]?[1-9]\\d{2}\\b", "\\bCT[ ]?[1-9]\\d{2}"],
  ["numbers", "a pct id may be longer", LINT, "\\s+[1-9]\\d{2}\\b\n/x", "\\s+[1-9]\\d{2}\n/x"],
  ["comments", "scan # comments", LINT, "%i[on_comment on_embdoc_beg", "%i[on_embdoc_beg"],
  ["comments", "scan =begin blocks", LINT, " on_embdoc on_embdoc_end]", " on_embdoc_end]"],
  ["comments", "skip a line that contains a comment", LINT, "blank(out, offset, text.chomp.bytesize) if %i",
   "blank(out, (out.rindex(\"\\n\", offset) || -1) + 1, offset - (out.rindex(\"\\n\", offset) || -1) - 1 + text.chomp.bytesize) if %i"],
  ["heredoc", "take every # line for a comment", LINT, "when \".rb\" then mask_ruby(src)", "when \".rb\" then mask_ruby(src).gsub(/^[ \\t]*#.*$/n) { |c| \" \" * c.length }"],
  ["multibyte", "start a line by characters instead of bytes", LINT, "starts.last + l.bytesize", "starts.last + l.length"],
  ["multibyte", "end a comment by characters instead of bytes", LINT, "blank(out, offset, text.chomp.bytesize) if %i", "blank(out, offset, text.chomp.length) if %i"],
  ["scope", "skip roles/", LINT, "Dir.glob([\"roles/**/*\", ", "Dir.glob(["],
  ["scope", "scan only roles/**/*.rb", LINT, "Dir.glob([\"roles/**/*\", ", "Dir.glob([\"roles/**/*.rb\", "],
  ["scope", "skip lib/fleet/", LINT, "\"lib/fleet/**/*\", ", ""],
  ["scope", "skip fleet/", LINT, "\"fleet/**/*\", \"converge.rb\"", "\"converge.rb\""],
  ["scope", "skip converge.rb", LINT, "\"fleet/**/*\", \"converge.rb\"", "\"fleet/**/*\""],
  ["scope", "skip dotfiles", LINT, "], File::FNM_DOTMATCH)", "])"],
  ["other files", "scan their comments", LINT, "else src.b.gsub(/^[ \\t]*#.*$/n) { |c| \" \" * c.length }", "else src.b"],
  ["binary", "read the bytes as they are", LINT, "File.read(file).scrub", "File.read(file)"],
  ["include: the same name", "exempt the argument of any call", LINT, "next unless dir && call[1] == :on_ident", "dir ||= \"cookbooks\""],
  ["include: a name with no such", "exempt an include whose target does not exist", LINT, " if File.directory?(\"\#{dir}/\#{arg[2].split(\"::\").first}\")", ""],
  ["include: a name with no such", "look up include_role in cookbooks/", LINT, "\"include_role\" => \"roles\"", "\"include_role\" => \"cookbooks\""],
  ["include: an existing", "do not strip ::recipe", LINT, "arg[2].split(\"::\").first}", "arg[2]}"],
  ["include: an existing", "drop include_platform_cookbook", LINT, "\"include_platform_cookbook\" => \"cookbooks\", ", ""],
  ["role.json: kind fields", "exempt pve-host in every JSON field", LINT, "KIND_NAMES.include?(text) && kinds.any? { |f| field?(path, f) }", "KIND_NAMES.include?(text)"],
  ["role.json: kind fields", "match a field by its last names only", LINT, "path.length == pattern.length && path.zip(pattern)", "path.last(pattern.length - 1).zip(pattern.drop(1))"],
  ["role.json: a host key", "exempt every name in a kind field", LINT, "KIND_NAMES.include?(text) && kinds", "kinds"],
  ["role.json: a literal secret", "do not scan JSON", LINT, "when \".json\" then mask_json(file, src)", "when \".json\" then src.b.gsub(/[^\\n]/n, \" \")"],
  ["consumes: an existing", "exempt the whole value", LINT, "blank(out, offset, dir.bytesize) if dir", "blank(out, offset, text.bytesize) if dir"],
  ["consumes: an existing", "find cookbooks/ anywhere in the value", LINT, "text[%r{\\Acookbooks/", "text[%r{cookbooks/"],
  ["consumes: a cookbook path that", "exempt a path that does not exist", LINT, " if dir && File.directory?(dir)", " if dir"],
  ["consumes: a cookbook path in another", "exempt cookbook paths in every field", LINT, "elsif field?(path, CONSUMES_LINES) && ", "elsif "],
  ["catalog", "drop its kind fields", LINT, "  %r{\\Aroles/catalog\\.json\\z} =>", "  %r{\\Aroles/none\\.json\\z} =>"],
  ["pinned-roles", "drop its kind keys", LINT, "  %r{\\Afleet/pinned-roles\\.json\\z} =>", "  %r{\\Afleet/none\\.json\\z} =>"],
  ["JSON", "end a string at an escaped quote", LINT, "scanner.skip(/\"((?:[^\"\\\\]|\\\\.)*)\"/n)", "scanner.skip(/\"([^\"]*)\"/n)"],
  ["JSON", "keep the exemptions of broken JSON", LINT, "  rescue JSON::ParserError\n    return out\n", "  rescue JSON::ParserError\n    nil\n"],
  ["baseline: a listed leak", "compare the indentation", LINT, "[i + 1, line.strip, hits]", "[i + 1, line.chomp, hits]"],
  ["baseline: one more copy", "ignore the count", LINT, "next if found.length <= allowed\n", "next if allowed.positive?\n"],
  ["baseline: another leak", "ignore the file of an entry", LINT, "allowed = allowed_leaks.fetch(key, 0)", "allowed = allowed_leaks.select { |k, _| k[1] == key[1] }.values.sum"],
  ["baseline: another leak", "allow a whole file", LINT, "allowed = allowed_leaks.fetch(key, 0)", "allowed = allowed_leaks.select { |k, _| k[0] == key[0] }.values.sum"],
  ["baseline: a count above", "accept a count that is too high", LINT, "  next if found >= allowed\n", "  next if found.positive?\n"],
  ["baseline: an entry whose leak", "accept an entry without its leak", LINT, "  next if found >= allowed\n", "  next\n"],
  ["baseline: a group without", "do not require a reason", LINT, "%w[file removed_by reason].all?", "%w[file removed_by].all?"],
  ["baseline: a group without", "do not require removed_by", LINT, "%w[file removed_by reason].all?", "%w[file reason].all?"],
  ["baseline: a group without", "accept a zero count", LINT, "n.is_a?(Integer) && n.positive?", "n.is_a?(Integer)"],
  ["baseline: a generated", "accept a generated file", LINT, " if GENERATED.include?(g[\"file\"])", " if false"],
  ["baseline: a missing", "take a missing baseline for an empty one", LINT, "rescue Errno::ENOENT, JSON::ParserError, KeyError => e\n  add", "rescue Errno::ENOENT, JSON::ParserError, KeyError => e\n  return {} if e.is_a?(Errno::ENOENT)\n  add"],
], focus: true)
FleetTest.finish
