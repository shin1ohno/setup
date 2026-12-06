#!/bin/bash
# Plan test T4: apt-upgrades-gate against a fake /proc (uptime, stat), fixture
# es-cluster-health.prom files and the kill-switch, with a process matcher that
# reports nothing alive (test-uu-origins.sh runs the real matcher on real
# processes, T14). Runs unprivileged, no docker.
#
#   bash cookbooks/apt-upgrades/test/test-gate.sh [<cookbook dir>]
set -uo pipefail
dir=${1:-$(cd "$(dirname "$0")/.." && pwd)}
gate="$dir/files/apt-upgrades-gate.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
ng() { fail=$((fail + 1)); echo "FAIL $1"; }

now=1800000000
host_boot=1794955276                 # /proc/stat btime: the PVE host's boot
mkdir -p "$T/proc" "$T/tf" "$T/state" "$T/run" "$T/etc"
# The CT booted 2 days after the host, 100 s before "now" (lxcfs uptime).
printf '100.42 50.00\n' > "$T/proc/uptime"
printf 'cpu  1 2 3 4\nbtime %s\n' "$host_boot" > "$T/proc/stat"
cat > "$T/procs.sh" <<'STUB'
apt_upgrades_live_pids() { return 0; }
STUB
cat > "$T/procs-error.sh" <<'STUB'
apt_upgrades_live_pids() { return 3; }
STUB

health() { # color scrape_ts
  local c v
  for c in green yellow red unknown; do
    v=0; [ "$c" = "$1" ] && v=1
    echo "elasticsearch_cluster_status{color=\"$c\"} $v"
  done
  echo "# HELP elasticsearch_cluster_health_scrape_timestamp_seconds Unix time of last health probe"
  echo "elasticsearch_cluster_health_scrape_timestamp_seconds $2"
}
run() { # expected-exit name args...
  local want=$1 name=$2; shift 2
  APT_UPGRADES_PROC="$T/proc" APT_UPGRADES_TEXTFILE_DIR="$T/tf" APT_UPGRADES_STATE_DIR="$T/state" \
    APT_UPGRADES_RUN_DIR="$T/run" APT_UPGRADES_KILL_SWITCH="$T/etc/99zz-apt-upgrades-disabled" \
    APT_UPGRADES_LIB="${LIB:-$T/procs.sh}" APT_UPGRADES_NOW=$now APT_UPGRADES_LOCK_WAIT=2 \
    bash "$gate" "$@" >"$T/out" 2>&1
  local rc=$?
  if [ "$rc" = "$want" ]; then ok "$name (exit $rc)"; else ng "$name: exit $rc, want $want"; cat "$T/out"; fi
}
h="$T/tf/es-cluster-health.prom"

health green $((now - 30)) > "$h"
run 0 "--es: green, fresh, scraped after the CT boot" --es
run 0 "no --es: passes without a health file check" 
health yellow $((now - 30)) > "$h"; run 1 "--es: yellow" --es
grep -q 'es-not-green' "$T/run/gate-reason" && ok "reason file names es-not-green" || ng "reason file names es-not-green"
health red $((now - 30)) > "$h"; run 1 "--es: red" --es
health unknown $((now - 30)) > "$h"; run 1 "--es: unknown" --es
health green $((now - 700)) > "$h"; run 1 "--es: green but older than 600 s" --es
health green $((now - 30)) | grep -v scrape_timestamp > "$h"; run 1 "--es: green without a scrape timestamp" --es
rm -f "$h"; run 1 "--es: health file missing" --es
# LXC-shaped: fresh (300 s) and green, but scraped before the CT's own boot
# (now - uptime = now - 100) and long after the host's boot (btime).
health green $((now - 300)) > "$h"
run 1 "--es: LXC case, fresh green scrape older than the CT boot (btime would pass)" --es
grep -q 'es-health-before-boot' "$T/run/gate-reason" && ok "reason names es-health-before-boot" || ng "reason names es-health-before-boot"

# Kill-switch, with and without --es; --refresh (apt-daily.service) passes it.
health green $((now - 30)) > "$h"
: > "$T/etc/99zz-apt-upgrades-disabled"
rm -f "$T/state/gate.last" "$T/state/gate-refresh.last"
run 1 "kill-switch without --es"
grep -q 'reason=kill-switch' "$T/state/gate.last" 2>/dev/null && grep -q '^epoch=1800000000$' "$T/state/gate.last" && grep -q '^exit=1$' "$T/state/gate.last" \
  && ok "C1 refusal recorded in gate.last (epoch, reason, exit)" || ng "C1 refusal recorded in gate.last"
run 1 "kill-switch with --es" --es
run 0 "kill-switch with --refresh: the list refresh still runs (L3)" --refresh
before=$(cat "$T/state/gate.last")
health yellow $((now - 30)) > "$h"
run 1 "kill-switch with --refresh --es: the ES check still refuses" --refresh --es
grep -q 'reason=es-not-green' "$T/state/gate-refresh.last" 2>/dev/null && [ "$(cat "$T/state/gate.last")" = "$before" ] \
  && ok "--refresh refusals go to gate-refresh.last, gate.last untouched" || ng "--refresh refusals go to gate-refresh.last, gate.last untouched"
health green $((now - 30)) > "$h"
rm -f "$T/etc/99zz-apt-upgrades-disabled"

# A matcher that cannot see processes refuses instead of passing.
LIB="$T/procs-error.sh" run 1 "matcher error refuses"
LIB="$T/procs.sh" run 0 "after the kill-switch is gone: pass"
run 2 "unknown argument" --bogus

echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
