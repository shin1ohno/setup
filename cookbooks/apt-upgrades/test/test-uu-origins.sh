#!/bin/bash
# Real unattended-upgrades 2.12 in a debian:13 container against local
# fixture repos (plan tests T1, T2, T14, correction C2, B9, B15, L1), and the
# real records and logs test-metrics.sh (T7) classifies.
#
#   test-uu-origins.sh [--tree <setup tree>] [--dumps <dir>] [--fixtures <dir>]
#
# --dumps: the output of test-entries.sh (made when missing); the apt
# configuration under test is what the entries render: housekeeping
# (unforced, the PR-1 auto canary) for the fleet pattern, the dpkg lock
# timeout and 20auto-upgrades, homebridge (forced auto) for the blacklist.
# --fixtures: where the T7 records and logs go (default: a temp dir).
#
# Three flat repos stand in for the fleet's origins: (a) Origin Debian, Label
# Debian-Security, Codename trixie-security; (b) Origin Docker, Label Docker
# CE, Suite trixie; (c) no Origin, no Label, Suite stable (repo.homebridge.io's
# shape) carrying a package named homebridge. Only (a) may be selected.
# The container needs the network once, to install unattended-upgrades; the
# Debian sources are removed before any fixture is used.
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
IMAGE="${APT_UPGRADES_TEST_IMAGE:-debian:13@sha256:3cda3ca472ce45507a5109c6a3907093e24d9ae67d55954c9a07a45665dafba2}"
[ -n "$dumps" ] || dumps=$(mktemp -d)
mkdir -p "$dumps"; dumps=$(cd "$dumps" && pwd)
[ -d "$dumps/rendered" ] || bash "$tree/cookbooks/apt-upgrades/test/test-entries.sh" dumps --tree "$tree" --out "$dumps" >/dev/null || { echo "FAIL dumps"; exit 1; }
[ -n "$fixtures" ] || fixtures=$(mktemp -d)
mkdir -p "$fixtures"; fixtures=$(cd "$fixtures" && pwd)

