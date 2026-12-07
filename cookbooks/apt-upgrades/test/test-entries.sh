#!/bin/bash
# Entry-derived tests of cookbooks/apt-upgrades: what each pve/*.rb entry
# compiles to under the real mitamae, read from test/fleet/equivalence.sh's
# dump (node attributes + every resource with its content or execute command).
#
#   test-entries.sh [--tree <setup tree>] [--out <dir>]
#   test-entries.sh dumps --tree <t> --out <dir>   only produce the dumps
#
# Two trees are dumped: the tree itself ("unforced", PR-1: observe by default)
# and a copy whose cookbook default mode is forced to auto ("forced"), so the
# entries' overrides act as they will once the default flips (plan section 10).
# The dumps and the files the execute resources would write are left in
# <out>/{forced,unforced}/<key>.json and <out>/rendered/<tree>/<key>/<path>
# for test-uu-origins.sh, test-units.sh and test-dpkg-lock.sh.
#
# Checks (plan tests T2, T5, T6, T11, T13, correction C3):
#   - every entry that calls lxc_entry, and every shim that calls
#     fleet_legacy_entry with the baseline roles, compiles apt-upgrades (B1)
#   - 20auto-upgrades, the fleet pattern and the needrestart config are written
#     before package[unattended-upgrades] / package[needrestart], the debconf
#     preseed before the package (C3)
#   - unforced: only housekeeping is auto; the es-0/1/2 and homebridge
#     overrides are inert (no drop-in, Unattended-Upgrade "0") (T11)
#   - forced: the PVE host stays observe, without unattended-upgrades or
#     needrestart (T6); every other entry has the gate and PATH drop-ins on
#     both apt units, --es exactly on es-0/1/2, each notifying daemon-reload;
#     es-0/1/2 windows reset the vendor time and are pairwise distinct (T11)
#   - homebridge renders the blacklist and the needrestart override (T2, T5)
#   - no resource names, writes or removes the owner's kill-switch (T13)
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tree=$(cd "$here/../../.." && pwd)
out=""
mode=all
[ "${1:-}" = dumps ] && { mode=dumps; shift; }
while [ $# -gt 0 ]; do
  case "$1" in
    --tree) tree=$(cd "$2" && pwd); shift 2 ;;
    --out) out=$2; shift 2 ;;
    *) echo "usage: $0 [dumps] [--tree <dir>] [--out <dir>]" >&2; exit 2 ;;
  esac
done
[ -n "$out" ] || out=$(mktemp -d)
mkdir -p "$out"
out=$(cd "$out" && pwd)
equiv="$tree/test/fleet/equivalence.sh"

