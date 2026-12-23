# frozen_string_literal: true
#
# The pin (bin/fleet-pin, lib/fleet/pin.rb): T4-9, the offline checks on both
# files, T4-10, the tool that writes them, and T4-12, the paths a self-heal
# pull request may not change, of the role split plan (section 5.4, with
# revision 1 and acceptance notes 1, B8 and B9).
#
# Each case builds a seat in a temporary directory: a setup clone with this
# tree's tools and roles and synthetic shims, a home-monitor clone with a
# synthetic devices.json (both real git repositories), and stand-ins on PATH
# for aws, curl, hostname and terraform. The fake aws answers as the operator's
# admin user unless the call names the seat's profile. Positive controls at the
# end, each tied to the one case that must fail.
#
#   ruby test/fleet/pin_test.rb
require_relative "helper"
require "digest"
require "pty"
require "stringio"
require "yaml"
require "zlib"
load "#{__dir__}/fake-terraform"

FleetTest.load_lib
PIN = "fleet/pin.json"
SUMMARY = "fleet/pinned-roles.json"
ACCOUNT = "arn:aws:iam::123456789012"
GIT_ENV = { "GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_SYSTEM" => "/dev/null", "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@example.invalid",
            "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@example.invalid" }.freeze

RENDER = <<~'SH'
  #!/usr/bin/env bash
  # Stands in for home-monitor's script: the same arguments and output.
  set -euo pipefail
  [[ "$1" == "--repo" ]]
  tmp="$(mktemp -d)"
  mkdir "$tmp/contracts"
  for f in contracts/devices.json contracts/role-catalog.json inventory-body.tf; do git -C "$2" show "$3:$f" > "$tmp/$f"; done
  echo "render-inventory: terraform 0.0.0" >&2
  terraform -chdir="$tmp" console | base64 -d
SH
FAKES = {
  "aws" => <<~'SH',
    #!/bin/sh
    printf '%s\n' "$*" >> "$FAKE/aws-calls"
    case "$*" in *"--profile pve-bootstrap-ssm"*) who=seat ;; *) who=default ;; esac
    case "$1 $2" in
      "sts get-caller-identity") cat "$FAKE/sts-$who.json" ;;
      "ssm get-parameter") cat "$FAKE/version-${4##*:}.json" ;;
      "ssm get-parameter-history") cat "$FAKE/history.json" ;;
      *) exit 64 ;;
    esac
  SH
  "curl" => "#!/bin/sh\nprintf '%s\\n' \"$*\" >> \"$FAKE/curl-calls\"\ncat \"$FAKE/metrics\"\n",
  "hostname" => "#!/bin/sh\ncat \"$FAKE/hostname\"\n",
}.freeze

def sh(dir, *cmd)
  out, st = Open3.capture2e(GIT_ENV, *cmd, chdir: dir)
  raise "#{cmd.join(" ")}: #{out}" unless st.success?
  out.strip
end

def deep(obj)
  JSON.parse(JSON.generate(obj))
end

class Seat
  attr_reader :dir, :setup, :home, :fake

  def initialize(dir)
    @dir = dir
    @setup = "#{dir}/setup"
    @home = "#{dir}/home-monitor"
    @fake = "#{dir}/fake"
  end

  # host-a is the canary, the dev workstation and the seat. host-g sets an
  # optional parameter that has no default.
  def self.machines
    @machines ||= FleetTest.fixture("inventory-synthetic.json")["machines"].tap do |m|
      m["host-g"]["roles"] << { "role" => "lxc-base", "params" => { "apt_upgrades_mode" => "auto" } }
    end
    deep(@machines)
  end

  def create
    FileUtils.mkdir_p([setup, "#{home}/contracts", "#{home}/scripts", "#{fake}/bin", "#{dir}/tmp"])
    %w[bin/fleet-pin bin/fleet-plan lib/fleet roles cookbooks/ssh-keys/files/aws-config.json .github/workflows].each do |rel|
      FileUtils.mkdir_p(File.dirname("#{setup}/#{rel}"))
      FileUtils.cp_r("#{FleetTest::ROOT}/#{rel}", "#{setup}/#{rel}")
    end
    bind(Seat.machines)
    [setup, home].each { |repo| sh(repo, "git", "init", "-q", "-b", "main") }
    commit(setup, "base")
    sh(setup, "git", "update-ref", "refs/remotes/origin/main", "HEAD")

    FAKES.each { |name, text| script("#{fake}/bin/#{name}", text) }
    FileUtils.cp("#{FleetTest::ROOT}/test/fleet/fake-terraform", "#{fake}/bin/terraform")
    script("#{home}/scripts/render-inventory.sh", RENDER)
    File.write("#{home}/contracts/role-catalog.json", File.read("#{setup}/roles/catalog.json"))
    File.write("#{home}/contracts/role-catalog.lock.json", JSON.generate("setup_commit" => sh(setup, "git", "rev-parse", "HEAD")))
    File.write("#{home}/inventory-body.tf", "# synthetic\n")
    File.write("#{fake}/hostname", "host-a\n")
    caller_is("user/fleet/host-a")
    File.write("#{fake}/sts-default.json", JSON.generate("Arn" => "#{ACCOUNT}:user/admin"))
    File.write("#{fake}/history.json", JSON.generate("Parameters" => []))
    publish(7, Seat.machines)
    self
  end

  def script(path, text)
    File.write(path, text)
    File.chmod(0o755, path)
  end

  def commit(repo, message)
    sh(repo, "git", "add", "-A")
    sh(repo, "git", "commit", "-q", "--allow-empty", "-m", message)
    sh(repo, "git", "rev-parse", "HEAD")
  end

  # Shims and hosts.json that give these machines the same slices.
  def bind(machines)
    FleetTest.write_files(setup, FleetTest.shim_binding({ "machines" => machines }, Dir.glob("#{setup}/roles/*/role.json").map { |f| JSON.parse(File.read(f)) }))
  end

  def caller_is(resource)
    File.write("#{fake}/sts-seat.json", JSON.generate("Arn" => "#{ACCOUNT}:#{resource}"))
  end

  # A home-monitor commit with these machines, pushed but not applied.
  def push(machines, **top)
    File.write("#{home}/contracts/devices.json", JSON.pretty_generate({ "version" => 3, "devices" => machines }.merge(top.transform_keys(&:to_s))) + "\n")
    sha = commit(home, "devices")
    sh(home, "git", "update-ref", "refs/remotes/origin/main", "HEAD")
    sha
  end

  def rendered
    FakeTerraform.render(*%w[contracts/devices.json contracts/role-catalog.json inventory-body.tf].map { |f| File.binread("#{home}/#{f}") })
  end

  # The same commit, applied: SSM version n. Returns the body bytes.
  def publish(n, machines, **top)
    push(machines, **top)
    put(n, rendered)
  end

  # An SSM version with exactly this body, whoever wrote it.
  def put(n, body, **envelope)
    schema = JSON.parse(body)["schema"]
    gz = StringIO.new("".b)
    Zlib::GzipWriter.new(gz).tap { |w| w.write(body) }.close
    value = { "body" => [gz.string].pack("m0"), "encoding" => "gzip+base64", "format" => "fleet-inventory", "schema" => schema,
              "sha256" => Digest::SHA256.hexdigest(body) }.merge(envelope.transform_keys(&:to_s))
    File.write("#{fake}/version-#{n}.json", JSON.generate("Parameter" => { "Version" => n, "Value" => JSON.generate(value) }))
    history = JSON.parse(File.read("#{fake}/history.json"))
    history["Parameters"] << { "Version" => n, "LastModifiedDate" => "2026-01-0#{n}T00:00:00Z", "LastModifiedUser" => "#{ACCOUNT}:user/admin" }
    File.write("#{fake}/history.json", JSON.generate(history))
    body
  end

  def env
    GIT_ENV.merge("PATH" => "#{fake}/bin:#{ENV.fetch("PATH")}", "FAKE" => fake, "TMPDIR" => "#{dir}/tmp")
  end

  def command(args)
    online = args.empty? || args.include?("--version") || args.include?("--render")
    [RbConfig.ruby, "#{setup}/bin/fleet-pin", *args, *(online ? ["--home-monitor", home] : [])]
  end

  # [exit status, output] without a terminal.
  def run(*args)
    out, st = Open3.capture2e(env, *command(args), stdin_data: "")
    [st.exitstatus, out]
  end

  # The same on a terminal, where the operator types `answer` at the prompt.
  def type(answer, *args)
    out = +""
    PTY.spawn(env, *command(args)) do |reader, writer, pid|
      begin
        loop do
          out << reader.readpartial(4096)
          next unless answer && out.include?("Type the version number")
          writer.puts(answer)
          answer = nil
        end
      rescue EOFError, Errno::EIO
        Process.wait(pid)
      end
    end
    [$?.exitstatus, out.delete("\r")]
  end

  def pin_file
    "#{setup}/#{PIN}"
  end

  def written?
    File.exist?(pin_file) || File.exist?("#{setup}/#{SUMMARY}")
  end

  def pin
    JSON.parse(File.read(pin_file))
  end

  def summary
    JSON.parse(File.read("#{setup}/#{SUMMARY}"))
  end

  # A pair of files written by hand, consistent with each other; the block may
  # edit the pin and the summary before the digests are computed.
  def hand_write(n)
    # Decoded here: the case may be about a schema this tree does not accept.
    envelope = JSON.parse(JSON.parse(File.read("#{fake}/version-#{n}.json"))["Parameter"]["Value"])
    bytes = Zlib.gunzip(envelope["body"].unpack1("m0"))
    decoded = { "bytes" => bytes, "sha256" => envelope["sha256"], "body" => JSON.parse(bytes) }
    sum = Fleet::Pin.summary(decoded)
    pin = Fleet::Pin.build(version: n, decoded: decoded, commit: sh(home, "git", "rev-parse", "HEAD"), roles_bytes: "")
    yield(pin, sum) if block_given?
    write_pair(pin, sum)
  end

  def write_pair(pin, sum)
    FileUtils.mkdir_p("#{setup}/fleet")
    File.write("#{setup}/#{SUMMARY}", JSON.pretty_generate(Fleet::Pin.sorted(sum), indent: " ") + "\n")
    File.write(pin_file, JSON.pretty_generate(pin.merge("pinned_roles_sha256" => Digest::SHA256.file("#{setup}/#{SUMMARY}").hexdigest)) + "\n")
  end

  # Commits the current pin as main's and moves origin/main there.
  def merge(message = "pin")
    sha = commit(setup, message)
    sh(setup, "git", "update-ref", "refs/remotes/origin/main", "HEAD")
    sha
  end

  def role(name)
    path = "#{setup}/roles/#{name}/role.json"
    r = JSON.parse(File.read(path))
    yield r
    File.write(path, JSON.pretty_generate(r) + "\n")
  end
end

# One seat with version 7 published and nothing pinned, and one whose main pins
# version 7; each case gets a copy.
TEMPLATES = Dir.mktmpdir("fleet-pin-test")
at_exit { FileUtils.remove_entry(TEMPLATES) }
Seat.new("#{TEMPLATES}/fresh").create
FileUtils.cp_r("#{TEMPLATES}/fresh", "#{TEMPLATES}/pinned", preserve: true)
Seat.new("#{TEMPLATES}/pinned").tap do |s|
  s.hand_write(7)
  s.merge
end

def seat(template = "fresh")
  Dir.mktmpdir("fleet-pin-case") do |dir|
    FileUtils.cp_r("#{TEMPLATES}/#{template}", "#{dir}/seat", preserve: true)
    yield Seat.new("#{dir}/seat")
  end
end

def show(out)
  puts out.lines.map { |l| "     | #{l}" }.join
  false
end

# The run ended with exit 1 and named this reason.
def refused(result, reason)
  status, out = result
  (status == 1 && out.include?("refused: ") && out.include?(reason)) || show(out)
end

def passed(result, text)
  status, out = result
  (status.zero? && out.include?(text)) || show(out)
end

# The write was refused for this reason, before the prompt, and left no file.
def no_pin(s, reason, *args, version: 7)
  refused(s.type(version.to_s, "--version", version.to_s, *args), reason) && !s.written?
end

# ---- T4-10: the write ----

FleetTest.check("T4-10 the first pin: confirmed on a terminal, both files are written and pass verify --offline") do
  seat do |s|
    result = s.type("7", "--version", "7")
    next false unless passed(result, "wrote #{SUMMARY} and #{PIN}")
    body = s.rendered
    source = JSON.parse(body)["source"]
    expected = { "format" => "fleet-pin", "pin_schema" => 1,
                 "inventory" => { "parameter" => "/host-registry/inventory", "version" => 7, "schema" => 3,
                                  "sha256" => Digest::SHA256.hexdigest(body), "bytes" => body.bytesize },
                 "home_monitor_commit" => sh(s.home, "git", "rev-parse", "HEAD"),
                 "inputs" => source.slice("devices_json_sha256", "role_catalog_sha256", "renderer_sha256"),
                 "pinned_roles_sha256" => Digest::SHA256.file("#{s.setup}/#{SUMMARY}").hexdigest }
    result[1].include?("version 7: written 2026-01-07T00:00:00Z by user/admin") && s.pin == expected &&
      Dir.children("#{s.setup}/fleet").sort == %w[pin.json pinned-roles.json] && passed(s.run("verify", "--offline"), "OK: both files")
  end
end
FleetTest.check("T4-10 refuses without --version, and asks AWS nothing") do
  seat do |s|
    status, out = s.run
    status == 2 && out.include?("--version N is required") && !File.exist?("#{s.fake}/aws-calls") && !s.written?
  end
end
FleetTest.check("T4-10 refuses a caller that is not user/fleet/<this machine>") do
  %w[user/admin user/fleet/host-a/x user/other/host-a assumed-role/fleet/host-a].all? do |who|
    seat do |s|
      s.caller_is(who)
      no_pin(s, "not user/fleet/<this machine>") && !File.read("#{s.fake}/aws-calls").include?("ssm ")
    end
  end
