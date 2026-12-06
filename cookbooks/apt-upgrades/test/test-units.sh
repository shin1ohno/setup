#!/bin/bash
# The rendered drop-ins under a real systemd 257 (debian:13 container booted
# with systemd as PID 1): plan tests T3 (ES windows replace the vendor time),
# T11 (ExecCondition and PATH wired on both apt units), B13 / correction C1
# (the owner's kill-switch makes a started apt-daily-upgrade.service end with
# Result=exec-condition; the gate's gate.last, not ExecMainStartTimestamp,
# makes the writer report skipped_gate) and L3 (apt-daily.service still runs
# under the kill-switch). Leaves the real skip as fixture "vii" for
# test-metrics.sh.
#
#   test-units.sh [--tree <setup tree>] [--dumps <dir>] [--fixtures <dir>]
set -uo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tree=$(cd "$here/../../.." && pwd)
dumps="" fixtures=""
while [ $# -gt 0 ]; do
  case "$1" in
    --tree) tree=$(cd "$2" && pwd); shift 2 ;;
    --dumps) dumps=$2; shift 2 ;;
    --fixtures) fixtures=$2; shift 2 ;;
    *) echo "usage: $0 [--tree <dir>] [--dumps <dir>] [--fixtures <dir>]" >&2; exit 2 ;;
  esac
done
BASE="${APT_UPGRADES_TEST_IMAGE:-debian:13@sha256:3cda3ca472ce45507a5109c6a3907093e24d9ae67d55954c9a07a45665dafba2}"
IMG=apt-upgrades-test-systemd:local
[ -n "$dumps" ] || dumps=$(mktemp -d)
mkdir -p "$dumps"; dumps=$(cd "$dumps" && pwd)
[ -d "$dumps/rendered" ] || bash "$tree/cookbooks/apt-upgrades/test/test-entries.sh" dumps --tree "$tree" --out "$dumps" >/dev/null || { echo "FAIL dumps"; exit 1; }
[ -n "$fixtures" ] || fixtures=$(mktemp -d)
mkdir -p "$fixtures"; fixtures=$(cd "$fixtures" && pwd)
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
ng() { fail=$((fail + 1)); echo "FAIL $1"; }

printf 'FROM %s\nRUN apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq --no-install-recommends systemd systemd-sysv procps >/dev/null && rm -rf /var/lib/apt/lists/*\nCMD ["/sbin/init"]\n' "$BASE" \
  | docker build -q -t "$IMG" - >/dev/null || { echo "FAIL building the systemd image"; exit 1; }
name="apt-upgrades-units-$$"
docker run -d --name "$name" --privileged --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw \
  --tmpfs /run --tmpfs /run/lock -v "$tree/cookbooks/apt-upgrades/files:/f:ro" -v "$dumps/rendered:/r:ro" "$IMG" >/dev/null \
  || { echo "FAIL starting the systemd container"; exit 1; }
trap 'docker rm -f "$name" >/dev/null 2>&1' EXIT
cx() { docker exec "$name" bash -c "$1"; }
for _ in $(seq 1 60); do
  st=$(cx 'systemctl is-system-running 2>/dev/null'); case "$st" in running|degraded) break ;; esac; sleep 1
done
[ "$(cx 'readlink /proc/1/exe')" = /usr/lib/systemd/systemd ] && ok "systemd is PID 1 ($st, $(cx 'systemctl --version | head -1'))" || { ng "systemd not PID 1"; exit 1; }
cx 'systemctl cat apt-daily-upgrade.timer | grep -q "^OnCalendar=\*-\*-\* 6:00"' && ok "vendor apt-daily-upgrade.timer has OnCalendar 6:00" || ng "vendor timer not found"

