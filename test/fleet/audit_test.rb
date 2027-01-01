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
# the ones only such a cookbook uses (mcp-probe, consent-app, lxc-shared-user, amdgpu-dpm,
# ac-loss-power-on).
# Each conversion adds its own. With the PVE host, the last entry that called
# lxc_entry, came the cookbooks of roles/lxc-core (node-exporter, timezone, ...).
ROLE_ONLY = %w[
  ac-loss-power-on amdgpu-dpm apt-upgrades auto-mitamae-orchestrator auto-mitamae-target consent-app lan-vpc-route
  lxc-apm-server lxc-consent
  lxc-dev-workstation lxc-elasticsearch lxc-es-memory lxc-homebridge lxc-hydra lxc-kibana lxc-mask-unsupported-units
  lxc-monitoring lxc-pro-router lxc-roon lxc-roon-mcp lxc-samba lxc-shared-user lxc-systemd-hardening-fix lxc-weave
  mac-block-tracker mcp-probe node-exporter pve-host restic-backup self-heal-loops self-heal-observer sshd-hardening timezone
  unbound unbound-watchdog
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

# Each case below adds one file to the synthetic tree; [ok, unreachable, output].
def audit_with(files, *args, env: {})
  Dir.mktmpdir("fleet-audit") do |dir|
    tree(dir)
    files.each { |rel, text| write(dir, rel, text) }
    out, err, st = Open3.capture3(env, RbConfig.ruby, "#{FleetTest::ROOT}/#{AUDIT}", "--root", dir, *args)
    [st.success?, out[/unreachable\s+: \d+ \(([^)]*)\)/, 1].to_s.split(", "), out + err]
  end
end
FleetTest.check("audit reads recipes as UTF-8 whatever the caller's locale (LC_ALL=C)") do
  ok, _, output = audit_with({ "cookbooks/cb-entry/default.rb" => "# 日本語のコメント\n" }, env: { "LC_ALL" => "C", "LANG" => "C" })
  puts output.lines.first(3).map { |l| "     #{l}" }.join unless ok
  ok
end
FleetTest.check("audit counts a per-OS split cookbook (darwin.rb and linux.rb, no default.rb) that nothing includes") do
  ok, unreachable, = audit_with({ "cookbooks/cb-split/darwin.rb" => "\n", "cookbooks/cb-split/linux.rb" => "\n" })
  !ok && unreachable == ["cb-split"]
end
FleetTest.check("audit: an include inside a def ... end body is not an edge") do
  ok, unreachable, = audit_with({ "cookbooks/cb-helper/default.rb" => "\n",
                                  "cookbooks/functions/default.rb" => "def helper\n  include_cookbook \"cb-helper\"\nend\n" })
  !ok && unreachable == ["cb-helper"]
end
FleetTest.check("audit: a stale include (its target recipe does not exist) fails, though its cookbook name is reached") do
  ok, unreachable, output = audit_with({ "cookbooks/cb-gone/linux.rb" => "\n", "cookbooks/cb-gone/darwin.rb" => "\n",
                                         "roles/role-a/default.rb" => "include_cookbook \"cb-role\"\ninclude_cookbook \"cb-gone\"\n" })
  !ok && unreachable.empty? && output.include?("roles/role-a/default.rb: include_cookbook \"cb-gone\" -> cookbooks/cb-gone/default.rb does not exist")
end
FleetTest.check("audit: a recipe that reads cookbooks/X/files or ../X/files keeps X reachable") do
  ok, = audit_with({ "cookbooks/cb-store/default.rb" => "\n", "cookbooks/cb-sibling/default.rb" => "\n",
                     "converge.rb" => "include_recipe \"cookbooks/cb-engine/default\"\nFile.read(\"cookbooks/cb-store/files/x\")\n",
                     "cookbooks/cb-engine/default.rb" => "File.read(File.join(__dir__, \"../cb-sibling/files/y\"))\n" })
  ok
end
FleetTest.check("audit: a stale include inside a CI test recipe heredoc fails") do
  wf = "      run: |\n        cat > t.rb << 'EOF'\n        include_cookbook \"cb-gone\"\n        EOF\n"
  ok, _, output = audit_with({ ".github/workflows/w.yml" => wf })
  !ok && output.include?(".github/workflows/w.yml:3: include_cookbook \"cb-gone\" -> cookbooks/cb-gone/default.rb does not exist")
end
FleetTest.check("audit: a recipe heredoc in a form the CI-recipe scan does not read fails") do
  wf = "      run: |\n        cat <<'EOF' > t.rb\n        include_cookbook \"cb-entry\"\n        EOF\n"
  ok, _, output = audit_with({ ".github/workflows/w.yml" => wf })
  !ok && output.include?(".github/workflows/w.yml:2: unsupported recipe heredoc form")
end

FleetTest.positive_controls(__FILE__, [
  ["drop the role roots", AUDIT, "(exclude_pve ? [] : Dir[\"pve/*.rb\"].sort) + ROLE_ROOTS)", "(exclude_pve ? [] : Dir[\"pve/*.rb\"].sort))"],
  ["treat every roles/*/default.rb as a root", AUDIT, "ROLE_ROOTS = Dir[\"roles/*/role.json\"].sort.map { |f| File.join(File.dirname(f), \"default.rb\") }",
   "ROLE_ROOTS = Dir[\"roles/*/default.rb\"].sort"],
  ["drop the converge.rb root", AUDIT, "\"claude-cloud.rb\", \"converge.rb\"]", "\"claude-cloud.rb\"]"],
  ["ignore --exclude-entries", AUDIT, "(exclude_pve ? [] : Dir[\"pve/*.rb\"].sort)", "Dir[\"pve/*.rb\"].sort"],
  ["read recipes in the caller's locale", AUDIT, "Encoding.default_external = Encoding::UTF_8\n", ""],
  ["count only cookbooks with a default.rb", AUDIT, ".select { |d| File.directory?(d) && !Dir[\"\#{d}/*.rb\"].empty? }",
   ".select { |d| File.file?(\"\#{d}/default.rb\") }"],
  ["follow includes inside method bodies", AUDIT, "next unless method_body_indents.empty?", "next if false"],
  ["drop stale includes", AUDIT, "missing_targets << \"\#{include_as_written} -> \#{path} does not exist\" if", "nil if"],
  ["ignore file-store references", AUDIT, "file_store_cookbooks(line).each { |cb| reached_cookbooks << cb }", "nil"],
  ["skip CI test recipes", AUDIT, "ci_stale << \"\#{rel}:\#{ln}: include_cookbook", "nil && ci_stale << \"\#{rel}:\#{ln}: include_cookbook"],
  ["skip a recipe heredoc in another form", AUDIT, "elsif raw =~ /<<.*\\.rb\\b|\\.rb\\b.*<</", "elsif false"],
  ["read include_recipe paths without appending .rb", AUDIT, "path.end_with?(\".rb\") ? path : \"\#{path}.rb\"", "path"],
])
FleetTest.finish