end
FleetTest.check("T4-10 refuses another machine's fleet user, and a host the inventory does not know") do
  seat do |s|
    s.caller_is("user/fleet/host-b")
    no_pin(s, "the caller is user/fleet/host-b, but this machine is host-a")
  end && seat do |s|
    File.write("#{s.fake}/hostname", "stranger\n")
    no_pin(s, "no single machine with hostname stranger")
  end
end
FleetTest.check("T4-10 every AWS call names the seat's profile") do
  seat do |s|
    s.type("7", "--version", "7")
    calls = File.readlines("#{s.fake}/aws-calls")
    s.written? && calls.size == 3 && calls.all? { |c| c.include?("--profile pve-bootstrap-ssm") }
  end
end
FleetTest.check("T4-10 refuses a version that does not exist, or that the history does not list") do
  seat { |s| no_pin(s, "aws ssm get-parameter failed", version: 8) } && seat do |s|
    File.write("#{s.fake}/history.json", JSON.generate("Parameters" => []))
    no_pin(s, "version 7 is not in the parameter's history")
  end
end
FleetTest.check("T4-10 refuses an answer for another version than the one asked for") do
  seat do |s|
    s.publish(8, Seat.machines, note: 1)
    FileUtils.cp("#{s.fake}/version-8.json", "#{s.fake}/version-7.json")
    no_pin(s, "asked for version 7, got 8")
  end
end
{ "an envelope whose digest is not its body's" => [{ sha256: "0" * 64 }, "differs from the envelope's"],
  "an unknown encoding" => [{ encoding: "zstd+base64" }, "unknown encoding"],
  "an unknown format" => [{ format: "other" }, "unknown format"] }.each do |what, (envelope, reason)|
  FleetTest.check("T4-10 refuses #{what}") do
    seat do |s|
      s.put(7, s.rendered, **envelope)
      no_pin(s, reason)
    end
  end
end
FleetTest.check("T4-10 refuses a schema setup does not accept") do
  seat do |s|
    s.publish(8, Seat.machines, inventory_schema: 4)
    no_pin(s, "is not in ACCEPTED_SCHEMAS", version: 8)
  end
