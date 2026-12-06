#!/bin/bash
# Installed as /usr/local/sbin/apt-upgrades-gate by setup cookbooks/apt-upgrades
# and run as the ExecCondition of apt-daily-upgrade.service and
# apt-daily.service on every machine in auto mode:
#
#   apt-upgrades-gate [--es] [--refresh]
#
# Exit 0 lets the unit run; exit 1 makes systemd skip it (Result=exec-condition,
# the unit is not failed). It refuses when
#   - the owner's kill-switch /etc/apt/apt.conf.d/99zz-apt-upgrades-disabled
#     exists (not with --refresh: apt-daily.service then still refreshes the
#     lists, and the kill-switch's own `APT::Periodic::Unattended-Upgrade "0"`
#     already skips its download-only run);
#   - with --es (es-0/1/2): es-cluster-health.prom is missing, not green, older
#     than 600 s, or not newer than this CT's own boot. The boot is
#     now - /proc/uptime: lxcfs gives each CT its own uptime, while /proc/stat
#     btime is the PVE host's boot, so a green file written before a CT-only
#     restart would pass a btime check;
#   - an earlier unattended-upgrade, dpkg or apt-get is alive (procs.sh). The
#     metric writer's own apt-get -s holds probe.lock while it runs, and the
#     gate takes the same lock first (up to 30 s), so the writer never looks
#     like a package manager here.
#
# Every run writes /run/apt-upgrades/gate-reason. Every refusal also writes
# /var/lib/apt-upgrades/gate.last (the install unit) or gate-refresh.last
# (--refresh): epoch, reason, exit. The metric writer reports skipped_gate
# when gate.last is newer than the install record; systemd 257 empties
# ExecMainStartTimestamp on a skipped activation, so the unit cannot say.
#
# The APT_UPGRADES_* variables below exist for the tests only.
set -u
PROC=${APT_UPGRADES_PROC:-/proc}
KILL_SWITCH=${APT_UPGRADES_KILL_SWITCH:-/etc/apt/apt.conf.d/99zz-apt-upgrades-disabled}
TEXTFILE_DIR=${APT_UPGRADES_TEXTFILE_DIR:-/var/lib/node_exporter/textfile}
STATE_DIR=${APT_UPGRADES_STATE_DIR:-/var/lib/apt-upgrades}
RUN_DIR=${APT_UPGRADES_RUN_DIR:-/run/apt-upgrades}
LIB=${APT_UPGRADES_LIB:-/usr/local/lib/apt-upgrades/procs.sh}
LOCK_WAIT=${APT_UPGRADES_LOCK_WAIT:-30}
ES_MAX_AGE=600

es=0 refresh=0
for a in "$@"; do
  case "$a" in
    --es) es=1 ;;
    --refresh) refresh=1 ;;
    *) echo "usage: apt-upgrades-gate [--es] [--refresh]" >&2; exit 2 ;;
  esac
done

now=${APT_UPGRADES_NOW:-$(date +%s)}

record() { # exit reason
  local tmp
  mkdir -p "$RUN_DIR" "$STATE_DIR" 2>/dev/null
  tmp="$RUN_DIR/.gate-reason.$$"
  printf 'epoch=%s\nreason=%s\nexit=%s\nrefresh=%s\n' "$now" "$2" "$1" "$refresh" > "$tmp" 2>/dev/null &&
    mv -f "$tmp" "$RUN_DIR/gate-reason" 2>/dev/null
  if [ "$1" != 0 ]; then
    local last="$STATE_DIR/gate.last"
    [ "$refresh" = 1 ] && last="$STATE_DIR/gate-refresh.last"
    printf 'epoch=%s\nreason=%s\nexit=%s\n' "$now" "$2" "$1" > "$last.tmp" 2>/dev/null &&
      mv -f "$last.tmp" "$last" 2>/dev/null
  fi
}
refuse() { record 1 "$1"; echo "apt-upgrades-gate: skip: $1" >&2; exit 1; }

# 1. The owner's kill-switch.
if [ "$refresh" = 0 ] && [ -e "$KILL_SWITCH" ]; then
  refuse "kill-switch $KILL_SWITCH"
fi

# 2. Elasticsearch: green, fresh, and scraped after this CT booted.
if [ "$es" = 1 ]; then
  f="$TEXTFILE_DIR/es-cluster-health.prom"
  [ -r "$f" ] || refuse "es-health-missing $f"
  green=$(awk '$1 == "elasticsearch_cluster_status{color=\"green\"}" { print $2 }' "$f")
  [ "$green" = 1 ] || refuse "es-not-green"
  ts=$(awk '$1 == "elasticsearch_cluster_health_scrape_timestamp_seconds" { printf "%d", $2 }' "$f")
  [ -n "$ts" ] || refuse "es-health-no-timestamp"
  [ $((now - ts)) -le "$ES_MAX_AGE" ] || refuse "es-health-stale age=$((now - ts))s"
  up=$(awk '{ printf "%d", $1 }' "$PROC/uptime" 2>/dev/null)
  [ -n "$up" ] || refuse "no-uptime $PROC/uptime"
  boot=$((now - up))
  [ "$ts" -gt "$boot" ] || refuse "es-health-before-boot scrape=$ts boot=$boot"
fi

# 3. No earlier run alive. Hold the writer's probe lock while looking.
# shellcheck source=/dev/null
. "$LIB" || refuse "no-matcher $LIB"
mkdir -p "$RUN_DIR" 2>/dev/null
exec 9>"$RUN_DIR/probe.lock" || refuse "probe-lock-open"
flock -w "$LOCK_WAIT" 9 || refuse "probe-lock-timeout"
alive=""
for kind in unattended-upgrade dpkg apt-get; do
  pids=$(apt_upgrades_live_pids "$kind") || refuse "matcher-error $kind"
  pids=$(printf '%s' "$pids" | tr '\n' ' ')
  [ -n "${pids// /}" ] && alive="$alive $kind:${pids% }"
done
[ -z "$alive" ] || refuse "running${alive}"

record 0 ok
exit 0
