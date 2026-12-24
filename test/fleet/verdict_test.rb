# frozen_string_literal: true
#
# The required check syntax-check is a verdict: a job that only reads the results
# of other jobs in test-setup.yml. A verdict that is skipped counts as passed, and
# one that is always green hides every failure behind it. So this suite runs behind
# the verdict and in another required check, supply-chain, and each run checks that
# the other is there: only a change of both workflows can switch it off.
#
#   ruby test/fleet/verdict_test.rb
require_relative "helper"

WORKFLOW = ".github/workflows/test-setup.yml"
SUPPLY = ".github/workflows/supply-chain.yml"
SETUP, CHAIN = [WORKFLOW, SUPPLY].map { |f| YAML.load_file("#{FleetTest::ROOT}/#{f}") }
JOBS = SETUP["jobs"].freeze
VERDICT = JOBS.fetch("syntax-check").freeze
NEEDS = VERDICT["needs"].freeze
REQUIRED = (NEEDS - ["role-equivalence"]).freeze
# A job outside the verdict is listed here, so a new job is either in it or left out on
# purpose. apt-upgrades is a required check itself; the others are not required.
OUTSIDE = %w[test-macos test-linux apt-upgrades cos-distribution deskstack-privacy session-search-linux memory-session-suites error-simulation converge-real].freeze

def verdict(changed = {}, without: [])
  needs = (NEEDS - without).to_h { |job| [job, { "result" => changed.fetch(job, "success"), "outputs" => {} }] }
  Open3.capture2e({ "NEEDS" => JSON.generate(needs) }, "bash", "-e", "-c", VERDICT["steps"][0]["run"])[1].success?
end

FleetTest.check("syntax-check waits for every job of the workflow that is not listed as outside") do
  NEEDS.sort == (JOBS.keys - OUTSIDE - ["syntax-check"]).sort
end
# Compared whole, so that no other key can skip the job or its step, or hide its result.
FleetTest.check("syntax-check runs whatever its jobs returned, and its one step reads their results") do
  VERDICT.reject { |k, _| %w[needs steps].include?(k) } ==
    { "runs-on" => "ubuntu-latest", "if" => "always() && github.event_name != 'schedule'", "timeout-minutes" => 5, "permissions" => {} } &&
    VERDICT["steps"].map { |st| st.except("run") } == [{ "name" => "Every shard succeeded", "env" => { "NEEDS" => "${{ toJSON(needs) }}" } }]
end
# 'other' stands for a result that GitHub adds later.
FleetTest.check("syntax-check passes only when every required job succeeded") do
  verdict && REQUIRED.all? { |job| %w[failure cancelled skipped other].none? { |r| verdict({ job => r }) } && !verdict(without: [job]) }
end
FleetTest.check("syntax-check passes whatever role-equivalence, which is advisory, returned") do
  %w[failure cancelled skipped].all? { |r| verdict({ "role-equivalence" => r }) }
end
FleetTest.check("no required job, and none of its steps, can be skipped or fail and still report success") do
  [*REQUIRED, "apt-upgrades"].all? do |name|
    job = JOBS.fetch(name)
    job["if"] == "github.event_name != 'schedule'" && !job.key?("continue-on-error") &&
      job["steps"].none? { |st| %w[if continue-on-error shell].any? { |key| st.key?(key) } }
  end
end
# GitHub skips a job after a failure in its needs, and counts a skipped required check as
# passed. Behind the verdict a skipped job fails it.
FleetTest.check("apt-upgrades, a required check outside the verdict, waits for no job") do
  !JOBS.fetch("apt-upgrades").key?("needs")
end
FleetTest.check("no job takes another job's check name, and no default shell drops -e") do
  JOBS.each_value.none? { |job| job.key?("name") || job.key?("defaults") } && !SETUP.key?("defaults")
