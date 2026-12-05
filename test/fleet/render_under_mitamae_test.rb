# frozen_string_literal: true
#
# T8 of the phase 2 plan (Linear SH1-487): the render under mitamae's mruby
# (bin/mitamae local test/fleet/render-under-mitamae.rb, which includes the
# CT 111 recipe cookbooks/lxc-monitoring/fleet_sd.rb). The success path
# must write a file byte-identical to CRuby's bin/fleet-plan output; a fetch
# that fails, a resolver that raises (also a ScriptError, which a bare rescue
# misses) and a library that does not load must keep the file, write the
# status and end with exit 0. Positive controls at the end.
#
#   ruby test/fleet/render_under_mitamae_test.rb   # MITAMAE=<binary>, default bin/mitamae (./bin/setup)
require_relative "helper"

ENV["MITAMAE"] ||= "#{FleetTest::REPO}/bin/mitamae"
ROOT = FleetTest::ROOT
FIX = FleetTest::FIXTURES
KEEP = "[\n{\"targets\":[\"198.51.100.200:9100\"],\"labels\":{\"job\":\"node-host-a\",\"host\":\"host-a\"}}\n]\n"

# One mitamae run in a fresh directory. Returns exit status, log, file, status text.
def mitamae(dir, lib_dir: "#{ROOT}/lib/fleet", fetch: ["cat", "#{FIX}/registry-synthetic.json"],
            push_set: "#{FIX}/hosts-synthetic.json", current: nil, allow_shrink: false)
  sd = "#{dir}/node.json"
  File.open(sd, "w") { |f| f.write(current) } if current
  File.open("#{dir}/allow-shrink", "w") { |f| f.write("") } if allow_shrink
  node = { "fleet_sd" => {
    "lib_dir" => lib_dir, "roles_dir" => "#{ROOT}/roles", "push_set" => push_set, "alerts_dir" => "#{FIX}/alerts",
    "prometheus_yml" => "#{FIX}/prometheus-synthetic.yml", "policy" => "#{FIX}/host-policy-synthetic.json",
    "fetch_command" => fetch, "sd_path" => sd, "status_path" => "#{dir}/fleet-sd.prom",
    "allow_shrink_file" => "#{dir}/allow-shrink"
  } }
  File.open("#{dir}/node.json.attrs", "w") { |f| f.write(JSON.generate(node)) }
  log, st = Open3.capture2e(ENV["MITAMAE"], "local", "-j", "#{dir}/node.json.attrs", "#{ROOT}/test/fleet/render-under-mitamae.rb", chdir: dir)
  { exit: st.exitstatus, log: log, file: File.exist?(sd) ? File.read(sd) : nil,
    status: File.exist?("#{dir}/fleet-sd.prom") ? File.read("#{dir}/fleet-sd.prom") : "" }
end

def case_dir
  Dir.mktmpdir("fleet-t8") { |dir| yield dir }
end

status_of = ->(r, res) { r[:status].include?("fleet_sd_render_status{result=\"#{res}\"} 1") }
explain = ->(r) { puts r[:log].lines.last(4).map { |l| "     | #{l}" }.join }

FleetTest.check("T8 mitamae binary present (#{ENV["MITAMAE"]})") { File.executable?(ENV["MITAMAE"]) }

FleetTest.check("T8 (1) success writes the file byte-identical to CRuby bin/fleet-plan") do
  cruby, = Open3.capture2(RbConfig.ruby, "#{ROOT}/bin/fleet-plan", "targets", "node-metrics", "--file-sd",
                          "--registry", "#{FIX}/registry-synthetic.json", "--push-set", "#{FIX}/hosts-synthetic.json",
                          err: File::NULL)
  case_dir do |dir|
    r = mitamae(dir)
    explain.call(r) unless r[:exit].zero?
    r[:exit].zero? && !cruby.empty? && r[:file] == cruby && status_of.call(r, "ok") &&
      r[:status].include?("fleet_sd_targets 4") && r[:status].include?("fleet_sd_ignored_entries 8")
  end
end
FleetTest.check("T8 (2) a fetch that fails keeps the file, reports fetch_failed, exit 0") do
  case_dir do |dir|
    r = mitamae(dir, fetch: ["false"], current: KEEP)
    r[:exit].zero? && r[:file] == KEEP && status_of.call(r, "fetch_failed")
  end