install_dropins() { # tree-kind entry-key
  cx "rm -rf /etc/systemd/system/apt-daily-upgrade.timer.d /etc/systemd/system/apt-daily-upgrade.service.d /etc/systemd/system/apt-daily.service.d
      for p in etc/systemd/system/apt-daily-upgrade.timer.d etc/systemd/system/apt-daily-upgrade.service.d etc/systemd/system/apt-daily.service.d; do
        [ -d /r/$1/$2/\$p ] && mkdir -p /\$p && cp /r/$1/$2/\$p/50-fleet.conf /\$p/
      done; systemctl daemon-reload"
}
calendars() { cx 'systemctl show -p TimersCalendar apt-daily-upgrade.timer' | grep -o 'OnCalendar=[^;]*' | sed 's/ *$//'; }

# --- T3 / T11 on the three ES nodes (forced auto: what PR-2 will converge).
declare -A want=([es-0]="*-*-* 04:00:00" [es-1]="*-*-* 05:30:00" [es-2]="*-*-* 07:00:00")
seen=""
for k in es-0 es-1 es-2; do
  install_dropins forced "$k"
  cals=$(calendars)
  n=$(printf '%s\n' "$cals" | grep -c 'OnCalendar=')
  if [ "$n" = 1 ] && [ "$cals" = "OnCalendar=${want[$k]}" ]; then
    ok "T3 $k: exactly one calendar, ${want[$k]} (vendor 06:00 reset)"
  else
    ng "T3 $k: calendars: $(echo $cals)"
  fi
  seen="$seen|$cals"
  for u in apt-daily-upgrade.service apt-daily.service; do
    ec=$(cx "systemctl show -p ExecCondition $u")
    case "$ec" in *"path=/usr/local/sbin/apt-upgrades-gate ; argv[]=/usr/local/sbin/apt-upgrades-gate --es"*) ok "T11 $k $u: ExecCondition gate --es" ;; *) ng "T11 $k $u: '$ec'" ;; esac
    cx "systemctl show -p Environment $u" | grep -q 'PATH=/usr/local/lib/apt-upgrades/bin:' && ok "T11 $k $u: wrapper dir first on PATH" || ng "T11 $k $u: PATH"
  done
done
d=$(printf '%s\n' "$seen" | tr '|' '\n' | sed '/^$/d' | sort -u | wc -l)
[ "$d" = 3 ] && ! printf '%s' "$seen" | grep -q '06:00' && ok "T3 the three windows are pairwise distinct, none 06:00" || ng "T3 windows: $seen"

# --- T11 / C1 / B13 / L3 on the canary as PR-1 renders it (housekeeping, auto).
install_dropins unforced housekeeping
cals=$(calendars)
[ "$cals" = "OnCalendar=*-*-* 06:00:00" ] && ok "housekeeping keeps the Debian window" || ng "housekeeping calendars: $(echo $cals)"
for u in apt-daily-upgrade.service apt-daily.service; do
  ec=$(cx "systemctl show -p ExecCondition $u")
  case "$ec" in *"argv[]=/usr/local/sbin/apt-upgrades-gate --es"*) ng "T11 housekeeping $u carries --es" ;;
    *"path=/usr/local/sbin/apt-upgrades-gate ; argv[]=/usr/local/sbin/apt-upgrades-gate"*) ok "T11 housekeeping $u: ExecCondition gate (no --es)" ;;
    *) ng "T11 housekeeping $u: '$ec'" ;; esac
done
cx 'install -D -m 0755 /f/apt-upgrades-gate.sh /usr/local/sbin/apt-upgrades-gate
    install -D -m 0755 /f/apt-upgrades-metrics.sh /usr/local/sbin/apt-upgrades-metrics
    install -D -m 0644 /f/apt-upgrades-procs.sh /usr/local/lib/apt-upgrades/procs.sh
    install -D -m 0755 /f/unattended-upgrade-wrapper.sh /usr/local/lib/apt-upgrades/bin/unattended-upgrade
    cp /r/unforced/housekeeping/etc/apt/apt.conf.d/20auto-upgrades /etc/apt/apt.conf.d/
    cp /r/unforced/housekeeping/etc/default/apt-upgrades /etc/default/apt-upgrades'