end
FleetTest.check("T4-10 refuses a body no commit on origin/main has the inputs of") do
  seat do |s|
    sh(s.home, "git", "update-ref", "refs/remotes/origin/main", s.push(Seat.machines, note: "other"))
    s.put(8, s.rendered.sub(/"devices_json_sha256":"[0-9a-f]{4}/) { |m| m[0..-5] + "0000" })
    no_pin(s, "has the inputs this body names", version: 8)
  end && seat do |s|
    File.write("#{s.home}/contracts/devices.json", File.read("#{s.home}/contracts/devices.json") + "\n")
    s.put(8, s.rendered)
    no_pin(s, "has the inputs this body names", version: 8)
  end && seat do |s|
    s.put(8, JSON.generate(JSON.parse(s.rendered).reject { |k, _| k == "source" }))
    no_pin(s, "does not name its three inputs", version: 8)
  end
end
FleetTest.check("T4-10 refuses a body with copied digests and one extra role, which no commit renders") do
  seat do |s|
    body = JSON.parse(s.rendered)
    body["machines"]["host-l"]["roles"] << { "role" => "samba-server" }
    s.put(8, JSON.generate(body))
    no_pin(s, "that differ from", version: 8)
  end
end
FleetTest.check("T4-10 refuses a render that differs by one byte, or fails") do
  seat do |s|
    File.write("#{s.fake}/render-suffix", " ")
    no_pin(s, "that differ from")
  end && seat do |s|
    s.script("#{s.home}/scripts/render-inventory.sh", "#!/bin/sh\necho broken >&2\nexit 3\n")
    no_pin(s, "does not render: broken")
  end
end
FleetTest.check("T4-10 a newer commit that changes only the lock, or an input that is not applied, hides nothing") do
  seat do |s|
    wanted = sh(s.home, "git", "rev-parse", "HEAD")
    File.write("#{s.home}/contracts/role-catalog.lock.json", JSON.generate("setup_commit" => "1" * 40))
    s.commit(s.home, "relock")
    s.push(Seat.machines, note: "not applied yet")
    s.type("7", "--version", "7")
    s.written? && s.pin["home_monitor_commit"] == wanted
  end
end
FleetTest.check("T4-10 refuses a plan that does not resolve") do
  seat do |s|
    machines = Seat.machines
    # A machine without a hosts.json row, which compare-shim does not look at.
    machines["host-i"]["roles"] = [{ "role" => "no-such-role" }]
    s.publish(8, machines)
    no_pin(s, "refused: host-i: unknown role no-such-role", version: 8)
  end
end

# Every rule of plan section 1.1, on the library (the case above proves that
# the tool asks it).
RULES = {
  "a role with no role.json" => ["unknown role x", ->(m) { m["host-g"]["roles"] << { "role" => "x" } }],
  "a parameter the role does not declare" => ["declares no parameter x", ->(m) { m["host-g"]["roles"][0]["params"] = { "x" => 1 } }],
  "a parameter of the wrong type" => ["must have type string", ->(m) { m["host-g"]["roles"][1]["params"]["apt_upgrades_mode"] = 1 }],
  "a kind outside the role's platforms" => ["not in the platforms", ->(m) { m["host-d"]["roles"] << { "role" => "kibana" } }],
  "a required parameter missing on one holder" => ["requires parameter", ->(m) { m["host-c"]["roles"][0].delete("params") }],
  "two active holders of a cardinality 1 role" => ["has cardinality 1", ->(m) { m["host-l"]["roles"] << { "role" => "consent-app" } }],
  "a draining holder of an immovable role" => ["has a draining holder", ->(m) { m["host-g"]["state"] = "draining" }],
  "a frame without nesting" => ["needs nesting", ->(m) { m["host-b"]["frame"]["nesting"] = false }],
  "a frame without a needed mount" => ["needs mount", ->(m) { m["host-b"]["frame"]["mounts"] = [] }],
  "an unprivileged frame for a privileged role" => ["needs a privileged frame", ->(m) { m["host-k"]["frame"]["unprivileged"] = true }],
  "a planned machine with a role that does not exist" => ["host-e: unknown role x", ->(m) { m["host-e"]["roles"] << { "role" => "x" } }],
  "an unknown state" => ["host-g: unknown state", ->(m) { m["host-g"]["state"] = "retired" }],
  "an unknown ring" => ["host-g: unknown ring", ->(m) { m["host-g"]["ring"] = "late" }],
  "no canary" => ["no active push machine has ring canary", ->(m) { m["host-a"]["ring"] = "default" }],
  "a push machine without an ip" => ["converge mode push needs", ->(m) { m["host-l"].delete("ip") }],
  "a push machine of another kind" => ["converge mode push needs", ->(m) { m["host-i"].merge!("converge" => { "mode" => "push", "user" => "u" }, "ip" => "198.51.100.40") }],
  "a converge mode that does not exist" => ["converge must be", ->(m) { m["host-g"]["converge"] = { "mode" => "pull" } }],
  "a push machine without a user" => ["converge must be", ->(m) { m["host-g"]["converge"] = { "mode" => "push" } }],
  "no hostname" => ["hostnames must be", ->(m) { m["host-g"]["hostnames"] = [] }],
  "an upper-case hostname" => ["hostnames must be", ->(m) { m["host-g"]["hostnames"] = ["Host-G"] }],
  "one hostname on two machines" => ["host-g and host-h have the same hostname", ->(m) { m["host-h"]["hostnames"] << "host-g" }],
  "a managed phone" => ["is never managed", ->(m) { m["host-i"]["kind"] = "ios-client" }],
  "an unmanaged machine with roles" => ["not managed, but carries", ->(m) { m["host-i"]["managed"] = false }],
  "provides on a managed machine" => ["provides is only for", ->(m) { m["host-i"]["provides"] = [] }],
}.freeze
FleetTest.check("T4-10 the synthetic plan resolves") { Fleet::Pin.plan_problems({ "machines" => Seat.machines }, FleetTest.roles).empty? }
RULES.each do |what, (reason, edit)|
  FleetTest.check("T4-10 the plan rules refuse #{what}") do
    machines = Seat.machines
    edit.call(machines)
    problems = Fleet::Pin.plan_problems({ "machines" => machines }, FleetTest.roles)
    problems.any? { |p| p.include?(reason) } || show(problems.join("\n"))
  end
end
FleetTest.check("T4-10 a planned holder does not count against cardinality") do
  machines = Seat.machines
  machines["host-e"]["roles"] = [{ "role" => "consent-app" }]
  machines["host-e"]["frame"]["nesting"] = true
  Fleet::Pin.plan_problems({ "machines" => machines }, FleetTest.roles).empty?
end

FleetTest.check("T4-10 refuses a slice change of a machine that still has a hosts.json row") do
  seat do |s|
    machines = Seat.machines
    machines["host-c"]["roles"][0]["params"] = machines["host-b"]["roles"][0]["params"]
    s.publish(8, machines)
    next false unless no_pin(s, "compare-shim: host-c: param apt_upgrades.timer.on_calendar", version: 8)
    # The same version with the shim changed, and with the row gone.
    s.bind(machines)
    s.type("8", "--version", "8")
    s.written?
  end && seat do |s|
    machines = Seat.machines
    machines["host-g"]["roles"].pop
    s.publish(8, machines)
    hosts = "#{s.setup}/cookbooks/auto-mitamae-orchestrator/files/hosts.json"
    next false unless no_pin(s, "compare-shim: host-g: param apt_upgrades.mode", version: 8)
    File.write(hosts, JSON.generate(JSON.parse(File.read(hosts)).reject { |r| r["label"] == "host-g" }))
    s.type("8", "--version", "8")
    s.written?
  end
end
FleetTest.check("T4-10 refuses when compare-shim itself fails") do
  seat do |s|
    File.write("#{s.setup}/cookbooks/auto-mitamae-orchestrator/files/hosts.json", "{")
    no_pin(s, "compare-shim failed")
  end
end

# The write over an existing pin. `before` is what a refusal must leave alone.
def repin(s, version, *args, answer: version.to_s)
  before = File.read(s.pin_file)
  result = s.type(answer, "--version", version.to_s, *args)
  [result, File.read(s.pin_file) != before]
end

def keeps_pin(s, reason, version, *args, **opts)
  result, changed = repin(s, version, *args, **opts)
  refused(result, reason) && !changed
end

FleetTest.check("T4-10 refuses a holder change of a movable: false role") do
  [->(m) { m["host-l"]["roles"] << { "role" => "kibana" } }, ->(m) { m["host-k"]["roles"] = [] }].zip(%w[kibana roon-server]).all? do |edit, role|
    seat("pinned") do |s|
      machines = Seat.machines
      edit.call(machines)
      s.bind(machines)
      s.publish(8, machines)
      keeps_pin(s, "role #{role} is movable: false but its holders change", 8)
    end
  end
end
# Owner decision 2026-12-22: the first assignment of a role, and nothing else,
# is an accepted holder change of a movable: false role. Holders before, holders
# after, accepted.
FIRST_HOLDER = {
  "first holder" => [[], %w[host-l], true],
  "no change" => [%w[host-l], %w[host-l], true],
  "two first holders at once" => [[], %w[host-g host-l], false],
  "a second holder" => [%w[host-l], %w[host-g host-l], false],
  "a third holder" => [%w[host-g host-l], %w[host-g host-k host-l], false],
  "a swap" => [%w[host-l], %w[host-g], false],
  "a removal" => [%w[host-l], [], false],
  "a removal of one of two" => [%w[host-g host-l], %w[host-l], false],
}.freeze
def held_by(role, keys)
  machines = Seat.machines
  keys.each { |k| machines[k]["roles"] << { "role" => role } }
  { "machines" => machines }
end
FIRST_HOLDER.each do |what, (was, now, accepted)|
  FleetTest.check("T4-10 holder rule, cardinality n: #{what} is #{accepted ? "accepted" : "refused"}") do
    problems = Fleet::Pin.holder_problems(held_by("cos-ledger-client", was), held_by("cos-ledger-client", now), FleetTest.roles)
    want = accepted ? [] : ["role cos-ledger-client is movable: false but its holders change (+#{(now - was).join(",")} -#{(was - now).join(",")})"]
    problems == want || show(problems.join("\n"))
  end
end
FleetTest.check("T4-10 holder rule, cardinality 1: a first holder is refused") do
  problems = Fleet::Pin.holder_problems(held_by("kibana", []), held_by("kibana", %w[host-l]), FleetTest.roles)
  problems == ["role kibana is movable: false but its holders change (+host-l -)"] || show(problems.join("\n"))
end
FleetTest.check("T4-10 the tool pins a first holder, then refuses a second one, a swap and a removal") do
  seat("pinned") do |s|
    publish = lambda do |version, keys|
      machines = held_by("cos-ledger-client", keys)["machines"]
      s.bind(machines)
      s.publish(version, machines)
    end
    publish.call(8, %w[host-l])
    result, changed = repin(s, 8)
    next false unless passed(result, "wrote") && changed
    s.commit(s.setup, "pin 8")
    [%w[host-g host-l], %w[host-g], []].each.with_index(9).all? do |keys, version|
      publish.call(version, keys)
      keeps_pin(s, "role cos-ledger-client is movable: false but its holders change", version)
    end
  end
end
FleetTest.check("T4-10 refuses the loss of dev-workstation on a canary without --allow-seat-change") do
  seat("pinned") do |s|
    machines = Seat.machines
    machines["host-a"]["roles"].reject! { |e| e["role"] == "dev-workstation" }
    s.role("dev-workstation") { |r| r["movable"] = true }
    s.bind(machines)
    s.publish(8, machines)
    next false unless keeps_pin(s, "canary host-a loses dev-workstation", 8)
    result, changed = repin(s, 8, "--allow-seat-change")
    passed(result, "wrote") && changed
  end
end

def schema_four(s, metrics)
  path = "#{s.setup}/lib/fleet/inventory.rb"
  File.write(path, File.read(path).sub("ACCEPTED_SCHEMAS = [3]", "ACCEPTED_SCHEMAS = [3, 4]"))
  s.publish(8, Seat.machines, inventory_schema: 4)
  File.write("#{s.fake}/metrics", metrics) if metrics
end

def metrics(schemas, age)
  "# HELP fleet_orchestrator_info x\nfleet_orchestrator_info{accepted_schemas=\"#{schemas}\"} 1\n" \
    "fleet_orchestrator_cycle_timestamp_seconds #{Time.now.to_i - age}\n"
end

FleetTest.check("T4-10 without a current pin, a new schema needs no answer from the orchestrator") do
  seat do |s|
    schema_four(s, nil)
    s.type("8", "--version", "8")
    s.written? && s.pin["inventory"]["schema"] == 4 && !File.exist?("#{s.fake}/curl-calls")
  end
end
FleetTest.check("T4-10 with an unchanged schema, nothing is read from the orchestrator") do
  seat("pinned") do |s|
    s.publish(8, Seat.machines, note: 1)
    result, changed = repin(s, 8)
    passed(result, "wrote") && changed && !File.exist?("#{s.fake}/curl-calls")
  end
end
FleetTest.check("T4-10 refuses a new schema the orchestrator does not list") do
  [metrics("3", 60), "node_load1 1\n"].all? { |m| seat("pinned") { |s| schema_four(s, m); keeps_pin(s, "host-h does not accept schema 4", 8) } }
end
FleetTest.check("T4-10 refuses a new schema when the orchestrator's report is older than 15 minutes") do
  seat("pinned") { |s| schema_four(s, metrics("3,4", 16 * 60)); keeps_pin(s, "more than 15 minutes ago", 8) } &&
    seat("pinned") { |s| schema_four(s, metrics("3,4", 0).lines[0, 2].join); keeps_pin(s, "more than 15 minutes ago", 8) }
end
FleetTest.check("T4-10 refuses a new schema when the orchestrator cannot be read") do
  seat("pinned") { |s| schema_four(s, nil); keeps_pin(s, "cannot read the orchestrator's metrics on host-h", 8) }
end
FleetTest.check("T4-10 writes a new schema the orchestrator lists, read at its pinned address") do
  ["3,4", "3 4"].all? do |list|
    seat("pinned") do |s|
      schema_four(s, metrics(list, 14 * 60))
      result, changed = repin(s, 8)
      passed(result, "wrote") && changed && File.read("#{s.fake}/curl-calls").include?("http://198.51.100.17:9100/metrics")
    end
  end
end

FleetTest.check("T4-10 the summary comes from the body alone: the plan's synthetic example") do
  # Plan section 1.2: the body of 1,998 bytes and the digest of its summary.
  body = JSON.generate(FakeTerraform.sorted(FleetTest.fixture("inventory-plan-example.json")))
  decoded = { "bytes" => body, "sha256" => Digest::SHA256.hexdigest(body), "body" => JSON.parse(body) }
  bytes = Fleet::Pin.summary_bytes(Fleet::Pin.summary(decoded))
  decoded["sha256"] == "c11a3cd16660b2ff833bf1340ff1483852493a7e03b6e2e81b184d9899383442" &&
    Digest::SHA256.hexdigest(bytes) == "25d6c9e38d89f443d6947c5e1fdeced77c8bb5459a5b336b72fb0b68a8e46f66"
end
FleetTest.check("T4-10 the summary has the same bytes with other role files") do
  texts = [nil, ->(r) { r["params"]["tags"]["hardware"] = true }, ->(r) { r["baseline"]["kind"] = ["lxc"] }].map do |edit|
    seat do |s|
      s.role("elastic-agent", &edit) if edit
      s.bind(Seat.machines)
      s.type("7", "--version", "7")
      s.written? && File.read("#{s.setup}/#{SUMMARY}")
    end
  end
  texts.all? && texts.uniq.size == 1
end
FleetTest.check("T4-10 the summary counts active and draining machines, and leaves out planned and unmanaged ones") do
  machines = { "a" => { "kind" => "lxc", "managed" => true, "state" => "active", "roles" => [{ "role" => "r", "params" => { "p" => 1 } }] },
               "b" => { "kind" => "lxc", "managed" => true, "state" => "draining", "roles" => [{ "role" => "r" }] },
               "c" => { "kind" => "lxc", "managed" => true, "state" => "planned", "roles" => [{ "role" => "r" }] },
               "d" => { "kind" => "macos", "managed" => true, "state" => "active" }, "e" => { "kind" => "appliance", "managed" => false } }
  sum = Fleet::Pin.summary("sha256" => "x", "body" => { "machines" => machines })
  sum["machines_by_kind"] == { "lxc" => { "active" => 1, "draining" => 1 }, "macos" => { "active" => 1, "draining" => 0 } } &&
    sum["roles"] == { "r" => { "lxc" => { "active" => 1, "draining" => 1, "params" => { "p" => { "holders" => 1, "type" => "int" } } } } }
end

# The type recorded for one parameter whose holders have these values.
def recorded_type(*values)
  machines = values.each_with_index.to_h { |v, i| ["m#{i}", { "kind" => "lxc", "managed" => true, "state" => "active", "roles" => [{ "role" => "r", "params" => { "p" => v } }] }] }
  Fleet::Pin.summary("sha256" => "x", "body" => { "machines" => machines })["roles"]["r"]["lxc"]["params"]["p"]["type"]
rescue Fleet::Pin::Error
  "refused"
end
FleetTest.check("T4-10 value types: an empty list takes the type of the other holders, mixed types are refused") do
  object = [{ "a" => 1 }]
  [["x"], [["x"]], [true], [3], [object], [[]], [[], object], [object, []], [[], ["x"]], [["x"], object], ["x", 1], [[], "x"], [nil], [[1]]].map { |v| recorded_type(*v) } ==
    %w[string string-list bool int object-list empty-list object-list object-list string-list refused refused refused refused refused]
end

FleetTest.check("T4-10 refuses without a terminal") do
  seat { |s| refused(s.run("--version", "7"), "needs a terminal") && !s.written? }
end
FleetTest.check("T4-10 refuses without the version number typed at the prompt") do
  ["", "y", "8", "77"].all? { |answer| seat { |s| refused(s.type(answer, "--version", "7"), "not confirmed") && !s.written? } }
end
FleetTest.check("T4-10 the prompt follows the difference to the current pin") do
  seat("pinned") do |s|
    machines = Seat.machines
    machines["host-i"]["hostnames"] << "host-i-new"
    s.publish(8, machines)
    _, out = s.type("8", "--version", "8")
    changed = out.index("  host-i\thostnames\t")
    changed && changed < out.index("Type the version number")
  end
end
FleetTest.check("T4-10 writes through a temporary file and a rename") do
  seat("pinned") do |s|
    files = [PIN, SUMMARY].map { |f| "#{s.setup}/#{f}" }
    old = files.map { |f| File.read(f) }
    files.each_with_index { |f, i| File.link(f, "#{s.dir}/old-#{i}") }
    machines = Seat.machines
    machines["host-i"]["state"] = "planned"
    s.publish(8, machines)
    result, = repin(s, 8)
    # A write in place would change the bytes behind the second name too.
    passed(result, "wrote") && files.map { |f| File.read(f) }.zip(old).all? { |now, was| now != was } &&
      old.each_with_index.all? { |text, i| File.read("#{s.dir}/old-#{i}") == text } && Dir.children("#{s.setup}/fleet").size == 2
  end
end
FleetTest.check("T4-10 prints names only: no address, parameter value or envelope") do
  seat do |s|
    _, first = s.type("7", "--version", "7")
    machines = Seat.machines
    machines["host-a"]["roles"].last["params"]["journald_system_max_use"] = "777M"
    s.publish(8, machines)
    _, second = s.type("8", "--version", "8")
    envelope = JSON.parse(JSON.parse(File.read("#{s.fake}/version-7.json"))["Parameter"]["Value"])["body"]
    first.include?("wrote") && second.include?("compare-shim: host-a: param lxc_journald.system_max_use") &&
      [first, second].none? { |o| ["198.51.100.", "512M", "777M", envelope[0, 40], "123456789012"].any? { |v| o.include?(v) } }
  end
end
FleetTest.check("T4-10 notes a body published with another catalogue, and a lock that names an unknown setup commit") do
  seat do |s|
    File.write("#{s.setup}/roles/catalog.json", "{}\n")
    File.write("#{s.home}/contracts/role-catalog.lock.json", JSON.generate("setup_commit" => "1" * 40))
    s.publish(8, Seat.machines, note: 1)
    _, out = s.type("8", "--version", "8")
    _, quiet = seat { |t| t.type("7", "--version", "7") }
    s.written? && out.include?("note: the body was published with another roles/catalog.json") && out.include?("note: the setup commit") && !quiet.include?("note:")
  end
end
# Acceptance note B9: the required check would refuse such a pin.
FleetTest.check("T4-10 refuses, before the prompt, a new version whose inputs did not change") do
  seat("pinned") do |s|
    body = JSON.parse(s.rendered)
    body["machines"]["host-i"]["hostnames"] << "host-i-new"
    s.script("#{s.home}/scripts/render-inventory.sh", "#!/bin/sh\ncat '#{s.dir}/body'\n")
    File.write("#{s.dir}/body", s.put(8, JSON.generate(body)))
    keeps_pin(s, "inventory.version changes but no inputs digest does", 8)
  end
end
FleetTest.check("T4-10 refuses when the current pin is not what SSM has") do
  seat("pinned") do |s|
    s.publish(8, Seat.machines, note: 1)
    FileUtils.cp("#{s.fake}/version-8.json", "#{s.dir}/v8")
    other = JSON.parse(File.read("#{s.dir}/v8"))
    other["Parameter"]["Version"] = 7
    File.write("#{s.fake}/version-7.json", JSON.generate(other))
    keeps_pin(s, "current pin: inventory sha256", 8)
  end
end

# ---- T4-10: verify --online ----

FleetTest.check("T4-10 verify --online --render passes on the pin the tool wrote, before and after its merge") do
  seat do |s|
    s.type("7", "--version", "7")
    first = s.run("verify", "--online", "--render")
    s.commit(s.setup, "pin")
    second = s.run("verify", "--online", "--render")
    s.merge
    third = s.run("verify", "--online", "--render")
    [first, second, third].all? { |r| passed(r, "renders the same") && r[1].include?("equals its recomputation") && r[1].include?("OK: every managed machine resolves") } &&
      second[1].include?("this is the first pin") && third[1].include?("no changes")
  end
end
FleetTest.check("T4-10 verify --online --render refuses inputs that differ from the body's source") do
  Fleet::Pin::INPUT_KEYS.all? do |k|
    seat do |s|
      s.hand_write(7) { |p, _| p["inputs"][k] = "0" * 64 }
      refused(s.run("verify", "--online", "--render"), "inputs.#{k} differs from the body's source")
    end
  end
end
FleetTest.check("T4-10 verify --online refuses a pin whose length, digest or schema is not the body's") do
  { "bytes" => 1, "sha256" => "0" * 64 }.all? do |field, value|
    seat do |s|
      s.hand_write(7) do |p, sum|
        p["inventory"][field] = value
        sum["inventory_sha256"] = p["inventory"]["sha256"]
      end
      refused(s.run("verify", "--online", "--render"), field == "bytes" ? "the pin says 1" : "differs from the pin's")
    end
  end
end
FleetTest.check("T4-10 verify --online refuses a summary that is not the body's") do
  seat do |s|
    s.hand_write(7) { |_, sum| sum["roles"].delete("kibana") || sum["roles"].delete("consent-app") }
    passed(s.run("verify", "--offline"), "OK: both files") && refused(s.run("verify", "--online", "--render"), "differs from its recomputation")
  end
end
FleetTest.check("T4-10 verify --render refuses a commit that is not on origin/main, or does not hold the inputs") do
  seat do |s|
    s.hand_write(7) { |p, _| p["home_monitor_commit"] = "1" * 40 }
    refused(s.run("verify", "--online", "--render"), "is not on origin/main")
  end && seat do |s|
    main = sh(s.home, "git", "rev-parse", "HEAD")
    side = s.commit(s.home, "unpushed")
    sh(s.home, "git", "update-ref", "refs/remotes/origin/main", main)
    s.hand_write(7) { |p, _| p["home_monitor_commit"] = side }
    refused(s.run("verify", "--online", "--render"), "is not on origin/main")
  end && seat do |s|
    s.hand_write(7) { |p, _| p["home_monitor_commit"] = s.push(Seat.machines, note: 1) }
    refused(s.run("verify", "--online", "--render"), "does not hold the pinned inputs")
  end
end
FleetTest.check("T4-10 verify --render refuses a body its commit does not render") do
  seat do |s|
    body = JSON.parse(s.rendered)
    body["machines"]["host-i"]["hostnames"] << "host-i-new"
    s.put(8, JSON.generate(body))
    s.hand_write(8)
    passed(s.run("verify", "--online"), "OK: every") && refused(s.run("verify", "--online", "--render"), "that differ from")
  end
end
FleetTest.check("T4-10 verify --online on a seat needs the seat's fleet user") do
  seat("pinned") do |s|
    s.caller_is("user/admin")
    refused(s.run("verify", "--online"), "not user/fleet/<this machine>") && begin
      s.caller_is("user/fleet/host-b")
      refused(s.run("verify", "--online"), "but this machine is host-a")
    end
  end
end
FleetTest.check("T4-10 --oidc uses the job's credentials, reads only the version, and belongs to verify --online alone") do
  seat("pinned") do |s|
    result = s.run("verify", "--online", "--oidc")
    calls = File.readlines("#{s.fake}/aws-calls")
    passed(result, "OK: every managed machine") && calls.size == 1 && calls[0].start_with?("ssm get-parameter --name /host-registry/inventory:7 ") && !calls[0].include?("--profile") &&
      [["--version", "7", "--oidc"], ["verify", "--offline", "--oidc"], ["verify", "--online", "--render", "--oidc"]].all? { |a| s.run(*a)[0] == 2 }
  end
end

# A base in which dev-workstation may move: only the seat guard is left to refuse.
def movable_seat(s)
  s.role("dev-workstation") { |r| r["movable"] = true }
  s.commit(s.setup, "dev-workstation may move")
end

# Acceptance note 1: a consistent pair written by hand passes the offline check,
# so CI repeats the comparisons of step 7 against the pin before it.
def by_hand(machines)
  seat("pinned") do |s|
    yield s if block_given?
    s.bind(machines)
    s.publish(8, machines)
    s.hand_write(8)
    s.commit(s.setup, "by hand")
    passed(s.run("verify", "--offline", "--base", "HEAD^1"), "follows the pin rules") && s.run("verify", "--online", "--oidc", "--base", "HEAD^1")
  end
end
FleetTest.check("T4-10 verify --online --base refuses a holder change a hand-written pin makes") do
  machines = Seat.machines
  machines["host-k"]["roles"] = []
  refused(by_hand(machines), "role roon-server is movable: false but its holders change")
end
FleetTest.check("T4-10 verify --online --base refuses the seat change a hand-written pin makes") do
  machines = Seat.machines
  machines["host-a"]["roles"].reject! { |e| e["role"] == "dev-workstation" }
  refused(by_hand(machines) { |s| movable_seat(s) }, "canary host-a loses dev-workstation")
end
FleetTest.check("T4-10 verify --online --base prints the difference and passes a change no rule forbids") do
  machines = Seat.machines
  machines["host-i"]["hostnames"] << "host-i-new"
  result = by_hand(machines)
  passed(result, "OK: every managed machine resolves") && result[1].include?("  host-i\thostnames\n")
end
# CI logs and pull requests are public; the prompt is not.
FleetTest.check("T4-10 verify --online names the changed fields without a value, in CI and on the seat; the prompt shows the values") do
  seat("pinned") do |s|
    old = Seat.machines["host-g"]
    machines = Seat.machines
    g = machines["host-g"]
    g["ip"] = "203.0.113.77"
    g["hostnames"] = ["host-g-renamed"]
    g["converge"] = { "mode" => "push", "user" => "converge-user-x" }
    g["ring"] = "early"
    g["roles"].find { |e| e["role"] == "lxc-base" }["params"]["journald_system_max_use"] = "777M"
    values = ["203.0.113.77", "host-g-renamed", "converge-user-x", "777M", old["ip"]]
    s.bind(machines)
    s.publish(8, machines)
    prompt = s.type("8", "--version", "8")
    s.commit(s.setup, "pin 8")
    ci = s.run("verify", "--online", "--oidc", "--base", "HEAD^1")
    seat = s.run("verify", "--online", "--render", "--base", "HEAD^1")
    fields = %w[ring ip hostnames converge roles].map { |f| "  host-g\t#{f}\n" }.join
    [ci, seat].all? { |r| passed(r, fields) && (values.none? { |v| r[1].include?(v) } || show(r[1])) } &&
      (values.all? { |v| prompt[1].include?(v) } || show(prompt[1]))
  end
end
FleetTest.check("T4-10 verify --online refuses a machine whose shim passes another slice") do
  seat("pinned") do |s|
    path = "#{s.setup}/pve/lxc-host-c.rb"
    File.write(path, File.read(path).sub("*-*-* 02:30", "*-*-* 01:00"))
    refused(s.run("verify", "--online", "--oidc"), "compare-shim: host-c: param apt_upgrades.timer.on_calendar")
  end
end
FleetTest.check("T4-10 verify --online refuses roles the full plan does not resolve with, which the summary cannot show") do
  seat("pinned") do |s|
    s.role("consent-app") { |r| r["needs"] = { "mounts" => ["/srv/missing"] } }
    passed(s.run("verify", "--offline"), "OK: both files") && refused(s.run("verify", "--online", "--oidc"), "host-g: consent-app needs mount /srv/missing")
  end
end

# ---- T4-9: verify --offline ----

# main pins version 7; the block edits the tree of a pull request, which is
# checked against main. It must neither call AWS nor read home-monitor.
def pull_request(base: "HEAD^1")
  seat("pinned") do |s|
    yield s
    s.commit(s.setup, "pull request")
    File.delete("#{s.fake}/aws-calls") if File.exist?("#{s.fake}/aws-calls")
    result = s.run("verify", "--offline", *(base ? ["--base", base] : []))
    File.exist?("#{s.fake}/aws-calls") ? [-1, "called aws"] : result
  end
end

def offline_refuses(what, reason, &block)
  FleetTest.check("T4-9 refused: #{what}") { refused(pull_request(&block), reason) }
end

# Edits one file's text and repairs the digests that cover it, so that only
# the rule under test can refuse the pair.
def edit_pair(s)
  pin = s.pin
  sum = s.summary
  yield(pin, sum)
  s.write_pair(pin, sum)
end

FleetTest.check("T4-9 passes: an unchanged pin") { passed(pull_request { |_s| }, "follows the pin rules") }
FleetTest.check("T4-9 passes: a baseline change whose new holders break no rule") do
  passed(pull_request { |s| s.role("elastic-agent") { |r| (r["platforms"] << "macos") && (r["baseline"]["kind"] << "macos") } }, "OK: both files")
end
FleetTest.check("T4-9 passes: a pin written by bin/fleet-pin for a resize-only body of unchanged length") do
  lengths = nil
  result = pull_request do |s|
    machines = Seat.machines
    machines["host-g"]["description"] = "more memory"
    s.publish(8, machines)
    before = s.pin["inventory"]["bytes"]
    s.type("8", "--version", "8")
    lengths = [before, s.pin["inventory"]["bytes"], s.pin["inventory"]["version"]]
  end
  lengths[0] == lengths[1] && lengths[2] == 8 && passed(result, "version 8") && result[1].include?("follows the pin rules")
end
FleetTest.check("T4-9 passes: the first pin, whose base has none") do
  seat do |s|
    s.hand_write(7)
    s.commit(s.setup, "first pin")
    passed(s.run("verify", "--offline", "--base", "HEAD^1"), "OK: both files")
  end
end

offline_refuses("the pin files deleted", "do not exist") { |s| FileUtils.remove_entry("#{s.setup}/fleet") }
offline_refuses("one of the two files deleted", "has only one of") { |s| File.delete("#{s.setup}/#{SUMMARY}") }

# Roles against the summary.
offline_refuses("a listed role.json deleted", "pinned role consent-app has no roles/consent-app/role.json") { |s| File.delete("#{s.setup}/roles/consent-app/role.json") }
offline_refuses("a kind dropped from a pinned role's platforms", "kind lxc has 1 pinned holder(s) but is not in its platforms") { |s| s.role("consent-app") { |r| r["platforms"] = ["macos"] } }
offline_refuses("the declaration of a used parameter removed", "parameter journald_system_max_use is pinned on 1 holder(s)") { |s| s.role("lxc-base") { |r| r["params"].delete("journald_system_max_use") } }
offline_refuses("the declared type of a used parameter changed", "declared int but pinned as string") { |s| s.role("lxc-base") { |r| r["params"]["journald_system_max_use"]["type"] = "int" } }
offline_refuses("a parameter made required that one holder lacks", "parameter journald_enabled is required but 1 of ") { |s| s.role("lxc-base") { |r| r["params"]["journald_enabled"]["required"] = true } }
offline_refuses("tags made required on elastic-agent, whose baseline holders lack them", "parameter tags is required but 2 of 10 pinned") { |s| s.role("elastic-agent") { |r| r["params"]["tags"]["required"] = true } }
offline_refuses("macos added to a baseline role whose required parameter the Macs lack", "is required but 0 of 1 pinned holder(s) of kind macos") do |s|
  s.role("pve-hypervisor") { |r| (r["platforms"] << "macos") && (r["baseline"]["kind"] << "macos") }
end
offline_refuses("a baseline kind added without its platform", "kind macos has 1 pinned holder(s) but is not in its platforms") { |s| s.role("elastic-agent") { |r| r["baseline"]["kind"] << "macos" } }
offline_refuses("cardinality 1 on a role with two pinned holders", "role elasticsearch-node has cardinality 1 but 2 active") { |s| s.role("elasticsearch-node") { |r| r["cardinality"] = "1" } }
offline_refuses("a pinned parameter made derived", "parameter apt_upgrades_mode is derived but pinned") { |s| s.role("lxc-base") { |r| r["params"]["apt_upgrades_mode"]["derive"] = "key" } }
offline_refuses("movable: false on a role with a draining pinned holder", "is movable: false and has a draining pinned holder") do |s|
  edit_pair(s) { |_, sum| sum["roles"]["consent-app"]["lxc"].merge!("active" => 0, "draining" => 1) && sum["machines_by_kind"]["lxc"]["draining"] = 1 }
end

# Revision 1, "Pin checks (T4-9)".
WINDOW = "apt_upgrades_on_calendar"
offline_refuses("revision 1: the window's declaration removed", "parameter #{WINDOW} is pinned on 2 holder(s) of kind lxc but not declared") { |s| s.role("elasticsearch-node") { |r| r["params"].delete(WINDOW) } }
offline_refuses("revision 1: the window retyped to string-list", "parameter #{WINDOW} is declared string-list but pinned as string") { |s| s.role("elasticsearch-node") { |r| r["params"][WINDOW]["type"] = "string-list" } }
offline_refuses("revision 1: a summary with the window on all Elasticsearch holders but one", "parameter #{WINDOW} is required but 1 of 2 pinned") do |s|
  edit_pair(s) { |_, sum| sum["roles"]["elasticsearch-node"]["lxc"]["params"][WINDOW]["holders"] = 1 }
end
offline_refuses("revision 1: an inventory version without the windows", "parameter #{WINDOW} is required but 0 of 2 pinned") do |s|
  machines = Seat.machines
  %w[host-b host-c].each { |k| machines[k]["roles"][0].delete("params") }
  s.publish(8, machines)
  s.hand_write(8)
end
offline_refuses("revision 1: lxc-base.apt_upgrades_mode made required", "parameter apt_upgrades_mode is required but 1 of 10 pinned") { |s| s.role("lxc-base") { |r| r["params"]["apt_upgrades_mode"]["required"] = true } }
offline_refuses("revision 1: the declaration of a pinned lxc-base.apt_upgrades_mode removed", "parameter apt_upgrades_mode is pinned on 1 holder(s) of kind lxc but not declared") { |s| s.role("lxc-base") { |r| r["params"].delete("apt_upgrades_mode") } }

# Acceptance note B8: an empty list fits both list types and nothing else.
def empty_mounts(type)
  seat do |s|
    machines = Seat.machines
    machines["host-d"]["roles"][0]["params"]["data_mounts"] = []
    s.publish(8, machines)
    s.hand_write(8)
    s.role("pve-hypervisor") { |r| r["params"]["data_mounts"]["type"] = type }
    [s.summary["roles"]["pve-hypervisor"]["pve-host"]["params"]["data_mounts"]["type"], s.run("verify", "--offline")]
  end
end
FleetTest.check("T4-9 note B8: an empty list passes against either list type, a retype to bool is refused") do
  results = %w[object-list string-list bool].to_h { |t| [t, empty_mounts(t)] }
  results.values.all? { |type, _| type == "empty-list" } && passed(results["object-list"][1], "OK: both files") &&
    passed(results["string-list"][1], "OK: both files") && refused(results["bool"][1], "declared bool but pinned as empty-list")
end

# The change rules against the merge base.
offline_refuses("pinned-roles.json edited alone", "pinned_roles_sha256 is not the SHA-256") do |s|
  sum = s.summary
  sum["roles"].delete("consent-app")
  File.write("#{s.setup}/#{SUMMARY}", Fleet::Pin.summary_bytes(sum))
end
offline_refuses("the summary edited with the pin's digest repaired", "#{SUMMARY} changes but inventory.sha256 does not") { |s| edit_pair(s) { |_, sum| sum["roles"].delete("consent-app") } }
offline_refuses("machines_by_kind changed with the digest unchanged", "#{SUMMARY} changes but inventory.sha256 does not") { |s| edit_pair(s) { |_, sum| sum["machines_by_kind"]["macos"]["active"] = 2 } }

def drop_role(s, **inventory)
  File.delete("#{s.setup}/roles/consent-app/role.json")
  edit_pair(s) do |pin, sum|
    sum["roles"].delete("consent-app")
    pin["inventory"].merge!(inventory.transform_keys(&:to_s))
    sum["inventory_sha256"] = pin["inventory"]["sha256"]
    yield pin if block_given?
  end
end
offline_refuses("a role deleted with its summary entry, and only the version raised", "inventory.version changes but inventory.sha256 does not") { |s| drop_role(s, version: 8) }
offline_refuses("the same with the digest changed, but not the commit", "inventory.version changes but home_monitor_commit does not") { |s| drop_role(s, version: 8, sha256: "a" * 64) { |p| p["inputs"]["devices_json_sha256"] = "b" * 64 } }
offline_refuses("the same with the digest changed, but no input", "inventory.version changes but no inputs digest does") { |s| drop_role(s, version: 8, sha256: "a" * 64) { |p| p["home_monitor_commit"] = "b" * 40 } }
offline_refuses("the digest changed for the same version", "inventory.sha256 changes but inventory.version does not") { |s| drop_role(s, sha256: "a" * 64) }

def accept_four(s)
  path = "#{s.setup}/lib/fleet/inventory.rb"
  File.write(path, File.read(path).sub("ACCEPTED_SCHEMAS = [3]", "ACCEPTED_SCHEMAS = [3, 4]"))
end

# Each value that follows from the version, changed alone with a well-formed pair.
{
  "inventory.bytes" => ->(p, _s) { p["inventory"]["bytes"] += 1 },
  "inventory.sha256" => ->(p, s) { s["inventory_sha256"] = p["inventory"]["sha256"] = "a" * 64 },
  "home_monitor_commit" => ->(p, _s) { p["home_monitor_commit"] = "b" * 40 },
  "inputs.devices_json_sha256" => ->(p, _s) { p["inputs"]["devices_json_sha256"] = "b" * 64 },
  "inputs.role_catalog_sha256" => ->(p, _s) { p["inputs"]["role_catalog_sha256"] = "b" * 64 },
  "inputs.renderer_sha256" => ->(p, _s) { p["inputs"]["renderer_sha256"] = "b" * 64 },
  "pinned_roles_sha256" => ->(_p, s) { s["machines_by_kind"]["macos"]["active"] = 2 },
}.each do |field, change|
  offline_refuses("#{field} changed alone", "refused: #{field} changes but inventory.version does not") { |s| edit_pair(s, &change) }
end
FleetTest.check("T4-9 refused: inventory.schema changed alone") do
  seat("pinned") do |s|
    accept_four(s)
    s.commit(s.setup, "accept schema 4")
    edit_pair(s) { |p, _| p["inventory"]["schema"] = 4 }
    s.commit(s.setup, "schema alone")
    refused(s.run("verify", "--offline", "--base", "HEAD^1"), "refused: inventory.schema changes but inventory.version does not")
  end
end

# Note B5: the holders of an immovable role change by its role file too.
offline_refuses("a pinned movable: false role made movable", "role dev-workstation is pinned as movable: false and becomes movable") { |s| s.role("dev-workstation") { |r| r["movable"] = true } }
offline_refuses("a pinned movable: false role given a baseline", "role dev-workstation is pinned as movable: false and gains a baseline") { |s| s.role("dev-workstation") { |r| r["baseline"] = { "kind" => ["lxc"] } } }
FleetTest.check("T4-9 refused: every other pinned movable: false role made movable, each by name") do
  fixed = nil
  result = pull_request do |s|
    fixed = s.summary["roles"].keys.select { |n| JSON.parse(File.read("#{s.setup}/roles/#{n}/role.json"))["movable"] == false }
    fixed.each { |n| s.role(n) { |r| r["movable"] = true } }
  end
  fixed.size > 5 && fixed.all? { |n| refused(result, "role #{n} is pinned as movable: false and becomes movable") }
end

# mac-block-tracker moves before phase 7 (MOVABLE_EARLY). main pins it on host-g
# as movable: false, whatever the role file of this tree says by now.
def tracker_pinned
  seat("pinned") do |s|
    machines = Seat.machines
    machines["host-g"]["roles"] << { "role" => "mac-block-tracker" }
    s.role("mac-block-tracker") { |r| r["movable"] = false }
    s.bind(machines)
    s.publish(8, machines)
    s.hand_write(8)
    s.merge("pin the tracker on host-g")
    yield s, machines
  end
end
def tracker_movable(s)
  s.role("mac-block-tracker") { |r| yield(r.merge!("movable" => true)) if block_given?; r["movable"] = true }
  s.commit(s.setup, "tracker movable")
  s.run("verify", "--offline", "--base", "HEAD^1")
end
FleetTest.check("T4-9 passes: a pinned mac-block-tracker made movable, and then pinned on another machine") do
  tracker_pinned do |s, machines|
    next false unless passed(tracker_movable(s), "follows the pin rules")
    machines["host-g"]["roles"].pop
    machines["host-k"]["roles"] << { "role" => "mac-block-tracker" }
    s.bind(machines)
    s.publish(9, machines)
    s.hand_write(9)
    s.commit(s.setup, "move the tracker")
    result = s.run("verify", "--online", "--oidc", "--base", "HEAD^1")
    passed(result, "OK: every managed machine resolves") && result[1].include?("  host-g\troles\n") && result[1].include?("  host-k\troles\n")
  end
end
FleetTest.check("T4-9 refused: a pinned mac-block-tracker given a baseline, and one on two machines") do
  tracker_pinned { |s, _| refused(tracker_movable(s) { |r| r["baseline"] = { "kind" => ["lxc"] } }, "role mac-block-tracker is pinned as movable: false and gains a baseline") } &&
    tracker_pinned do |s, machines|
      machines["host-k"]["roles"] << { "role" => "mac-block-tracker" }
      s.publish(9, machines)
      s.hand_write(9)
      refused(tracker_movable(s), "role mac-block-tracker has cardinality 1 but 2 active")
    end
end
FleetTest.check("T4-9 passes: a movable role made movable: false, and an unpinned role made movable") do
  passed(pull_request { |s| s.role("lxc-base") { |r| r["movable"] = false } }, "follows the pin rules") && seat("pinned") do |s|
    unpinned = Dir.glob("#{s.setup}/roles/*/role.json").map { |f| JSON.parse(File.read(f)) }.find { |r| r["movable"] == false && !s.summary["roles"].key?(r["name"]) }
    raise "the fixture pins every immovable role" unless unpinned
    s.role(unpinned["name"]) { |r| r["movable"] = true }
    s.commit(s.setup, "change")
    passed(s.run("verify", "--offline", "--base", "HEAD^1"), "follows the pin rules")
  end
end
FleetTest.check("T4-9 limit (Q13): the same with the digest, the commit and an input changed passes offline") do
  passed(pull_request { |s| drop_role(s, version: 8, sha256: "a" * 64) { |p| p["inputs"]["devices_json_sha256"] = "b" * 64; p["home_monitor_commit"] = "b" * 40 } }, "follows the pin rules")
end

offline_refuses("ACCEPTED_SCHEMAS and the pinned schema changed together", "ACCEPTED_SCHEMAS and inventory.schema change together") do |s|
  accept_four(s)
  s.publish(8, Seat.machines, inventory_schema: 4)
  s.hand_write(8)
end
FleetTest.check("T4-9 passes: ACCEPTED_SCHEMAS changed alone, and then the pinned schema") do
  seat("pinned") do |s|
    accept_four(s)
    s.commit(s.setup, "accept schema 4")
    first = s.run("verify", "--offline", "--base", "HEAD^1")
    s.publish(8, Seat.machines, inventory_schema: 4)
    s.hand_write(8)
    s.commit(s.setup, "pin schema 4")
    [first, s.run("verify", "--offline", "--base", "HEAD^1")].all? { |r| passed(r, "follows the pin rules") }
  end
end
FleetTest.check("T4-9 refused: a --base that is not in the clone, or whose ACCEPTED_SCHEMAS cannot be read") do
  refused(pull_request(base: "no-such-rev") { |_s| }, "no commit no-such-rev") && seat("pinned") do |s|
    path = "#{s.setup}/lib/fleet/inventory.rb"
    good = File.read(path)
    File.write(path, good.sub("ACCEPTED_SCHEMAS = [3].freeze", "ACCEPTED_SCHEMAS = (3..3).to_a.freeze"))
    s.commit(s.setup, "unreadable")
    File.write(path, good)
    s.commit(s.setup, "back")
    refused(s.run("verify", "--offline", "--base", "HEAD^1"), "cannot read ACCEPTED_SCHEMAS")
  end
end
FleetTest.check("T4-9 without --base (push, manual runs) only the change rules are skipped") do
  passed(pull_request(base: nil) { |s| edit_pair(s) { |_, sum| sum["roles"].delete("consent-app") } }, "were not checked") &&
    refused(pull_request(base: nil) { |s| File.delete("#{s.setup}/roles/consent-app/role.json") }, "has no roles/consent-app/role.json")
end

# The shape of the files. Each edit keeps the digests consistent.
SHAPES = {
  "an extra key machines in the pin" => ["pin.json has an unknown key machines", ->(p, _s) { p["machines"] = {} }],
  "an extra key under inventory" => ["inventory has an unknown key host", ->(p, _s) { p["inventory"]["host"] = "x" }],
  "an extra key under inputs" => ["inputs has an unknown key x", ->(p, _s) { p["inputs"]["x"] = "0" * 64 }],
  "a missing key" => ["pin.json lacks the key home_monitor_commit", ->(p, _s) { p.delete("home_monitor_commit") }],
  "another format" => ["format is not fleet-pin", ->(p, _s) { p["format"] = "x" }],
  "another pin_schema" => ["pin_schema is not 1", ->(p, _s) { p["pin_schema"] = 2 }],
  "another parameter" => ["inventory.parameter is not", ->(p, _s) { p["inventory"]["parameter"] = "/host-registry/devices" }],
  "version 0" => ["inventory.version is not", ->(p, _s) { p["inventory"]["version"] = 0 }],
  "a version in quotes" => ["inventory.version is not", ->(p, _s) { p["inventory"]["version"] = "7" }],
  "a schema setup does not accept" => ["is not in ACCEPTED_SCHEMAS", ->(p, _s) { p["inventory"]["schema"] = 4 }],
  "no length" => ["inventory.bytes is not", ->(p, _s) { p["inventory"]["bytes"] = 0 }],
  "a 63-hex sha256" => ["inventory.sha256 is not 64 hex digits", ->(p, s) { s["inventory_sha256"] = p["inventory"]["sha256"] = "a" * 63 }],
  "an upper-case sha256" => ["inventory.sha256 is not 64 hex digits", ->(p, s) { s["inventory_sha256"] = p["inventory"]["sha256"] = "A" * 64 }],
  "a 39-hex commit" => ["home_monitor_commit is not 40 hex digits", ->(p, _s) { p["home_monitor_commit"] = "a" * 39 }],
  "a 63-hex input digest" => ["inputs.renderer_sha256 is not 64 hex digits", ->(p, _s) { p["inputs"]["renderer_sha256"] = "a" * 63 }],
  "a summary of another body" => ["inventory_sha256 differs from the pin's", ->(_p, s) { s["inventory_sha256"] = "a" * 64 }],
  "another summary format" => ["format is not fleet-pinned-roles", ->(_p, s) { s["format"] = "x" }],
  "baselines written into the summary" => ["pinned-roles.json has an unknown key baselines", ->(_p, s) { s["baselines"] = { "lxc" => ["lxc-base"] } }],
  "an extra key under a kind" => ["machines_by_kind.lxc has an unknown key keys", ->(_p, s) { s["machines_by_kind"]["lxc"]["keys"] = ["host-a"] }],
  "an extra key under a role" => ["roles.consent-app.lxc has an unknown key holders", ->(_p, s) { s["roles"]["consent-app"]["lxc"]["holders"] = ["host-g"] }],
  "an extra key under a parameter" => ["params.tags has an unknown key value", ->(_p, s) { s["roles"]["elastic-agent"]["lxc"]["params"]["tags"]["value"] = ["x"] }],
  "a parameter type that does not exist" => ["params.tags has an unknown type", ->(_p, s) { s["roles"]["elastic-agent"]["lxc"]["params"]["tags"]["type"] = "map" }],
  "more parameter holders than holders" => ["params.tags has a holder count", ->(_p, s) { s["roles"]["elastic-agent"]["lxc"]["params"]["tags"]["holders"] = 99 }],
  "more holders than machines" => ["counts holders that machines_by_kind does not have", ->(_p, s) { s["roles"]["consent-app"]["lxc"]["active"] = 99 }],
  "a kind without machines" => ["machines_by_kind.macos does not count machines", ->(_p, s) { s["machines_by_kind"]["macos"]["active"] = 0 }],
}.freeze
SHAPES.each { |what, (reason, edit)| offline_refuses("shape, #{what}", reason) { |s| edit_pair(s, &edit) } }
offline_refuses("shape, a pinned_roles_sha256 off by one digit", "pinned_roles_sha256 is not the SHA-256") do |s|
  File.write(s.pin_file, File.read(s.pin_file).sub(/(pinned_roles_sha256": "[0-9a-f]{63})(.)/) { $1 + ($2 == "0" ? "1" : "0") })
end
offline_refuses("shape, one byte added to pinned-roles.json", "is not in the form bin/fleet-pin writes") { |s| File.write("#{s.setup}/#{SUMMARY}", File.read("#{s.setup}/#{SUMMARY}") + "\n") }
offline_refuses("shape, a key written twice", "pin.json is not in the form bin/fleet-pin writes") do |s|
  File.write(s.pin_file, File.read(s.pin_file).sub("    \"version\": 7,\n", "    \"version\": 6,\n    \"version\": 7,\n"))
end
offline_refuses("shape, a file that is not JSON", "is not JSON") { |s| File.write(s.pin_file, "version 7\n") }

# ---- T4-12, and the workflow steps ----

SKILL = "cookbooks/claude-code/files/skills/self-heal-resolve/SKILL.md"
WORKFLOW = ".github/workflows/test-setup.yml"
BOUNDARY = %w[fleet/pin.json fleet/pinned-roles.json roles/*/role.json roles/catalog.json].freeze
GUARD = %w[bin/fleet-pin lib/fleet/pin.rb .github/workflows/test-setup.yml .github/workflows/ssm-validation.yml .github/workflows/supply-chain.yml].freeze
ONLINE = ".github/workflows/ssm-validation.yml"
SUPPLY = ".github/workflows/supply-chain.yml"
WORKFLOWS = [WORKFLOW, ONLINE, SUPPLY].to_h { |f| [f, YAML.load_file("#{FleetTest::ROOT}/#{f}")] }.freeze
STEPS = { "fleet-pin" => WORKFLOW, "role-equivalence" => WORKFLOW, "ssm-validation" => ONLINE, "supply-chain" => SUPPLY }.to_h { |job, f| [job, WORKFLOWS[f]["jobs"].fetch(job)["steps"]] }.freeze
SEAT_LABEL = "contains(github.event.pull_request.labels.*.name, 'fleet-seat-change')"

# Runs the one step of a job whose script contains `command`, as GitHub does for
# this event: in a clone as deep as the job's checkout, with the step's env.
# The block edits the branch; a pull request checks out its merge into a main
# that has moved on. base: edits main before the branch. Returns the status, the
# output with the step's outputs after it, and the commit at the tip of main.
def ci(job, command, event: "pull_request", branch: "feat/x", labels: [], base: nil)
  seat("pinned") do |s|
    base&.call(s)
    # GitHub keeps the main of the branch's creation as the recorded base.
    recorded = sh(s.setup, "git", "rev-parse", "main")
    sh(s.setup, "git", "checkout", "-q", "-b", branch)
    yield s
    s.commit(s.setup, "change")
    if event == "pull_request"
      sh(s.setup, "git", "checkout", "-q", "main")
      s.role("weave") { |r| r["description"] = "changed on main" }
      s.commit(s.setup, "main moves on")
      sh(s.setup, "git", "checkout", "-q", "--detach")
      sh(s.setup, "git", "merge", "-q", "--no-ff", "-m", "merge", branch)
    end
    depth = STEPS[job].find { |st| st["uses"].to_s.start_with?("actions/checkout@") }["with"].fetch("fetch-depth", 1)
    sh(s.dir, "git", "clone", "-q", *(["--depth", depth.to_s] unless depth.zero?), "file://#{s.setup}", "#{s.dir}/checkout")
    found = STEPS[job].select { |st| st["run"].to_s.include?(command) }
    raise "#{found.size} steps of #{job} run #{command}" unless found.size == 1
    context = { "github.event_name" => event, "github.head_ref" => branch, "github.event.pull_request.base.sha" => recorded, SEAT_LABEL => labels.include?("fleet-seat-change").to_s }
    env = s.env.merge(found[0].fetch("env", {}).transform_values { |v| v.gsub(/\$\{\{ (.+?) \}\}/) { context.fetch($1) } })
    env["GITHUB_OUTPUT"] = "#{s.dir}/outputs"
    FileUtils.touch(env["GITHUB_OUTPUT"])
    env["PATH"] = "#{s.fake}/bin:#{RbConfig::CONFIG["bindir"]}:#{ENV.fetch("PATH")}"
    out, st = Open3.capture2e(env, "bash", "-e", "-c", found[0]["run"], chdir: "#{s.dir}/checkout")
    [st.exitstatus, out + File.read(env["GITHUB_OUTPUT"]), sh(s.setup, "git", "rev-parse", "main")]
  end
end

def guard(branch, &block)
  ci("supply-chain", "guard-branch", branch: branch, &block)
end

TOUCH = {
  "fleet/pin.json" => ->(s) { File.write(s.pin_file, File.read(s.pin_file) + "\n") },
  "fleet/pinned-roles.json" => ->(s) { File.write("#{s.setup}/#{SUMMARY}", File.read("#{s.setup}/#{SUMMARY}") + "\n") },
  "roles/kibana/role.json" => ->(s) { s.role("kibana") { |r| r["description"] = "x" } },
  "roles/catalog.json" => ->(s) { File.write("#{s.setup}/roles/catalog.json", "{}\n") },
}.freeze
TOUCH.each do |path, edit|
  FleetTest.check("T4-12 the step fails a fix/self-heal-x pull request that changes #{path}") do
    refused(guard("fix/self-heal-x", &edit), "a self-heal branch changes #{path} ")
  end
end
FleetTest.check("T4-12 the step fails one that adds, deletes or moves a role.json") do
  refused(guard("fix/self-heal-x") { |s| FileUtils.mkdir_p("#{s.setup}/roles/new") && File.write("#{s.setup}/roles/new/role.json", "{}\n") }, "changes roles/new/role.json ") &&
    refused(guard("fix/self-heal-x") { |s| File.delete("#{s.setup}/roles/kibana/role.json") }, "changes roles/kibana/role.json ") &&
    refused(guard("fix/self-heal-x") { |s| File.rename("#{s.setup}/roles/kibana/role.json", "#{s.setup}/roles/kibana/old.json") }, "changes roles/kibana/role.json ")
end
# The step runs the tool of the pull request's own tree, so a branch could edit
# the list that judges it.
FleetTest.check("T4-12 the step fails one that changes fleet/pin.json and takes it off the list in lib/fleet/pin.rb") do
  refused(guard("fix/self-heal-x") do |s|
    TOUCH["fleet/pin.json"].call(s)
    lib = File.read("#{s.setup}/lib/fleet/pin.rb")
    edited = lib.sub("GUARDED = [PIN_FILE, ", "GUARDED = [")
    raise "GUARDED was not edited" if edited == lib
    File.write("#{s.setup}/lib/fleet/pin.rb", edited)
  end, "a self-heal branch changes lib/fleet/pin.rb ")
end
GUARD.each do |path|
  FleetTest.check("T4-12 the step fails one that changes only #{path}") do
    refused(guard("fix/self-heal-x") { |s| File.write("#{s.setup}/#{path}", "# x\n", mode: "a") }, "a self-heal branch changes #{path} ")
  end
end
FleetTest.check("T4-12 the step passes a self-heal pull request with other files, and other branches") do
  passed(guard("fix/self-heal-x") { |s| File.write("#{s.setup}/roles/kibana/default.rb", "# x\n") }, "changes no path of boundary 9") &&
    passed(guard("fix/other", &TOUCH["fleet/pin.json"]), "not a fix/self-heal-* branch")
end
FleetTest.check("T4-12 the step runs on every pull request") do
  STEPS["supply-chain"].find { |st| st["run"].to_s.include?("guard-branch") }["if"] == "github.event_name == 'pull_request'"
end
FleetTest.check("T4-12 the step stops when HEAD is not GitHub's merge commit") do
  st = STEPS["supply-chain"].find { |s| s["run"].to_s.include?("guard-branch") }
  seat("pinned") do |s|
    out, status = Open3.capture2e(s.env.merge("HEAD_REF" => "fix/self-heal-x"), "bash", "-e", "-c", st["run"], chdir: s.setup)
    status.exitstatus == 1 && out.include?("HEAD is not GitHub's merge commit")
  end
end
FleetTest.check("T4-12 boundary 9 and the class D row of the skill list the four paths and the five files of the guard") do
  text = File.read("#{FleetTest::ROOT}/#{SKILL}")
  boundary = text[/^9\. .*?(?=^## )/m].to_s
  class_d = text.lines.grep(/^\| \*\*D\. /)
  own = File.read("#{FleetTest::ROOT}/bin/fleet-pin")[/^GUARD_FILES = %w\[(.*?)\]/, 1].split
  class_d.size == 1 && (BOUNDARY + GUARD).all? { |p| boundary.include?("   - `#{p}`\n") && class_d[0].include?("`#{p}`") } &&
    [boundary, class_d[0]].all? { |t| t.include?("guard-branch") } && Fleet::Pin::GUARDED.sort == BOUNDARY.sort && own.sort == GUARD.sort
end
FleetTest.check("T4-12 the skill's last check before a merge stops at each boundary 9 path") do
  text = File.read("#{FleetTest::ROOT}/#{SKILL}")
  stop = text[/^if (printf '%s\\n' "\$files" \| grep .*?); then$/m, 1]
  listed = text[/^9\. .*?(?=^## )/m].scan(/^   - `([^`]+)`$/).flatten.map { |p| p.sub("*", "kibana") }
  hit = ->(files) { Open3.capture2e({ "files" => files }, "bash", "-c", stop)[1].success? }
  listed.size == 13 && listed.all? { |p| hit.call("README.md\n#{p}") } && !hit.call("README.md\nroles/kibana/default.rb\nroles/a/b/role.json\nx/fleet/pin.json")
end
FleetTest.check("CI: fleet-pin runs this suite and compare_shim_test (note B18)") do
  %w[pin_test compare_shim_test].all? { |t| STEPS["fleet-pin"].one? { |st| st["run"].to_s.lines.include?("ruby test/fleet/#{t}.rb\n") && !st.key?("if") } }
end
FleetTest.check("CI: the offline step applies the change rules to a pull request, against its base") do
  edit = ->(s) { edit_pair(s) { |_, sum| sum["roles"].delete("consent-app") } }
  refused(ci("fleet-pin", "verify --offline", &edit), "#{SUMMARY} changes but inventory.sha256 does not") &&
    passed(ci("fleet-pin", "verify --offline") { |_s| }, "follows the pin rules") &&
    passed(ci("fleet-pin", "verify --offline", event: "push", &edit), "were not checked")
end
FleetTest.check("CI: the offline step refuses broken role files on push runs too") do
  refused(ci("fleet-pin", "verify --offline", event: "push") { |s| File.delete("#{s.setup}/roles/consent-app/role.json") }, "has no roles/consent-app/role.json")
end
FleetTest.check("CI: the online step compares a pull request's pin with its base's version") do
  machines = Seat.machines
  machines["host-k"]["roles"] = []
  edit = lambda do |s|
    s.bind(machines)
    s.publish(8, machines)
    s.hand_write(8)
  end
  refused(ci("ssm-validation", "verify --online", &edit), "role roon-server is movable: false but its holders change") &&
    passed(ci("ssm-validation", "verify --online") { |_s| }, "no changes") &&
    passed(ci("ssm-validation", "verify --online", event: "push") { |_s| }, "not compared with an earlier pin")
end
# main changes roles/weave/role.json after the branch (ci), which would select
# every shim if it counted as a change of the pull request.
def entries(event: "pull_request", &edit)
  ci("role-equivalence", "GITHUB_OUTPUT", event: event, &edit)
end
FleetTest.check("CI: role-equivalence takes the first parent of the merge commit as its base, not the recorded one") do
  result = entries { |s| File.write("#{s.setup}/README.md", "x\n") }
  passed(result, "\nrun=false\n") && passed(result, "\nbase=#{result[2]}\n") && result[1].include?("Base: #{result[2]}, the first parent of ")
end
FleetTest.check("CI: role-equivalence still compares what the pull request changes") do
  shims = Seat.machines.then { |m| FleetTest.shim_binding({ "machines" => m }, FleetTest.roles) }.keys.grep(%r{\Apve/}).sort
  one = entries { |s| File.write("#{s.setup}/#{shims[0]}", "# x\n", mode: "a") }
  all = entries { |s| s.role("kibana") { |r| r["description"] = "x" } }
  shims.size > 1 && passed(one, "\nentries=#{shims[0]} \nrun=true\n") && passed(all, "\nentries=#{shims.join(" ")} \nrun=true\n")
end
FleetTest.check("CI: role-equivalence stops when HEAD is not a merge commit") do
  status, out = entries(event: "push") { |s| s.role("kibana") { |r| r["description"] = "x" } }
  (status == 1 && out.include?("HEAD is not GitHub's merge commit")) || show(out)
end
FleetTest.check("CI: role-equivalence builds the base tree from the commit the filter step chose") do
  STEPS["role-equivalence"].one? { |st| st["run"].to_s.include?('git worktree add --detach "$RUNNER_TEMP/base" "$BASE"') && st["env"] == { "BASE" => "${{ steps.filter.outputs.base }}" } }
end
# The label accepts the seat change, and only that (answer to review finding R2).
def moved_seat(labels, base: method(:movable_seat), event: "pull_request", &more)
  machines = Seat.machines
  machines["host-a"]["roles"].reject! { |e| e["role"] == "dev-workstation" }
  more&.call(machines)
  ci("ssm-validation", "verify --online", event: event, labels: labels, base: base) do |s|
    s.bind(machines)
    s.publish(8, machines)
    s.hand_write(8)
  end
end
FleetTest.check("T4-10 CI: without the label fleet-seat-change the online step refuses a seat change") do
  refused(moved_seat([]), "canary host-a loses dev-workstation") && refused(moved_seat(["self-heal"]), "canary host-a loses dev-workstation")
end
FleetTest.check("T4-10 CI: with the label fleet-seat-change the online step accepts a seat change") do
  result = moved_seat(%w[self-heal fleet-seat-change])
  passed(result, "OK: every managed machine resolves") && result[1].include?("label fleet-seat-change: ") && result[1].include?("  host-a\troles\n")
end
FleetTest.check("T4-10 CI: the label accepts no other holder change, and no move of an immovable dev-workstation") do
  refused(moved_seat(["fleet-seat-change"]) { |m| m["host-k"]["roles"] = [] }, "role roon-server is movable: false but its holders change") &&
    refused(moved_seat(["fleet-seat-change"], base: nil), "role dev-workstation is movable: false but its holders change")
end
# GitHub reports a skipped job as passed, so a label event must start the online
# job alone, and must not skip it.
FleetTest.check("T4-10 CI: a label event starts the online job again, whatever the label, and no other job") do
  on = ->(f) { WORKFLOWS[f][true] || WORKFLOWS[f]["on"] } # YAML 1.1 reads the key on as true
  online = on.call(ONLINE)["pull_request"]
  main = on.call(WORKFLOW)["pull_request"]
  WORKFLOWS[ONLINE]["jobs"].keys == ["ssm-validation"] && online["types"].sort == %w[labeled opened reopened synchronize unlabeled] &&
    online["branches"] == main["branches"] && !main.key?("types") && !WORKFLOWS[WORKFLOW]["jobs"].key?("ssm-validation") &&
    WORKFLOWS[ONLINE]["jobs"]["ssm-validation"]["if"] == "github.event.pull_request.user.login != 'dependabot[bot]'"
end

# ---- positive controls ----

TOOL = "bin/fleet-pin"
LIB = "lib/fleet/pin.rb"
PLAN = "bin/fleet-plan"
INVENTORY = "lib/fleet/inventory.rb"
SLICE = "lib/fleet/slice.rb"
versioned = %w[inventory.sha256 inventory.bytes inventory.schema home_monitor_commit pinned_roles_sha256] # as in VERSIONED
FleetTest.positive_controls(__FILE__, [
  # T4-10: remove any one refusal; use the default credential chain; write in place.
  ["refuses without --version", "assume a version", TOOL, "  usage \"--version N is required\" unless opts[:version]\n", "  opts[:version] ||= 7\n"],
  ["every AWS call names the seat's profile", "use the default credential chain", TOOL, "  cmd += [\"--profile\", PROFILE] unless opts[:oidc]\n", ""],
  ["every AWS call names the seat's profile", "use the default chain for the parameter only", TOOL, "unless opts[:oidc]\n  out, err, ok = capture(*cmd)", "if args[0] == \"sts\"\n  out, err, ok = capture(*cmd)"],
  ["refuses a caller that is not user/fleet", "accept any caller", TOOL, "|| refuse(\"the caller is \#{arn.split(\":\").last}, not user/fleet/<this machine>\")", "|| \"host-a\""],
  ["refuses another machine's fleet user", "accept any fleet user", TOOL, "  refuse \"the caller is user/fleet/\#{principal}, but this machine is \#{key}\" unless principal == key\n", ""],
  ["refuses another machine's fleet user", "accept an unknown host", TOOL, "  refuse \"the inventory has no single machine with hostname \#{host}\" unless key\n", "  key ||= principal\n"],
  ["that the history does not list", "skip the history", TOOL, " or refuse \"version \#{version} is not in the parameter's history\"", " || {}"],
  ["an answer for another version", "ignore the answered version", TOOL, "  refuse \"asked for version \#{version}, got \#{param[\"Version\"]}\" unless param[\"Version\"] == version\n", ""],
  ["an envelope whose digest is not its body's", "skip the envelope digest", INVENTORY, "unless digest == env[\"sha256\"]", "if false"],
  ["refuses an unknown encoding", "accept any encoding", INVENTORY, "unless env[\"encoding\"] == \"gzip+base64\"", "if false"],
  ["refuses an unknown format", "accept any format", INVENTORY, "unless env[\"format\"] == \"fleet-inventory\"", "if false"],
  ["refuses a schema setup does not accept", "accept any schema", INVENTORY, "      return if ACCEPTED_SCHEMAS.include?(body[\"schema\"])\n", "      return\n"],
  ["no commit on origin/main has the inputs of", "take the newest commit", TOOL, "list.split(\"\\n\").find { |c| input_digests(dir, c) == source }", "list.split(\"\\n\").first"],
  ["no commit on origin/main has the inputs of", "accept a body that names no inputs", TOOL, "    refuse \"the body does not name its three inputs by digest\"\n", ""],
  ["hides nothing", "look at the newest commit only", TOOL, "list.split(\"\\n\").find {", "list.split(\"\\n\").first(1).find {"],
  ["one extra role, which no commit renders", "skip the render", TOOL, "  require_none(render_problems(opts[:home_monitor], commit, decoded[\"bytes\"]))\n", ""],
  ["differs by one byte", "compare the render without white space", TOOL, "  return [] if out == bytes\n", "  return [] if out.strip == bytes.strip\n"],
  ["differs by one byte", "accept a render that fails", TOOL, "  return [\"home-monitor \#{commit} does not render: \#{err.lines.last.to_s.strip}\"] unless ok\n", "  return [] unless ok\n"],
  ["refuses a plan that does not resolve", "skip the plan rules", TOOL, "  problems = Fleet::Pin.plan_problems(decoded[\"body\"], roles)\n", "  problems = []\n"],
  ["a slice change of a machine that still has", "skip compare-shim", TOOL, "    next if ok\n", "    next\n"],
  ["when compare-shim itself fails", "take a failed compare-shim as equal", TOOL, "different.empty? ? [\"compare-shim failed: \#{err.lines.last.to_s.strip}\"] : different", "different"],
  ["refuses a holder change of a movable", "skip the holder rule", TOOL, "    problems += Fleet::Pin.holder_problems(previous[\"body\"], decoded[\"body\"], roles)\n", ""],
  ["refuses a holder change of a movable", "refuse only lost holders", LIB, "-\#{(was - now).join(\",\")})\" unless was == now", "-\#{(was - now).join(\",\")})\" unless (was - now).empty?"],
  ["cardinality 1: a first holder", "let any unheld role get a holder", LIB, "next if was.empty? && now.size == 1 && idx[n][\"cardinality\"] == \"n\"", "next if was.empty? && now.size == 1"],
  ["first holder is accepted", "refuse the first holder", LIB, "        next if was.empty? && now.size == 1 && idx[n][\"cardinality\"] == \"n\"\n", ""],
  ["two first holders at once", "let several first holders in", LIB, "next if was.empty? && now.size == 1 && idx[n][\"cardinality\"] == \"n\"", "next if was.empty? && idx[n][\"cardinality\"] == \"n\""],
  ["a swap is refused", "let a held role move to one machine", LIB, "next if was.empty? && now.size == 1 && idx[n][\"cardinality\"] == \"n\"", "next if now.size == 1 && idx[n][\"cardinality\"] == \"n\""],
  ["refuses the loss of dev-workstation", "skip the seat rule", TOOL, "unless opts[:allow_seat_change]\n  end", "if false\n  end"],
  ["refuses the loss of dev-workstation", "ignore --allow-seat-change", TOOL, "unless opts[:allow_seat_change]\n  end", "\n  end"],
  ["a new schema needs no answer", "ask the orchestrator without a current pin", TOOL, "  if current\n    previous = fetch(opts, current", "  require_none(orchestrator_problems(body, roles, body[\"schema\"]))\n  if current\n    previous = fetch(opts, current"],
  ["nothing is read from the orchestrator", "ask the orchestrator on every pin", TOOL, "    if current[\"pin\"][\"inventory\"][\"schema\"] != body[\"schema\"]\n", "    if true\n"],
  ["the orchestrator does not list", "skip the accepted schemas", TOOL, "unless accepted.include?(schema.to_s)", "if false"],
  ["older than 15 minutes", "skip the age", TOOL, "if Time.now.to_f - written > ORCHESTRATOR_MAX_AGE", "if false"],
  ["when the orchestrator cannot be read", "accept an orchestrator that does not answer", TOOL, "so schema \#{schema} cannot be pinned\"] unless ok\n", "so schema \#{schema} cannot be pinned\"] if false\n  return [] unless ok\n"],
  ["the plan's synthetic example", "write the summary unsorted", LIB, "      JSON.pretty_generate(sorted(summary), indent: \" \") + \"\\n\"", "      JSON.pretty_generate(summary, indent: \" \") + \"\\n\""],
  ["the same bytes with other role files", "read the role files for the summary", TOOL, "  roles_text = Fleet::Pin.summary_bytes(Fleet::Pin.summary(decoded))\n",
   "  roles_text = Fleet::Pin.summary_bytes(Fleet::Pin.summary(decoded).merge(\"baselines\" => roles.select { |r| r[\"baseline\"] }.map { |r| r[\"baseline\"] }))\n"],
  ["counts active and draining machines", "count planned machines", [
    [LIB, "m[\"managed\"] == true && LIVE.include?(m[\"state\"])", "m[\"managed\"] == true"],
    [LIB, "        kind[m[\"state\"]] += 1\n", "        kind[m[\"state\"].sub(\"planned\", \"active\")] += 1\n"],
    [LIB, "named[m[\"state\"]] += 1", "named[m[\"state\"].sub(\"planned\", \"active\")] += 1"],
  ]],
  ["mixed types are refused", "record the first holder's type", LIB, "            param[\"type\"] = type if param[\"type\"] == \"empty-list\" && type.end_with?(\"-list\")\n", ""],
  ["refuses without a terminal", "write without a terminal", TOOL, "  refuse \"confirming a pin needs a terminal\" unless $stdin.tty?\n", ""],
  ["refuses without the version number typed", "accept any answer", TOOL, "unless $stdin.gets.to_s.strip == version.to_s", "unless $stdin.gets"],
  ["the prompt follows the difference", "leave out the difference", TOOL, "    print_diff(previous, decoded, values: true)\n  else\n    puts \"first pin", "  else\n    puts \"first pin"],
  ["through a temporary file and a rename", "write in place", TOOL, "  File.binwrite(tmp, bytes)\n  File.rename(tmp, path)\n", "  File.binwrite(path, bytes)\n"],
  ["prints names only", "print the addresses", TOOL, "[key, m[\"kind\"], m[\"state\"]", "[key, m[\"ip\"], m[\"kind\"], m[\"state\"]"],
  ["notes a body published with another catalogue", "skip the catalogue note", TOOL, "unless source[\"role_catalog_sha256\"] == catalogue", "if false"],
  ["notes a body published with another catalogue", "skip the lock note", TOOL, "  return unless commit\n", "  return\n"],
  ["a new version whose inputs did not change", "leave the change rules to CI", TOOL, "{ \"pin\" => pin, \"roles_text\" => roles_text })) if current\n", "{ \"pin\" => pin, \"roles_text\" => roles_text })) if false\n"],
  ["the current pin is not what SSM has", "trust the current pin", TOOL, "    require_none(Fleet::Pin.body_problems(current[\"pin\"], current[\"roles_text\"], previous).map { |p| \"current pin: \#{p}\" })\n", ""],
  # verify --online.
  ["refuses inputs that differ from the body's source", "skip the inputs", LIB, "      INPUT_KEYS.each { |k| out << \"inputs.\#{k} differs from the body's source\" unless pin[\"inputs\"][k] == source[k] }\n", ""],
  ["whose length, digest or schema is not", "skip the length", INVENTORY, "unless decoded[\"bytes\"].bytesize == inv[\"bytes\"]", "if false"],
  ["whose length, digest or schema is not", "skip the digest", INVENTORY, "unless decoded[\"sha256\"] == inv[\"sha256\"]", "if false"],
  ["refuses a summary that is not the body's", "skip the recomputation", LIB, "unless summary_bytes(summary(decoded)) == roles_text", "if false"],
  ["a commit that is not on origin/main", "accept any commit", TOOL, "unless git(dir, \"merge-base\", \"--is-ancestor\", commit, \"origin/main\")[2]", "if false"],
  ["a commit that is not on origin/main", "skip the inputs of the commit", TOOL, "unless input_digests(dir, commit) == pin[\"inputs\"]", "if false"],
  ["a body its commit does not render", "skip the render in verify", TOOL, "    require_none(render_problems(dir, commit, decoded[\"bytes\"]))\n", ""],
  ["needs the seat's fleet user", "skip the caller in verify", TOOL, "  principal = fleet_principal(opts) unless opts[:oidc]\n", "  principal = \"host-a\"\n"],
  ["needs the seat's fleet user", "skip the machine in verify", TOOL, "    check_seat(principal, decoded[\"body\"])\n", ""],
  ["belongs to verify --online alone", "let --oidc write", TOOL, "  allow(opts, :version, :allow_seat_change)\n", "  allow(opts, :version, :allow_seat_change, :oidc)\n"],
  ["belongs to verify --online alone", "let --oidc render", TOOL, "    usage \"--render runs on a seat, not with --oidc\" if opts[:render] && opts[:oidc]\n", ""],
  ["a holder change a hand-written pin makes", "compare nothing with the base's version", TOOL, "  previous = was && fetch(opts, was[\"pin\"][\"inventory\"][\"version\"])\n", "  previous = nil\n"],
  ["the seat change a hand-written pin makes", "accept a seat change in verify", TOOL, "unless opts[:allow_seat_change]\n  end", "if false\n  end"],
  ["prints the difference and passes", "print no difference in verify", TOOL, "  if previous\n    print_diff(previous, decoded, values: false)\n  else\n    puts base", "  if previous\n    puts\n  else\n    puts base"],
  ["whose shim passes another slice", "skip compare-shim in verify", TOOL, "    next if ok\n", "    next\n"],
  ["which the summary cannot show", "skip the needs", SLICE, "raise Error, \"\#{machine}: \#{n} needs mount \#{path}\" unless", "next unless true ||"],
  # T4-9.
  ["T4-9 refused: the pin files deleted", "accept a tree without a pin", TOOL, "  now = pinned_in_tree\n  roles = load_roles\n  problems =", "  now = pair_in_tree || exit(0)\n  roles = load_roles\n  problems ="],
  ["one of the two files deleted", "accept one file", TOOL, "  return nil if pin_text.nil? && roles_text.nil?\n", "  exit 0 if pin_text.nil? || roles_text.nil?\n"],
  ["a listed role.json deleted", "skip unknown roles", LIB, "        next out << \"pinned role \#{name} has no roles/\#{name}/role.json\" unless role\n", "        next unless role\n"],
  ["a kind dropped from", "skip the platforms", LIB, "unless role[\"platforms\"].include?(kind)\n          declared", "if false\n          declared"],
  ["the declaration of a used parameter removed", "skip undeclared parameters", LIB, "            next out << \"role \#{name}: parameter \#{pn} is pinned on \#{p[\"holders\"]} holder(s) of kind \#{kind} but not declared\" unless pd\n", "            next unless pd\n"],
  ["the declared type of a used parameter changed", "skip the types", LIB, "unless accepts?(pd[\"type\"], p[\"type\"])", "if false"],
  ["a parameter made required that one holder lacks", "accept a required parameter one holder carries", LIB, "unless carried == holders", "unless carried > 0"],
  ["tags made required on elastic-agent", "count named holders only", LIB, "held = baseline.call(name).include?(kind) ? machines[kind] : mine", "held = mine"],
  ["macos added to a baseline role", "check named kinds only", LIB, "(named.keys | (baseline.call(name) & machines.keys)).sort.each", "named.keys.sort.each"],
  ["cardinality 1 on a role with two", "skip the cardinality", LIB, "if role[\"cardinality\"] == \"1\" && totals", "if false && totals"],
  ["a pinned parameter made derived", "skip derived parameters", LIB, "if pd[\"derive\"] && pd[\"derive\"] != \"agent_tags\"", "if false"],
  ["movable: false on a role with a draining", "skip draining holders", LIB, "if role[\"movable\"] == false && totals[\"draining\"] > 0", "if false"],
  ["note B8", "take an empty list as a list of strings", LIB, "        if v.empty? then \"empty-list\"\n", "        if v.empty? then \"string-list\"\n"],
  ["note B8", "let an empty list fit any type", LIB, "recorded == \"empty-list\" ? declared.to_s.end_with?(\"-list\") :", "recorded == \"empty-list\" ? true :"],
  ["pinned-roles.json edited alone", "skip the digest of the summary", LIB, "unless pin[\"pinned_roles_sha256\"] == Inventory.sha256(roles_text)", "if false"],
  ["machines_by_kind changed with the digest unchanged", "let the summary change alone", LIB, "if old[\"roles_text\"] != new[\"roles_text\"] && !digest", "if false"],
  ["and only the version raised", "let the version change alone", LIB, "inventory.version changes but inventory.sha256 does not\" unless digest", "inventory.version changes but inventory.sha256 does not\" if false"],
  ["but not the commit", "let the commit stay", LIB, "if was[\"home_monitor_commit\"] == now[\"home_monitor_commit\"]", "if false"],
  ["but no input", "let the inputs stay", LIB, "if was[\"inputs\"] == now[\"inputs\"]", "if false"],
  ["the digest changed for the same version", "let every value change without the version", LIB, "        out.concat(changed.map { |f| \"\#{f} changes but inventory.version does not\" })\n", ""],
  *versioned.map { |f| ["#{f} changed alone", "let #{f} change alone", LIB, "(%w[#{versioned.join(" ")}] +", "(%w[#{(versioned - [f]).join(" ")}] +"] },
  *%w[devices_json_sha256 role_catalog_sha256 renderer_sha256].map { |k| ["inputs.#{k} changed alone", "let inputs.#{k} change alone", LIB, "INPUT_KEYS.map { |k| \"inputs.\#{k}\" }", "(INPUT_KEYS - [\"#{k}\"]).map { |k| \"inputs.\#{k}\" }"] },
  ["role made movable", "let a pinned role become movable", LIB, "(fixed - MOVABLE_EARLY).reject { |n| now[n][\"movable\"] == false }", "[]"],
  ["every other pinned movable: false role", "let a second role become movable early", LIB, "MOVABLE_EARLY = %w[mac-block-tracker]", "MOVABLE_EARLY = %w[mac-block-tracker roon-server]"],
  ["a pinned mac-block-tracker made movable", "hold mac-block-tracker until phase 7 too", LIB, "MOVABLE_EARLY = %w[mac-block-tracker]", "MOVABLE_EARLY = %w[]"],
  ["a pinned mac-block-tracker given a baseline", "exempt mac-block-tracker from the baseline rule", LIB, "fixed.select { |n| now[n][\"baseline\"]", "(fixed - MOVABLE_EARLY).select { |n| now[n][\"baseline\"]"],
  ["role given a baseline", "let a pinned role gain a baseline", LIB, "fixed.select { |n| now[n][\"baseline\"] && now[n][\"baseline\"] != was[n][\"baseline\"] }", "[]"],
  ["an unpinned role made movable", "hold every role of the base", TOOL, "was[\"summary\"][\"roles\"].keys.filter_map", "Dir.children(\"\#{REPO}/roles\").filter_map"],
  ["T4-9 passes: an unchanged pin", "hold the movable roles too", LIB, "select { |n| now[n] && was[n][\"movable\"] == false }", "select { |n| now[n] }"],
  ["names the changed fields without a value", "print the values in verify", TOOL, "print_diff(previous, decoded, values: false)", "print_diff(previous, decoded, values: true)"],
  ["names the changed fields without a value", "hide the values at the prompt", TOOL, "print_diff(previous, decoded, values: true)", "print_diff(previous, decoded, values: false)"],
  ["names the changed fields without a value", "let diff --names print values", PLAN, "puts opts[:names] ? ", "puts false ? "],
  ["ACCEPTED_SCHEMAS and the pinned schema changed together", "let both schemas change together", LIB, "      [\"ACCEPTED_SCHEMAS and inventory.schema change together; accept the schema in an earlier pull request\"]\n", "      []\n"],
  ["a --base that is not in the clone", "skip an unknown base", TOOL, "ok ? sha.strip : refuse(\"no commit \#{rev} in this clone\")", "ok ? sha.strip : nil"],
  ["whose ACCEPTED_SCHEMAS cannot be read", "take unreadable schemas as unchanged", LIB, " or raise Error, \"cannot read ACCEPTED_SCHEMAS\"", " or return Inventory::ACCEPTED_SCHEMAS"],
  ["an extra key machines in the pin", "open the key sets", LIB, "(obj.keys - keys).map { |k| \"\#{where} has an unknown key \#{k}\" } + ", ""],
  ["baselines written into the summary", "open the key sets of the summary", LIB, "(obj.keys - keys).map { |k| \"\#{where} has an unknown key \#{k}\" } + ", ""],
  ["shape, a 63-hex sha256", "accept shorter digests", LIB, "/\\A[0-9a-f]{\#{length}}\\z/", "/\\A[0-9a-f]+\\z/"],
  ["shape, a 39-hex commit", "accept shorter commits", LIB, "unless hex?(pin[\"home_monitor_commit\"], 40)", "if false"],
  ["shape, version 0", "accept version 0", LIB, "inv[\"version\"] >= 1", "inv[\"version\"] >= 0"],
  ["shape, a schema setup does not accept", "accept any pinned schema", LIB, "unless Inventory::ACCEPTED_SCHEMAS.include?(inv[\"schema\"])\n", "if false\n"],
  ["shape, a summary of another body", "skip the digest binding", LIB, "unless summary[\"inventory_sha256\"] == pin[\"inventory\"][\"sha256\"]", "if false"],
  ["shape, a pinned_roles_sha256 off by one", "compare the first 63 digits", LIB, "unless pin[\"pinned_roles_sha256\"] == Inventory.sha256(roles_text)", "unless pin[\"pinned_roles_sha256\"][0, 63] == Inventory.sha256(roles_text)[0, 63]"],
  ["shape, a key written twice", "accept any form", LIB, "unless pin_bytes(pin) == pin_text", "if false"],
  # T4-12: delete a path from the skill; let the step pass.
  *(BOUNDARY + GUARD).map { |p| ["boundary 9 and the class D row", "delete #{p} from boundary 9", SKILL, "   - `#{p}`\n", ""] },
  ["boundary 9 and the class D row", "delete the paths from the class D row", SKILL, "（`fleet/pin.json`・`fleet/pinned-roles.json`・`roles/*/role.json`・`roles/catalog.json`、", "（"],
  *GUARD.map { |p| ["boundary 9 and the class D row", "delete #{p} from the class D row", SKILL, p == GUARD.last ? "・`#{p}`" : "`#{p}`・", ""] },
  ["boundary 9 and the class D row", "guard a file the skill does not list", TOOL, "GUARD_FILES = %w[bin/fleet-pin ", "GUARD_FILES = %w[bin/fleet-plan bin/fleet-pin "],
  ["last check before a merge", "let the skill merge a change of the guard", SKILL, "     -e bin/fleet-pin \\\n", ""],
  ["last check before a merge", "let the skill merge a pin change", SKILL, "     -e fleet/pin.json \\\n", ""],
  ["pull request that changes fleet/pin.json", "let the step pass", SUPPLY, "guard-branch --branch \"$HEAD_REF\" --base 'HEAD^1'\n", "guard-branch --branch \"$HEAD_REF\" --base 'HEAD^1' || true\n"],
  ["pull request that changes fleet/pin.json", "let the tool pass fleet/pin.json", LIB, "    GUARDED = [PIN_FILE, ", "    GUARDED = ["],
  ["pull request that changes roles/kibana/role.json", "let the tool pass a role.json", LIB, "ROLES_FILE, \"roles/*/role.json\", ", "ROLES_FILE, "],
  ["adds, deletes or moves", "follow renames", TOOL, "\"--no-renames\", ", ""],
  ["with other files, and other branches", "guard every branch", TOOL, "  unless opts[:branch].start_with?(SELF_HEAL_BRANCH)\n", "  if false\n"],
  ["takes it off the list in lib/fleet/pin.rb", "drop the implementation-file check", TOOL, "  own = files & GUARD_FILES\n", "  own = []\n"],
  ["changes only bin/fleet-pin", "let a branch change bin/fleet-pin", TOOL, "GUARD_FILES = %w[bin/fleet-pin ", "GUARD_FILES = %w["],
  ["changes only lib/fleet/pin.rb", "let a branch change lib/fleet/pin.rb", TOOL, "bin/fleet-pin lib/fleet/pin.rb .github", "bin/fleet-pin .github"],
  ["changes only .github/workflows/test-setup.yml", "let a branch change the workflow", TOOL, " .github/workflows/test-setup.yml .github", " .github"],
  ["changes only .github/workflows/ssm-validation.yml", "let a branch change the online workflow", TOOL, " .github/workflows/ssm-validation.yml .github", " .github"],
  ["changes only .github/workflows/supply-chain.yml", "let a branch change the workflow that runs the step", TOOL, " .github/workflows/supply-chain.yml].freeze", "].freeze"],
  ["runs on every pull request", "skip the step", SUPPLY, "        if: github.event_name == 'pull_request'\n        env:\n          HEAD_REF", "        if: false\n        env:\n          HEAD_REF"],
  ["the step stops when HEAD is not", "guard a branch head", SUPPLY, "{ echo \"HEAD is not GitHub's merge commit\"; exit 1; }", "true"],
  # The other steps of S4-6.
  ["runs this suite and compare_shim_test", "drop compare_shim_test", WORKFLOW, "        ruby test/fleet/compare_shim_test.rb\n", ""],
  ["the offline step applies the change rules", "check out one commit in fleet-pin", WORKFLOW, "        fetch-depth: 2 # the pin steps", "        fetch-depth: 1 # the pin steps"],
  ["the offline step applies the change rules", "drop --base from the offline step", WORKFLOW, "verify --offline \"${base[@]}\"", "verify --offline"],
  ["takes the first parent of the merge commit", "take the recorded base", [
    [WORKFLOW, "      id: filter\n", "      id: filter\n      env:\n        BASE_SHA: ${{ github.event.pull_request.base.sha }}\n"],
    [WORKFLOW, "        base=\"$(git rev-parse 'HEAD^1')\"\n", "        base=\"$(git merge-base \"$BASE_SHA\" HEAD)\"\n"],
  ]],
  ["takes the first parent of the merge commit", "take the branch's fork point", WORKFLOW, "        base=\"$(git rev-parse 'HEAD^1')\"\n", "        base=\"$(git merge-base 'HEAD^1' 'HEAD^2')\"\n"],
  ["takes the first parent of the merge commit", "check out one commit in role-equivalence", WORKFLOW, "        fetch-depth: 0 # the base is", "        fetch-depth: 1 # the base is"],
  ["still compares what the pull request changes", "compare the merge commit with itself", WORKFLOW, "        base=\"$(git rev-parse 'HEAD^1')\"\n", "        base=\"$(git rev-parse HEAD)\"\n"],
  ["stops when HEAD is not a merge commit", "accept any commit as HEAD", WORKFLOW, "{ echo \"HEAD is not GitHub's merge commit\"; exit 1; }\n        base=\"$(git", "true\n        base=\"$(git"],
  ["builds the base tree from the commit", "build the base tree from HEAD", WORKFLOW, "        BASE: ${{ steps.filter.outputs.base }}\n", "        BASE: HEAD\n"],
  ["the online step compares", "check out one commit in ssm-validation", ONLINE, "        fetch-depth: 2 # the pin step compares", "        fetch-depth: 1 # the pin step compares"],
  ["the online step compares", "drop --base from the online step", ONLINE, "          args=(--base 'HEAD^1')\n", "          args=()\n"],
  ["without the label fleet-seat-change", "accept a seat change without the label", ONLINE, "if [ \"$SEAT_CHANGE\" = true ]; then", "if true; then"],
  ["with the label fleet-seat-change", "ignore the label", ONLINE, "            args+=(--allow-seat-change)\n", ""],
  ["the label accepts no other holder change", "let the option accept every holder change", TOOL, "    problems += Fleet::Pin.holder_problems(previous[\"body\"], decoded[\"body\"], roles)\n", "    problems += Fleet::Pin.holder_problems(previous[\"body\"], decoded[\"body\"], roles) unless opts[:allow_seat_change]\n"],
  ["a label event starts the online job again", "leave the label events out", ONLINE, ", labeled, unlabeled ]", " ]"],
  ["a label event starts the online job again", "run only for one label", ONLINE, "    if: github.event.pull_request.user.login != 'dependabot[bot]'\n", "    if: github.event.label.name == 'fleet-seat-change'\n"],
  ["a label event starts the online job again", "start every job on a label", WORKFLOW, "  pull_request:\n    branches: [ main ]\n", "  pull_request:\n    branches: [ main ]\n    types: [ opened, synchronize, reopened, labeled ]\n"],
  # One per rule of plan section 1.1 that lib/fleet/pin.rb adds to the resolver's.
  ["a planned machine with a role", "skip planned machines", LIB, "            Resolver.slice(inventory: active, roles: uncounted, machine: key)\n", ""],
  ["does not count against cardinality", "count planned holders", LIB, "{ |r| r.merge(\"cardinality\" => \"n\", \"movable\" => true) }", "{ |r| r }"],
  ["refuse an unknown ring", "skip the ring", LIB, "        out << \"\#{key}: unknown ring\" unless RINGS.include?(m[\"ring\"])\n", ""],
  ["refuse no canary", "skip the canary", LIB, "if ready.empty?", "if false"],
  ["a push machine without an ip", "skip the ip of a push machine", LIB, " && !m[\"ip\"].to_s.empty?", ""],
  ["a push machine of another kind", "push any kind", LIB, "PUSH_KINDS.include?(m[\"kind\"]) && ", ""],
  ["one hostname on two machines", "skip shared hostnames", LIB, "if keys.size > 1 }", "if false }"],
  ["an upper-case hostname", "accept upper case", LIB, " && h == h.downcase", ""],
  ["a managed phone", "manage any kind", LIB, "if NEVER_MANAGED.include?(m[\"kind\"])", "if false"],
  ["an unmanaged machine with roles", "skip unmanaged machines", LIB, "unless bound.empty?", "if false"],
  ["provides on a managed machine", "skip provides", LIB, "if m.key?(\"provides\")", "if false"],
], focus: true)
FleetTest.finish
