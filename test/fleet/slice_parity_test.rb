# frozen_string_literal: true
#
# T4-6 of the role split plan (phase 4, section 5.4): mruby/CRuby parity of
# the slice. For every managed machine of the synthetic inventory (and of a
# variant with faults, so error messages are compared too), the line written
# by test/fleet/slice-under-mitamae.rb under mitamae's mruby must be
# byte-identical to CRuby's `bin/fleet-plan slice <key>` output.
#
#   ruby test/fleet/slice_parity_test.rb   # MITAMAE=<binary>, default bin/mitamae (./bin/setup)
require_relative "helper"

ENV["MITAMAE"] ||= "#{FleetTest::REPO}/bin/mitamae"
ROOT = FleetTest::ROOT
FIX = "#{FleetTest::FIXTURES}/inventory-synthetic.json"

def mruby_lines(dir, inventory)
  attrs = { "fleet_slice" => { "lib_dir" => "#{ROOT}/lib/fleet", "roles_dir" => "#{ROOT}/roles", "inventory" => inventory,
                               "out" => "#{dir}/out.txt" } }
  File.write("#{dir}/attrs.json", JSON.generate(attrs))
  log, st = Open3.capture2e(ENV["MITAMAE"], "local", "-j", "#{dir}/attrs.json", "#{ROOT}/test/fleet/slice-under-mitamae.rb", chdir: dir)
  puts log.lines.last(4).map { |l| "     | #{l}" }.join unless st.success?
  st.success? && File.exist?("#{dir}/out.txt") ? File.read("#{dir}/out.txt").lines.map(&:chomp) : nil
end

def cruby_lines(inventory)
  body = JSON.parse(File.read(inventory))
  body["machines"].keys.sort.select { |k| body["machines"][k]["managed"] == true }.map do |k|
    out, err, st = FleetTest.run("bin/fleet-plan", "slice", k, "--inventory", inventory)
    st.success? ? "#{k}\t#{out.chomp}" : "#{k}\tERROR #{err.chomp.sub(/\Afleet-plan: /, "")}"
  end
end

def parity(inventory)
  Dir.mktmpdir("fleet-t4-6") do |dir|
    m = mruby_lines(dir, inventory)
    c = cruby_lines(inventory)
    (m || []).zip(c).each { |a, b| puts "     mruby: #{a}\n     cruby: #{b}" unless a == b }
    yield(m, c) if block_given?
    !m.nil? && m == c
  end
end

FleetTest.check("T4-6 mitamae binary present (#{ENV["MITAMAE"]})") { File.executable?(ENV["MITAMAE"]) }
FleetTest.check("T4-6 every synthetic machine's slice is byte-identical under mruby and CRuby") do
  parity(FIX) { |_m, c| puts "     #{c.size} machines" }
end
FleetTest.check("T4-6 error messages are identical too (faulty variant of the fixture)") do
  Dir.mktmpdir("fleet-t4-6-bad") do |dir|
    b = JSON.parse(File.read(FIX))
    b["machines"]["host-g"]["roles"] << { "role" => "no-such-role" }
    b["machines"]["host-d"]["roles"][0]["params"].delete("service_nic")
    b["machines"]["host-k"]["frame"]["unprivileged"] = true
    File.write("#{dir}/bad.json", JSON.generate(b))
    errors = 0
    ok = parity("#{dir}/bad.json") { |_m, c| errors = c.count { |l| l.include?("\tERROR ") } }
    ok && errors == 3
  end
end

FleetTest.positive_controls(__FILE__, [
  ["use a CRuby-only method in slice.rb (Array#sum)", "lib/fleet/slice.rb",
   "active = hs.select { |h| h[1] == \"active\" }.size", "active = hs.sum { |h| h[1] == \"active\" ? 1 : 0 }"],
  ["use a CRuby-only method in slice.rb (Array#sum in the draining count)", "lib/fleet/slice.rb",
   "draining = hs.size - active", "draining = hs.sum { |h| h[1] == \"draining\" ? 1 : 0 }"],
])
FleetTest.finish
