# frozen_string_literal: true
#
# T4-4 of the role split plan (phase 4, section 5.4): bin/lint-cookbooks check
# 17, no host literal in roles/, converge.rb, lib/fleet/ and fleet/ outside
# config/host-leak-baseline.json. Most cases run the linter on a synthetic tree
# and compare the reported "file:line" list; three run it on the repository.
# The --base rule runs in repositories of two commits, and the CI step that
# calls it runs with a stand-in for the linter. Each positive control names the
# one case that must see it.
#
#   ruby test/fleet/host_free_test.rb
require_relative "lint_tree"

BODY = "roles/role-a/default.rb"
JSON_ROLE = "roles/role-a/role.json"
BASELINE = "config/host-leak-baseline.json"

# Cookbook directories that the include exemption looks up.
COOKBOOKS = %w[pve-host lxc-pro-router].to_h { |c| ["cookbooks/#{c}/default.rb", "# #{c}\n"] }.freeze

def leaks(files, env = {})
  LintTree.synthetic(17, COOKBOOKS.merge(files), env)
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
FleetTest.check("repository: an OS hostname of the FLEET table fails") do
  out, ok = LintTree.repository { |d| LintTree.append("#{d}/roles/kibana/default.rb", %w[ohnos-macbook dgyk09tw31 sh1-dev-instance-1].map { |h| "x = \"#{h}\"\n" }.join) }
  !ok && out.include?("FAIL: 3 violation(s)")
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
FleetTest.check("OS hostnames: the overrides and aliases of the FLEET table are denied, in any case") do
  table = "# \"aliases\" => [\"old-name\"]\nfleet = {\n  \"a\" => { \"hostname_override\" => \"serial99\" },\n  \"b\" => { \"ip\" => \"x\",\n    \"aliases\" => [\"b-book\",\n      \"b-two\"] },\n}\n"
  got = leaks("cookbooks/host-profile/default.rb" => table,
              BODY => "a = \"serial99\"\nb = \"B-Book.local\"\nc = \"b-two\"\nd = \"old-name\"\ne = \"serial990\"\nf = \"ab-two\"\n")
  got == ["#{BODY}:1", "#{BODY}:2", "#{BODY}:3"]
end
FleetTest.check("IPv6: the LAN prefix is denied, in any case") do
  body_reports?("a = \"fd97:b085:767d::64\"\nb = \"FD97:B085:767D:1::1\"\nc = \"fd97:b085:767e::1\"\nd = \"2001:db8::1\"\n", 1, 2)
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
  each_line?(["x = \"on CT 104\""], all: true)
end
FleetTest.check("CT token: ct104 is denied, with a hyphen or underscore and inside a longer name") do
  each_line?(["x = \"CT104\"", "x = \"ct-104\"", "x = \"ct_104_data\"", "x = \"/es-memory-ct119/bucket-name\""], all: true) &&
    each_line?(["x = \"/<key>-ct<ct_id>/bucket-name\"", "x = \"product104\"", "x = \"ct1040\"", "x = \"ct010\""], all: false)
end
FleetTest.check("CT path: /lxc/104 is denied") do
  each_line?(["x = \"/etc/pve/lxc/104.conf\"", "x = \"/var/lib/lxc/104/rootfs\""], all: true) &&
    each_line?(["x = \"/etc/pve/lxc/1040.conf\"", "x = \"/lxc/104.config\"", "x = \"/srv/lxc/all.conf\""], all: false)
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

FleetTest.check("encoding: UTF-8 recipes are read as UTF-8 under LC_ALL=C") do
  leaks({ "cookbooks/pve-host/default.rb" => "# 日本語\nx = 1\n", BODY => "# 日本語\n#{LEAK}" },
        { "LC_ALL" => "C", "LANG" => "C" }) == ["#{BODY}:2"]
end
FleetTest.check("output: the scan summary comes before the findings when stdout and stderr share a pipe") do
  Dir.mktmpdir("fleet-lint") do |dir|
    FleetTest.write_files(dir, COOKBOOKS.merge(BODY => LEAK, BASELINE => "{\"leaks\": []}\n"))
    out, ok = LintTree.run(dir)
    !ok && out.start_with?("cookbook lint (") && out.include?("\n  #{BODY}:1: host literal")
  end
