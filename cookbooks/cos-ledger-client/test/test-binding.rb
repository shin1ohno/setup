# frozen_string_literal: true
#
# Which hosts get which cos-ledger-client binding (binding.rb, design 13 M4w/M6/M11), run on the module the
# recipe evaluates, plus the mac_hosts pin in default.rb.
#
#   ruby cookbooks/cos-ledger-client/test/test-binding.rb [<binding.rb> [<default.rb>]]
#   ruby cookbooks/cos-ledger-client/test/test-binding.rb --mutations
#
# --mutations is the negative control: it removes each guard from a copy of binding.rb and requires this
# suite to FAIL on the copy (a work label, an unlisted Mac and a Linux host must each be caught).
require "rbconfig"
require "tmpdir"

DIR = File.expand_path("..", __dir__)
EXPECTED_MAC_HOSTS = [].freeze

MUTATIONS = [
  ["work label no longer selects the work boundary",
   "if WORK_LABELS.include?(label) || WORK_HOSTNAMES.include?(hostname) || boundary == \"work\"",
   "if WORK_HOSTNAMES.include?(hostname) || boundary == \"work\""],
  ["work boundary check removed", "return { kind: \"work\", backend: backend }\n", "nil\n"],
  ["unlisted Mac guard removed", "unless mac_hosts.include?(name)", "unless true"],
  ["Linux host treated as a Mac", "    if darwin\n", "    if true\n"],
  ["Mac binding not limited to darwin (label match on Linux)", "    if darwin\n", "    if darwin || mac_hosts.include?(label)\n"],
  ["Mac session name not host-qualified", "session_name: \"mac.\#{name}\"", "session_name: name"],
  ["Mac owner qualifier dropped", "owner_host: \"mac.\#{name}\"", "owner_host: nil"],
  ["work Mac binds without an explicit work_backend", "if darwin && work_backend.nil?", "if false"],
  # SH1-678 N1: the work backend is files unless sqlite is chosen explicitly.
  ["work backend defaults to sqlite", "DEFAULT_WORK_BACKEND = \"files\"", "DEFAULT_WORK_BACKEND = \"sqlite\""],
  ["explicit work_backend ignored", "backend = work_backend || DEFAULT_WORK_BACKEND", "backend = DEFAULT_WORK_BACKEND"],
  ["work_backend validation removed", "unless WORK_BACKENDS.include?(backend)", "unless true"],
  # SH1-687: the blobs option (M10).
  ["a hand-set blobs option is dropped when the attribute is unset",
   "return (existing.is_a?(Hash) ? existing : nil) if attribute.nil?", "return nil if attribute.nil?"],
  ["a non-Hash existing blobs value is kept", "existing.is_a?(Hash) ? existing : nil", "existing"],
  ["blobs false no longer removes the option", "return nil if attribute == false\n", "\n"],
  ["a non-Hash blobs attribute is accepted", "unless attribute.is_a?(Hash)", "unless true"],
  ["an unknown blobs field is accepted", "unless unknown.empty?", "unless true"],
  ["any blobs store is accepted", "unless BLOB_STORES.include?(value[\"store\"])", "unless true"],
  ["a work host may render blobs store s3", "if kind == \"work\" && value[\"store\"] != \"local\"", "if false"],
].freeze

if ARGV.first == "--mutations"
  source = File.read(File.join(DIR, "binding.rb"), encoding: "UTF-8")
  failures = 0
  MUTATIONS.each do |name, from, to|
    abort "mutation #{name.inspect}: anchor not found exactly once" unless source.scan(from).size == 1
    Dir.mktmpdir("cos-ledger-binding") do |tmp|
      path = File.join(tmp, "binding.rb")
      File.write(path, source.sub(from) { to }, encoding: "UTF-8")
      out = IO.popen([RbConfig.ruby, __FILE__, path, File.join(DIR, "default.rb")], err: [:child, :out], &:read)
      # Caught only by a failing check, not by a crash or a load error of the mutated copy.
      caught = !$?.success? && out =~ /^FAIL / && out =~ /^\d+ passed, [1-9]\d* failed$/
      failures += 1 unless caught
      first = out.lines.grep(/\AFAIL/).first.to_s.strip
      puts "#{caught ? "caught " : "MISSED "} #{name}#{caught ? " — #{first}" : ""}"
    end
  end
  puts "#{MUTATIONS.size - failures}/#{MUTATIONS.size} mutations caught"
  exit(failures == 0 ? 0 : 1)
end

binding_path = ARGV[0] || File.join(DIR, "binding.rb")
default_path = ARGV[1] || File.join(DIR, "default.rb")
eval(File.read(binding_path, encoding: "UTF-8"), TOPLEVEL_BINDING, binding_path) # rubocop:disable Security/Eval

