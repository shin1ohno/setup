# frozen_string_literal: true
#
# Evaluates cookbooks/ssh-keys/default.rb unmodified under CRuby through a stub
# mitamae DSL and verifies the generated `~/.ssh/config.d/ssh-keys` both textually
# and with real `ssh -F <file> -G <host>`.
#
# What this protects:
#   - Devices that have a `/host-registry/home-local-records` A record whose
#     IP does not belong to another device in `/host-registry/devices` get a
#     bare alias (`Host <k>` -> `HostName <k>.home.local`) with
#     `AddressFamily inet` on `<k>` and `<k>.home.local`, while keeping `<k>.*`
#     (MagicDNS / mDNS) working without forcing IPv4.
#   - Entries whose `home.local` label now points at another device's IP (e.g.
#     `pro` -> `roon` LXC at 192.168.1.20) NEVER get a bare `home.local` alias.
#   - Hosts absent from `home-local-records` (e.g. `neo`) stay `<k>.*`.
#   - Missing or malformed `/host-registry/home-local-records` degrades cleanly
#     to `<k>.*` only with no warning.
#
# Fixtures mirror the real `/host-registry/devices` SSM payload (no `managed`
# field; `contracts.tf` strips it before publishing `/host-registry/devices`).
#
# Positive controls: three mutants (IP-owner check removed, home-local-records
# check removed, AddressFamily inet removed) MUST each fail.
#
# Usage: ruby test-ssh-config.rb [RECIPE]
require "json"
require "open3"
require "tmpdir"

HERE = File.expand_path(__dir__)
DEFAULT_RECIPE = File.join(HERE, "..", "default.rb")

K_MINI = "AAAAC3NzaC1lZDI1NTE5AAAAIDiiAfTAHAfzxbA6U5L2BV31j+PVsWRJjQt0fIh4cvzB"
K_PRODEV = "AAAAC3NzaC1lZDI1NTE5AAAAIG/SIURPGcs4RU+FsTjVub8TJhNDRgiYtqFzBm2riddh"
K_WORKPRO = "AAAAC3NzaC1lZDI1NTE5AAAAIOYNORPASnxTHLnGqaKfAyIwQKXxthNa5hyYPZvyPx/o"
K_NEO = "AAAAC3NzaC1lZDI1NTE5AAAAIHSa0nFH0y4Cb7il4YsU73bvsjpMu11bmvM5LeenOokY"
K_NRT = "AAAAC3NzaC1lZDI1NTE5AAAAINqGHsDvR/HiqPxZhZ+W+HbfKvcU7ybWmYpHMtRsFWpI"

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

class RecipeFixture
  Result = Struct.new(:stdout, :exit_status)

  attr_reader :node, :files

  def initialize(home, ssm, hostname: "mini")
    @home = home
    @ssm = ssm
    @hostname = hostname
    @files = {}
    @node = { setup: { user: "fixture", group: "fixture", home: home, root: "#{home}/.setup" } }
  end

  def include_platform_cookbook(_name); end

  def require_external_auth(**_opts); end

  def run_command(command, **_opts)
    raise "unexpected command: #{command.inspect}" unless command.is_a?(String)
    return Result.new("#{@hostname}\n", 0) if command == "hostname -s"

    name = command[/--name '([^']+)'/, 1]
    raise "unexpected command: #{command.inspect}" unless name && command.start_with?("aws ssm get-parameter ")

    @ssm.key?(name) ? Result.new("#{@ssm[name]}\n", 0) : Result.new("", 1)
  end

  def directory(_path); end

  def file(path, &block)
    rec = ResourceRecorder.new
    rec.instance_eval(&block) if block
    @files[path] = rec.attrs
  end

  def execute(_name, &block)
    rec = ResourceRecorder.new
    rec.instance_eval(&block) if block
  end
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

def shown(got, want)
  got == want ? "" : " (got #{got.inspect}, want #{want.inspect})"
end

