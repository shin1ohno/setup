#!/usr/bin/env bash
# Runs the `apt-mark hold` resources of cookbooks/elastic-agent/linux.rb and
# cookbooks/lxc-apm-server/default.rb, copied verbatim out of the recipes,
# under the real mitamae binary in a debian:13 container while another
# process holds the dpkg lock (the 2026-12-08 CT 116 failure: apt-daily's
# apt-get held /var/lib/dpkg/lock-frontend and `apt-mark hold elastic-agent`
# exited 100 at once, because apt-mark does not read DPkg::Lock::Timeout).
#
# The holders take real fcntl locks: a perl process on lock-frontend and lock
# (what an apt frontend such as `apt-get check` holds), or dpkg itself
# installing a package whose postinst sleeps. The packages held are local
# dummies named elastic-agent and apm-server. --network none; nothing outside
# the throwaway container changes.
#
# Cases:
#   A1 elastic-agent, lock held 10 s by an apt-like holder: exit 0 after
#      waiting >= 8 s, and the package is on hold
#   A2 the resource as it was before (plain `apt-mark hold elastic-agent`),
#      same holder: exits non-zero within 3 s, not on hold (the old failure;
#      the positive control that the holder really blocks apt-mark)
#   B  elastic-agent, lock held 10 s by a running dpkg: exit 0 after >= 6 s
#   C  lock never released: the recipe's loop with its 120 s deadline cut to
#      6 s in a copy (both "120" literals) fails non-zero after
#      6-15 s, says the lock was still held, and the package is not on hold
#   C-full (--full only) the same with the real 120 s deadline and a 140 s
#      holder: fails non-zero after 120-130 s
#   D  a failure that is not a lock (package unknown to dpkg) fails at once
#      (< 3 s) without retrying
#   E  second converge: the not_if guard skips the resource (no run)
#   F  apm-server (cookbooks/lxc-apm-server), lock held 10 s: exit 0 after
#      >= 8 s, on hold
#
# Usage: test-apt-mark-lock-wait.sh [--mitamae PATH] [--full]
#   PATH defaults to <repo>/bin/mitamae (./bin/setup fetches it).
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
mitamae=$repo/bin/mitamae
full=0
while [ $# -gt 0 ]; do
  case "$1" in
    --mitamae) mitamae=$2; shift 2 ;;
    --full) full=1; shift ;;
    *) echo "usage: $0 [--mitamae PATH] [--full]" >&2; exit 2 ;;
  esac
done
[ -x "$mitamae" ] || { echo "FATAL: mitamae not found at $mitamae (run ./bin/setup)" >&2; exit 2; }
IMAGE="${APT_MARK_TEST_IMAGE:-debian:13@sha256:3cda3ca472ce45507a5109c6a3907093e24d9ae67d55954c9a07a45665dafba2}"

work=$(mktemp -d)
trap 'find "$work" -delete 2>/dev/null' EXIT
mkdir -p "$work/r"
cp "$(readlink -f "$mitamae")" "$work/mitamae"

# Copy each resource block out of its recipe, unchanged.
ruby -E UTF-8:UTF-8 - "$repo" "$work/r" <<'RUBY' || { echo "FATAL: could not extract the resources" >&2; exit 2; }
repo, out = ARGV
{ "elastic-agent" => "cookbooks/elastic-agent/linux.rb",
  "apm-server" => "cookbooks/lxc-apm-server/default.rb" }.each do |pkg, path|
  src = File.read(File.join(repo, path))
  blocks = src.scan(/^execute "apt-mark hold #{Regexp.escape(pkg)}" do\n.*?^end\n/m)
  raise "#{path}: #{blocks.size} apt-mark hold #{pkg} blocks" unless blocks.size == 1
  File.write(File.join(out, "new-#{pkg}.rb"), blocks[0])
  # Case C's copy: the deadline cut to 6 s. A block without the two 120
  # literals (no loop) is copied unchanged, and case C then fails.
  n120 = blocks[0].scan("120").size
  warn "#{path}: #{n120} '120' literals in the apt-mark hold #{pkg} block, expected 2" unless n120 == 2
  File.write(File.join(out, "short-#{pkg}.rb"), n120 == 2 ? blocks[0].gsub("120", "6") : blocks[0])
  File.write(File.join(out, "unknown-#{pkg}.rb"), blocks[0].gsub(pkg, "fx-not-installed"))
