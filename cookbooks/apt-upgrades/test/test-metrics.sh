#!/bin/bash
# Plan test T7 (B7, C1, L2): files/apt-upgrades-metrics.sh classifies the
# install record, never the last log block or the unit result, with the stated
# precedence. The records and logs are the real ones test-uu-origins.sh
# produced from apt.systemd.daily update/install runs (cases i-iv, vi) and the
# real ExecCondition skip test-units.sh produced in a systemd container (vii);
# v, viii and the dead/reused-PID variants of vi are those real files with one
# change each. Runs unprivileged on the host.
#
#   test-metrics.sh --fixtures <dir>      (the --fixtures dir of both tests)
set -uo pipefail
dir=$(cd "$(dirname "$0")/.." && pwd)
fixtures=""
while [ $# -gt 0 ]; do
  case "$1" in
    --fixtures) fixtures=$(cd "$2" && pwd); shift 2 ;;
    --cookbook) dir=$(cd "$2" && pwd); shift 2 ;;
    *) echo "usage: $0 --fixtures <dir> [--cookbook <dir>]" >&2; exit 2 ;;
  esac
done
[ -n "$fixtures" ] || { echo "usage: $0 --fixtures <dir>" >&2; exit 2; }
writer="$dir/files/apt-upgrades-metrics.sh"
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
ng() { fail=$((fail + 1)); echo "FAIL $1"; }

