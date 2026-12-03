# frozen_string_literal: true
#
# Evaluates cookbooks/ssh-keys/default.rb unmodified under CRuby through a stub
# mitamae DSL (`aws ssm get-parameter --output text` answers from an in-memory
# registry, `hostname -s` answers "host-a", any other command raises, resources
# are recorded instead of run) and checks which registry entries end up in the
# authorized_keys managed section.
#
# What this protects: only operator seats are trusted. An entry is an operator
# seat when its ssh block names both a login user (ssh.user) and a key file
# (ssh.key_file), or when it is client_only (a phone/tablet/app key slot).
# Every other entry with an SSM key (a service host whose ssh block carries only
# key_name + ssm_prefix, or only one of user/key_file) is left out: its public
# key is not fetched and not written, and a single INFO line names it. Lines
# outside the managed section stay as they are.
#
# Positive controls: mutants of the recipe (filter removed, client_only clause
# removed, user check dropped, key_file check dropped) MUST each fail; if one
# passes, this harness cannot see what it claims to test and the run FAILS.
#
# Usage: ruby test-operator-seats.rb [RECIPE]
#        ruby test-operator-seats.rb --registry DEVICES_JSON [RECIPE]
#   --registry evaluates the recipe against a real registry document (e.g. the
#   value of /host-registry/devices) with a throwaway public key per SSM prefix
#   and prints, per device, whether its key is trusted. It asserts nothing.
# Exit 0 when every assertion passes. One PASS/FAIL line per assertion.
require "json"
require "tmpdir"

HERE = File.expand_path(__dir__)
DEFAULT_RECIPE = File.join(HERE, "..", "default.rb")

# Public halves of throwaway ed25519 keys.
K1 = "AAAAC3NzaC1lZDI1NTE5AAAAIDiiAfTAHAfzxbA6U5L2BV31j+PVsWRJjQt0fIh4cvzB"
K2 = "AAAAC3NzaC1lZDI1NTE5AAAAIG/SIURPGcs4RU+FsTjVub8TJhNDRgiYtqFzBm2riddh"
K3 = "AAAAC3NzaC1lZDI1NTE5AAAAIOYNORPASnxTHLnGqaKfAyIwQKXxthNa5hyYPZvyPx/o"
K4 = "AAAAC3NzaC1lZDI1NTE5AAAAIHSa0nFH0y4Cb7il4YsU73bvsjpMu11bmvM5LeenOokY"
K5 = "AAAAC3NzaC1lZDI1NTE5AAAAINqGHsDvR/HiqPxZhZ+W+HbfKvcU7ybWmYpHMtRsFWpI"
K6 = "AAAAC3NzaC1lZDI1NTE5AAAAIBFjmjAnya0SojTmMjOk0Isg7eI7fISaMg3dE9H05f5j"
K7 = "AAAAC3NzaC1lZDI1NTE5AAAAIF6HmPE1GsSeNch+NDfNriVuhCVUMTOzqg+YycQAJoj9"
K8 = "AAAAC3NzaC1lZDI1NTE5AAAAIByf1oApOP0R/tLxA2ahqdGqDuVFp/+2EtzFUZKktPcu"
K9 = "AAAAC3NzaC1lZDI1NTE5AAAAIP6ZCZcjKJIymLJlEFKzheu/KuWeh+vrx6dot0JvV29c"
K10 = "AAAAC3NzaC1lZDI1NTE5AAAAIIiVYTXFuPLB+8KA6tSizmsK5lKQ9IKN3UYUO1e4v4RW"
K11 = "AAAAC3NzaC1lZDI1NTE5AAAAILeSLA23VlfhXl7YczMr30SqDbafNXCq52791yo6driS"
K12 = "AAAAC3NzaC1lZDI1NTE5AAAAIJZHGTe6XuBj4pscX3ONzDDUiL7gN5PdPKEB5iWvm75I"

