#!/bin/bash
# Plan test T12: files/apt-upgrades-check-homebridge.sh against fixtures in
# homebridge.log's format (ANSI colours, "[12/7/2026, 6:12:01 AM]" stamps in
# local time). Runs unprivileged, no docker.
#
#   bash cookbooks/apt-upgrades/test/test-check-homebridge.sh [<cookbook dir>]
set -uo pipefail
dir=${1:-$(cd "$(dirname "$0")/.." && pwd)}
check="$dir/files/apt-upgrades-check-homebridge.sh"
export TZ=Asia/Tokyo
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
ng() { fail=$((fail + 1)); echo "FAIL $1"; }
E=$'\e'
active="Mon 2026-11-30 16:03:57 JST"
since=$(date -d '2026-12-07 06:00:00' +%s)

clean() {
  printf '%s\n' \
    "${E}[37m[12/7/2026, 5:40:12 AM]${E}[39m ${E}[36m[EchonetLite]${E}[39m Polling 2 devices" \
    "${E}[37m[12/7/2026, 6:12:01 AM]${E}[39m ${E}[36m[EchonetLite]${E}[39m Polling 2 devices" \
    "${E}[37m[12/7/2026, 7:02:45 AM]${E}[39m Homebridge v2.0.18 is running on port 51826."
}
run() { # want name log active
  printf '%s\n' "$3" > "$T/log"
  HB_LOG="$T/log" HB_ACTIVE="$4" bash "$check" --since "$since" --active-before "$active" > "$T/out" 2>&1
  local rc=$?
  if [ "$rc" = "$1" ]; then ok "$2 (exit $rc)"; else ng "$2: exit $rc, want $1"; cat "$T/out"; fi
}

run 0 "clean log, ActiveEnterTimestamp unchanged" "$(clean)" "$active"
run 1 "EADDRINUSE after the window start" "$(clean; printf '%s\n' "${E}[37m[12/7/2026, 6:20:03 AM]${E}[39m ${E}[31m[EchonetLite] Failed to initialize Echonet Lite: bind EADDRINUSE 0.0.0.0:3610${E}[39m")" "$active"
run 0 "the same line before the window start" "$(printf '%s\n' "${E}[37m[12/6/2026, 11:59:03 PM]${E}[39m ${E}[31m[EchonetLite] Failed to initialize Echonet Lite: bind EADDRINUSE 0.0.0.0:3610${E}[39m"; clean)" "$active"
run 1 "an unstamped continuation line after a stamp in the window" "$(clean; printf '%s\n' "${E}[37m[12/7/2026, 6:30:00 AM]${E}[39m Error:" "    at Socket.bind: EADDRINUSE")" "$active"
run 1 "ActiveEnterTimestamp changed (homebridge was stopped and started)" "$(clean)" "Mon 2026-12-07 06:15:10 JST"
run 0 "a 12 PM stamp after a morning window start" "$(clean; printf '%s\n' "${E}[37m[12/7/2026, 12:05:00 PM]${E}[39m Polling 2 devices")" "$active"
HB_LOG="$T/missing" HB_ACTIVE="$active" bash "$check" --since "$since" --active-before "$active" >/dev/null 2>&1
[ $? = 2 ] && ok "unreadable log is an error, not a pass" || ng "unreadable log is an error, not a pass"
bash "$check" >/dev/null 2>&1; [ $? = 2 ] && ok "usage error" || ng "usage error"

echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
