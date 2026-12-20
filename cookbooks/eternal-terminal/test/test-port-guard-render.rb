# frozen_string_literal: true
#
# Unit tests for cookbooks/eternal-terminal/lib/port_guard.rb: the defaults,
# the fixed loopback and tailnet rows, how a changed setting changes the
# rendered sets, the text each prefix is written with, and every way a setting
# is refused. Then the same renders under mitamae's mruby, which linux.rb runs
# them in, must be byte-identical (skipped with a note when no mitamae binary
# is found). What the rendered file does to traffic is test-port-guard.sh's job.
#
#   ruby cookbooks/eternal-terminal/test/test-port-guard-render.rb
#   (MITAMAE=<binary>; default bin/mitamae of this checkout or of ~/ManagedProjects/setup)
require "json"
require "open3"
require "tmpdir"

COOKBOOK = File.expand_path("..", __dir__)
LIB = File.join(COOKBOOK, "lib", "port_guard.rb")
eval(File.read(LIB))
G = EtPortGuard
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

def set_line(text, name)
  text[/set #{name} \{.*?elements = \{ (.*?) \}/m, 1]
end

def render(setting)
  G.render(G.config(setting))
end

def refused(setting)
  G.config(setting)
  nil
rescue RuntimeError => e
  e.message
end

default = render(G.defaults)

# --- defaults ------------------------------------------------------------------
check("default sites are home_lan, itm_site and office") { G.config(G.defaults).keys == %w[home_lan itm_site office] }
check("default v4 set: loopback, tailnet, the home LAN once") do
  set_line(default, "allowed_v4") == "127.0.0.0/8, 100.64.0.0/10, 192.168.1.0/24"
end
check("default v6 set: loopback, tailnet, the home ULA") do
  set_line(default, "allowed_v6") == "::1, fd7a:115c:a1e0::/48, fd97:b085:767d::/64"
end
check("default listing names every site, office as (none)") do
  default.include?("#   itm_site           192.168.1.0/24\n") && default.include?("#   office             (none)\n")
end
check("rules: lo, both sets, then the final drop, all on tcp/2022") do
  default.include?(%(\t\ttcp dport 2022 iif "lo" accept\n\t\ttcp dport 2022 ip saddr @allowed_v4 accept\n) +
                   %(\t\ttcp dport 2022 ip6 saddr @allowed_v6 accept\n\t\ttcp dport 2022 drop\n))
end
check("the table is added, deleted and recreated, never the ruleset flushed") do
  default.include?("add table inet et_port_guard\ndelete table inet et_port_guard\n") &&
    default.lines.none? { |l| l =~ /\A\s*flush/ }
end
check("both sets take overlapping prefixes (auto-merge)") { default.scan("\t\tauto-merge\n").size == 2 }

# --- the fixed rows cannot be removed ------------------------------------------
[{}, { "home_lan" => [], "itm_site" => [], "office" => [] }].each do |setting|
  text = render(setting)
  check("setting #{setting.inspect}: loopback and tailnet stay") do
    set_line(text, "allowed_v4") == "127.0.0.0/8, 100.64.0.0/10" &&
      set_line(text, "allowed_v6") == "::1, fd7a:115c:a1e0::/48"
  end
end
check("a site set to nil counts as empty") { G.config({ "office" => nil }) == { "office" => [] } }

# --- a changed setting changes the sets ----------------------------------------
office = render(G.defaults.merge("office" => ["10.20.0.0/16", "2001:db8:20::/48"]))
check("adding an office prefix adds it to the v4 set") do
  set_line(office, "allowed_v4") == "127.0.0.0/8, 100.64.0.0/10, 192.168.1.0/24, 10.20.0.0/16"
end
check("adding an office prefix adds it to the v6 set") do
  set_line(office, "allowed_v6") == "::1, fd7a:115c:a1e0::/48, fd97:b085:767d::/64, 2001:db8:20::/48"
end
check("the listing shows the office prefixes") { office.include?("#   office             10.20.0.0/16 2001:db8:20::/48\n") }
narrow = render(G.defaults.merge("home_lan" => ["fd97:b085:767d::/64"], "itm_site" => []))
check("dropping the LAN from home_lan and itm_site removes 192.168.1.0/24") do
  set_line(narrow, "allowed_v4") == "127.0.0.0/8, 100.64.0.0/10"
end
itm_only = render(G.defaults.merge("home_lan" => ["fd97:b085:767d::/64"]))
check("itm_site alone keeps 192.168.1.0/24") { set_line(itm_only, "allowed_v4").end_with?("192.168.1.0/24") }
check("same setting, same bytes") { render(G.defaults) == default }
check("site order in the setting does not change the bytes") do
  render({ "office" => [], "itm_site" => ["192.168.1.0/24"], "home_lan" => ["192.168.1.0/24", "fd97:b085:767d::/64"] }) == default
end
check("symbol site names render like strings") do
  render({ home_lan: ["192.168.1.0/24", "fd97:b085:767d::/64"], itm_site: ["192.168.1.0/24"], office: [] }) == default
end

# --- the text each prefix is written with --------------------------------------
{
  "FD97:B085:767D:0000:0000:0000:0000:0000/64" => "fd97:b085:767d::/64",
  "2001:db8:0:0:1:0:0:0/128" => "2001:db8:0:0:1::",
  "2001:db8:0:0:1:0:0:1/128" => "2001:db8::1:0:0:1",
  "2001:db8:0:1:1:1:1:1/128" => "2001:db8:0:1:1:1:1:1",
  "fd00::/16" => "fd00::/16",
  "10.0.0.0/8" => "10.0.0.0/8",
  "192.168.1.43/32" => "192.168.1.43",
  "0.0.0.0/8" => "0.0.0.0/8",
}.each do |given, want|
  check("#{given} is written #{want}") { G.config({ "office" => [given] })["office"] == [[given.include?(":") ? :v6 : :v4, want]] }
end

# --- refused settings ------------------------------------------------------------
{
  "192.168.1.0/33" => "length must be 8 to 32",
  "10.0.0.0/7" => "length must be 8 to 32",
  "0.0.0.0/0" => "length must be 8 to 32",
  "256.1.1.0/24" => "is not an IPv4 address",
  "192.168.01.0/24" => "is not an IPv4 address",
  "192.168.1/24" => "is not an IPv4 address",
  "192.168.1.5/24" => "has host bits set; the network is 192.168.1.0/24",
  "192.168.1.0" => "is not address/length",
  " 192.168.1.0/24" => "is not address/length",
  "192.168.1.0/24 " => "is not address/length",
  "192.168.1.0/24\n10.0.0.0/8" => "is not address/length",
  "fd97::/129" => "length must be 16 to 128",
  "::/0" => "length must be 16 to 128",
  "fd00::/15" => "length must be 16 to 128",
  "fd97:::1/128" => "is not an IPv6 address",
  "fd97::b085::/64" => "is not an IPv6 address",
  "1:2:3:4:5:6:7:8:9/128" => "is not an IPv6 address",
  "1:2:3:4:5:6:7/128" => "is not an IPv6 address",
  "1:2:3:4:5:6:7:8::/128" => "is not an IPv6 address",
  "fd97:b085:767d:1:/64" => "is not an IPv6 address",
  "g::/64" => "is not address/length",
  "12345::/64" => "is not an IPv6 address",
  "::ffff:192.168.1.0/120" => "is neither an IPv4 nor an IPv6 address",
  "fd97:b085:767d::1/64" => "has host bits set; the network is fd97:b085:767d::/64",
  "fd97:b085:767d:4000::/49" => "has host bits set; the network is fd97:b085:767d::/49",
  "fd97:b085:767d:8000::/48" => "has host bits set; the network is fd97:b085:767d::/48",
}.each do |given, why|
  check("#{given.inspect} is refused: #{why}") do
    msg = refused({ "office" => [given] })
    msg && msg.include?("office: #{given.inspect}") && msg.include?(why) &&
      msg.include?("node[:eternal_terminal][:port_guard][:allowed_sources]")
  end
end
[42, nil, ["10.0.0.0/8"]].each do |given|
  check("element #{given.inspect} is refused") { (refused({ "office" => [given] }) || "").include?("is not address/length") }
end
{
  ["192.168.1.0/24"] => "expected a map of site name",
  "192.168.1.0/24" => "expected a map of site name",
  { "office" => "10.20.0.0/16" } => "office: expected a list of prefixes",
  { "Office" => [] } => "site name \"Office\" must be",
  { "home-lan" => [] } => "site name \"home-lan\" must be",
  { "tailnet" => [] } => "tailnet is always allowed",
  { "loopback" => ["127.0.0.0/8"] } => "loopback is always allowed",
}.each do |setting, why|
  check("setting #{setting.inspect} is refused: #{why}") { (refused(setting) || "").include?(why) }
end
# Positive control for the refusals: the edge values that must pass do.
check("edge values pass: /8, /16 v6, /32, /128") do
  refused({ "office" => ["10.0.0.0/8", "fd00::/16", "1.2.3.4/32", "fd97::1/128"] }).nil?
end

# --- the same renders under mitamae's mruby ------------------------------------
mitamae = ENV["MITAMAE"] || [File.expand_path("../../../bin/mitamae", __dir__),
                             File.expand_path("~/ManagedProjects/setup/bin/mitamae")].find { |m| File.executable?(m) }
if mitamae && File.executable?(mitamae)
  Dir.mktmpdir("et-port-guard-render") do |dir|
    cases = {
      "default" => G.defaults,
      "office" => G.defaults.merge("office" => ["10.20.0.0/16", "2001:DB8:20:0::/48"], "itm_site" => []),
      "bad" => { "office" => ["192.168.1.5/24"] },
    }
    recipe = File.join(dir, "render.rb")
    File.write(recipe, <<~RB)
      eval(File.read(#{LIB.inspect}))
      setting = node[:case_setting]
      begin
        text = EtPortGuard.render(EtPortGuard.config(setting))
      rescue RuntimeError => e
        text = "ERROR " + e.message
      end
      File.open(#{File.join(dir, "out").inspect}, "w") { |f| f.write(text) }
    RB
    cases.each do |name, setting|
      File.write(File.join(dir, "node.json"), JSON.generate({ "case_setting" => setting }))
      log, st = Open3.capture2e(mitamae, "local", "-j", File.join(dir, "node.json"), recipe, chdir: dir)
      got = File.exist?(File.join(dir, "out")) ? File.read(File.join(dir, "out")) : ""
      File.delete(File.join(dir, "out")) if File.exist?(File.join(dir, "out"))
      want = name == "bad" ? "ERROR #{refused(setting)}" : render(setting)
      check("mruby renders #{name} byte-identically (#{mitamae})") do
        st.success? || puts(log.lines.last(4).join)
        st.success? && got == want
      end
    end
  end
else
  puts "note mitamae not found: mruby parity skipped (set MITAMAE)"
end

puts "#{$pass} ok, #{$fail} failed"
exit($fail == 0 ? 0 : 1)