end
RUBY
# The resource as it was at f346cb31 (cookbooks/elastic-agent/linux.rb:120-123).
cat > "$work/r/old-elastic-agent.rb" <<'OLD'
execute "apt-mark hold elastic-agent" do
  command "apt-mark hold elastic-agent"
  not_if "apt-mark showhold | grep -q '^elastic-agent$'"
end
OLD

cat > "$work/inner.sh" <<'INNER'
set -u
export DEBIAN_FRONTEND=noninteractive
full=$1
mk() { # name postinst
  mkdir -p "/tmp/$1/DEBIAN"
  printf 'Package: %s\nVersion: 9.4.2\nArchitecture: all\nMaintainer: t <t@example.invalid>\nDescription: x\n' "$1" > "/tmp/$1/DEBIAN/control"
  [ -n "$2" ] && printf '#!/bin/sh\n%s\n' "$2" > "/tmp/$1/DEBIAN/postinst" && chmod 755 "/tmp/$1/DEBIAN/postinst"
  dpkg-deb --build --root-owner-group "/tmp/$1" "/tmp/$1.deb" >/dev/null
}
mk elastic-agent ""; mk apm-server ""; mk fx-hold 'sleep 10'
dpkg -i /tmp/elastic-agent.deb /tmp/apm-server.deb >/dev/null 2>&1 || { echo "FATAL dummy install"; exit 1; }
# perl_hold <seconds>: fcntl write locks on lock-frontend and lock, like an apt frontend.
perl_hold() {
  perl -e 'use Fcntl; my @f; for my $p ("/var/lib/dpkg/lock-frontend", "/var/lib/dpkg/lock") { open(my $fh, ">>", $p) or die "open $p: $!"; my $s = pack("ssx4qqlx4", F_WRLCK, 0, 0, 0, 0); fcntl($fh, F_SETLKW, $s) or die "lock $p: $!"; push @f, $fh } print STDERR "holder: locked\n"; sleep $ARGV[0];' "$1" &
  holder=$!; sleep 1
}
dpkg_hold() {
  dpkg -i /tmp/fx-hold.deb >/tmp/hold.log 2>&1 & holder=$!
  for _ in $(seq 1 100); do [ -e /var/lib/dpkg/info/fx-hold.postinst ] && break; sleep 0.1; done
  sleep 1
}
run() { # case recipe
  t0=$(date +%s)
  /m/mitamae local -l debug "/r/$2" >"/tmp/$1.log" 2>&1; rc=$?
  t1=$(date +%s)
  sed -i 's/\x1b\[[0-9;]*m//g' "/tmp/$1.log"
  held=$(apt-mark showhold | tr '\n' ' ')
  # lockerr: dpkg lock refusals apt-mark printed (one per try); stillheld: the
  # loop's own deadline message on stderr; ran: the resource ran (not skipped).
  lockerr=$(grep -c 'stderr | dpkg: error: dpkg frontend lock was locked' "/tmp/$1.log")
  stillheld=$(grep -c 'stderr | apt-mark hold [a-z-]*: the dpkg lock was still held after' "/tmp/$1.log")
  ran=$(grep -c 'executed will change' "/tmp/$1.log")
  echo "case=$1 rc=$rc elapsed=$((t1 - t0)) lockerr=$lockerr stillheld=$stillheld ran=$ran held=[${held% }]"
  grep -E 'stderr \| (dpkg: error|E: |apt-mark hold)|stdout \| .*hold|exit status' "/tmp/$1.log" | sed 's/^ *//' | awk '!seen[$0]++' | head -5 | sed "s/^/  $1| /"
}
reset() { apt-mark unhold elastic-agent apm-server >/dev/null 2>&1; }
reset; perl_hold 10; run A1 new-elastic-agent.rb; wait "$holder"
reset; perl_hold 10; run A2 old-elastic-agent.rb; wait "$holder"
reset; dpkg_hold;    run B new-elastic-agent.rb; wait "$holder"; dpkg -r fx-hold >/dev/null 2>&1
reset; perl_hold 40; run C short-elastic-agent.rb; kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null
if [ "$full" = 1 ]; then reset; perl_hold 140; run C-full new-elastic-agent.rb; kill "$holder" 2>/dev/null; wait "$holder" 2>/dev/null; fi
reset; run D unknown-elastic-agent.rb
reset; run E0 new-elastic-agent.rb; run E new-elastic-agent.rb
reset; perl_hold 10; run F new-apm-server.rb; wait "$holder"
INNER