def sample_devices
  {
    "devices" => {
      "mini" => {
        "kind" => "macos",
        "ssh" => { "user" => "shin1ohno", "key_file" => "mini_ed25519", "ssm_prefix" => "/ssh-keys/devices/mini" },
      },
      "pro-dev" => {
        "kind" => "lxc",
        "ip" => "192.168.1.64",
        "ssh" => { "user" => "shin1ohno", "key_file" => "pro_ed25519", "ssm_prefix" => "/ssh-keys/devices/pro" },
      },
      "work-pro" => {
        "kind" => "macos",
        "hostname_override" => "DGYK09TW31",
        "ssh" => { "user" => "sh1", "key_file" => "work-pro_ed25519", "ssm_prefix" => "/ssh-keys/devices/work-pro" },
      },
      "neo" => {
        "kind" => "macos",
        "ssh" => { "user" => "shin1ohno", "key_file" => "neo_ed25519", "ssm_prefix" => "/ssh-keys/devices/neo" },
      },
      "pro" => {
        "kind" => "linux-bare-metal",
        "ssh" => { "user" => "root", "key_file" => "pro_ed25519", "ssm_prefix" => "/ssh-keys/devices/pro" },
      },
      "roon" => {
        "kind" => "lxc",
        "ip" => "192.168.1.20",
        "ssh" => { "key_name" => "roon-lxc" },
      },
      "nrt" => {
        "kind" => "ec2-tailscale",
        "ssh" => { "user" => "ec2-user", "key_file" => "nrt_ed25519", "ssm_prefix" => "/ssh-keys/devices/nrt" },
      },
      "ipad-pro-yebisu" => {
        "kind" => "ios-client",
        "client_only" => true,
        "ssh" => { "ssm_prefix" => "/ssh-keys/devices/ipad-pro-yebisu" },
      },
    },
  }
end

def base_ssm(home_local: :present)
  ssm = {
    "/host-registry/devices" => JSON.generate(sample_devices),
    "/ssh-keys/devices/mini/public" => "ssh-ed25519 #{K_MINI} mini",
    "/ssh-keys/devices/pro/public" => "ssh-ed25519 #{K_PRODEV} pro",
    "/ssh-keys/devices/work-pro/public" => "ssh-ed25519 #{K_WORKPRO} work-pro",
    "/ssh-keys/devices/neo/public" => "ssh-ed25519 #{K_NEO} neo",
    "/ssh-keys/devices/nrt/public" => "ssh-ed25519 #{K_NRT} nrt",
    "/ssh-keys/devices/ipad-pro-yebisu/public" => "ssh-ed25519 #{K_MINI} ipad-pro-yebisu",
  }
  case home_local
  when :present
    ssm["/host-registry/home-local-records"] = JSON.generate(
      "pro-dev" => ["192.168.1.64"],
      "work-pro" => ["192.168.1.90"],
      "mini" => ["192.168.1.43"],
      "pro" => ["192.168.1.20"],
    )
  when :invalid_json
    ssm["/host-registry/home-local-records"] = "{not-json"
  end
  ssm
end

def render(source, ssm)
  MItamae.messages.clear
  Dir.mktmpdir("ssh-keys-config-test-") do |home|
    fixture = RecipeFixture.new(home, ssm)
    fixture.instance_eval(source, File.expand_path(DEFAULT_RECIPE))
    cfg = fixture.files["#{home}/.ssh/config.d/ssh-keys"]
    warnings = MItamae.messages.select { |l, _| l == :warn }.map(&:last)
                      .reject { |w| w.include?("/ssh-keys/devices/mini/private") }
    return {
      content: cfg && cfg[:content],
      home: home,
      warnings: warnings,
    }
  end
end

def ssh_eval(config_text, target)
  Dir.mktmpdir("ssh-keys-sshg-") do |dir|
    cfg = File.join(dir, "config")
    File.write(cfg, config_text)
    out, err, st = Open3.capture3("ssh", "-F", cfg, "-G", target)
    raise "ssh -G #{target} failed (rc=#{st.exitstatus}): #{err}" unless st.success?

    parsed = {}
    out.each_line do |line|
      key, val = line.strip.split(/\s+/, 2)
      next unless key

      if parsed.key?(key)
        parsed[key] = Array(parsed[key]) + [val]
      else
        parsed[key] = val
      end
    end
    parsed
  end
end

