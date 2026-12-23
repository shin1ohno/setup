# frozen_string_literal: true
#
# bin/fleet-plan check-identity (role split phase 5, S5-3): the `ip` rows of
# host-profile's fleet table against the inventory, on this tree's table and on
# synthetic inventories. Also the default source of fleet-plan, which is the
# pinned inventory. Ends with positive controls.
#
#   ruby test/fleet/check_identity_test.rb
require "base64"
require "digest"
require "zlib"
require_relative "helper"

TABLE = File.read("#{FleetTest::ROOT}/cookbooks/host-profile/default.rb")
IPS = TABLE.scan(/^\s+"([\w-]+)" => \{[^}]*"ip" => "([\d.]+)"/).to_h

# An inventory that holds the rows' machines, with `ips` in place of their addresses.
def inventory(dir, ips)
  body = FleetTest.fixture("inventory-scrape.json")
  ips.each { |label, ip| body["machines"][label] = body["machines"]["host-b"].merge("ip" => ip) }
  path = "#{dir}/inventory.json"
  File.write(path, JSON.generate(body))
  path
end

def check_identity(ips, *more)
  Dir.mktmpdir { |dir| FleetTest.run("bin/fleet-plan", "check-identity", "--inventory", inventory(dir, ips), *more) }
end

FleetTest.check("the table under test has the three Elasticsearch nodes") { IPS.keys.sort == %w[es-0 es-1 es-2] }
FleetTest.check("the same addresses: exit 0, naming every node checked") do
  out, _err, st = check_identity(IPS)
  st.success? && IPS.keys.all? { |l| out.include?(l) }
end
IPS.each_key do |label|
  FleetTest.check("another address of #{label}: exit 1, naming only it, without an address") do
    out, err, st = check_identity(IPS.merge(label => "198.51.100.99"))
    !st.success? && out == "differs\t#{label}\tip\n" && !(out + err).match?(/\d+\.\d+\.\d+\.\d+/)
  end
end
FleetTest.check("a node the inventory lacks: exit 1, saying so") do
  out, _err, st = check_identity(IPS.reject { |l, _| l == "es-1" })
  !st.success? && out == "differs\tes-1\tnot in the inventory\n"
end
FleetTest.check("a node without an ip in the inventory: exit 1") do
  out, _err, st = check_identity(IPS.merge("es-2" => nil))
  !st.success? && out == "differs\tes-2\tip\n"
end
FleetTest.check("a table without any ip is refused: the check would compare nothing") do
  Dir.mktmpdir do |dir|
    FileUtils.mkdir_p("#{dir}/host-profile")
    File.write("#{dir}/host-profile/default.rb", "fleet = {\n  \"other\" => {},\n}\n")
    _out, err, st = check_identity(IPS, "--cookbooks-dir", dir)
    !st.success? && err.include?("no row")
  end
end

# The default source: the version fleet/pin.json names, with a stand-in for aws.
def pinned(dir, body, *args)
  gz = Zlib.gzip(body, level: 9)
  envelope = { "format" => "fleet-inventory", "schema" => 3, "encoding" => "gzip+base64",
               "sha256" => Digest::SHA256.hexdigest(body), "body" => Base64.strict_encode64(gz) }
  pin = JSON.parse(File.read("#{FleetTest::ROOT}/fleet/pin.json"))
  pin["inventory"].merge!("version" => 41, "schema" => 3, "sha256" => Digest::SHA256.hexdigest(body), "bytes" => body.bytesize)
  File.write("#{dir}/pin.json", JSON.generate(pin))
  File.write("#{dir}/value", JSON.generate(envelope))
  FileUtils.mkdir_p("#{dir}/bin")
  File.write("#{dir}/bin/aws", "#!/bin/sh\necho \"$*\" >> #{dir}/calls\ncat #{dir}/value\n")
  File.chmod(0o755, "#{dir}/bin/aws")
  out, err, st = Open3.capture3({ "PATH" => "#{dir}/bin:#{ENV["PATH"]}" }, RbConfig.ruby, "#{FleetTest::ROOT}/bin/fleet-plan", *args, "--pin", "#{dir}/pin.json")
  [out, err, st, File.exist?("#{dir}/calls") ? File.read("#{dir}/calls") : ""]
end
SCRAPE = File.read("#{FleetTest::FIXTURES}/inventory-scrape.json")
GOLDEN = File.read("#{FleetTest::ROOT}/test/fleet/golden/node-synthetic.json")
FleetTest.check("without a source, targets reads the pinned version and equals the golden file") do
  Dir.mktmpdir do |dir|
    out, err, st, calls = pinned(dir, SCRAPE, "targets", "node-metrics", "--file-sd")
    puts err unless st.success?
    st.success? && out == GOLDEN && calls.include?("--name /host-registry/inventory:41 ") && calls.lines.size == 1
  end
end
FleetTest.check("--pinned says the same as no source") do
  Dir.mktmpdir do |dir|
    out, _err, st, = pinned(dir, SCRAPE, "targets", "node-metrics", "--file-sd", "--pinned")
    st.success? && out == GOLDEN
  end