end

# --- structural exemptions --------------------------------------------------

FleetTest.check("include: an existing cookbook's name passes as the literal argument") do
  each_line?(["include_cookbook \"pve-host\"", "include_cookbook(\"pve-host::linux\")", "include_platform_cookbook \"pve-host\""], all: false)
end
FleetTest.check("include: the same name in another position fails") do
  each_line?(["x = \"pve-host\"", "log \"pve-host\"", "include_cookbook \"pve-host\" if x == \"pve-host\"",
              "include_cookbook x, \"pve-host\""], all: true)
end
FleetTest.check("include: a host name in the ::recipe part fails") do
  each_line?(["include_cookbook \"pve-host::es-0\"", "include_platform_cookbook(\"pve-host::pro-dev\")"], all: true)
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
  text = baseline
  n = text.lines.index { |l| l.include?("es-0") } + 1
  leaks(BODY => "x = 1\n", BASELINE => text) == ["#{BASELINE}:#{n}"]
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

# --- the baseline against a base revision -----------------------------------

ONE = { BODY => LEAK, BASELINE => baseline }.freeze
TWO = { BODY => LEAK * 2, BASELINE => baseline(lines: { "x = \"es-0\"" => 2 }) }.freeze

# The findings of check 17 on the second commit: ["path:line", ...].
def against_base(first, second, **opts)
  LintTree.two_commits(first, second, **opts).lines.map(&:strip).select { |l| l.end_with?("(check 17)") }.map { |l| l[/\A[^:]+:\d+/] }
end

def entry_line(text, part)
  "#{BASELINE}:#{text.lines.index { |l| l.include?(part) } + 1}"
end

FleetTest.check("base: a new leak with its new entry fails at the entry") do
  text = baseline(lines: { "x = \"es-0\"" => 1, "y = \"es-1\"" => 1 })
  against_base(ONE, { BODY => "#{LEAK}y = \"es-1\"\n", BASELINE => text }) == [entry_line(text, "es-1")]
end
FleetTest.check("base: one more copy with a higher count fails at the entry") do
  against_base(ONE, TWO) == [entry_line(TWO[BASELINE], "es-0")]
end
FleetTest.check("base: the same text listed for another file fails") do
  against_base(ONE, { BODY => "x = 1\n", "converge.rb" => LEAK, BASELINE => baseline(file: "converge.rb") }).size == 1
end
FleetTest.check("base: an equal or smaller baseline passes") do
  against_base(ONE, {}) == [] && against_base(TWO, ONE) == [] && against_base(ONE, { BODY => "x = 1\n", BASELINE => "{\"leaks\": []}\n" }) == []
end
FleetTest.check("base: a base without the file is skipped") do
  against_base({ BODY => "x = 1\n" }, ONE) == []
end
FleetTest.check("base: a revision that does not exist stops the linter") do
  LintTree.two_commits(ONE, {}, rev: "nope").start_with?("lint-cookbooks: cannot read --base nope")
end

# The step of job generators that runs the linter, in a repository whose HEAD is a
# merge commit or not; the tools are stand-ins and the linter prints its
# arguments. [output, success?]
WORKFLOW = ".github/workflows/test-setup.yml"
def guardrail_step(event, merge:)
  steps = YAML.load_file("#{FleetTest::ROOT}/#{WORKFLOW}")["jobs"]["generators"]["steps"].select { |s| s["run"].to_s.include?("./bin/lint-cookbooks") }
  raise "#{steps.size} steps run the linter" unless steps.size == 1 && steps[0]["env"] == { "EVENT" => "${{ github.event_name }}" }
  Dir.mktmpdir("fleet-lint") do |dir|
    %w[audit-cookbook-reachability lint-cookbooks check-host-configs].each do |tool|
      FleetTest.write_files(dir, { "bin/#{tool}" => "#!/bin/sh\necho \"#{tool}:$*\"\n" })
      File.chmod(0o755, "#{dir}/bin/#{tool}")
    end
    LintTree.git(dir, "init", "--quiet", "--initial-branch", "main")
    LintTree.git(dir, "commit", "--quiet", "--allow-empty", "--message", "base")
    LintTree.git(dir, "checkout", "--quiet", "-b", "topic")
    LintTree.git(dir, "commit", "--quiet", "--allow-empty", "--message", "change")
    if merge
      LintTree.git(dir, "checkout", "--quiet", "main")
      LintTree.git(dir, "merge", "--quiet", "--no-ff", "--message", "merge", "topic")
    end
    out, status = Open3.capture2e({ "EVENT" => event }, "bash", "-e", "-c", steps[0]["run"], chdir: dir)
    [out, status.success?]
  end
