# frozen_string_literal: true
#
# T4-11 of the role split plan (phase 4, section 5.4): the reachability
# audit (bin/audit-cookbook-reachability) takes converge.rb and every
# assignable role body (roles/<name>/default.rb beside a role.json) as roots,
# and a roles/ directory without role.json is not a root. Runs the audit on
# synthetic trees built in a temporary directory, and on the repository.
# Positive controls at the end.
#
#   ruby test/fleet/audit_test.rb
require_relative "helper"

AUDIT = "bin/audit-cookbook-reachability"

def write(dir, rel, text)
  FileUtils.mkdir_p(File.dirname("#{dir}/#{rel}"))
  File.write("#{dir}/#{rel}", text)
end

# cb-entry: only the pve/ entry reaches it; cb-role: only the assignable role
# role-a; cb-bundle: only the bundle bundle-b, which the entry includes;
# cb-engine: only converge.rb.
def tree(dir)
  %w[functions cb-entry cb-role cb-bundle cb-engine].each { |c| write(dir, "cookbooks/#{c}/default.rb", "# #{c}\n") }
  write(dir, "pve/lxc-x.rb", "include_recipe \"../cookbooks/functions/default\"\ninclude_cookbook \"cb-entry\"\ninclude_role \"bundle-b\"\n")
  write(dir, "roles/role-a/role.json", "{}\n")
  write(dir, "roles/role-a/default.rb", "include_cookbook \"cb-role\"\n")
  write(dir, "roles/bundle-b/default.rb", "include_cookbook \"cb-bundle\"\n")
  write(dir, "converge.rb", "include_recipe \"cookbooks/cb-engine/default\"\n")
end

# [exit status success?, unreachable cookbook names]
def audit(dir, *args)
  out, err, st = FleetTest.run(AUDIT, "--root", dir, *args)
  line = out[/unreachable\s+: \d+ \(([^)]*)\)/, 1]
  [st.success?, line ? line.split(", ") : [], out + err]
end

def with_tree
  Dir.mktmpdir("fleet-audit") do |dir|
    tree(dir)
    yield dir
  end
end

FleetTest.check("T4-11 positive control: the synthetic tree is fully reachable") do
  with_tree { |d| audit(d)[0] }
end
FleetTest.check("T4-11 with pve/ excluded, the role root and converge.rb still reach their cookbooks") do
  with_tree do |d|
    ok, unreachable, = audit(d, "--exclude-entries", "pve")
    !ok && unreachable.sort == %w[cb-bundle cb-entry functions] && !unreachable.include?("cb-role")
  end
end
FleetTest.check("T4-11 a role with no role.json is not a root (pve/ excluded, the phase 6 rehearsal)") do
  with_tree do |d|
    File.delete("#{d}/roles/role-a/role.json")
    ok, unreachable, = audit(d, "--exclude-entries", "pve")
    !ok && unreachable.include?("cb-role")
  end
end
FleetTest.check("T4-11 a role body without role.json is not a root even with pve/ present") do
  with_tree do |d|
    File.delete("#{d}/roles/role-a/role.json")
    ok, unreachable, = audit(d)
    !ok && unreachable == ["cb-role"]
  end
end
FleetTest.check("T4-11 converge.rb is a root") do
  with_tree do |d|
    File.delete("#{d}/converge.rb")
    ok, unreachable, = audit(d)
    !ok && unreachable == ["cb-engine"]
  end
end
FleetTest.check("T4-11 the repository passes the audit with pve/*.rb and role roots") do
  out, err, st = FleetTest.run(AUDIT, "--root", FleetTest::REPO)
  puts err.lines.first(5).map { |l| "     #{l}" }.join unless st.success?
  st.success? && out.include?("OK: every cookbook is reachable")
end
# The audit does not follow a shim's call, so a role whose entry is converted is
# what keeps its cookbooks reachable: the ones only those entries included, and
# the ones only such a cookbook uses (mcp-probe, consent-app, lxc-shared-user).
# Each conversion adds its own. With the PVE host, the last entry that called
# lxc_entry, came the cookbooks of roles/lxc-core (node-exporter, timezone, ...).
ROLE_ONLY = %w[
  apt-upgrades auto-mitamae-orchestrator auto-mitamae-target consent-app cos-ledger-client lan-vpc-route lxc-apm-server lxc-consent
  lxc-dev-workstation lxc-elasticsearch lxc-es-memory lxc-homebridge lxc-hydra lxc-kibana lxc-mask-unsupported-units
  lxc-monitoring lxc-pro-router lxc-roon lxc-roon-mcp lxc-samba lxc-shared-user lxc-systemd-hardening-fix lxc-weave
  mac-block-tracker mcp-probe node-exporter pve-host self-heal-loops self-heal-observer timezone unbound
  unbound-watchdog
].freeze
FleetTest.check("T4-11 without the role roots, the cookbooks only converted entries used are unreachable in the repository") do
  Dir.mktmpdir("fleet-audit") do |dir|
    text = File.read("#{FleetTest::REPO}/#{AUDIT}")
    next false unless text.scan(" + ROLE_ROOTS)").size == 1
    File.write("#{dir}/audit", text.sub(" + ROLE_ROOTS)", ")"))
    out, _, st = Open3.capture3(RbConfig.ruby, "#{dir}/audit", "--root", FleetTest::REPO)
    unreachable = out[/unreachable\s+: \d+ \(([^)]*)\)/, 1].to_s.split(", ").sort
    puts "     unreachable: #{unreachable.join(", ")}"
    !st.success? && unreachable == ROLE_ONLY
  end
end

# The phase 6 rehearsal on the repository: without pve/, the role files alone
# keep every cookbook reachable, and each role.json counts. roles/ is a copy, so
# that one can go; the rest are links.
def rehearsal
  Dir.mktmpdir("fleet-audit") do |dir|
    (Dir.children(FleetTest::REPO) - %w[.git roles]).each { |f| File.symlink("#{FleetTest::REPO}/#{f}", "#{dir}/#{f}") }
    FileUtils.cp_r("#{FleetTest::REPO}/roles", "#{dir}/roles")
    yield dir if block_given?
    audit(dir, "--exclude-entries", "pve")
  end
end
FleetTest.check("T4-11 the repository passes the audit with pve/ excluded, and not without roles/samba-server/role.json") do
  ok, = rehearsal
  without, unreachable, = rehearsal { |d| File.delete("#{d}/roles/samba-server/role.json") }
  puts "     unreachable: #{unreachable.join(", ")}"
  ok && !without && unreachable.include?("lxc-samba")
end

FleetTest.positive_controls(__FILE__, [
  ["drop the role roots", AUDIT, "(exclude_pve ? [] : Dir[\"pve/*.rb\"].sort) + ROLE_ROOTS)", "(exclude_pve ? [] : Dir[\"pve/*.rb\"].sort))"],
  ["treat every roles/*/default.rb as a root", AUDIT, "ROLE_ROOTS = Dir[\"roles/*/role.json\"].sort.map { |f| File.join(File.dirname(f), \"default.rb\") }",
   "ROLE_ROOTS = Dir[\"roles/*/default.rb\"].sort"],
  ["drop the converge.rb root", AUDIT, "\"claude-cloud.rb\", \"converge.rb\"]", "\"claude-cloud.rb\"]"],
  ["ignore --exclude-entries", AUDIT, "(exclude_pve ? [] : Dir[\"pve/*.rb\"].sort)", "Dir[\"pve/*.rb\"].sort"],
])
FleetTest.finish