BEGIN_LINE = "# BEGIN ssh-keys-managed"
END_LINE = "# END ssh-keys-managed"

# --- stub mitamae ---

module MItamae
  @messages = []
  class << self
    attr_reader :messages

    def logger
      log = Object.new
      msgs = @messages
      %i[info warn debug error].each { |level| log.define_singleton_method(level) { |m| msgs << [level, m] } }
      log
    end
  end
end

# Records a resource block's attributes (content, command, sensitive, ...).
class ResourceRecorder
  attr_reader :attrs

  def initialize
    @attrs = {}
  end

  def method_missing(name, *args)
    @attrs[name] = args.first
  end

  def respond_to_missing?(*)
    true
  end
end

# The stub DSL the recipe is instance_eval'ed in.
class RecipeFixture
  Result = Struct.new(:stdout, :exit_status)

  # authorized_keys can be made a symlink into /etc/pve (the PVE host's pmxcfs
  # path) without touching the real /etc/pve.
  class File < ::File
    class << self
      attr_accessor :pve_link

      def symlink?(path) = (pve_link && path == pve_link) || super
      def realpath(path, *rest) = pve_link && path == pve_link ? "/etc/pve/priv/authorized_keys" : super
      def exist?(path) = path.start_with?("/etc/pve/") ? false : super
    end
  end

  attr_reader :node, :files, :executes, :commands

  def initialize(home, ssm)
    @home = home
    @ssm = ssm
    @files = {}
    @executes = []
    @commands = []
    @node = { setup: { user: "fixture", group: "fixture", home: home, root: "#{home}/.setup" } }
  end

  def include_platform_cookbook(_name); end

  def require_external_auth(**_opts); end

  def run_command(command, **_opts)
    raise "unexpected command: #{command.inspect}" unless command.is_a?(String)

    @commands << command
    return Result.new("host-a\n", 0) if command == "hostname -s"

    name = command[/--name '([^']+)'/, 1]
    raise "unexpected command: #{command}" unless command.start_with?("aws ssm get-parameter") && name
    return Result.new("", 255) unless @ssm.key?(name)

    Result.new("#{@ssm[name]}\n", 0)
  end

  def directory(_path, &block)
    ResourceRecorder.new.instance_eval(&block)
  end

  def execute(name, &block)
    rec = ResourceRecorder.new
    rec.instance_eval(&block)
    @executes << [name, rec.attrs]
  end

  def file(path, &block)
    rec = ResourceRecorder.new
    rec.instance_eval(&block)
    @files[path] = rec.attrs
  end
end

# --- fixture registry: one entry per shape ---

def seat(prefix, extra = {}) = { "ssh" => { "user" => "op", "key_name" => prefix, "key_file" => "#{prefix}_ed25519",
                                             "ssm_prefix" => "/ssh-keys/devices/#{prefix}" } }.merge(extra)

DEVICES = {
  # Included (operator seats).
  "host-a" => seat("host-a"), # the current device
  "seat-mac" => seat("seat-mac", "hostname_override" => "SERIAL01"),
  "twin-a" => seat("twin"),
  "twin-b" => seat("twin"),
  "client-tablet" => { "client_only" => true, "ssh" => { "ssm_prefix" => "/ssh-keys/devices/client-tablet" } },
  "client-app" => { "kind" => "app-client", "client_only" => true,
                    "ssh" => { "ssm_prefix" => "/ssh-keys/devices/client-app" } },
  # Excluded.
  "svc-a" => { "ssh" => { "key_name" => "svc-a", "ssm_prefix" => "/ssh-keys/devices/svc-a" } },
  "svc-user-only" => { "ssh" => { "user" => "root", "key_name" => "svc-user-only",
                                  "ssm_prefix" => "/ssh-keys/devices/svc-user-only" } },
  "svc-keyfile-only" => { "ssh" => { "key_name" => "svc-keyfile-only", "key_file" => "svc_ed25519",
                                     "ssm_prefix" => "/ssh-keys/devices/svc-keyfile-only" } },
  "svc-blank" => { "ssh" => { "user" => " ", "key_file" => "", "ssm_prefix" => "/ssh-keys/devices/svc-blank" } },
  "svc-client-false" => { "client_only" => false, "ssh" => { "ssm_prefix" => "/ssh-keys/devices/svc-client-false" } },
  "svc-client-string" => { "client_only" => "true",
                           "ssh" => { "ssm_prefix" => "/ssh-keys/devices/svc-client-string" } },
  # Shares the current device's SSM prefix: the key stays (host-a is a seat),
  # but this entry's name must not join the line's comment.
  "svc-shared" => { "ssh" => { "key_name" => "svc-shared", "ssm_prefix" => "/ssh-keys/devices/host-a" } },
  # No SSM key at all: skipped before and after.
  "no-key" => { "ssh" => { "key_name" => "no-key" } },
}.freeze

