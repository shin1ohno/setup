# frozen_string_literal: true
#
# Shared harness for test/fleet/*_test.rb: one PASS/FAIL line per case, and
# positive controls. Each test file lists mutants (one textual edit of the
# library, the glue or a fixture); the harness copies the tree, applies the
# edit (which must match exactly once), reruns the same test file against the
# copy, and FAILS unless the mutant makes at least one case fail. A mutant
# that passes means the suite cannot see what it claims to test.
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
  COPIED = %w[bin/fleet-plan bin/fleet-catalog bin/audit-cookbook-reachability lib/fleet test/fleet roles pve
              cookbooks/lxc-monitoring cookbooks/functions cookbooks/auto-mitamae-orchestrator/files/hosts.json
              config/host-policy.json cookbooks/ssh-keys/files/aws-config.json].freeze
  @failed = []

  def self.check(name)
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
  def self.positive_controls(test_file, mutants)
    return if ENV["FLEET_ROOT"]
    mutants.each do |name, *rest|
      edits = rest.first.is_a?(Array) ? rest.first : [rest]
      Dir.mktmpdir("fleet-mutant") do |dir|
        copy_tree(dir)
        applied = edits.all? do |rel, from, to, all|
          path = "#{dir}/#{rel}"
          if from.nil?
            next check("mutant '#{name}' creates #{rel}, which must not exist") { false } if File.exist?(path)
            FileUtils.mkdir_p(File.dirname(path))
            File.open(path, "w") { |f| f.write(to) }
            next true
          end
          text = File.read(path)
          hits = text.scan(from).size
          next check("mutant '#{name}' edit of #{rel} matches #{all ? "at least" : "exactly"} once (#{hits} found)") { false } unless all ? hits >= 1 : hits == 1
          File.open(path, "w") { |f| f.write(all ? text.gsub(from) { to } : text.sub(from) { to }) }
          true
        end
        next unless applied
        out, status = Open3.capture2e({ "FLEET_ROOT" => dir, "FLEET_REPO" => REPO }, RbConfig.ruby, File.expand_path(test_file).sub(REPO, dir))
        failing = out.lines.grep(/^FAIL /).map { |l| l.sub(/^FAIL /, "").strip }
        check("mutant '#{name}' is caught by: #{failing.empty? ? "nothing" : failing.join("; ")}") do
          !status.success? && !failing.empty?
        end
      end
    end
  end

  def self.finish
    puts(@failed.empty? ? "OK: all cases passed" : "FAILED: #{@failed.size} case(s)")
    exit(@failed.empty? ? 0 : 1)
  end
end
