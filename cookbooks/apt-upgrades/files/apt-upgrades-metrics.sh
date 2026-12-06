#!/bin/bash
# Installed as /usr/local/sbin/apt-upgrades-metrics by setup cookbooks/apt-upgrades.
# Run by apt-upgrades-metrics.timer (every 15 min) and as the ExecStartPost of
# apt-daily-upgrade.service in auto mode. Writes
# /var/lib/node_exporter/textfile/apt-upgrades.prom atomically.
#
# apt_unattended_last_result{result=...} is classified from the install record
# that the unattended-upgrade wrapper writes (install.last), never from the
# unit result (apt.systemd.daily swallows the exit code, so the unit always
# succeeds) and never from the last log block (the daily --download-only run
# logs "Starting unattended upgrades script" and returns before any closing
# line; it writes download.last, exported separately). Precedence:
#   skipped_gate  the gate refused the install unit after the record started
#                 (gate.last newer than install.last's start, or gate.last
#                 and no install.last)
#   never         no install record
#   running       start, no end, and the recorded PID is alive with the
#                 recorded start time (a PID reused after a reboot does not count)
#   incomplete    start, no end, PID gone (killed, crashed, rebooted)
#   lock          exit != 0 and the log between start and end says the lock
#                 could not be taken
#   error         exit != 0, or exit 0 with an ERROR line between start and end
#   ok            otherwise
# The log lines are read from unattended-upgrades.log.1 and .log (a run may
# straddle the rotation) by their local-time stamp, converted with this
# machine's own time zone.
#
# The pending counts come from `apt-get -s dist-upgrade` with
# Debug::NoLocking (as root a simulation would otherwise take the dpkg lock);
# that and `dpkg --audit` run under probe.lock, which the gate takes before it
# looks for apt-get, so the gate never mistakes this writer for a package
# manager.
#
# The APT_UPGRADES_* variables below exist for the tests only.
set -u
PROC=${APT_UPGRADES_PROC:-/proc}
STATE_DIR=${APT_UPGRADES_STATE_DIR:-/var/lib/apt-upgrades}
TEXTFILE_DIR=${APT_UPGRADES_TEXTFILE_DIR:-/var/lib/node_exporter/textfile}
RUN_DIR=${APT_UPGRADES_RUN_DIR:-/run/apt-upgrades}
LOG_DIR=${APT_UPGRADES_LOG_DIR:-/var/log/unattended-upgrades}
LISTS_DIR=${APT_UPGRADES_LISTS_DIR:-/var/lib/apt/lists}
KILL_SWITCH=${APT_UPGRADES_KILL_SWITCH:-/etc/apt/apt.conf.d/99zz-apt-upgrades-disabled}
ENV_FILE=${APT_UPGRADES_ENV_FILE:-/etc/default/apt-upgrades}
LIB=${APT_UPGRADES_LIB:-/usr/local/lib/apt-upgrades/procs.sh}
SKIP_PROBES=${APT_UPGRADES_SKIP_PROBES:-0}
OUT="$TEXTFILE_DIR/apt-upgrades.prom"

now=${APT_UPGRADES_NOW:-$(date +%s)}
APT_UPGRADES_MODE=observe
# shellcheck source=/dev/null
[ -r "$ENV_FILE" ] && . "$ENV_FILE"
mode=$APT_UPGRADES_MODE
# shellcheck source=/dev/null
. "$LIB" || { echo "apt-upgrades-metrics: cannot read $LIB" >&2; exit 1; }
mkdir -p "$STATE_DIR" "$RUN_DIR" "$TEXTFILE_DIR" 2>/dev/null

# rec_get <file> <key>: the last value of key=... in a record file.
rec_get() { [ -r "$1" ] && sed -n "s/^$2=//p" "$1" | tail -1; }
is_int() { case "${1:-}" in ''|*[!0-9]*) return 1 ;; esac; return 0; }