PUBLIC = {
  "host-a" => "ssh-ed25519 #{K1}",
  "seat-mac" => "ssh-ed25519 #{K2}",
  "twin" => "ssh-ed25519 #{K3}",
  "client-tablet" => "ssh-ed25519 #{K4} someone@tablet",
  "client-app" => "ssh-ed25519 #{K5} app-key",
  "svc-a" => "ssh-ed25519 #{K6}",
  "svc-user-only" => "ssh-ed25519 #{K7}",
  "svc-keyfile-only" => "ssh-ed25519 #{K8}",
  "svc-blank" => "ssh-ed25519 #{K9}",
  "svc-client-false" => "ssh-ed25519 #{K10}",
  "svc-client-string" => "ssh-ed25519 #{K11}",
}.freeze

EXPECTED_MANAGED = [
  "ssh-ed25519 #{K1} host-a",
  "ssh-ed25519 #{K2} seat-mac",
  "ssh-ed25519 #{K3} twin-a,twin-b",
  "ssh-ed25519 #{K4} someone@tablet",
  "ssh-ed25519 #{K5} app-key",
].freeze

EXCLUDED = %w[svc-a svc-user-only svc-keyfile-only svc-blank svc-client-false svc-client-string svc-shared].freeze
EXCLUDED_KEYS = [K6, K7, K8, K9, K10, K11].freeze

def ssm_for(devices, publics)
  ssm = { "/host-registry/devices" => JSON.generate("devices" => devices) }
  publics.each { |prefix, value| ssm["/ssh-keys/devices/#{prefix}/public"] = value }
  ssm
end

def render(source, ssm, existing: nil, pve: false)
  MItamae.messages.clear
  Dir.mktmpdir("ssh-keys-seats-") do |home|
    auth = "#{home}/.ssh/authorized_keys"
    if existing
      Dir.mkdir("#{home}/.ssh")
      File.write(auth, existing)
    end
    RecipeFixture::File.pve_link = pve ? auth : nil
    fixture = RecipeFixture.new(home, ssm)
    error = nil
    begin
      fixture.instance_eval(source, File.expand_path(DEFAULT_RECIPE))
    rescue StandardError => e
      error = "#{e.class}: #{e.message}"
    ensure
      RecipeFixture::File.pve_link = nil
    end
    target = pve ? "#{home}/.setup/ssh-keys/authorized_keys.staged" : auth
    attrs = fixture.files[target]
    return { content: attrs && attrs[:content], commands: fixture.commands, error: error,
             infos: MItamae.messages.select { |l, _| l == :info }.map(&:last),
             warnings: MItamae.messages.select { |l, _| l == :warn }.map(&:last) }
  end
end

def managed_lines(content)
  return nil unless content

  lines = content.lines.map(&:chomp)
  b = lines.index(BEGIN_LINE)
  e = lines.index(END_LINE)
  b && e ? lines[(b + 1)...e] : nil