$pass = 0
$fail = 0
def check(name)
  if yield
    $pass += 1
    puts "ok   #{name}"
  else
    $fail += 1
    puts "FAIL #{name}"
  end
rescue StandardError => e
  $fail += 1
  puts "FAIL #{name}: #{e.class}: #{e.message}"
end

def decide(label:, hostname:, darwin:, mac_hosts:, dual_hosts: %w[pro-dev], boundary: nil, work_backend: nil)
  CosLedgerClientBinding.decide(label: label, hostname: hostname, darwin: darwin, boundary: boundary,
                                dual_hosts: dual_hosts, mac_hosts: mac_hosts, work_backend: work_backend)
end

text = File.read(default_path, encoding: "UTF-8")
assignments = text.scan(/^mac_hosts = %w\[([^\]]*)\]$/)
mac_hosts = assignments.size == 1 ? assignments.first.first.split : nil
puts "     mac_hosts: #{mac_hosts.inspect}"
check("mac_hosts is assigned once, as a %w[] literal") { assignments.size == 1 }
check("mac_hosts lists exactly #{EXPECTED_MAC_HOSTS.inspect} (no Mac is bound before its canary)") do
  mac_hosts == EXPECTED_MAC_HOSTS
end
check("default.rb decides through CosLedgerClientBinding.decide with mac_hosts and dual_hosts") do
  text.include?("ledger_binding = ::CosLedgerClientBinding.decide(") &&
    text.include?("dual_hosts: dual_hosts, mac_hosts: mac_hosts")
end
check("default.rb passes the work_backend attribute to the decision") do
  text.include?("work_backend: node.dig(:cos_ledger_client, :work_backend),\n)")
end
# SH1-678 N1: the recipe takes the work backend from the binding; it has no sqlite default of its own.
check("default.rb takes the work backend from the binding decision (no sqlite default in the recipe)") do
  text.include?("work_backend = ledger_binding[:backend] if work") && !text.include?('|| "sqlite"')
end
check("default.rb returns before any resource for a skipped host") do
  text =~ /^if ledger_binding\[:kind\] == "skip"\n.*\n  return\nend$/
end

# The list as it is today: every Mac is skipped and keeps files.
%w[neo mini].each do |mac|
  check("#{mac} is skipped while mac_hosts is #{mac_hosts.inspect}") do
    decide(label: mac == "neo" ? "neo" : nil, hostname: mac == "neo" ? "ohnos-macbook" : "mini", darwin: true,
           mac_hosts: mac_hosts || [])[:kind] == "skip"
  end
end

listed = %w[neo mini]
neo = decide(label: "neo", hostname: "ohnos-macbook", darwin: true, mac_hosts: listed)
check("listed neo (label) renders the personal Mac binding") { neo[:kind] == "personal" && neo[:platform] == "darwin" }
check("neo: session mac.neo, owner_host mac.neo") { neo[:session_name] == "mac.neo" && neo[:owner_host] == "mac.neo" }
check("neo: aws login profile default, no timer, backend files") do
  neo[:source_profile] == "default" && neo[:timer] == false && neo[:backend] == "files"
end
mini = decide(label: nil, hostname: "mini", darwin: true, mac_hosts: listed)
check("listed mini (hostname, no label) is mac.mini") do
  mini[:kind] == "personal" && mini[:session_name] == "mac.mini" && mini[:owner_host] == "mac.mini"
end
check("neo and mini never share an owner qualifier") { neo[:owner_host] != mini[:owner_host] }
check("a listed Mac in dual_hosts gets backend dual") do
  decide(label: "neo", hostname: "x", darwin: true, mac_hosts: listed, dual_hosts: %w[pro-dev neo])[:backend] == "dual"
end

# Negative controls: none of these may get the personal Mac binding.
[["work-pro (label)", "work-pro", "dgyk09tw31"], ["work-pro (hostname only)", nil, "dgyk09tw31"],
 ["sh1-cloud", "sh1-cloud", "sh1-dev-instance-1"], ["work-claude", "work-claude", "work-claude"]].each do |name, l, h|
  all_listed = [*listed, "work-pro", "work-claude", "sh1-cloud", "dgyk09tw31"]
  check("#{name} on darwin with work_backend set is the work boundary even when listed in mac_hosts") do
    decide(label: l, hostname: h, darwin: true, mac_hosts: all_listed, work_backend: "sqlite")[:kind] == "work"
  end
  # darwin.rb includes the cookbook (M11): without the attribute a work Mac is skipped, never personal and
  # never flipped to SQLite.
  check("#{name} on darwin without work_backend is skipped (stays on files), even when listed in mac_hosts") do
    decide(label: l, hostname: h, darwin: true, mac_hosts: all_listed)[:kind] == "skip"
  end
  # SH1-678 N1 changed the default's meaning: without the attribute a Linux work host is the work boundary on
  # backend "files" (it was "sqlite", the M4w flip); sqlite needs work_backend "sqlite" explicitly.
  check("#{name} on Linux without the attribute is the work boundary on backend files (sqlite is never a default)") do
    b = decide(label: l, hostname: h, darwin: false, mac_hosts: all_listed)
    b[:kind] == "work" && b[:backend] == "files"
  end
  check("#{name} on Linux with work_backend sqlite is the work boundary on backend sqlite") do
    b = decide(label: l, hostname: h, darwin: false, mac_hosts: all_listed, work_backend: "sqlite")
    b[:kind] == "work" && b[:backend] == "sqlite"
  end
  check("#{name} on darwin with work_backend files is the work boundary on backend files") do
    b = decide(label: l, hostname: h, darwin: true, mac_hosts: all_listed, work_backend: "files")
    b[:kind] == "work" && b[:backend] == "files"
  end