end
FleetTest.check("T8 (3) a resolver that raises keeps the file, reports resolver_error, exit 0") do
  case_dir do |dir|
    File.open("#{dir}/hosts.json", "w") do |f|
      f.write(JSON.generate(JSON.parse(File.read("#{FIX}/hosts-synthetic.json")) + [{ "host" => "198.51.100.16", "label" => "host-f" }]))
    end
    r = mitamae(dir, push_set: "#{dir}/hosts.json", current: KEEP)
    r[:exit].zero? && r[:file] == KEEP && status_of.call(r, "resolver_error") && r[:log].include?("target host-f has no ip") &&
      r[:status].include?("fleet_sd_unscraped{label=\"host-f\",reason=\"no_ip\"} 1")
  end
end
FleetTest.check("T8 (3b) a resolver raising NotImplementedError keeps the file, exit 0") do
  case_dir do |dir|
    FileUtils.mkdir_p("#{dir}/lib")
    FileUtils.cp(Dir.glob("#{ROOT}/lib/fleet/*.rb"), "#{dir}/lib")
    File.open("#{dir}/lib/resolver.rb", "a") do |f|
      f.write("\nmodule ::Fleet\n  module Resolver\n    def self.plan(**_)\n      raise NotImplementedError, \"t8\"\n    end\n  end\nend\n")
    end
    r = mitamae(dir, lib_dir: "#{dir}/lib", current: KEEP)
    explain.call(r) unless r[:exit].zero?
    r[:exit].zero? && r[:file] == KEEP && status_of.call(r, "resolver_error") &&
      r[:log].include?("NotImplementedError: t8")
  end
end
FleetTest.check("T8 (4) a library that does not load keeps the file, reports resolver_error, exit 0") do
  case_dir do |dir|
    r = mitamae(dir, lib_dir: "#{dir}/no-such-lib", current: KEEP)
    explain.call(r) unless r[:exit].zero?
    r[:exit].zero? && r[:file] == KEEP && status_of.call(r, "resolver_error")
  end
end

# Copies the library into dir/lib and appends `extra` to one of its files.
def lib_variant(dir, file, extra)
  FileUtils.mkdir_p("#{dir}/lib")
  FileUtils.cp(Dir.glob("#{ROOT}/lib/fleet/*.rb"), "#{dir}/lib")
  File.open("#{dir}/lib/#{file}", "a") { |f| f.write(extra) }
  "#{dir}/lib"
end
FleetTest.check("T8 (5) a library mruby cannot parse (SyntaxError, a ScriptError) keeps the file, exit 0") do
  case_dir do |dir|
    r = mitamae(dir, lib_dir: lib_variant(dir, "resolver.rb", "\ndef x(\n"), current: KEEP)
    explain.call(r) unless r[:exit].zero?
    r[:exit].zero? && r[:file] == KEEP && status_of.call(r, "resolver_error") && r[:log].include?("SyntaxError")
  end
end
FleetTest.check("T8 (5b) NotImplementedError from SdRender.inputs (outside SdRender.run) keeps the file, exit 0") do
  case_dir do |dir|
    extra = "\nmodule ::Fleet\n  module SdRender\n    def self.inputs(**_)\n      raise NotImplementedError, \"t8 inputs\"\n    end\n  end\nend\n"
    r = mitamae(dir, lib_dir: lib_variant(dir, "sd_render.rb", extra), current: KEEP)
    explain.call(r) unless r[:exit].zero?
    r[:exit].zero? && r[:file] == KEEP && status_of.call(r, "resolver_error") && r[:log].include?("NotImplementedError: t8 inputs")
  end
end
six = "[\n" + (1..6).map { |i| JSON.generate({ "targets" => ["198.51.100.#{100 + i}:9100"], "labels" => { "job" => "node-old-#{i}", "host" => "old-#{i}" } }) }.join(",\n") + "\n]\n"
FleetTest.check("T8 (6) without the allow-shrink file, two targets fewer are kept (validation_failed)") do
  case_dir do |dir|
    r = mitamae(dir, current: six)
    r[:exit].zero? && r[:file] == six && status_of.call(r, "validation_failed")
  end
end
FleetTest.check("T8 (6b) with the allow-shrink file, two targets fewer are written") do
  case_dir do |dir|
    r = mitamae(dir, current: six, allow_shrink: true)
    r[:exit].zero? && r[:file] != six && JSON.parse(r[:file]).size == 4 && status_of.call(r, "ok")
  end
end
FleetTest.check("T8 (7) a SystemStackError (neither StandardError nor ScriptError) keeps the file, exit 0") do
  case_dir do |dir|
    extra = "\nmodule ::Fleet\n  module SdRender\n    def self.inputs(**k)\n      inputs(**k)\n    end\n  end\nend\n"
    r = mitamae(dir, lib_dir: lib_variant(dir, "sd_render.rb", extra), current: KEEP)
    explain.call(r) unless r[:exit].zero?
    r[:exit].zero? && r[:file] == KEEP && status_of.call(r, "resolver_error") && r[:log].include?("SystemStackError")
  end