end

class Reporter
  attr_reader :failures

  def initialize(label, quiet)
    @label = label
    @quiet = quiet
    @failures = 0
  end

  def check(ok, msg)
    @failures += 1 unless ok
    puts "#{ok ? 'PASS' : 'FAIL'}  [#{@label}] #{msg}" unless @quiet
  end
end

def shown(got, want) = got == want ? "" : " (got #{got.inspect[0, 400]}, want #{want.inspect[0, 400]})"

def run_cases(label, source, quiet: false)
  r = Reporter.new(label, quiet)
  ssm = ssm_for(DEVICES, PUBLIC)

  out = render(source, ssm)
  r.check(out[:error].nil?, "fresh host: recipe evaluates#{shown(out[:error], nil)}")
  got = managed_lines(out[:content])
  r.check(got == EXPECTED_MANAGED, "fresh host: managed section holds exactly the operator seats" +
          shown(got, EXPECTED_MANAGED))
  content = out[:content].to_s
  EXCLUDED_KEYS.each_with_index do |key, i|
    r.check(!content.include?(key), "fresh host: key of #{EXCLUDED[i]} is not written")
  end
  r.check(!content.include?("svc-shared"), "fresh host: an excluded entry sharing a seat's key does not join its comment")
  fetched = out[:commands].map { |c| c[%r{--name '(/ssh-keys/devices/[^']+/public)'}, 1] }.compact
  not_fetched = EXCLUDED.reject { |d| d == "svc-shared" }.map { |d| "/ssh-keys/devices/#{d}/public" }
  r.check((fetched & not_fetched).empty?, "fresh host: excluded keys are not fetched#{shown(fetched & not_fetched, [])}")
  want_fetched = %w[host-a seat-mac twin twin client-tablet client-app].map { |p| "/ssh-keys/devices/#{p}/public" }
  r.check(fetched.sort == want_fetched.sort, "fresh host: seat keys are fetched#{shown(fetched.sort, want_fetched.sort)}")
  EXCLUDED.each do |d|
    named = out[:infos].select { |m| m.include?("ssh-keys: #{d} is not an operator seat") }
    r.check(named.length == 1, "fresh host: one INFO line names #{d}#{shown(named.length, 1)}")
  end
  # host-a's private key has no fixture value; that warning is not about this filter.
  warnings = out[:warnings].reject { |w| w.include?("/ssh-keys/devices/host-a/private") }
  r.check(warnings.empty?, "fresh host: no other warnings#{shown(warnings, [])}")

  # A host that converged before the filter: the old managed section trusted
  # service keys. Unmanaged lines (a hand-added key, a hand-added copy of a
  # service key, a hand-added copy of a seat key) are handled as before.
  hand = "ssh-ed25519 #{K12} hand-added"
  svc_copy = "ssh-ed25519 #{K6}"
  seat_copy = "ssh-ed25519 #{K2} old-seat-copy"
  existing = [hand, svc_copy, seat_copy, "", BEGIN_LINE, "ssh-ed25519 #{K6} svc-a", "ssh-ed25519 #{K7} svc-user-only",
              "ssh-ed25519 #{K1} host-a", END_LINE, ""].join("\n")
  out = render(source, ssm, existing: existing)
  got = managed_lines(out[:content])
  r.check(got == EXPECTED_MANAGED, "converged host: service keys leave the managed section" + shown(got, EXPECTED_MANAGED))
  unmanaged = out[:content].to_s.split(BEGIN_LINE).first.to_s.lines.map(&:chomp).reject(&:empty?)
  r.check(unmanaged == [hand, svc_copy], "converged host: unmanaged lines kept as they are, seat copy deduped" +
          shown(unmanaged, [hand, svc_copy]))

  # PVE host: the staged pmxcfs content gets the same managed section.
  out = render(source, ssm, existing: existing, pve: true)
  got = managed_lines(out[:content])
  r.check(got == EXPECTED_MANAGED, "pve host: staged managed section holds exactly the operator seats" +
          shown(got, EXPECTED_MANAGED))

  # Only service entries: nothing is trusted, so no authorized_keys is written
  # (as before, when no key at all was available).
  only_svc = DEVICES.select { |k, _| k == "host-a" || EXCLUDED.include?(k) }
                    .merge("host-a" => seat("host-a"))
  out = render(source, ssm_for(only_svc, PUBLIC.reject { |k, _| k == "host-a" }))
  r.check(out[:content].nil?, "service entries only: no authorized_keys written#{shown(out[:content], nil)}")

  r.failures
end

# --registry: classify a real registry document with the unmodified recipe.
def classify(source, path)
  devices = JSON.parse(File.read(path))["devices"]
  keys = {}
  publics = {}
  devices.each_value do |d|
    prefix = d.dig("ssh", "ssm_prefix") or next
    short = prefix.delete_prefix("/ssh-keys/devices/")
    next if publics.key?(short)

    blob = [[11].pack("N") + "ssh-ed25519" + [32].pack("N") + format("%032d", keys.length)].pack("m0")
    keys[short] = blob
    publics[short] = "ssh-ed25519 #{blob}"
  end
  fixture_devices = devices.dup
  # The recipe needs "hostname -s" (host-a) to match one entry.
  fixture_devices["host-a"] = { "ssh" => { "user" => "op", "key_file" => "x", "ssm_prefix" => "/ssh-keys/devices/zz-host-a" } }
  out = render(source, ssm_for(fixture_devices, publics))
  lines = managed_lines(out[:content]) || []
  devices.each do |name, d|
    prefix = d.dig("ssh", "ssm_prefix")
    if prefix.nil?
      state = "no SSM key (not in the managed set before or after)"
    else
      blob = keys[prefix.delete_prefix("/ssh-keys/devices/")]
      line = lines.find { |l| l.split(/\s+/)[1] == blob }
      state = line ? "TRUSTED" : "NOT TRUSTED (not an operator seat)"
    end
    ssh = d["ssh"] || {}
    puts format("%-20s %-36s user=%-5s key_file=%-5s client_only=%-5s %s", name, prefix.to_s,
                !ssh["user"].to_s.empty?, !ssh["key_file"].to_s.empty?, d["client_only"] == true, state)
  end
end

args = ARGV.dup
registry = nil
if (i = args.index("--registry"))
  registry = args[i + 1]
  args.slice!(i, 2)
end
recipe = File.expand_path(args[0] || DEFAULT_RECIPE)
head = File.read(recipe)

if registry
  classify(head, registry)
  exit 0
end

failures = run_cases("head", head)

if recipe == File.expand_path(DEFAULT_RECIPE)
  filter = /^  unless operator_seat\.call\(dev\)\n.*?^    next\n  end\n/m
  mutants = {
    "negative: operator-seat filter removed" => head.sub(filter, ""),
    "negative: client_only clause removed" => head.sub(/^  return true if dev\["client_only"\] == true\n/, ""),
    "negative: user check dropped" => head.sub('!ssh["user"].to_s.strip.empty? && ', ""),
    "negative: key_file check dropped" => head.sub(' && !ssh["key_file"].to_s.strip.empty?', ""),
  }
  mutants.each do |name, mutant|
    if mutant == head
      failures += 1
      puts "FAIL  [#{name}] could not build the mutant from #{recipe} (pattern drifted)"
      next
    end
    mutant_failures = run_cases(name, mutant, quiet: true)
    ok = mutant_failures.positive?
    failures += 1 unless ok
    puts "#{ok ? 'PASS' : 'FAIL'}  [#{name}] the mutant fails #{mutant_failures} assertion(s)"
  end
end

puts(failures.positive? ? "FAILED: #{failures}" : "OK")
exit(failures.positive? ? 1 : 0)