end
# YAML reads the key `on` as true.
FleetTest.check("supply-chain runs this suite on every pull request, and fails with it") do
  job = CHAIN["jobs"].fetch("supply-chain")
  suite = job["steps"].select { |st| st["run"].to_s.include?("verdict_test") }
  CHAIN[true].key?("pull_request") && CHAIN[true]["pull_request"].nil? && !CHAIN.key?("defaults") &&
    %w[if name needs continue-on-error defaults].none? { |key| job.key?(key) } &&
    suite.map { |st| st.except("name") } == [{ "run" => "ruby test/fleet/verdict_test.rb" }]
end

FleetTest.check("fleet-catalogue runs this suite too, so that dropping it from supply-chain fails syntax-check") do
  JOBS.fetch("fleet-catalogue")["steps"].one? { |st| st["run"].to_s.lines.map(&:strip).include?("ruby test/fleet/verdict_test.rb") }
end

STEP = "    - name: Every shard succeeded\n"
FleetTest.positive_controls(__FILE__, [
  ["waits for every job", "leave a shard out of the verdict", WORKFLOW, "    - fleet-catalogue\n", ""],
  ["waits for every job", "leave fleet-pin out and count six", [[WORKFLOW, "    - fleet-pin\n", ""], [WORKFLOW, "length == 7", "length == 6"]]],
  ["whatever its jobs returned", "skip the verdict after a failure", WORKFLOW, "    if: always() && github.event_name != 'schedule'\n", "    if: github.event_name != 'schedule'\n"],
  ["whatever its jobs returned", "skip the verdict's step", WORKFLOW, STEP, "#{STEP}      if: github.event_name == 'push'\n"],
  ["whatever its jobs returned", "let the verdict's step fail", WORKFLOW, STEP, "#{STEP}      continue-on-error: true\n"],
  ["whatever its jobs returned", "read constant results", WORKFLOW, "        NEEDS: ${{ toJSON(needs) }}\n", "        NEEDS: '{}'\n"],
  ["every required job succeeded", "accept a skipped or cancelled shard", WORKFLOW, "all(.[]; .result == \"success\")", "all(.[]; .result != \"failure\")"],
  ["every required job succeeded", "list the bad results", WORKFLOW, "all(.[]; .result == \"success\")", "all(.[]; .result | IN(\"failure\", \"cancelled\", \"skipped\") | not)"],
  ["every required job succeeded", "accept a missing shard", WORKFLOW, "length == 7 and ", ""],
  ["every required job succeeded", "print the verdict only", WORKFLOW, "jq -e 'del", "jq 'del"],
  ["which is advisory", "require role-equivalence", WORKFLOW, "del(.[\"role-equivalence\"]) | length == 7", "length == 8"],
  ["no required job, and none", "let a shard fail", WORKFLOW, "  fleet-pin:\n    runs-on: ubuntu-latest\n", "  fleet-pin:\n    runs-on: ubuntu-latest\n    continue-on-error: true\n"],
  ["no required job, and none", "set a step aside", WORKFLOW, "    - name: Cookbook guardrails", "    - if: false\n      name: Cookbook guardrails"],
  ["waits for no job", "let a failed job skip apt-upgrades", WORKFLOW, "  apt-upgrades:\n", "  apt-upgrades:\n    needs: test-linux\n"],
  ["another job's check name", "call a shard syntax-check", WORKFLOW, "  generators:\n", "  generators:\n    name: syntax-check\n"],
  ["another job's check name", "run the steps without -e", WORKFLOW, "\njobs:\n", "\ndefaults:\n  run:\n    shell: bash {0}\n\njobs:\n"],
  ["supply-chain runs this suite", "skip this suite", SUPPLY, "        run: ruby test/fleet/verdict_test.rb\n", "        if: false\n        run: ruby test/fleet/verdict_test.rb\n"],
  ["supply-chain runs this suite", "ignore its result", SUPPLY, "        run: ruby test/fleet/verdict_test.rb\n", "        run: ruby test/fleet/verdict_test.rb || true\n"],
  ["supply-chain runs this suite", "run it for some paths only", SUPPLY, "  pull_request:\n", "  pull_request:\n    paths: ['cookbooks/**']\n"],
  ["fleet-catalogue runs this suite too", "run the suite in supply-chain only", WORKFLOW, "        ruby test/fleet/verdict_test.rb\n", ""],
], focus: true)
FleetTest.finish
