# frozen_string_literal: true
#
# Unit tests for cookbooks/apt-upgrades/lib/render.rb under CRuby (the module
# also runs under mitamae's mruby; test-entries.sh renders it there).
# Plan test T5 (needrestart list-only, homebridge override) plus the render
# invariants the other tests build on.
#
#   ruby cookbooks/apt-upgrades/test/test-render.rb [<cookbook dir>]
dir = ARGV[0] || File.expand_path("..", __dir__)
eval(File.read(File.join(dir, "lib", "render.rb")))
R = AptUpgrades::Render
$pass = 0
$fail = 0
def check(name)
  if yield
    $pass += 1
    puts "ok   #{name}"
  else
    $fail += 1
    puts "FAIL #{name}"
  end
rescue StandardError => e
  $fail += 1
  puts "FAIL #{name}: #{e.class}: #{e.message}"
end

observe = R.config({})
auto = R.config({ mode: "auto" })
hb = R.config({ mode: "auto", package_blacklist: ["homebridge"] })
es = R.config({ mode: "auto", es_gate: true, timer: { on_calendar: "*-*-* 05:30", randomized_delay: "15m" } })
pve = R.config({ mode: "observe", update_lists: false, needrestart: false, unattended_upgrades: false })

check("default mode is observe") { observe["mode"] == "observe" }
check("observe: Unattended-Upgrade 0, lists 1") do
  s = R.auto_upgrades(observe)
  s.include?(%(APT::Periodic::Unattended-Upgrade "0";)) && s.include?(%(APT::Periodic::Update-Package-Lists "1";))
end
check("auto: Unattended-Upgrade 1") { R.auto_upgrades(auto).include?(%(APT::Periodic::Unattended-Upgrade "1";)) }
check("PVE host: Unattended-Upgrade 0, lists 0") do
  s = R.auto_upgrades(pve)
  s.include?(%(APT::Periodic::Unattended-Upgrade "0";)) && s.include?(%(APT::Periodic::Update-Package-Lists "0";))
end
check("origins: Debian and Debian-Security only, after #clear") do
  s = R.unattended_upgrades(auto)
  pats = s.scan(/^\s+"(origin=[^"]*)";$/).flatten
  s.index("#clear Unattended-Upgrade::Origins-Pattern;") < s.index("Unattended-Upgrade::Origins-Pattern {") &&
    pats.sort == ["origin=Debian,codename=${distro_codename},label=Debian",
                  "origin=Debian,codename=${distro_codename},label=Debian-Security",
                  "origin=Debian,codename=${distro_codename}-security,label=Debian-Security"].sort
end
check("no trixie-updates, no third-party origin in the pattern") do
  s = R.unattended_upgrades(auto)
  !s.include?("-updates") && !s.include?("Docker") && !s.include?("site=") && !s.include?("a=stable")
end
check("Automatic-Reboot false, Remove-Unused-Dependencies false") do
  s = R.unattended_upgrades(auto)
  s.include?(%(Unattended-Upgrade::Automatic-Reboot "false";)) && s.include?(%(Unattended-Upgrade::Remove-Unused-Dependencies "false";))
end
check("homebridge blacklisted") do
  R.unattended_upgrades(hb) =~ /Unattended-Upgrade::Package-Blacklist \{\n\s+"homebridge";\n\};/
end
check("T5 needrestart list-only on every config") do
  [observe, auto, hb, es].all? { |c| R.needrestart(c).include?("$nrconf{restart} = 'l';") && R.needrestart(c).include?("$nrconf{kernelhints} = 0;") }
end
check("T5 homebridge never restarted by needrestart") { R.needrestart(hb).include?("qr(^homebridge) => 0") }
check("T5 no override_rc without a blacklist") { !R.needrestart(auto).include?("override_rc") }
check("dpkg lock timeout 120") { R.dpkg_lock.include?(%(DPkg::Lock::Timeout "120";)) }
check("observe renders no drop-in") { R.dropins(observe).empty? && R.dropins(pve).empty? }
check("auto: gate + PATH on both units, metrics after the install unit") do
  d = R.dropins(auto)
  up = d[R::DROPIN_UPGRADE_SERVICE]
  dl = d[R::DROPIN_DAILY_SERVICE]
  up.include?("ExecCondition=/usr/local/sbin/apt-upgrades-gate\n") &&
    dl.include?("ExecCondition=/usr/local/sbin/apt-upgrades-gate --refresh\n") &&
    [up, dl].all? { |x| x.include?("Environment=PATH=/usr/local/lib/apt-upgrades/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin\n") } &&
    up.include?("TimeoutStartSec=45min") && up.include?("ExecStartPost=-/usr/local/sbin/apt-upgrades-metrics") &&
    !d.key?(R::DROPIN_UPGRADE_TIMER)
end
check("es: --es on both units, window with reset line") do
  d = R.dropins(es)
  d[R::DROPIN_UPGRADE_SERVICE].include?("ExecCondition=/usr/local/sbin/apt-upgrades-gate --es\n") &&
    d[R::DROPIN_DAILY_SERVICE].include?("ExecCondition=/usr/local/sbin/apt-upgrades-gate --es --refresh\n") &&
    d[R::DROPIN_UPGRADE_TIMER] == "# Managed by setup cookbooks/apt-upgrades.\n[Timer]\nOnCalendar=\nOnCalendar=*-*-* 05:30\nRandomizedDelaySec=15m\n"
end
check("bad mode raises") { begin; R.config({ mode: "on" }); false; rescue RuntimeError; true; end }
check("unknown origin raises") { begin; R.config({ origins: ["Docker"] }); false; rescue RuntimeError; true; end }
check("auto without the package raises") { begin; R.config({ mode: "auto", unattended_upgrades: false }); false; rescue RuntimeError; true; end }
check("bad blacklist name raises") { begin; R.config({ package_blacklist: ["a;b"] }); false; rescue RuntimeError; true; end }
check("the kill-switch path is a constant nobody renders") do
  [observe, auto, hb, es].all? { |c| ![R.auto_upgrades(c), R.unattended_upgrades(c), R.needrestart(c), *R.dropins(c).values].join.include?("99zz") }
end

puts "passed=#{$pass} failed=#{$fail}"
exit($fail == 0 ? 0 : 1)