W=$(mktemp -d)
trap 'docker run --rm -v "$W:/w" "$IMAGE" rm -rf /w/x >/dev/null 2>&1; rm -rf "$W"' EXIT
mkdir -p "$W/conf/fleet" "$W/conf/homebridge" "$W/files"
hk="$dumps/rendered/unforced/housekeeping"
hb="$dumps/rendered/forced/homebridge"
cp "$hk/etc/apt/apt.conf.d/52fleet-unattended-upgrades" "$hk/etc/apt/apt.conf.d/20auto-upgrades" "$W/conf/fleet/" 2>/dev/null
[ -e "$hk/etc/apt/apt.conf.d/52fleet-dpkg-lock" ] && cp "$hk/etc/apt/apt.conf.d/52fleet-dpkg-lock" "$W/conf/fleet/"
cp "$hb/etc/apt/apt.conf.d/52fleet-unattended-upgrades" "$W/conf/homebridge/" 2>/dev/null
cp "$tree"/cookbooks/apt-upgrades/files/*.sh "$W/files/"

cat > "$W/inner.sh" <<'INNER'
#!/bin/bash
set -u
export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8 TZ=Asia/Tokyo
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
ng() { fail=$((fail + 1)); echo "FAIL $1"; }
note() { echo "     $1"; }
apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq unattended-upgrades apt-utils procps python3 tzdata >/tmp/inst.log 2>&1 \
  || { echo "FAIL installing unattended-upgrades"; tail -5 /tmp/inst.log; exit 1; }
ln -sf /usr/share/zoneinfo/Asia/Tokyo /etc/localtime
# Hermetic from here: no Debian source, only the fixtures.
rm -f /etc/apt/sources.list.d/debian.sources /etc/apt/sources.list
rm -rf /var/lib/apt/lists/*
printf '%s\n' 'APT::Periodic::RandomSleep "0";' > /etc/apt/apt.conf.d/10test-no-sleep

mkdeb() { # repo name version [postinst body]
  local d=/tmp/build/$2-$3
  mkdir -p "$d/DEBIAN"
  printf 'Package: %s\nVersion: %s\nArchitecture: all\nMaintainer: test <test@example.invalid>\nDescription: apt-upgrades fixture\n' "$2" "$3" > "$d/DEBIAN/control"
  if [ -n "${4:-}" ]; then printf '#!/bin/sh\n%s\n' "$4" > "$d/DEBIAN/postinst"; chmod 755 "$d/DEBIAN/postinst"; fi
  dpkg-deb --build --root-owner-group "$d" "/repo/$1/$2_$3_all.deb" >/dev/null
}
index() {
  (cd /repo/a && apt-ftparchive packages . > Packages && apt-ftparchive \
    -o APT::FTPArchive::Release::Origin=Debian -o APT::FTPArchive::Release::Label=Debian-Security \
    -o APT::FTPArchive::Release::Codename=trixie-security -o APT::FTPArchive::Release::Suite=stable-security release . > Release)
  (cd /repo/b && apt-ftparchive packages . > Packages && apt-ftparchive \
    -o APT::FTPArchive::Release::Origin=Docker -o "APT::FTPArchive::Release::Label=Docker CE" \
    -o APT::FTPArchive::Release::Codename=trixie -o APT::FTPArchive::Release::Suite=trixie release . > Release)
  (cd /repo/c && apt-ftparchive packages . > Packages && apt-ftparchive \
    -o APT::FTPArchive::Release::Codename=stable -o APT::FTPArchive::Release::Suite=stable release . > Release)
  apt-get update -qq >/dev/null 2>&1
}
mkdir -p /repo/a /repo/b /repo/c
printf 'deb [trusted=yes] file:/repo/%s ./\n' a b c > /etc/apt/sources.list.d/fixtures.list
mkdeb a fx-sec 1; mkdeb a fx-fail 1; mkdeb a fx-slow 1; mkdeb b fx-docker 1; mkdeb c homebridge 1
index
apt-get install -y -qq fx-sec fx-fail fx-slow fx-docker homebridge >/dev/null 2>&1 || { echo "FAIL installing v1 fixtures"; exit 1; }
mkdeb a fx-sec 2; mkdeb b fx-docker 2; mkdeb c homebridge 2
index

cp /c/fleet/52fleet-unattended-upgrades /c/fleet/20auto-upgrades /c/fleet/52fleet-dpkg-lock /etc/apt/apt.conf.d/
selected() { # the packages a dry run would upgrade
  unattended-upgrade --dry-run -d > /tmp/dry.log 2>&1
  sed -n 's/.*Packages that will be upgraded: //p' /tmp/dry.log | tail -1 | tr ' ' '\n' | sed '/^$/d' | sort | tr '\n' ' '
}

# --- T1: the fleet pattern selects Debian-Security only.
pats=$(apt-config dump | grep -c '^Unattended-Upgrade::Origins-Pattern:: ')
[ "$pats" = 3 ] && ok "T1 apt-config: exactly the 3 fleet patterns after #clear" || ng "T1 apt-config: $pats patterns"
apt-config dump >/tmp/dump.txt 2>&1 && ! grep -q '^E:' /tmp/dump.txt && ok "T1 the rendered files parse (apt-config dump, empty blacklist block)" || { ng "T1 apt-config dump"; grep '^E:' /tmp/dump.txt; }
s=$(selected)
[ "$s" = "fx-sec " ] && ok "T1 only the Debian-Security fixture is selected ($s)" || { ng "T1 only the Debian-Security fixture is selected, got '$s'"; grep -iE 'Checking|Allowed|upgrade' /tmp/dry.log | head -20; }

# --- T2: homebridge's render plus a pattern that matches its repo (a=stable).
printf '%s\n' 'Unattended-Upgrade::Origins-Pattern:: "a=stable";' > /etc/apt/apt.conf.d/53test-match-stable
s=$(selected)
case "$s" in *homebridge*) ok "T2 control: a=stable selects (c) without the blacklist ($s)" ;; *) ng "T2 control: a=stable does not reach (c): '$s'" ;; esac
cp /c/homebridge/52fleet-unattended-upgrades /etc/apt/apt.conf.d/
s=$(selected)
case "$s" in *homebridge*) ng "T2 homebridge's render still selects homebridge: '$s'" ;; *fx-sec*) ok "T2 homebridge's blacklist keeps it out ($s)" ;; *) ng "T2 nothing selected: '$s'" ;; esac
rm -f /etc/apt/apt.conf.d/53test-match-stable
cp /c/fleet/52fleet-unattended-upgrades /etc/apt/apt.conf.d/

# --- The recording wrapper, the gate and the writer, as the cookbook installs them.
install -D -m 0755 /f/unattended-upgrade-wrapper.sh /usr/local/lib/apt-upgrades/bin/unattended-upgrade
install -D -m 0644 /f/apt-upgrades-procs.sh /usr/local/lib/apt-upgrades/procs.sh
install -D -m 0755 /f/apt-upgrades-gate.sh /usr/local/sbin/apt-upgrades-gate
install -D -m 0755 /f/apt-upgrades-metrics.sh /usr/local/sbin/apt-upgrades-metrics
printf 'APT_UPGRADES_MODE=auto\n' > /etc/default/apt-upgrades
UNIT_PATH=/usr/local/lib/apt-upgrades/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin
daily() { rm -f /var/lib/apt/periodic/*; env -i PATH=$UNIT_PATH LC_ALL=C.UTF-8 TZ=Asia/Tokyo /usr/lib/apt/apt.systemd.daily "$1"; }
save() { # case
  mkdir -p "/out/$1"
  cp /var/lib/apt-upgrades/*.last "/out/$1/" 2>/dev/null
  cp /var/log/unattended-upgrades/unattended-upgrades.log "/out/$1/" 2>/dev/null
  echo Asia/Tokyo > "/out/$1/TZ"
}
result() { APT_UPGRADES_SKIP_PROBES=1 apt-upgrades-metrics; sed -n 's/^apt_unattended_last_result{result="\([a-z_]*\)"} 1$/\1/p' /var/lib/node_exporter/textfile/apt-upgrades.prom; }

# --- T7 (i): a real download-only run, then a real install run.
daily update; rc_u=$?
grep -q -- '--download-only' /var/lib/apt-upgrades/download.last 2>/dev/null && grep -q '^exit=0$' /var/lib/apt-upgrades/download.last \
  && ok "T7 apt.systemd.daily update ran the download-only run through the wrapper (download.last, exit 0)" \
  || { ng "T7 download.last missing (apt.systemd.daily update exit $rc_u)"; ls -la /var/lib/apt-upgrades/; }
[ ! -e /var/lib/apt-upgrades/install.last ] && ok "T7 the download-only run writes no install record" || ng "T7 the download-only run wrote install.last"
# The download run's own lines, cut by the record's millisecond stamps (the T2
# dry runs just before may have logged in the same second).
ds=$(sed -n 's/^start_local=//p' /var/lib/apt-upgrades/download.last); de=$(sed -n 's/^end_local=//p' /var/lib/apt-upgrades/download.last)
blk=$(awk -v s="$ds" -v e="$de" 'substr($0,1,23) >= s && substr($0,1,23) <= e' /var/log/unattended-upgrades/unattended-upgrades.log)
printf '%s\n' "$blk" | grep -q 'Starting unattended upgrades script' && ! printf '%s\n' "$blk" | grep -qE 'All upgrades installed|No packages found' \
  && ok "T7 the download-only block has a start and no closing line" || { ng "T7 download-only block shape"; printf '%s\n' "$blk"; }
daily install; rc_i=$?
grep -q '^exit=0$' /var/lib/apt-upgrades/install.last 2>/dev/null && grep -q '^end=' /var/lib/apt-upgrades/install.last \
  && ok "T7 apt.systemd.daily install recorded exit 0 in install.last" || { ng "T7 install.last after install (exit $rc_i)"; cat /var/lib/apt-upgrades/install.last; }
[ "$(dpkg-query -W -f='${Version}' fx-sec)" = 2 ] && [ "$(dpkg-query -W -f='${Version}' fx-docker)" = 1 ] && [ "$(dpkg-query -W -f='${Version}' homebridge)" = 1 ] \
  && ok "T1 the real install run upgraded fx-sec only" || ng "T1 the real install run: fx-sec $(dpkg-query -W -f='${Version}' fx-sec) fx-docker $(dpkg-query -W -f='${Version}' fx-docker) homebridge $(dpkg-query -W -f='${Version}' homebridge)"
r=$(result); [ "$r" = ok ] && ok "T7 (i) classified ok in the container" || ng "T7 (i) classified '$r'"
save i
# --- (iv): a download-only run alone after the ok install.
sleep 1; daily update
r=$(result); [ "$r" = ok ] && ok "T7 (iv) a later download-only run leaves the result ok" || ng "T7 (iv) classified '$r'"
save iv

# --- (ii): a package whose postinst fails; apt.systemd.daily itself exits 0.
mkdeb a fx-fail 2 'echo "fx-fail postinst fails on purpose" >&2; exit 1'; index
sleep 1; daily install; rc=$?
[ "$rc" = 0 ] && ok "T7 (ii) apt.systemd.daily install exits 0 although the run failed (the swallow)" || ng "T7 (ii) apt.systemd.daily exit $rc"
grep -q '^exit=1$' /var/lib/apt-upgrades/install.last && ok "T7 (ii) the wrapper recorded exit 1" || { ng "T7 (ii) install.last"; cat /var/lib/apt-upgrades/install.last; }
r=$(result); [ "$r" = error ] && ok "T7 (ii) classified error" || ng "T7 (ii) classified '$r'"
save ii
dpkg --purge --force-remove-reinstreq fx-fail >/dev/null 2>&1; rm -f /repo/a/fx-fail_*; index
[ -z "$(dpkg --audit 2>&1)" ] && ok "fixture cleanup: dpkg --audit clean" || ng "fixture cleanup: dpkg --audit not clean"

# --- T14 / L1: the real shutdown helper is not a run.
/usr/share/unattended-upgrades/unattended-upgrade-shutdown --wait-for-signal >/tmp/shutdown.log 2>&1 &
helper=$!
sleep 3
if kill -0 "$helper" 2>/dev/null && [ "$(cat /proc/$helper/comm)" = unattended-upgr ]; then
  ok "T14 the real unattended-upgrade-shutdown helper runs (comm unattended-upgr, like unattended-upgrade)"
else
  ng "T14 the shutdown helper did not stay up"; cat /tmp/shutdown.log
fi
GS="APT_UPGRADES_STATE_DIR=/tmp/gate-state"   # gate refusals here must not touch the T7 records
env $GS apt-upgrades-gate; rc=$?
[ "$rc" = 0 ] && ok "T14 gate passes with only the helper alive" || { ng "T14 gate refused with only the helper alive: $(cat /run/apt-upgrades/gate-reason)"; }
APT_UPGRADES_SKIP_PROBES=1 apt-upgrades-metrics
rs=$(sed -n 's/^apt_unattended_running_seconds //p' /var/lib/node_exporter/textfile/apt-upgrades.prom)
[ "$rs" = 0 ] && ok "L1 running_seconds 0 with only the helper alive" || ng "L1 running_seconds '$rs' with only the helper alive"

# --- (iii) / C2 / B9: a converge-like apt-get holds dpkg; a run started then is lock.
# fx-conv's postinst holds dpkg until this test touches /tmp/conv-release; the
# 600 s exit is only a hang guard.
mkdeb a fx-conv 1 'i=0; while [ ! -e /tmp/conv-release ] && [ $i -lt 3000 ]; do i=$((i + 1)); sleep 0.2; done'; index
apt-get install -y -qq fx-conv >/tmp/conv.log 2>&1 &
conv=$!
for _ in $(seq 1 60); do pgrep -x dpkg >/dev/null && break; sleep 0.5; done
pgrep -x dpkg >/dev/null && ok "C2 fixture: the converge's dpkg is alive" || ng "C2 fixture: no dpkg seen"
# Started as apt.systemd.daily starts it once its `apt-get check` has the lock
# (that check waits up to DPkg::Lock::Timeout; unattended-upgrade does not).
sleep 1; t0=$(date +%s); env -i PATH=$UNIT_PATH LC_ALL=C.UTF-8 TZ=Asia/Tokyo unattended-upgrade >/tmp/uu-lock.log 2>&1; t1=$(date +%s)
grep -qE '^exit=[1-9]' /var/lib/apt-upgrades/install.last && [ $((t1 - t0)) -lt 15 ] \
  && ok "C2/B9 an unattended-upgrade started while a converge holds dpkg exits non-zero within $((t1 - t0)) s (no wait despite DPkg::Lock::Timeout)" \
  || { ng "C2/B9 lock run: $((t1 - t0)) s"; cat /var/lib/apt-upgrades/install.last; }
r=$(result); [ "$r" = lock ] && ok "B9 (iii) classified lock" || ng "B9 (iii) classified '$r'"
save iii
pgrep -x dpkg >/dev/null && ok "C2 fixture: the converge still held dpkg when the run had ended" || ng "C2 fixture: the converge let go of dpkg too early"
touch /tmp/conv-release
wait "$conv"; rc=$?
[ "$rc" = 0 ] && ok "fixture: the converge-like install finished" || ng "fixture: converge-like install exit $rc"

# --- T14 / C2 / B9: a real unattended-upgrade with a real dpkg child alive.
# fx-slow's postinst holds the run (and its dpkg locks) until this test touches
# /tmp/b9-release, so nothing below depends on how fast the runner is. The
# 600 s exit is only a hang guard; it leaves /tmp/b9-expired, which fails B9.
mkdeb a fx-slow 2 'i=0; while [ ! -e /tmp/b9-release ]; do [ $i -ge 3000 ] && { touch /tmp/b9-expired; break; }; i=$((i + 1)); sleep 0.2; done'
mkdeb a fx-other 1; index
rm -f /var/lib/apt/periodic/*
env PATH=$UNIT_PATH:/bin:/sbin unattended-upgrade >/tmp/uu-slow.log 2>&1 &
uu=$!
for _ in $(seq 1 120); do
  pgrep -f '^/usr/bin/python3 /usr/bin/unattended-upgrade' >/dev/null && pgrep -x dpkg >/dev/null && break; sleep 0.5
done
sleep 2
if pgrep -f '^/usr/bin/python3 /usr/bin/unattended-upgrade' >/dev/null && pgrep -x dpkg >/dev/null; then
  ok "C2 fixture: a real /usr/bin/python3 /usr/bin/unattended-upgrade with a real dpkg child is alive"
else
  ng "C2 fixture: no live unattended-upgrade + dpkg"; cat /tmp/uu-slow.log
fi
r=$(result); [ "$r" = running ] && ok "T7 (vi) classified running while the run is alive" || ng "T7 (vi) classified '$r'"
rs=$(sed -n 's/^apt_unattended_running_seconds //p' /var/lib/node_exporter/textfile/apt-upgrades.prom)
[ "${rs:-0}" -gt 0 ] && ok "L1 running_seconds $rs > 0 while the real run is alive" || ng "L1 running_seconds '$rs' while the run is alive"
save vi-running
env $GS apt-upgrades-gate; rc=$?
reason=$(sed -n 's/^reason=//p' /run/apt-upgrades/gate-reason)
[ "$rc" = 1 ] && case "$reason" in *unattended-upgrade:*dpkg:*) true ;; *) false ;; esac \
  && ok "T14 gate refuses while the real run is alive ($reason)" || ng "T14 gate exit $rc, reason '$reason'"
# B9, the converge direction: apt-get waits for the run's dpkg lock
# (DPkg::Lock::Timeout) and succeeds once the run lets go. No elapsed time is
# measured: the run holds its locks until the release below; Debug::Locking's
# "Lock: <file> wait <s>" line (stderr, printed on entry to apt's lock wait)
# shows apt-get took the lock with the fleet's 120 s timeout; apt-get alive and
# fx-other not installed at the release show it was held back; exit 0 and
# fx-other installed afterwards show the wait ended in success. apt's own
# "Waiting for cache lock" line is not required: in PR 1465 apt-get waited 28 s
# and exited 0 without it (cause not established).
# Test-only knobs: APT_UPGRADES_TEST_B9_DELAY=<s> starts the converge late (a
# slowed converge); APT_UPGRADES_TEST_B9_RC=<n> makes it exit <n> after the real
# apt-get (the negative control).
b9_get=apt-get
if [ -n "${APT_UPGRADES_TEST_B9_DELAY:-}${APT_UPGRADES_TEST_B9_RC:-}" ]; then
  mkdir -p /b9
  printf '#!/bin/sh\nsleep %s\n/usr/bin/apt-get "$@"; rc=$?\nexit %s\n' \
    "${APT_UPGRADES_TEST_B9_DELAY:-0}" "${APT_UPGRADES_TEST_B9_RC:-\$rc}" > /b9/apt-get
  chmod 755 /b9/apt-get; b9_get=/b9/apt-get
fi
$b9_get -o Debug::Locking=true install -y fx-other >/tmp/other.log 2>&1 &
other=$!
for _ in $(seq 1 2400); do   # a hang guard only; the loop ends on the line
  grep -q '^Lock: /var/lib/dpkg/lock-frontend wait ' /tmp/other.log && break
  kill -0 "$other" 2>/dev/null || break
  sleep 0.25
done
blocked=no
kill -0 "$other" 2>/dev/null && [ "$(dpkg-query -W -f='${Status}' fx-other 2>/dev/null)" != "install ok installed" ] \
  && pgrep -f '^/usr/bin/python3 /usr/bin/unattended-upgrade' >/dev/null && blocked=yes
touch /tmp/b9-release
wait "$other"; rc=$?
lockline=$(grep -m1 '^Lock: /var/lib/dpkg/lock-frontend wait ' /tmp/other.log)
if [ "$blocked" = yes ] && [ "$lockline" = "Lock: /var/lib/dpkg/lock-frontend wait 120" ] && [ ! -e /tmp/b9-expired ] \
  && [ "$rc" = 0 ] && [ "$(dpkg-query -W -f='${Version}' fx-other 2>/dev/null)" = 1 ]; then
  ok "B9 a converge's apt-get waited for the unattended run's lock ($lockline) and succeeded once it was released"
else
  ng "B9 converge apt-get exit $rc (blocked while the run held the lock: $blocked; lock line '$lockline'; hang guard expired: $([ -e /tmp/b9-expired ] && echo yes || echo no))"
  tail -5 /tmp/other.log
fi
wait "$uu"
r=$(result); [ "$r" = ok ] && ok "T7 the slow run ended ok" || ng "T7 the slow run classified '$r'"

# --- B15: the writer's own apt-get is excluded through probe.lock.
mkdir -p /fake
printf '#!/bin/sh\nsleep 6\nexec /usr/bin/apt-get "$@"\n' > /fake/apt-get; chmod 755 /fake/apt-get
PATH=/fake:$PATH apt-upgrades-metrics &
writer=$!
for _ in $(seq 1 40); do pgrep --ns 1 --nslist pid -x apt-get >/dev/null && break; sleep 0.25; done
pgrep --ns 1 --nslist pid -x apt-get >/dev/null && ok "B15 control: the writer's apt-get is visible to the matcher" || ng "B15 control: the writer's apt-get never appeared"
t0=$(date +%s); env $GS apt-upgrades-gate; rc=$?; t1=$(date +%s)
wait "$writer"
[ "$rc" = 0 ] && [ $((t1 - t0)) -ge 2 ] && ok "B15 gate waited $((t1 - t0)) s for probe.lock, then passed" \
  || ng "B15 gate exit $rc after $((t1 - t0)) s ($(cat /run/apt-upgrades/gate-reason | tr '\n' ' '))"
kill "$helper" 2>/dev/null
echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
INNER

docker run --rm -e APT_UPGRADES_TEST_B9_DELAY -e APT_UPGRADES_TEST_B9_RC \
  -v "$W/inner.sh:/t/inner.sh:ro" -v "$W/conf:/c:ro" -v "$W/files:/f:ro" -v "$fixtures:/out" "$IMAGE" bash /t/inner.sh
rc=$?
docker run --rm -v "$fixtures:/out" "$IMAGE" chown -R "$(id -u):$(id -g)" /out >/dev/null 2>&1
echo "fixtures: $fixtures"
exit "$rc"