# window_lines <start> <end>: the u-u log lines stamped between the two
# (continuation lines follow the stamped line before them). Each bound is
# either the record's *_local value in the log's own format (milliseconds,
# so a run that logged in the same second as this one stays out) or epoch
# seconds, converted with this machine's time zone (older records).
window_lines() {
  local s=$1 e=$2 f files="" w=19
  case "$s" in *-*) w=23 ;; *) s=$(date -d "@$s" '+%Y-%m-%d %H:%M:%S') ;; esac
  case "$e" in *-*) ;; *) e=$(date -d "@$e" '+%Y-%m-%d %H:%M:%S') ;; esac
  for f in "$LOG_DIR/unattended-upgrades.log.1" "$LOG_DIR/unattended-upgrades.log"; do
    [ -r "$f" ] && files="$files $f"
  done
  [ -n "$files" ] || return 0
  # shellcheck disable=SC2086
  awk -v s="$s" -v e="$e" -v w="$w" '
    /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]:[0-9][0-9]/ {
      t = substr($0, 1, w); inw = (t >= s && t <= e)
    }
    inw { print }' $files
}

classify() {
  local inst="$STATE_DIR/install.last" gate="$STATE_DIR/gate.last"
  local start end rc pid pstart g lines ls_ le_
  g=$(rec_get "$gate" epoch)
  start=$(rec_get "$inst" start)
  if is_int "$g" && { ! is_int "$start" || [ "$g" -gt "$start" ]; }; then
    echo skipped_gate; return
  fi
  if ! is_int "$start"; then echo never; return; fi
  end=$(rec_get "$inst" end)
  rc=$(rec_get "$inst" exit)
  if ! is_int "$end"; then
    pid=$(rec_get "$inst" pid)
    pstart=$(rec_get "$inst" pid_start)
    if is_int "$pid" && [ -n "$pstart" ] && [ "$(apt_upgrades_pid_start "$pid" "$PROC")" = "$pstart" ]; then
      echo running
    else
      echo incomplete
    fi
    return
  fi
  ls_=$(rec_get "$inst" start_local); le_=$(rec_get "$inst" end_local)
  if [ -n "$ls_" ] && [ -n "$le_" ]; then
    lines=$(window_lines "$ls_" "$le_")
  else
    lines=$(window_lines "$start" "$end")
  fi
  if [ "$rc" != 0 ]; then
    if printf '%s\n' "$lines" | grep -qE 'Lock could not be acquired|Lock file is already taken'; then
      echo lock
    else
      echo error
    fi
    return
  fi
  if printf '%s\n' "$lines" | grep -qE '^[0-9-]+ [0-9:,]+ ERROR '; then echo error; return; fi
  echo ok
}

# Age in seconds of the oldest live unattended-upgrade or dpkg, 0 when none.
# /proc/stat btime + starttime/CLK_TCK: inside an LXC /proc/uptime is the
# CT's (lxcfs) while starttime counts from the host's boot, so ps etimes and
# an uptime-based age would be wrong there.
running_seconds() {
  local btime hz pid st age oldest=0
  btime=$(awk '$1 == "btime" { print $2 }' "$PROC/stat" 2>/dev/null)
  hz=$(getconf CLK_TCK 2>/dev/null || echo 100)
  is_int "$btime" || { echo 0; return; }
  for pid in $(apt_upgrades_live_pids unattended-upgrade dpkg); do
    st=$(apt_upgrades_pid_start "$pid" "$PROC") || continue
    is_int "$st" || continue
    age=$((now - btime - st / hz))
    [ "$age" -gt "$oldest" ] && oldest=$age
  done
  echo "$oldest"
}