stage() { # case-name source-case -> $T/<case>/{state,log}
  local c=$1 s=$2
  mkdir -p "$T/$c/state" "$T/$c/log" "$T/$c/tf" "$T/$c/run"
  [ -d "$fixtures/$s" ] || { ng "fixture $s missing under $fixtures"; return 1; }
  cp "$fixtures/$s"/*.last "$T/$c/state/" 2>/dev/null
  cp "$fixtures/$s"/unattended-upgrades.log* "$T/$c/log/" 2>/dev/null
  cp "$fixtures/$s/TZ" "$T/$c/TZ" 2>/dev/null || echo UTC > "$T/$c/TZ"
  printf 'APT_UPGRADES_MODE=auto\n' > "$T/$c/env"
}
classify() { # case -> the 7 result lines
  local c=$1
  TZ=$(cat "$T/$c/TZ") APT_UPGRADES_STATE_DIR="$T/$c/state" APT_UPGRADES_LOG_DIR="$T/$c/log" \
    APT_UPGRADES_TEXTFILE_DIR="$T/$c/tf" APT_UPGRADES_RUN_DIR="$T/$c/run" APT_UPGRADES_ENV_FILE="$T/$c/env" \
    APT_UPGRADES_KILL_SWITCH="$T/$c/no-kill-switch" APT_UPGRADES_LIB="$dir/files/apt-upgrades-procs.sh" \
    APT_UPGRADES_SKIP_PROBES=1 bash "$writer" 2>"$T/$c/err"
  grep '^apt_unattended_last_result{' "$T/$c/tf/apt-upgrades.prom" 2>/dev/null
}
golden() { # expected result -> the 7 lines it must produce
  local r v
  for r in ok error lock incomplete running skipped_gate never; do
    v=0; [ "$r" = "$1" ] && v=1
    echo "apt_unattended_last_result{result=\"$r\"} $v"
  done
}
expect() { # case expected description
  local got
  got=$(classify "$1")
  if [ "$got" = "$(golden "$2")" ]; then
    ok "$1: $2 ($3)"
  else
    ng "$1: want $2 ($3), got: $(printf '%s\n' "$got" | sed -n 's/.*result="\([a-z_]*\)"} 1$/\1/p')"
    cat "$T/$1/err"
  fi
}
setkey() { # file key value: replace key=... (append when absent)
  if grep -q "^$2=" "$1"; then sed -i "s|^$2=.*|$2=$3|" "$1"; else echo "$2=$3" >> "$1"; fi
}

# (i) a real download-only run, then a real successful install run.
stage i i && expect i ok "download-only block followed by a successful install"
grep -q '^apt_unattended_last_run_duration_seconds [0-9]' "$T/i/tf/apt-upgrades.prom" && grep -q '^apt_unattended_download_last_exit 0$' "$T/i/tf/apt-upgrades.prom" \
  && ok "i: duration and the download-only exit exported separately" || ng "i: duration / download exit missing"
# (ii) a postinst exits 1; apt.systemd.daily exited 0 (the unit reads success).
stage ii ii && expect ii error "install exit 1 under apt.systemd.daily exit 0"
# (iii) a converge held dpkg.
stage iii iii && expect iii lock "Lock could not be acquired between start and end"
# (iv) a download-only run alone after the ok install: its block has no closing line.
stage iv iv && expect iv ok "a later download-only block is ignored"
dl_i=$(sed -n 's/^start=//p' "$fixtures/i/download.last"); dl_iv=$(sed -n 's/^start=//p' "$fixtures/iv/download.last")
[ "$dl_iv" -gt "$dl_i" ] && ok "iv: the fixture's download-only run is newer than the install run" || ng "iv: fixture shape"
# (v) i with an ERROR line inside the install run's window, exit still 0.
stage v i && {
  sl=$(sed -n 's/^start_local=//p' "$T/v/state/install.last")
  awk -v s="$sl" '{ print } !done && substr($0, 1, 23) > s && / INFO Starting unattended upgrades script/ { print substr($0, 1, 23) " ERROR An error occurred: injected for test case v"; done = 1 }' \
    "$T/v/log/unattended-upgrades.log" > "$T/v/log/x" && mv "$T/v/log/x" "$T/v/log/unattended-upgrades.log"
  grep -q 'injected for test case v' "$T/v/log/unattended-upgrades.log" || ng "v: could not inject the ERROR line"
  expect v error "exit 0 but an ERROR line between start and end"
}
# An ERROR in another run's lines (before this run's start) does not count.
stage v2 i && {
  sed -i '1s/^\(.\{23\}\) [A-Z]* /\1 ERROR earlier run: /' "$T/v2/log/unattended-upgrades.log"
  expect v2 ok "an ERROR line before the run's start is not this run's"
}
# (vi) start, no end: the recorded PID alive with its start time -> running;
# gone -> incomplete; a reused PID (alive, other start time) -> incomplete (L2).
my_start=$(sed 's/.*) //' /proc/$$/stat | cut -d' ' -f20)
stage vi-alive vi-running && { setkey "$T/vi-alive/state/install.last" pid $$; setkey "$T/vi-alive/state/install.last" pid_start "$my_start"; \
  grep -q '^end=' "$T/vi-alive/state/install.last" && ng "vi fixture has an end" ; expect vi-alive running "start, no end, PID alive"; }
stage vi-gone vi-running && { setkey "$T/vi-gone/state/install.last" pid 2147483646; expect vi-gone incomplete "start, no end, PID gone"; }
stage vi-reused vi-running && { setkey "$T/vi-reused/state/install.last" pid $$; setkey "$T/vi-reused/state/install.last" pid_start 1; \
  expect vi-reused incomplete "L2: PID alive but its start time differs (reused after a reboot)"; }
# (vii) a real ExecCondition skip (C1): gate.last newer than the record.
if [ -d "$fixtures/vii" ]; then
  stage vii vii && expect vii skipped_gate "real ExecCondition skip: gate.last, no install.last"
  stage vii-after-ok i && { cp "$fixtures/vii/gate.last" "$T/vii-after-ok/state/"; \
    g=$(sed -n 's/^epoch=//p' "$T/vii-after-ok/state/gate.last"); s=$(sed -n 's/^start=//p' "$T/vii-after-ok/state/install.last"); \
    [ "$g" -gt "$s" ] || setkey "$T/vii-after-ok/state/gate.last" epoch $((s + 60)); expect vii-after-ok skipped_gate "gate.last newer than an ok record"; }
  stage vii-before i && { cp "$fixtures/vii/gate.last" "$T/vii-before/state/"; s=$(sed -n 's/^start=//p' "$T/vii-before/state/install.last"); \
    setkey "$T/vii-before/state/gate.last" epoch $((s - 60)); expect vii-before ok "a skip older than the run does not hide its result"; }
else
  ng "vii: no real ExecCondition skip fixture (run test-units.sh with the same --fixtures)"
fi
# (viii) the run's lines were rotated into .log.1.
stage viii iii && {
  mv "$T/viii/log/unattended-upgrades.log" "$T/viii/log/unattended-upgrades.log.1"
  echo "2099-01-01 00:00:00,000 INFO Starting unattended upgrades script" > "$T/viii/log/unattended-upgrades.log"
  expect viii lock "record older than the current log's first line: detail from .log.1"
}
# never
mkdir -p "$T/never/state" "$T/never/log"; echo UTC > "$T/never/TZ"; printf 'APT_UPGRADES_MODE=auto\n' > "$T/never/env"
expect never never "no install record"
grep -q '^apt_unattended_last_run_timestamp_seconds [0-9]' "$T/never/tf/apt-upgrades.prom" \
  && ok "never in auto: last_run_timestamp falls back to when auto mode was first seen" || ng "never: no last_run_timestamp fallback"

echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