end
check("a work_backend other than files or sqlite is refused") do
  %w[dual remote Files].all? do |value|
    decide(label: "sh1-cloud", hostname: "sh1-dev-instance-1", darwin: false, mac_hosts: [], work_backend: value)
    false
  rescue RuntimeError
    true
  end
end
check("the boundary attribute work wins over a listed Mac (with work_backend set)") do
  decide(label: "neo", hostname: "x", darwin: true, mac_hosts: listed, boundary: "work",
         work_backend: "files")[:kind] == "work"
end
check("the boundary attribute work on a listed Mac without work_backend is skipped, not personal") do
  decide(label: "neo", hostname: "x", darwin: true, mac_hosts: listed, boundary: "work")[:kind] == "skip"
end
[["pro", "pro"], [nil, "studio"], [nil, "neo2"], ["air", "air"]].each do |l, h|
  check("unlisted Mac #{(l || h).inspect} is skipped (stays on files)") do
    decide(label: l, hostname: h, darwin: true, mac_hosts: listed)[:kind] == "skip"
  end
end
linux = decide(label: nil, hostname: "pro-dev", darwin: false, mac_hosts: [*listed, "pro-dev"])
check("Linux pro-dev never gets the Mac binding, even if named in mac_hosts") do
  linux[:kind] == "personal" && linux[:platform] == "linux" && linux[:owner_host].nil? && linux[:mac].nil?
end
check("Linux pro-dev keeps session pro-dev, the fleet profile, the timer and backend dual") do
  linux[:session_name] == "pro-dev" && linux[:source_profile].nil? && linux[:timer] && linux[:backend] == "dual"
end
check("a Linux host labelled like a Mac (neo) gets no owner qualifier") do
  b = decide(label: "neo", hostname: "neo", darwin: false, mac_hosts: listed)
  b[:platform] == "linux" && b[:owner_host].nil? && b[:session_name] == "neo"
end
check("air is skipped on Linux") { decide(label: "air", hostname: "air", darwin: false, mac_hosts: listed)[:kind] == "skip" }
check("a listed Mac name that is not a host label is refused") do
  begin
    decide(label: "Bad Name", hostname: "x", darwin: true, mac_hosts: ["Bad Name"])
    false
  rescue RuntimeError
    true
  end
end

# The config generator itself (the render_config heredoc in default.rb), fed an SSM value of the deployed
# shape, with the arguments the recipe passes for a listed Mac and for pro-dev.
require "json"
require "open3"
heredoc = text[/^render_config = <<~PY\.strip\n(.*?)^PY$/m, 1]
check("default.rb has the render_config generator") { heredoc }
if heredoc
  script = heredoc.gsub(/^  /, "")
  ssm = JSON.generate("functions" => { "control" => "https://c", "read" => "https://r", "work" => "https://w" },
                      "region" => "ap-northeast-1", "roles" => { "controller" => "arn:c" })
  render = lambda do |*args|
    out, status = Open3.capture2("python3", "-I", "-c", script, *args, stdin_data: ssm)
    status.success? ? JSON.parse(out) : nil
  end
  mac = render.call(*[neo[:source_profile], neo[:session_name], neo[:backend], neo[:owner_host]].compact.map(&:to_s))
  check("a listed Mac's rendered config: personal, session mac.neo, profile default, owner_host mac.neo") do
    mac && mac["boundary"] == "personal" && mac["session_name"] == "mac.neo" &&
      mac["source_profile"] == "default" && mac["owner_host"] == "mac.neo" && mac["backend"] == "files" &&
      mac["urls"]["control"] == "https://c"
  end
  dev = render.call("pve-bootstrap-ssm", "pro-dev", "dual")
  check("pro-dev's rendered config has no owner_host (its ids stay unqualified)") do
    dev && !dev.key?("owner_host") && dev["session_name"] == "pro-dev" && dev["backend"] == "dual"
  end