# The owner's kill-switch, written exactly as the runbook writes it.
cx "printf '%s\n' 'APT::Periodic::Unattended-Upgrade \"0\";' > /etc/apt/apt.conf.d/99zz-apt-upgrades-disabled"
x=$(cx 'eval $(apt-config shell X APT::Periodic::Unattended-Upgrade); echo "$X"')
[ "$x" = 0 ] && ok "B13 apt-config resolves the interval to 0 with the kill-switch over 20auto-upgrades \"1\"" || ng "B13 interval '$x'"
cx 'systemctl start apt-daily-upgrade.service'; rc=$?
res=$(cx 'systemctl show -p Result --value apt-daily-upgrade.service')
[ "$rc" = 0 ] && [ "$res" = exec-condition ] && ok "B13 started apt-daily-upgrade.service ends with Result=exec-condition" || ng "B13 start rc=$rc Result=$res"
ems=$(cx 'systemctl show --timestamp=unix -p ExecMainStartTimestamp --value apt-daily-upgrade.service')
echo "     C1 premise: ExecMainStartTimestamp after the skip = '$ems'"
cx 'test ! -e /var/lib/apt-upgrades/install.last' && ok "B13 no install record after the skip" || ng "B13 install.last exists"
cx 'grep -q "^reason=kill-switch" /var/lib/apt-upgrades/gate.last && grep -q "^exit=1$" /var/lib/apt-upgrades/gate.last' && ok "C1 gate.last records the refusal (reason kill-switch, exit 1)" || ng "C1 gate.last: $(cx 'cat /var/lib/apt-upgrades/gate.last 2>&1' | tr '\n' ' ')"
cx 'grep -q "^reason=kill-switch" /run/apt-upgrades/gate-reason' && ok "the gate reason file names the kill-switch" || ng "gate-reason"
cx 'systemctl start apt-upgrades-metrics.service 2>/dev/null || /usr/local/sbin/apt-upgrades-metrics'
r=$(cx 'sed -n "s/^apt_unattended_last_result{result=\"\([a-z_]*\)\"} 1$/\1/p" /var/lib/node_exporter/textfile/apt-upgrades.prom')
[ "$r" = skipped_gate ] && ok "C1 the writer reports skipped_gate after the real ExecCondition skip" || ng "C1 the writer reports '$r'"
cx 'grep -q "^apt_upgrades_kill_switch 1$" /var/lib/node_exporter/textfile/apt-upgrades.prom' && ok "apt_upgrades_kill_switch 1" || ng "kill_switch metric"
mkdir -p "$fixtures/vii"
docker cp "$name:/var/lib/apt-upgrades/gate.last" "$fixtures/vii/gate.last" >/dev/null 2>&1 && echo UTC > "$fixtures/vii/TZ" || ng "saving fixture vii"
# L3: the list refresh unit is not refused by the kill-switch alone.
cx 'systemctl start apt-daily.service' >/dev/null 2>&1
res=$(cx 'systemctl show -p Result --value apt-daily.service')
[ "$res" != exec-condition ] && cx 'grep -q "^refresh=1$" /run/apt-upgrades/gate-reason && grep -q "^reason=ok$" /run/apt-upgrades/gate-reason' \
  && ok "L3 apt-daily.service runs under the kill-switch (Result=$res, gate ok with --refresh)" || ng "L3 apt-daily.service Result=$res"
# Without the kill-switch the gate lets the install unit run.
cx 'rm -f /etc/apt/apt.conf.d/99zz-apt-upgrades-disabled; systemctl start apt-daily-upgrade.service' >/dev/null 2>&1
res=$(cx 'systemctl show -p Result --value apt-daily-upgrade.service')
cx 'grep -q "^reason=ok$" /run/apt-upgrades/gate-reason' && [ "$res" = success ] && ok "without the kill-switch the unit runs (Result=success)" || ng "unit without kill-switch: Result=$res"

docker exec "$name" chown -R "$(id -u):$(id -g)" /r >/dev/null 2>&1 || true
echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