end
FleetTest.check("check-scrape on the inventory: exit 1 for a pushed machine nothing scrapes, with the way to fix it") do
  Dir.mktmpdir do |dir|
    body = JSON.parse(SCRAPE)
    body["machines"]["host-i"]["converge"] = { "mode" => "push", "user" => "root" }
    out, err, st, = pinned(dir, JSON.generate(body), "check-scrape", "--prometheus", "#{FleetTest::FIXTURES}/prometheus-synthetic.yml",
                           "--policy", "#{FleetTest::FIXTURES}/host-policy-synthetic.json", "--alerts-dir", "#{FleetTest::FIXTURES}/alerts")
    !st.success? && out.include?("unscraped\thost-i\tkind") && err.include?("re-pin")
  end
end
FleetTest.check("two sources are a usage error") do
  _out, err, st = FleetTest.run("bin/fleet-plan", "check-scrape", "--pinned", "--ssm")
  !st.success? && err.include?("usage:")
end
FleetTest.check("--push-set beside an inventory is a usage error, for every command that could ignore it") do
  hosts = "#{FleetTest::FIXTURES}/hosts-synthetic.json"
  %w[table where targets check-scrape].all? do |command|
    [[], ["--pinned"], ["--inventory", "#{FleetTest::FIXTURES}/inventory-scrape.json"]].all? do |source|
      Dir.mktmpdir do |dir|
        _out, err, st, calls = pinned(dir, SCRAPE, command, *source, "--push-set", hosts)
        !st.success? && err.include?("usage:") && calls.empty?
      end
    end
  end
end
FleetTest.check("--push-set still goes with the phase 2 registry") do
  _out, err, st = FleetTest.run("bin/fleet-plan", "table", "--registry", "#{FleetTest::FIXTURES}/registry-synthetic.json",
                                "--push-set", "#{FleetTest::FIXTURES}/hosts-synthetic.json")
  puts err unless st.success?
  st.success?
end
FleetTest.check("check-identity does not take the phase 2 registry") do
  _out, err, st = FleetTest.run("bin/fleet-plan", "check-identity", "--registry", "#{FleetTest::FIXTURES}/registry-synthetic.json")
  !st.success? && err.include?("usage:")
end

# The CI steps that run both checks against the real pin.
FleetTest.check("ssm-validation runs check-scrape and check-identity against the pin") do
  steps = YAML.load_file("#{FleetTest::ROOT}/.github/workflows/ssm-validation.yml")["jobs"].values.flat_map { |j| j["steps"] || [] }
  runs = steps.map { |s| s["run"].to_s.lines.reject { |l| l =~ /\A\s*#/ }.join }.join("\n")
  ["ruby bin/fleet-plan check-scrape --pinned", "ruby bin/fleet-plan check-identity --pinned"].all? { |c| runs.include?(c) } && !runs.include?("--ssm")
end

FleetTest.check("fleet-plan reads the repository's UTF-8 alert and config files whatever the caller's locale (LC_ALL=C)") do
  out, err, st = Open3.capture3({ "LC_ALL" => "C", "LANG" => "C" }, RbConfig.ruby, "#{FleetTest::ROOT}/bin/fleet-plan",
                                "targets", "node-metrics", "--inventory", "#{FleetTest::FIXTURES}/inventory-synthetic.json")
  puts "     #{err.lines.first}" unless st.success?
  st.success? && out.lines.grep(/:9100$/).any?
end

tool = "bin/fleet-plan"
FleetTest.positive_controls(__FILE__, [
  ["another address of es-0", "compare nothing", tool, "machines[label] && machines[label][\"ip\"] == rows[label][\"ip\"]", "true"],
  ["a node the inventory lacks", "accept a node the inventory lacks", tool, "machines[label] && machines[label][\"ip\"] == rows[label][\"ip\"]",
   "machines[label].nil? || machines[label][\"ip\"] == rows[label][\"ip\"]"],
  ["another address of es-0", "print a difference and exit 0", tool, "in cookbooks/host-profile differ from the inventory\"\n      exit 1\n",
   "in cookbooks/host-profile differ from the inventory\"\n"],
  ["a table without any ip is refused", "accept a table without an ip", tool, "with the last one\" if rows.empty?", "with the last one\" if false"],
  ["without a source, targets reads", "no default source", tool, "opts[:pinned] = true if sources.empty?", "abort parser.banner if sources.empty?"],
  ["two sources are a usage error", "accept two sources", tool, "when \"table\", *SCRAPE_COMMANDS\n  abort parser.banner if sources.size > 1\n", "when \"table\", *SCRAPE_COMMANDS\n"],
  ["--push-set beside an inventory", "ignore --push-set beside an inventory", tool, "  abort parser.banner if opts[:push_set_given] && !opts[:registry] && !opts[:ssm]\n", ""],
  ["--push-set still goes with", "refuse --push-set beside the registry", tool, "if opts[:push_set_given] && !opts[:registry] && !opts[:ssm]", "if opts[:push_set_given]"],
  ["ssm-validation runs check-scrape", "let ssm-validation read the registry", ".github/workflows/ssm-validation.yml", "check-scrape --pinned", "check-scrape --ssm"],
  ["ssm-validation runs check-scrape", "drop the check-identity step", ".github/workflows/ssm-validation.yml", "        ruby bin/fleet-plan check-identity --pinned\n", "        true\n"],
  ["whatever the caller's locale", "read the alert and config files in the caller's locale", tool, "Encoding.default_external = Encoding::UTF_8\n", ""],
], focus: true)
FleetTest.finish