esc() { printf '%s' "$1" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g'; }

result=$(classify)
tmp=$(mktemp "$TEXTFILE_DIR/.apt-upgrades.prom.XXXXXX") || exit 1
trap 'rm -f "$tmp"' EXIT
{
  echo "# HELP apt_upgrades_mode Fleet unattended-upgrades mode of this machine (1 = current)"
  echo "# TYPE apt_upgrades_mode gauge"
  for m in observe auto; do
    v=0; [ "$m" = "$mode" ] && v=1
    echo "apt_upgrades_mode{mode=\"$m\"} $v"
  done
  ks=0; [ -e "$KILL_SWITCH" ] && ks=1
  echo "# HELP apt_upgrades_kill_switch 1 while the owner's kill-switch file exists"
  echo "# TYPE apt_upgrades_kill_switch gauge"
  echo "apt_upgrades_kill_switch $ks"

  echo "# HELP apt_unattended_last_result Result of the last unattended-upgrade install run (1 = current)"
  echo "# TYPE apt_unattended_last_result gauge"
  for r in ok error lock incomplete running skipped_gate never; do
    v=0; [ "$r" = "$result" ] && v=1
    echo "apt_unattended_last_result{result=\"$r\"} $v"
  done

  inst="$STATE_DIR/install.last"
  start=$(rec_get "$inst" start); end=$(rec_get "$inst" end)
  if [ "$mode" = auto ] && [ ! -e "$STATE_DIR/auto-since" ]; then
    echo "$now" > "$STATE_DIR/auto-since" 2>/dev/null
  fi
  [ "$mode" = auto ] || rm -f "$STATE_DIR/auto-since" 2>/dev/null
  last_ts=$start
  is_int "$last_ts" || last_ts=$(cat "$STATE_DIR/auto-since" 2>/dev/null)
  if is_int "$last_ts"; then
    echo "# HELP apt_unattended_last_run_timestamp_seconds Start of the last install run (in auto mode with no run yet: when auto mode was first seen)"
    echo "# TYPE apt_unattended_last_run_timestamp_seconds gauge"
    echo "apt_unattended_last_run_timestamp_seconds $last_ts"
  fi
  if is_int "$start" && is_int "$end"; then
    echo "# HELP apt_unattended_last_run_duration_seconds Duration of the last finished install run"
    echo "# TYPE apt_unattended_last_run_duration_seconds gauge"
    echo "apt_unattended_last_run_duration_seconds $((end - start))"
  fi
  dl="$STATE_DIR/download.last"
  dstart=$(rec_get "$dl" start); dexit=$(rec_get "$dl" exit)
  if is_int "$dstart"; then
    echo "# HELP apt_unattended_download_last_run_timestamp_seconds Start of the last download-only run"
    echo "# TYPE apt_unattended_download_last_run_timestamp_seconds gauge"
    echo "apt_unattended_download_last_run_timestamp_seconds $dstart"
  fi
  if is_int "$dexit"; then
    echo "# HELP apt_unattended_download_last_exit Exit code of the last download-only run"
    echo "# TYPE apt_unattended_download_last_exit gauge"
    echo "apt_unattended_download_last_exit $dexit"
  fi
  g=$(rec_get "$STATE_DIR/gate.last" epoch)
  if is_int "$g"; then
    echo "# HELP apt_upgrades_gate_last_refusal_timestamp_seconds When the gate last refused the install unit"
    echo "# TYPE apt_upgrades_gate_last_refusal_timestamp_seconds gauge"
    echo "apt_upgrades_gate_last_refusal_timestamp_seconds $g"
  fi
  echo "# HELP apt_unattended_running_seconds Age of the oldest live unattended-upgrade or dpkg, 0 when none"
  echo "# TYPE apt_unattended_running_seconds gauge"
  echo "apt_unattended_running_seconds $(running_seconds)"

  if [ "$SKIP_PROBES" != 1 ]; then
    # Age of the lists: the trixie-security InRelease (apt sets its mtime to
    # the server's Last-Modified), else the newest InRelease.
    newest=""
    for f in "$LISTS_DIR"/*security*_InRelease "$LISTS_DIR"/*_InRelease; do
      [ -e "$f" ] || continue
      m=$(stat -c %Y "$f" 2>/dev/null) || continue
      { [ -z "$newest" ] || [ "$m" -gt "$newest" ]; } && newest=$m
      case "$f" in *security*) break ;; esac
    done
    if is_int "$newest"; then
      echo "# HELP apt_lists_age_seconds Age of the security list (server Last-Modified)"
      echo "# TYPE apt_lists_age_seconds gauge"
      echo "apt_lists_age_seconds $((now - newest))"
    fi

    exec 9>"$RUN_DIR/probe.lock"
    flock -w 300 9 || true
    sim=$(LC_ALL=C apt-get -s -o Debug::NoLocking=1 dist-upgrade 2>/dev/null); sim_rc=$?
    audit=$(dpkg --audit 2>/dev/null)
    flock -u 9

    echo "# HELP apt_upgrades_pending_probe_ok 1 when the dist-upgrade simulation succeeded"
    echo "# TYPE apt_upgrades_pending_probe_ok gauge"
    if [ "$sim_rc" = 0 ]; then
      echo "apt_upgrades_pending_probe_ok 1"
      # "Inst <pkg> [<old>] (<new> <Label>:<version>/<archive>[, ...] [<arch>])"
      # -> "<pkg>\t<origin>"; the first origin counts. Debian's -updates and
      # -backports suites carry the label Debian too; they are not in the
      # fleet's pattern, so they get their own origin name.
      pend=$(printf '%s\n' "$sim" | awk '
        /^Inst / {
          pkg = $2
          i = index($0, "("); if (i == 0) next
          o = substr($0, i + 1); sub(/\)[^)]*$/, "", o)
          sub(/^[^ ]+ /, "", o)          # the new version
          sub(/ \[[^]]*\]$/, "", o)      # the architecture
          sub(/, .*/, "", o)             # only the first origin
          label = o; sub(/:.*/, "", label)
          arch = o; sub(/^[^\/]*\//, "", arch)
          if (label == "Debian" && arch ~ /-updates$/) label = "Debian-Updates"
          if (label == "Debian" && arch ~ /-backports$/) label = "Debian-Backports"
          print pkg "\t" label
        }')
      seen="$STATE_DIR/pending-seen"
      new=$(printf '%s\n' "$pend" | awk -F'\t' -v now="$now" -v seen="$seen" '
        BEGIN { while ((getline l < seen) > 0) { split(l, a, "\t"); first[a[1] "\t" a[2]] = a[3] } }
        NF == 2 { k = $1 "\t" $2; print k "\t" ((k in first) ? first[k] : now) }')
      printf '%s\n' "$new" | sed '/^$/d' > "$seen.tmp" && mv -f "$seen.tmp" "$seen"
      echo "# HELP apt_upgrades_pending Upgradable packages by first origin (dist-upgrade simulation)"
      echo "# TYPE apt_upgrades_pending gauge"
      for o in Debian-Security Debian; do
        printf 'apt_upgrades_pending{origin="%s"} %s\n' "$o" "$(printf '%s\n' "$pend" | awk -F'\t' -v o="$o" '$2 == o' | wc -l)"
      done
      printf '%s\n' "$pend" | awk -F'\t' 'NF == 2 && $2 != "Debian" && $2 != "Debian-Security" { c[$2]++ } END { for (k in c) print k "\t" c[k] }' |
        sort | while IFS="$(printf '\t')" read -r o n; do
          printf 'apt_upgrades_pending{origin="%s"} %s\n' "$(esc "$o")" "$n"
        done
      sec=$(printf '%s\n' "$new" | awk -F'\t' -v now="$now" 'NF == 3 && $2 == "Debian-Security" && now - $3 > m { m = now - $3 } END { print m + 0 }')
      man=$(printf '%s\n' "$new" | awk -F'\t' -v now="$now" 'NF == 3 && $2 != "Debian-Security" && $2 != "Debian" && now - $3 > m { m = now - $3 } END { print m + 0 }')
      echo "# HELP apt_upgrades_security_oldest_pending_seconds Since when the oldest pending Debian-Security update has been seen"
      echo "# TYPE apt_upgrades_security_oldest_pending_seconds gauge"
      echo "apt_upgrades_security_oldest_pending_seconds $sec"
      echo "# HELP apt_upgrades_manual_oldest_pending_seconds Since when the oldest pending update from a manual origin has been seen"
      echo "# TYPE apt_upgrades_manual_oldest_pending_seconds gauge"
      echo "apt_upgrades_manual_oldest_pending_seconds $man"
    else
      echo "apt_upgrades_pending_probe_ok 0"
    fi
    broken=0; [ -n "$audit" ] && broken=1
    echo "# HELP apt_dpkg_audit_broken 1 when dpkg --audit reports half-installed or half-configured packages"
    echo "# TYPE apt_dpkg_audit_broken gauge"
    echo "apt_dpkg_audit_broken $broken"
    if command -v needrestart >/dev/null 2>&1; then
      nr=$(needrestart -b -r l 2>/dev/null | grep -c '^NEEDRESTART-SVC:')
      echo "# HELP apt_needrestart_services Services running outdated code (needrestart -b -r l)"
      echo "# TYPE apt_needrestart_services gauge"
      echo "apt_needrestart_services $nr"
    fi
  fi
  echo "# HELP apt_upgrades_metrics_timestamp_seconds When this file was written"
  echo "# TYPE apt_upgrades_metrics_timestamp_seconds gauge"
  echo "apt_upgrades_metrics_timestamp_seconds $now"
} > "$tmp"
chmod 0644 "$tmp"
mv -f "$tmp" "$OUT"
trap - EXIT