end
FleetTest.check("CI: a pull request run compares with the first parent, a push run has no base") do
  pr, pr_ok = guardrail_step("pull_request", merge: true)
  push, push_ok = guardrail_step("push", merge: false)
  pr_ok && push_ok && pr.include?("lint-cookbooks:--base HEAD^1\n") && push.include?("lint-cookbooks:\n")
end
FleetTest.check("CI: a pull request run that is not on a merge commit fails") do
  out, ok = guardrail_step("pull_request", merge: false)
  !ok && out.include?("not GitHub's merge commit")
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
  ["repository passes", "drop the include exemption", LINT, "    blank(out, arg[0], name.bytesize) if File.directory?", "    next if File.directory?"],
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
  ["CT name", "allow CT 104", LINT, "  | \\bCT[ ][1-9]\\d{2}\\b\n", ""],
  ["CT token", "allow ct104", LINT, "  | (?<![A-Za-z0-9])(?i:ct)[_-]?[1-9]\\d{2}(?![0-9])\n", ""],
  ["CT token", "match the case of CT", LINT, "(?i:ct)[_-]?", "(?:CT)[_-]?"],
  ["CT token", "allow a separator in ct-104", LINT, "(?i:ct)[_-]?", "(?i:ct)"],
  ["CT token", "ct may start inside a word", LINT, "(?<![A-Za-z0-9])(?i:ct)[_-]?", "(?i:ct)[_-]?"],
  ["CT token", "a ct104 number may be longer", LINT, "(?i:ct)[_-]?[1-9]\\d{2}(?![0-9])", "(?i:ct)[_-]?[1-9]\\d{2}"],
  ["CT path", "allow /lxc/104", LINT, "  | \\/lxc\\/[1-9]\\d{2}(?:\\.conf\\b|\\/)\n", ""],
  ["CT path", "allow /lxc/104.conf", LINT, "(?:\\.conf\\b|\\/)", "\\/"],
  ["CT path", "allow /lxc/104/", LINT, "(?:\\.conf\\b|\\/)", "\\.conf\\b"],
  ["IPv6", "allow the LAN prefix", LINT, "  | (?i:fd97:b085:767d:)\n", ""],
  ["IPv6", "match the case of the prefix", LINT, "(?i:fd97:b085:767d:)", "(?:fd97:b085:767d:)"],
  ["repository: an OS hostname", "allow the OS hostnames", LINT, "Regexp.union(OS_HOSTNAMES.map", "Regexp.union([].map"],
  ["OS hostnames", "read no override", LINT, "\"(?:hostname_override|aliases)\"", "\"(?:aliases)\""],
  ["OS hostnames", "read no alias", LINT, "\"(?:hostname_override|aliases)\"", "\"(?:hostname_override)\""],
  ["OS hostnames", "read commented rows", LINT, "File.readlines(HOST_PROFILE).grep_v(/\\A\\s*#/).join", "File.read(HOST_PROFILE)"],
  ["OS hostnames", "match their case", LINT, "/\#{Regexp.escape(h)}/i })", "/\#{Regexp.escape(h)}/ })"],
  ["OS hostnames", "one may start inside a word", LINT, "(?<![A-Za-z0-9])\#{Regexp.union", "\#{Regexp.union"],
  ["OS hostnames", "one may end inside a word", LINT, "/i })}(?![A-Za-z0-9])", "/i })}"],
  ["include: a host name in the ::recipe", "exempt the ::recipe part", LINT, "blank(out, arg[0], name.bytesize)", "blank(out, arg[0], arg[2].bytesize)"],
  ["base: a new leak", "ignore --base", LINT, "if BASE_REV && (base_text", "if false && (base_text"],
  ["base: a new leak", "accept a new entry", LINT, "    next if allowed <= before\n", "    next if allowed <= before || before.zero?\n"],
  ["base: one more copy", "accept a higher count", LINT, "    next if allowed <= before\n", "    next if before.positive?\n"],
  ["base: the same text", "compare the text only", LINT, "before = base_leaks.fetch(key, 0)", "before = base_leaks.select { |k, _| k[1] == key[1] }.values.sum"],
  ["base: an equal", "refuse an equal count", LINT, "    next if allowed <= before\n", "    next if allowed < before\n"],
  ["base: a base without", "take a missing file for an empty baseline", LINT, "  return if listed.empty?\n", "  return \"{\\\"leaks\\\": []}\" if listed.empty?\n"],
  ["base: a revision", "skip a revision that does not exist", LINT, "  abort \"lint-cookbooks: cannot read --base \#{rev}: \#{listed.strip}\" unless status.success?\n", "  return unless status.success?\n"],
  ["CI: a pull request run compares", "run the linter without its base", WORKFLOW, "./bin/lint-cookbooks \"${base[@]}\"", "./bin/lint-cookbooks"],
  ["CI: a pull request run compares", "compare a push run too", WORKFLOW, "        base=()\n        if [ \"$EVENT\" = pull_request ]; then\n          git rev-parse --verify --quiet 'HEAD^2^{commit}' > /dev/null || { echo \"HEAD is not GitHub's merge commit\"; exit 1; }\n          base=(--base 'HEAD^1')\n        fi\n        ./bin/audit", "        base=(--base 'HEAD^1')\n        ./bin/audit"],
  ["CI: a pull request run that is not", "accept any HEAD", WORKFLOW, "          git rev-parse --verify --quiet 'HEAD^2^{commit}' > /dev/null || { echo \"HEAD is not GitHub's merge commit\"; exit 1; }\n          base=(--base 'HEAD^1')\n        fi\n        ./bin/audit", "          base=(--base 'HEAD^1')\n        fi\n        ./bin/audit"],
  ["pct", "allow pct exec 104", LINT, "  | \\bpct\\s+[a-z]+\\s+[1-9]\\d{2}\\b\n", ""],
  ["numbers", "a ct_id may be longer", LINT, "\\b\\W{1,6}[1-9]\\d{2}\\b", "\\b\\W{1,6}[1-9]\\d{2}"],
  ["numbers", "a CT number may be longer", LINT, "\\bCT[ ][1-9]\\d{2}\\b", "\\bCT[ ][1-9]\\d{2}"],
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
  ["include: a name with no such", "exempt an include whose target does not exist", LINT, " if File.directory?(\"\#{dir}/\#{name}\")", ""],
  ["include: a name with no such", "look up include_role in cookbooks/", LINT, "\"include_role\" => \"roles\"", "\"include_role\" => \"cookbooks\""],
  ["include: an existing", "do not strip ::recipe", LINT, "name = arg[2].split(\"::\").first", "name = arg[2]"],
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
  ["baseline: a missing", "take a missing baseline for an empty one", LINT, "? File.read(LEAK_BASELINE) : \"\"", "? File.read(LEAK_BASELINE) : \"{\\\"leaks\\\": []}\""],
  ["encoding: UTF-8 recipes", "read recipes in the locale's encoding", LINT, "Encoding.default_external = Encoding::UTF_8",
   "Encoding.default_external = Encoding.default_external"],
  ["output: the scan summary comes before", "leave stdout buffered behind stderr", LINT, "$stdout.flush", "nil"],
], focus: true)
FleetTest.finish
