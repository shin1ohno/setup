#!/bin/bash
# Plan test T9: with the fleet's 52fleet-dpkg-lock (as an entry renders it),
# apt-get waits for a dpkg frontend lock another process holds instead of
# failing with exit 100. /var/lib/dpkg/lock-frontend
# (the lock apt and dpkg take) is held for 20 s by a dpkg run whose postinst
# sleeps, while `apt-get install` of a local dummy package runs. The
# other direction (unattended-upgrade does not wait, correction C2) is in
# test-uu-origins.sh.
#
#   test-dpkg-lock.sh [--tree <setup tree>] [--dumps <dir>]
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tree=$(cd "$here/../../.." && pwd)
dumps=""
while [ $# -gt 0 ]; do
  case "$1" in
    --tree) tree=$(cd "$2" && pwd); shift 2 ;;
    --dumps) dumps=$2; shift 2 ;;
    *) echo "usage: $0 [--tree <dir>] [--dumps <dir>]" >&2; exit 2 ;;
  esac
done
IMAGE="${APT_UPGRADES_TEST_IMAGE:-debian:13@sha256:3cda3ca472ce45507a5109c6a3907093e24d9ae67d55954c9a07a45665dafba2}"
[ -n "$dumps" ] || dumps=$(mktemp -d)
mkdir -p "$dumps"; dumps=$(cd "$dumps" && pwd)
[ -d "$dumps/rendered" ] || bash "$tree/cookbooks/apt-upgrades/test/test-entries.sh" dumps --tree "$tree" --out "$dumps" >/dev/null || { echo "FAIL dumps"; exit 1; }
conf="$dumps/rendered/unforced/housekeeping/etc/apt/apt.conf.d"
W=$(mktemp -d)
trap 'rm -rf "$W"' EXIT
mkdir -p "$W/conf"
[ -e "$conf/52fleet-dpkg-lock" ] && cp "$conf/52fleet-dpkg-lock" "$W/conf/"
cat > "$W/inner.sh" <<'INNER'
set -u
export DEBIAN_FRONTEND=noninteractive
cp /c/* /etc/apt/apt.conf.d/ 2>/dev/null
mk() { # name postinst
  mkdir -p "/tmp/$1/DEBIAN"
  printf 'Package: %s\nVersion: 1\nArchitecture: all\nMaintainer: t <t@example.invalid>\nDescription: x\n' "$1" > "/tmp/$1/DEBIAN/control"
  [ -n "$2" ] && printf '#!/bin/sh\n%s\n' "$2" > "/tmp/$1/DEBIAN/postinst" && chmod 755 "/tmp/$1/DEBIAN/postinst"
  dpkg-deb --build --root-owner-group "/tmp/$1" "/tmp/$1.deb" >/dev/null
}
mk fx-lock ""
mk fx-hold 'sleep 20'
# The holder: dpkg itself installing a package whose postinst sleeps 20 s
# (dpkg takes lock-frontend when no frontend holds it, as a converge's run does).
dpkg -i /tmp/fx-hold.deb >/tmp/hold.log 2>&1 &
holder=$!
for _ in $(seq 1 100); do [ -e /var/lib/dpkg/info/fx-hold.postinst ] && break; sleep 0.1; done
sleep 2
t0=$(date +%s)
apt-get install -y /tmp/fx-lock.deb >/tmp/install.log 2>&1; rc=$?
t1=$(date +%s)
wait "$holder"
echo "rc=$rc waited=$((t1 - t0))"
grep -m1 'Waiting for cache lock\|Could not get lock' /tmp/install.log
dpkg-query -W -f='installed=${Version}\n' fx-lock 2>/dev/null || echo installed=none
INNER
out=$(docker run --rm --network none -v "$W/inner.sh:/t.sh:ro" -v "$W/conf:/c:ro" "$IMAGE" bash /t.sh 2>&1)
printf '%s\n' "$out" | sed 's/^/     /'
pass=0 fail=0
rc=$(printf '%s\n' "$out" | sed -n 's/^rc=\([0-9]*\).*/\1/p'); waited=$(printf '%s\n' "$out" | sed -n 's/.*waited=\([0-9]*\).*/\1/p')
if [ "$rc" = 0 ] && [ "${waited:-0}" -ge 8 ] && printf '%s\n' "$out" | grep -q 'Waiting for cache lock' && printf '%s\n' "$out" | grep -q '^installed=1$'; then
  echo "ok   T9 apt-get waited ${waited} s for the held dpkg lock and installed"; pass=1
else
  echo "FAIL T9 apt-get rc=$rc after ${waited:-?} s (exit 100 at once means no DPkg::Lock::Timeout)"; fail=1
fi
echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