end

# T8 (8): the production defaults of the recipe, with no node[:fleet_sd] at all.
# A stub `timeout` first on PATH records the fetch command and fails, so no
# AWS call is made; the status write to the production textfile path fails
# for a non-root user, which the log names. Refuses to run where that path is
# writable, so the test never touches a real node_exporter.
textfile = "/var/lib/node_exporter/textfile"
FleetTest.check("T8 (8) production defaults: sd/ under the deploy dir, the textfile path, timeout 30 on the fetch") do
  next (puts("     #{textfile} is writable here; refusing to run") || false) if File.writable?(textfile)
  aws = JSON.parse(File.read("#{ROOT}/cookbooks/ssh-keys/files/aws-config.json"))
  case_dir do |dir|
    FileUtils.mkdir_p(["#{dir}/stub", "#{dir}/deploy/monitoring/sd"])
    File.open("#{dir}/deploy/monitoring/sd/node.json", "w") { |f| f.write(KEEP) }
    File.open("#{dir}/stub/timeout", "w") { |f| f.write("#!/bin/sh\nprintf '%s ' \"$@\" > #{dir}/fetch-args\nexit 1\n") }
    File.chmod(0o755, "#{dir}/stub/timeout")
    File.open("#{dir}/attrs.json", "w") { |f| f.write(JSON.generate("setup" => { "home" => dir })) }
    log, st = Open3.capture2e({ "PATH" => "#{dir}/stub:#{ENV["PATH"]}" }, ENV["MITAMAE"], "local", "-j", "#{dir}/attrs.json",
                              "#{ROOT}/test/fleet/render-under-mitamae.rb", chdir: dir)
    args = File.exist?("#{dir}/fetch-args") ? File.read("#{dir}/fetch-args").strip : ""
    want = "30 aws ssm get-parameter --name /host-registry/devices --query Parameter.Value --output text " \
           "--profile #{aws["aws_profile"]} --region #{aws["aws_region"]}"
    puts "     fetch args: #{args}" unless args == want
    puts log.lines.last(3).map { |l| "     | #{l}" }.join unless st.success?
    st.success? && args == want && File.read("#{dir}/deploy/monitoring/sd/node.json") == KEEP &&
      log.include?("#{dir}/deploy/monitoring/sd/node.json kept") && log.include?("#{textfile}/fleet-sd.prom")
  end
end

glue = "cookbooks/lxc-monitoring/fleet_sd.rb"
load_lines = "      eval(File.read(\"\#{t[:lib_dir]}/resolver.rb\"))\n      eval(File.read(\"\#{t[:lib_dir]}/sd_render.rb\"))\n"
FleetTest.positive_controls(__FILE__, [
  ["use a CRuby-only method (Hash#sum)", "lib/fleet/resolver.rb",
   "\"ignored\" => devices.size", "\"ignored\" => devices.sum { |_k, _v| 1 }"],
  ["remove the rescue from the glue", glue, "    rescue Exception => glue_error", "    rescue NoMemoryError => glue_error"],
  ["narrow the glue's rescue to a bare rescue", glue, "    rescue Exception => glue_error", "    rescue => glue_error"],
  ["narrow the glue's rescue to StandardError, ScriptError", glue, "    rescue Exception => glue_error",
   "    rescue StandardError, ScriptError => glue_error"],
  ["drop the 30 s timeout from the fetch", glue, "fetch_command: [\"timeout\", \"30\", \"aws\",", "fetch_command: [\"aws\","],
  ["move sd_path out of the ./sd mount", glue, "/deploy/monitoring/sd/node.json\",", "/deploy/monitoring/node.json\","],
  ["move status_path out of the textfile dir", glue, "status_path: \"/var/lib/node_exporter/textfile/fleet-sd.prom\",",
   "status_path: \"/var/lib/node_exporter/fleet-sd.prom\","],
  ["drop the allow-shrink wiring", glue, "allow_shrink: File.exist?(t[:allow_shrink_file])", "allow_shrink: false"],
  ["narrow every rescue to StandardError", [["lib/fleet/sd_render.rb", "rescue Exception", "rescue StandardError", :all],
                                            [glue, "rescue Exception", "rescue StandardError", :all]]],
  ["load the library at compile time", [[glue, load_lines, ""],
                                        [glue, "fleet_sd_override = node[:fleet_sd] || {}\n",
                                         "fleet_sd_override = node[:fleet_sd] || {}\nt = fleet_sd_override\n#{load_lines.gsub(/^ +/, "")}"]]],
])
FleetTest.finish