end
check("the recipe passes owner_host to the generator only when the binding has one") do
  text.include?('owner_host_arg = ledger_binding[:owner_host] ? " #{ledger_binding[:owner_host]}" : ""') &&
    text.include?("\#{session_name} \#{backend}\#{owner_host_arg} >")
end

# The blobs option (M10, SH1-687): binding.rb blobs_option, and the recipe's use of it.
hand = { "store" => "local", "dir" => "/srv/blobs", "limit" => 4096 }
def blobs(attribute, existing, kind = "work")
  CosLedgerClientBinding.blobs_option(attribute: attribute, existing: existing, kind: kind)
end

def refused?
  yield
  false
rescue RuntimeError
  true
end
check("blobs unset keeps a hand-set option (work and personal)") do
  blobs(nil, hand) == hand && blobs(nil, hand, "personal") == hand
end
check("blobs unset with no option, or a non-Hash one, renders none") do
  blobs(nil, nil).nil? && blobs(nil, "local").nil? && blobs(nil, ["local"]).nil?
end
check("blobs false removes even a hand-set option") { blobs(false, hand).nil? && blobs(false, nil, "personal").nil? }
check("a blobs attribute wins over a hand-set option, with string keys") do
  blobs({ store: "local", limit: 1024 }, hand) == { "store" => "local", "limit" => 1024 }
end
check("a personal host may render the s3 store") { blobs({ "store" => "s3" }, nil, "personal") == { "store" => "s3" } }
check("a work host refuses the s3 store") { refused? { blobs({ "store" => "s3" }, nil) } }
check("an unknown blobs field is refused") { refused? { blobs({ "store" => "local", "bucket" => "b" }, nil, "personal") } }
check("a blobs store other than local or s3 is refused") do
  [nil, "S3", "dynamodb"].all? { |store| refused? { blobs({ "store" => store }, nil, "personal") } }
end
check("a blobs attribute that is not a Hash is refused") do
  ["local", true, ["local"]].all? { |value| refused? { blobs(value, nil, "personal") } }
end
check("default.rb asks blobs_option with the attribute, the existing value and the binding kind") do
  text.include?("::CosLedgerClientBinding.blobs_option(attribute: node.dig(:cos_ledger_client, :blobs),") &&
    text.include?("existing: existing_blobs, kind: ledger_binding[:kind])")
end
check("default.rb carries the decided blobs into the rewritten work config") do
  text.include?('work_config["blobs"] = blobs if blobs')
end

# The personal hosts' in-place setter (the set_backend heredoc), run on a config file.
setter = text[/^set_backend = <<~PY\.strip\n(.*?)^PY$/m, 1]
check("default.rb has the set_backend setter") { setter }
if setter
  script = setter.gsub(/^  /, "")
  Dir.mktmpdir("cos-ledger-setter") do |dir|
    path = File.join(dir, "config.json")
    apply = lambda do |backend, value|
      system("python3", "-I", "-c", script, path, backend, JSON.generate(value)) && JSON.parse(File.read(path))
    end
    File.write(path, JSON.generate("backend" => "files", "boundary" => "personal", "urls" => { "control" => "c" }))
    set = apply.call("dual", "store" => "s3")
    check("the setter sets backend and blobs and keeps every other field") do
      set == { "backend" => "dual", "blobs" => { "store" => "s3" }, "boundary" => "personal", "urls" => { "control" => "c" } }
    end
    # Mode and inode through python3 (lint-cookbooks flags File.stat in any .rb under cookbooks/).
    stat = -> { IO.popen(["python3", "-I", "-c", "import os,sys; s=os.lstat(sys.argv[1]); print(oct(s.st_mode & 0o777), s.st_ino)", path], &:read).split }
    check("the setter keeps the file mode 0600") { stat.call.first == "0o600" }
    before = stat.call.last
    check("the setter leaves a config that already matches untouched") do
      apply.call("dual", "store" => "s3") == set && stat.call.last == before
    end
    check("the setter removes blobs for null") do
      apply.call("dual", nil) == { "backend" => "dual", "boundary" => "personal", "urls" => { "control" => "c" } }
    end
  end
end
check("the recipe passes the decided blobs to the setter and to its not_if as one shell word") do
  text.scan("\#{config_path} \#{backend} \#{blobs_json}\"\n").size == 2 &&
    text.include?("(sys.argv[2], json.loads(sys.argv[3]))") &&
    text.include?(%q(blobs_json = "'#{JSON.generate(blobs).gsub("'") { "'\\\\''" }}'"))
end

puts "#{$pass} passed, #{$fail} failed"
exit($fail == 0 ? 0 : 1)