make_dumps() {
  local forced="$out/tree-forced" e
  rm -rf "$forced"; mkdir -p "$forced"
  tar -C "$tree" --exclude=./.git -cf - . | tar -x -C "$forced"
  # Force the cookbook default to auto; positive control: the line must exist.
  if ! grep -q '"mode" => "observe",' "$forced/cookbooks/apt-upgrades/lib/render.rb"; then
    echo "FAIL cannot force the default mode: no '\"mode\" => \"observe\",' in lib/render.rb"; return 1
  fi
  sed -i 's/"mode" => "observe",/"mode" => "auto",/' "$forced/cookbooks/apt-upgrades/lib/render.rb"
  entries=$({ grep -l 'lxc_entry(' "$tree"/pve/*.rb
    grep -l '^fleet_legacy_entry(' "$tree"/pve/*.rb | xargs -r grep -LE '^[^#]*baselines: false'
  } | sed "s|^$tree/||" | sort -u)
  [ -n "$entries" ] || { echo "FAIL no entry calls lxc_entry or fleet_legacy_entry"; return 1; }
  for t in unforced forced; do
    src=$tree; [ "$t" = forced ] && src=$forced
    for e in $entries; do echo "$t $src $e"; done
  done | xargs -P 4 -L 1 bash -c '
    t=$0 src=$1 e=$2; k=$(basename "$e" .rb); k=${k#lxc-}
    "'"$equiv"'" run "$src" "$e" "'"$out"'/run-$t-$k" dump --no-aws >/dev/null 2>&1
    if [ "$(cat "'"$out"'/run-$t-$k/dump.exit" 2>/dev/null)" = 0 ]; then
      mkdir -p "'"$out"'/$t"; cp "'"$out"'/run-$t-$k/dump.json" "'"$out"'/$t/$k.json"
    else
      echo "FAIL dry run of $e ($t), see '"$out"'/run-$t-$k/dump.log"
    fi'
  ruby -EUTF-8:UTF-8 -rjson -rfileutils -e '
    out = ARGV[0]
    %w[forced unforced].each do |t|
      Dir.glob("#{out}/#{t}/*.json").each do |f|
        k = File.basename(f, ".json")
        JSON.parse(File.read(f))["resources"].each do |r|
          next unless r["type"] == "execute" && r["name"].start_with?("apt-upgrades write ")
          path = r["name"].sub("apt-upgrades write ", "")
          body = r["content"][/\n(.*)APT_UPGRADES_EOF\n\z/m, 1]
          next unless body
          dest = File.join(out, "rendered", t, k, path)
          FileUtils.mkdir_p(File.dirname(dest))
          File.write(dest, body)
        end
      end
    end' "$out" || { echo "FAIL extracting the rendered files"; return 1; }
  n=$(ls "$out"/forced/*.json "$out"/unforced/*.json 2>/dev/null | wc -l)
  expect=$(( $(printf '%s\n' "$entries" | wc -l) * 2 ))
  echo "dumps: $n of $expect in $out"
  [ "$n" = "$expect" ]
}

if [ ! -d "$out/forced" ] || [ ! -d "$out/unforced" ]; then
  make_dumps || exit 1
fi
[ "$mode" = dumps ] && exit 0

ruby -EUTF-8:UTF-8 -rjson - "$out" <<'RUBY'
out = ARGV[0]
$pass = 0; $fail = 0
def check(name, ok, detail = nil)
  if ok then $pass += 1; puts "ok   #{name}"
  else $fail += 1; puts "FAIL #{name}#{detail ? ": #{detail}" : ""}" end
end
load_dir = ->(t) { Dir.glob("#{out}/#{t}/*.json").sort.to_h { |f| [File.basename(f, ".json"), JSON.parse(File.read(f))] } }
forced, unforced = load_dir.("forced"), load_dir.("unforced")
check("dumps exist for the same entries in both trees", !forced.empty? && forced.keys == unforced.keys, forced.keys.inspect)
rid = ->(r) { "#{r["type"]}[#{r["name"]}]" }
idx = ->(d, id) { d["resources"].index { |r| rid.(r) == id } }
write = ->(path) { "execute[apt-upgrades write #{path}]" }
body = ->(d, path) { r = d["resources"].find { |x| rid.(x) == write.(path) }; r && r["content"][/\n(.*)APT_UPGRADES_EOF\n\z/m, 1] }
UP = "/etc/systemd/system/apt-daily-upgrade.service.d/50-fleet.conf"
DL = "/etc/systemd/system/apt-daily.service.d/50-fleet.conf"
TM = "/etc/systemd/system/apt-daily-upgrade.timer.d/50-fleet.conf"
AU = "/etc/apt/apt.conf.d/20auto-upgrades"
PAT = "/etc/apt/apt.conf.d/52fleet-unattended-upgrades"
NR = "/etc/needrestart/conf.d/50fleet.conf"
PATHLINE = "Environment=PATH=/usr/local/lib/apt-upgrades/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin"
ES = %w[es-0 es-1 es-2]

{ "forced" => forced, "unforced" => unforced }.each do |t, dumps|
  dumps.each do |k, d|
    # B1: compiled through lxc-core
    check("#{t} #{k}: apt-upgrades compiled", d["resources"].any? { |r| r["recipe"].to_s.start_with?("cookbooks/apt-upgrades/") } && d["node"].key?("apt_upgrades"))
    # C3: config before the packages
    pkg = idx.(d, "package[unattended-upgrades]")
    if pkg
      a = idx.(d, write.(AU)); p = idx.(d, write.(PAT)); s = idx.(d, "execute[apt-upgrades preseed enable_auto_updates false]")
      check("#{t} #{k}: C3 20auto-upgrades, pattern and preseed before package[unattended-upgrades]",
            a && p && s && a < pkg && p < pkg && s < pkg, "20auto=#{a.inspect} pattern=#{p.inspect} preseed=#{s.inspect} package=#{pkg}")
      %w[apt-daily-upgrade.service.d apt-daily.service.d].each do |u|
        w = d["resources"].index { |r| r["type"] == "execute" && r["name"] == "apt-upgrades write /etc/systemd/system/#{u}/50-fleet.conf" }
        check("#{t} #{k}: #{u} drop-in before the package", w.nil? || w < pkg)
      end
    end
    npkg = idx.(d, "package[needrestart]")
    if npkg
      n = idx.(d, write.(NR))
      check("#{t} #{k}: needrestart config before package[needrestart]", n && n < npkg, "config=#{n.inspect} package=#{npkg}")
      check("#{t} #{k}: T5 needrestart list-only", body.(d, NR).to_s.include?("$nrconf{restart} = 'l';"))
    end
    # T13: the kill-switch is never managed
    bad = d["resources"].select do |r|
      r["name"].include?("99zz-apt-upgrades-disabled") ||
        (r["type"] == "execute" && r["content"].to_s.include?("99zz-apt-upgrades-disabled")) ||
        (%w[file template].include?(r["type"]) && r["content"].to_s.include?("99zz"))
    end
    check("#{t} #{k}: T13 no resource manages the kill-switch", bad.empty?, bad.map { |r| rid.(r) }.inspect)
  end
end

# Unforced (PR-1): housekeeping auto, everything else observe and inert.
unforced.each do |k, d|
  auto = k == "housekeeping"
  check("unforced #{k}: mode #{auto ? "auto" : "observe"}", d["node"]["apt_upgrades"]["mode"] == (auto ? "auto" : "observe"))
  check("unforced #{k}: Unattended-Upgrade \"#{auto ? 1 : 0}\"", body.(d, AU).to_s.include?(%(APT::Periodic::Unattended-Upgrade "#{auto ? 1 : 0}";)))
  dropin_writes = d["resources"].select { |r| r["type"] == "execute" && r["name"].start_with?("apt-upgrades") && r["content"].to_s =~ /ExecCondition=|OnCalendar=/ }
  if auto
    check("unforced #{k}: drop-ins written", dropin_writes.size == 2, dropin_writes.map { |r| r["name"] }.inspect)
  else
    check("unforced #{k}: T11 no drop-in rendered (override inert in observe)", dropin_writes.empty?, dropin_writes.map { |r| r["name"] }.inspect)
  end
end

# Forced: the PVE host stays observe (T6).
pve = forced["pve-host"]
check("forced pve-host present", !pve.nil?)
if pve
  check("forced pve-host: T6 mode observe", pve["node"]["apt_upgrades"]["mode"] == "observe")
  check("forced pve-host: T6 Unattended-Upgrade \"0\" and Update-Package-Lists \"0\"",
        body.(pve, AU).to_s.include?(%(APT::Periodic::Unattended-Upgrade "0";)) && body.(pve, AU).to_s.include?(%(APT::Periodic::Update-Package-Lists "0";)))
  check("forced pve-host: T6 no package[unattended-upgrades], no package[needrestart]",
        idx.(pve, "package[unattended-upgrades]").nil? && idx.(pve, "package[needrestart]").nil?)
  check("forced pve-host: T6 no drop-in", [UP, DL, TM].all? { |p| idx.(pve, write.(p)).nil? })
end

# Forced: every other entry auto with the gate wired (T11).
windows = {}
forced.each do |k, d|
  next if k == "pve-host"
  check("forced #{k}: mode auto", d["node"]["apt_upgrades"]["mode"] == "auto")
  check("forced #{k}: Unattended-Upgrade \"1\"", body.(d, AU).to_s.include?(%(APT::Periodic::Unattended-Upgrade "1";)))
  check("forced #{k}: package[unattended-upgrades]", !idx.(d, "package[unattended-upgrades]").nil?)
  es = ES.include?(k)
  gate = "ExecCondition=/usr/local/sbin/apt-upgrades-gate#{es ? " --es" : ""}"
  { UP => "", DL => " --refresh" }.each do |path, extra|
    r = d["resources"].find { |x| rid.(x) == write.(path) }
    b = body.(d, path).to_s
    check("forced #{k}: T11 #{File.basename(File.dirname(path))} has #{gate}#{extra} and the wrapper PATH",
          b.lines.map(&:chomp).include?(gate + extra) && b.lines.map(&:chomp).include?(PATHLINE), b.inspect)
    notifies = r && r["meta"]["notifies"]
    check("forced #{k}: T11 #{File.basename(File.dirname(path))} notifies daemon-reload",
          notifies.to_a.any? { |n| n[0] == "run" && n[1] == "execute[apt-upgrades daemon-reload]" })
  end
  check("forced #{k}: daemon-reload execute exists", !idx.(d, "execute[apt-upgrades daemon-reload]").nil?)
  tb = body.(d, TM)
  if es
    cals = tb.to_s.lines.map(&:chomp).select { |l| l.start_with?("OnCalendar=") }
    check("forced #{k}: T3 timer drop-in resets the vendor calendar first", cals.first == "OnCalendar=" && cals.size == 2, cals.inspect)
    windows[k] = cals.last
  else
    check("forced #{k}: no timer drop-in (Debian default window)", tb.nil?)
  end
end
check("forced es-0/1/2: windows 04:00 / 05:30 / 07:00",
      windows == { "es-0" => "OnCalendar=*-*-* 04:00", "es-1" => "OnCalendar=*-*-* 05:30", "es-2" => "OnCalendar=*-*-* 07:00" }, windows.inspect)
check("forced es-0/1/2: windows pairwise distinct, none at 06:00",
      windows.values.uniq.size == 3 && windows.values.none? { |w| w.include?("06:00") })

# Homebridge (T2 render, T5).
hb = forced["homebridge"]
check("forced homebridge: blacklist rendered", body.(hb, PAT).to_s =~ /Package-Blacklist \{\n\s+"homebridge";\n\};/)
check("forced homebridge: T5 needrestart never restarts homebridge", body.(hb, NR).to_s.include?("qr(^homebridge) => 0"))
others = forced.reject { |k, _| k == "homebridge" }
check("forced: no other entry blacklists homebridge", others.none? { |_, d| body.(d, PAT).to_s.include?(%("homebridge";)) })

puts "passed=#{$pass} failed=#{$fail}"
exit($fail == 0 ? 0 : 1)
RUBY