def run_suite(label, source, quiet: false)
  r = Reporter.new(label, quiet)

  # 1. Normal case: home-local-records present.
  out = render(source, base_ssm(home_local: :present))
  cfg = out[:content]
  r.check(!cfg.nil? && !cfg.empty?, "config.d/ssh-keys rendered")
  r.check(out[:warnings].empty?, "no unexpected warnings#{shown(out[:warnings], [])}")

  if cfg
    pro_dev = ssh_eval(cfg, "pro-dev")
    r.check(pro_dev["hostname"] == "pro-dev.home.local", "pro-dev resolves HostName to pro-dev.home.local#{shown(pro_dev['hostname'], 'pro-dev.home.local')}")
    r.check(pro_dev["addressfamily"] == "inet", "pro-dev uses AddressFamily inet#{shown(pro_dev['addressfamily'], 'inet')}")
    r.check(pro_dev["user"] == "shin1ohno", "pro-dev uses user shin1ohno#{shown(pro_dev['user'], 'shin1ohno')}")
    r.check(pro_dev["identitiesonly"] == "yes", "pro-dev sets IdentitiesOnly yes#{shown(pro_dev['identitiesonly'], 'yes')}")

    pro_dev_hl = ssh_eval(cfg, "pro-dev.home.local")
    r.check(pro_dev_hl["addressfamily"] == "inet", "pro-dev.home.local uses AddressFamily inet#{shown(pro_dev_hl['addressfamily'], 'inet')}")
    r.check(pro_dev_hl["user"] == "shin1ohno", "pro-dev.home.local uses user shin1ohno#{shown(pro_dev_hl['user'], 'shin1ohno')}")

    pro_dev_ts = ssh_eval(cfg, "pro-dev.bat-qilin.ts.net")
    r.check(pro_dev_ts["hostname"] == "pro-dev.bat-qilin.ts.net", "pro-dev.bat-qilin.ts.net keeps its hostname#{shown(pro_dev_ts['hostname'], 'pro-dev.bat-qilin.ts.net')}")
    r.check(pro_dev_ts["addressfamily"] == "any", "pro-dev.bat-qilin.ts.net keeps AddressFamily any#{shown(pro_dev_ts['addressfamily'], 'any')}")
    r.check(pro_dev_ts["user"] == "shin1ohno", "pro-dev.bat-qilin.ts.net uses user shin1ohno#{shown(pro_dev_ts['user'], 'shin1ohno')}")

    work_pro = ssh_eval(cfg, "work-pro")
    r.check(work_pro["hostname"] == "work-pro.home.local", "work-pro resolves HostName to work-pro.home.local#{shown(work_pro['hostname'], 'work-pro.home.local')}")
    r.check(work_pro["addressfamily"] == "inet", "work-pro uses AddressFamily inet#{shown(work_pro['addressfamily'], 'inet')}")
    r.check(work_pro["user"] == "sh1", "work-pro uses user sh1#{shown(work_pro['user'], 'sh1')}")

    neo = ssh_eval(cfg, "neo")
    r.check(neo["hostname"] == "neo", "neo (absent from home-local-records) keeps bare hostname#{shown(neo['hostname'], 'neo')}")
    r.check(neo["addressfamily"] == "any", "neo keeps AddressFamily any#{shown(neo['addressfamily'], 'any')}")

    pro = ssh_eval(cfg, "pro")
    r.check(pro["hostname"] == "pro", "retired pro (managed=false) is NOT redirected to pro.home.local#{shown(pro['hostname'], 'pro')}")

    nrt = ssh_eval(cfg, "nrt")
    r.check(nrt["hostname"] == "nrt", "nrt (managed=false) keeps bare hostname#{shown(nrt['hostname'], 'nrt')}")
  end

  # 2. Graceful degradation when home-local-records is missing or invalid JSON.
  %i[absent invalid_json].each do |mode|
    deg = render(source, base_ssm(home_local: mode))
    r.check(deg[:warnings].empty?, "home-local-records #{mode}: no warnings#{shown(deg[:warnings], [])}")
    pd = ssh_eval(deg[:content], "pro-dev")
    r.check(pd["hostname"] == "pro-dev", "home-local-records #{mode}: falls back without bare alias#{shown(pd['hostname'], 'pro-dev')}")
    pd_hl = ssh_eval(deg[:content], "pro-dev.home.local")
    r.check(pd_hl["user"] == "shin1ohno", "home-local-records #{mode}: pro-dev.* still matches#{shown(pd_hl['user'], 'shin1ohno')}")
  end

  r.failures
end

def mutate(source, old_str, new_str, desc)
  raise "mutant anchor not found for #{desc}: #{old_str.inspect}" unless source.include?(old_str)

  source.sub(old_str, new_str)
end

recipe_path = ARGV[0] || DEFAULT_RECIPE
source = File.read(recipe_path)
failures = run_suite("head", source)

if ARGV.empty?
  mutants = {
    "negative: ip-owner check removed" =>
      mutate(source, 'ips.all? { |ip| ip_owners[ip].nil? || ip_owners[ip] == k }', "true", "ip-owner check"),
    "negative: home-local-records check removed" =>
      mutate(source, "if home_local_owned.call(k, dev)", "if true", "home-local check"),
    "negative: AddressFamily inet removed" =>
      mutate(source, 'config_entries << "    AddressFamily inet"', 'config_entries << "    # no AddressFamily"', "AddressFamily inet"),
  }
  mutants.each do |desc, mut|
    mf = run_suite(desc, mut, quiet: true)
    ok = mf > 0
    puts "#{ok ? 'PASS' : 'FAIL'}  [control] #{desc} (#{mf} assertion(s) caught it)"
    failures += 1 unless ok
  end
end

puts "\n#{failures == 0 ? 'ALL PASSED' : "#{failures} FAILURE(S)"}"
exit(failures == 0 ? 0 : 1)