out=$(docker run --rm --network none -v "$work/inner.sh:/t.sh:ro" -v "$work/r:/r:ro" -v "$work/mitamae:/m/mitamae:ro" "$IMAGE" bash /t.sh "$full" 2>&1)
printf '%s\n' "$out"

pass=0 fail=0
field() { printf '%s\n' "$out" | sed -n "s/^case=$1 .*$2=\([^ ]*\).*/\1/p"; }
heldof() { printf '%s\n' "$out" | sed -n "s/^case=$1 .*held=\[\(.*\)\]$/\1/p"; }
check() { # name condition message
  if eval "$2"; then echo "ok   $1 $3"; pass=$((pass + 1)); else echo "FAIL $1 $3"; fail=$((fail + 1)); fi
}
rc() { field "$1" rc; }
el() { field "$1" elapsed; }
has_held() { printf ' %s ' "$(heldof "$1")" | grep -q " $2 "; }

check A1 '[ "$(rc A1)" = 0 ] && [ "$(el A1)" -ge 8 ] && [ "$(field A1 lockerr)" -ge 2 ] && has_held A1 elastic-agent' \
  "new elastic-agent hold retried $(field A1 lockerr) times over $(el A1) s while an apt-like holder kept the lock, exit $(rc A1), on hold"
check A2 '[ "$(rc A2)" != 0 ] && [ "$(el A2)" -le 3 ] && [ "$(field A2 lockerr)" -ge 1 ] && ! has_held A2 elastic-agent' \
  "old elastic-agent hold failed (mitamae exit $(rc A2)) after $(el A2) s on the same lock, not on hold"
check B '[ "$(rc B)" = 0 ] && [ "$(el B)" -ge 6 ] && [ "$(field B lockerr)" -ge 1 ] && has_held B elastic-agent' \
  "new hold waited $(el B) s for a running dpkg, exit $(rc B), on hold"
check C '[ "$(rc C)" != 0 ] && [ "$(el C)" -ge 6 ] && [ "$(el C)" -le 15 ] && [ "$(field C stillheld)" -ge 1 ] && ! has_held C elastic-agent' \
  "lock never released: failed (mitamae exit $(rc C)) after $(el C) s with the 6 s deadline copy, said so, not on hold"
if [ "$full" = 1 ]; then
  check C-full '[ "$(rc C-full)" != 0 ] && [ "$(el C-full)" -ge 120 ] && [ "$(el C-full)" -le 130 ] && [ "$(field C-full stillheld)" -ge 1 ] && ! has_held C-full elastic-agent' \
    "lock never released, real 120 s deadline: failed (mitamae exit $(rc C-full)) after $(el C-full) s, said so, not on hold"
fi
check D '[ "$(rc D)" != 0 ] && [ "$(el D)" -le 3 ] && [ "$(field D lockerr)" = 0 ] && [ "$(field D stillheld)" = 0 ]' \
  "a non-lock failure exits at once (mitamae exit $(rc D), $(el D) s), no retry"
check E '[ "$(rc E0)" = 0 ] && [ "$(field E0 ran)" = 1 ] && [ "$(rc E)" = 0 ] && [ "$(field E ran)" = 0 ]' \
  "second converge: guard skips the resource"
check F '[ "$(rc F)" = 0 ] && [ "$(el F)" -ge 8 ] && [ "$(field F lockerr)" -ge 2 ] && has_held F apm-server' \
  "new apm-server hold retried $(field F lockerr) times over $(el F) s, exit $(rc F), on hold"
echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
