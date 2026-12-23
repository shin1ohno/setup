# frozen_string_literal: true
#
# Shared harness for test/fleet/*_test.rb: one PASS/FAIL line per case, and
# positive controls. Each test file lists mutants (one textual edit of the
# library, the glue or a fixture); the harness copies the tree, applies the
# edit (which must match exactly once), reruns the same test file against the
# copy, and FAILS unless the mutant makes at least one case fail. A mutant
# that passes means the suite cannot see what it claims to test.
require "etc"
require "fileutils"
require "json"
require "open3"
require "tmpdir"
require "yaml"

Encoding.default_external = Encoding::UTF_8

module FleetTest
  # The repository; a mutant run gets it through FLEET_REPO, since its own
  # copy of this file sits inside the copied tree.
  REPO = ENV["FLEET_REPO"] || File.expand_path("../..", __dir__)
  # The tree under test: the repository, or a mutant copy of it.
  ROOT = ENV["FLEET_ROOT"] || REPO
  FIXTURES = "#{ROOT}/test/fleet/fixtures".freeze
  COPIED = %w[bin/fleet-plan bin/fleet-catalog bin/fleet-pin bin/fleet-verify bin/audit-cookbook-reachability
              bin/lint-cookbooks converge.rb lib/fleet fleet test/fleet roles pve config/host-leak-baseline.json
              cookbooks/lxc-monitoring cookbooks/functions cookbooks/host-profile cookbooks/gate-report
              cookbooks/apt-upgrades cookbooks/auto-mitamae-orchestrator/files/hosts.json
              config/host-policy.json cookbooks/ssh-keys/files/aws-config.json .github/workflows/test-setup.yml
              .github/workflows/ssm-validation.yml .github/workflows/supply-chain.yml
              cookbooks/claude-code/files/skills/self-heal-resolve/SKILL.md
              docs/pve-role-placement.md].freeze
  @failed = []

  def self.check(name)
    # A focused mutant runs only the case it names (positive_controls).
    return true if ENV["FLEET_ROOT"] && ENV["FLEET_CASE"] && !name.include?(ENV["FLEET_CASE"])
    ok = begin
      yield
    rescue Exception => e # rubocop:disable Lint/RescueException -- a case must never abort the suite
      puts "     #{e.class}: #{e.message}"
      false
    end
    puts "#{ok ? "PASS" : "FAIL"} #{name}"
    @failed << name unless ok
    ok
  end

  def self.load_lib
    load "#{ROOT}/lib/fleet/resolver.rb"
    load "#{ROOT}/lib/fleet/sd_render.rb"
    load "#{ROOT}/lib/fleet/inventory.rb"
    load "#{ROOT}/lib/fleet/slice.rb"
    load "#{ROOT}/lib/fleet/pin.rb"
  end

  # Runs a tool of the tree under test with CRuby: [stdout, stderr, status].
  def self.run(tool, *args)
    Open3.capture3(RbConfig.ruby, "#{ROOT}/#{tool}", *args)
  end

  def self.fixture(name)
    JSON.parse(File.read("#{FIXTURES}/#{name}"))
  end

  def self.roles
    Dir.glob("#{ROOT}/roles/*/role.json").sort.map { |f| JSON.parse(File.read(f)) }
  end

  # Records the arguments a shim (pve/*.rb) passes to fleet_legacy_entry.
  class ShimArgs
    attr_reader :args

    def include_recipe(_path); end

    def node
      { profile: { ip: "198.51.100.99" } }
    end

    def fleet_legacy_entry(**args)
      @args = args
    end
  end

  def self.shim_args(path)
    shim = ShimArgs.new
    shim.instance_eval(File.read(path), path)
    shim.args
  end

  # The binding that gives every pushed machine of an inventory body the same
  # slice through a shim: {relative path => text} of pve/*.rb, hosts.json and
  # host-profile's table. As in the repository, an Elasticsearch shim takes its
  # address from node[:profile]; every other fact is a literal.
  def self.shim_binding(body, role_files)
    idx = Fleet::Resolver.role_index(role_files)
    machines = body["machines"]
    files = {}
    table = []
    rows = Fleet::Inventory.push_set(body).map do |key|
      m = machines[key]
      named = (m["roles"] || []).to_h { |e| [e["role"], e["params"] || {}] }
      explicit = named.keys - Fleet::Resolver.baselines(idx, m["kind"])
      derived = explicit.flat_map { |r| ((idx[r] || {})["params"] || {}).values.filter_map { |pd| pd["derive"] } }
      facts = {}
      facts["kind: "] = m["kind"].inspect unless m["kind"] == "lxc"
      if derived.include?("ip")
        facts["ip: "] = explicit.include?("elasticsearch-node") ? "node[:profile][:ip]" : m["ip"].inspect
        table << "  #{key.inspect} => { \"ip\" => #{m["ip"].inspect} },\n" if explicit.include?("elasticsearch-node")
      end
      peers = derived.grep(/\Aip_of:/).to_h do |d|
        role = d.sub("ip_of:", "")
        holder = Fleet::Resolver.holders(body, idx, role).find { |h| h[1] == "active" }&.first
        [role, { "key" => holder, "ip" => (machines[holder] || {})["ip"] }]
      end
      facts["peers: "] = peers.inspect unless peers.empty?
      params = named.reject { |_, ps| ps.empty? }
      files["pve/lxc-#{key}.rb"] = "include_recipe \"../cookbooks/functions/default\"\n\nfleet_legacy_entry(\n  machine: #{key.inspect},\n" \
                                   "  roles: #{explicit.inspect},\n  params: #{params.inspect},\n" \
                                   "  facts: { #{facts.map { |k, v| k + v }.join(", ")} },\n)\n"
      row = { "host" => m["ip"], "user" => "root", "role" => "pve/lxc-#{key}.rb", "label" => key }
      row["ct_id"] = m["ct_id"] if m["ct_id"]
      row["canary"] = true if m["ring"] == "canary"
      row
    end
    files["cookbooks/host-profile/default.rb"] = "fleet = {\n  \"other\" => {},\n#{table.join}}\n"
    files["cookbooks/auto-mitamae-orchestrator/files/hosts.json"] = JSON.pretty_generate(rows) + "\n"
    files
  end

  def self.write_files(dir, files)
    files.each do |rel, text|
      FileUtils.mkdir_p(File.dirname("#{dir}/#{rel}"))
      File.write("#{dir}/#{rel}", text)
    end
  end

  def self.copy_tree(dest)
    COPIED.each do |rel|
      src = "#{REPO}/#{rel}"
      FileUtils.mkdir_p(File.dirname("#{dest}/#{rel}"))
      FileUtils.cp_r(src, "#{dest}/#{rel}")
    end
  end

  # mutants: [[name, relative path, from, to], ...] or
  # [[name, [[relative path, from, to, :all?], ...]], ...] for several edits.
  # Each edit must match exactly once unless marked :all (then at least once).
  # from = nil creates the file with the content `to` (it must not exist yet).
  # Mutants run on up to four threads and are reported in list order.
  # focus: each mutant starts with the name (or a part of it) of the one case
  # that must fail; only that case runs, which keeps a long suite short.
  def self.positive_controls(test_file, mutants, focus: false)
    return if ENV["FLEET_ROOT"]
    results = []
    queue = Queue.new
    mutants.each_with_index { |m, i| queue << [m, i] }
    queue.close
    workers = Array.new([Etc.nprocessors, 4].min) do
      Thread.new do
        while (m, i = queue.pop)
          results[i] = focus ? run_mutant(test_file, *m.drop(1), only: m.first) : run_mutant(test_file, *m)
        end
      end
    end
    workers.each(&:join)
    results.each { |name, caught| check(name) { caught } }
  end

  # [case name, caught?] of one mutant.
  def self.run_mutant(test_file, name, *rest, only: nil)
    edits = rest.first.is_a?(Array) ? rest.first : [rest]
    Dir.mktmpdir("fleet-mutant") do |dir|
      copy_tree(dir)
      edits.each do |rel, from, to, all|
        path = "#{dir}/#{rel}"
        if from.nil?
          return ["mutant '#{name}' creates #{rel}, which must not exist", false] if File.exist?(path)
          FileUtils.mkdir_p(File.dirname(path))
          File.open(path, "w") { |f| f.write(to) }
          next
        end
        text = File.read(path)
        hits = text.scan(from).size
        unless all ? hits >= 1 : hits == 1
          return ["mutant '#{name}' edit of #{rel} matches #{all ? "at least" : "exactly"} once (#{hits} found)", false]
        end
        File.open(path, "w") { |f| f.write(all ? text.gsub(from) { to } : text.sub(from) { to }) }
      end
      out, status = Open3.capture2e({ "FLEET_ROOT" => dir, "FLEET_REPO" => REPO, "FLEET_CASE" => only }, RbConfig.ruby, File.expand_path(test_file).sub(REPO, dir))
      failing = out.lines.grep(/^FAIL /).map { |l| l.sub(/^FAIL /, "").strip }
      ["mutant '#{name}' is caught by: #{failing.empty? ? "nothing" : failing.join("; ")}", !status.success? && !failing.empty?]
    end
  end

  def self.finish
    puts(@failed.empty? ? "OK: all cases passed" : "FAILED: #{@failed.size} case(s)")
    exit(@failed.empty? ? 0 : 1)
  end
end
