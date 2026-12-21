#!/usr/bin/env bash
# What etserver's settings files do: cookbooks/eternal-terminal/files/et.cfg
# (installed as /etc/et.cfg) and files/et.service.d/50-setup.conf (a drop-in
# for the package's et.service). test-version-guards.sh checks that linux.rb
# stages and installs them.
#
#   1. systemd accepts the drop-in: `systemd-analyze verify` of et.service with
#      the drop-in beside it reports nothing about the drop-in (negative
#      control: a copy with a misspelt key and a bad memory size is reported)
#   2. et.cfg sets [Debug] telemetry to false and [Debug] logdirectory to
#      /var/log/et, read section by section as SimpleIni reads it (negative
#      control: the same keys under [Networking] are not found)
#   3. the drop-in's ExecStartPre, run as root over fixture /tmp and /var/log,
#      creates /var/log/et 0700, moves root's etserver-*.log regular files out
#      of /tmp and leaves other names, another user's file, symlinks and
#      directories there, deletes
#      etserver logs older than 14 days and keeps newer ones and other files;
#      a second run changes nothing, and a 0755 /var/log/et goes back to 0700
#   4. a start the way systemd makes it (ExecStartPre, then etserver with the
#      drop-in's environment and et.cfg) leaves etserver's log and stderr
#      files, mode 0600, in a 0700 /var/log/et and none in /tmp (negative
#      control: the same start with the package's et.cfg logs to /tmp)
#
# Telemetry itself is not observable here: the debian-et build has it
# compiled out (no ET_NO_TELEMETRY string in /usr/bin/etserver), so case 2 is
# what checks the telemetry line, and test-version-guards.sh the environment.
#
# Cases 3 and 4 run in an unprivileged user + mount namespace (`unshare -r -m`)
# with fixture directories bound over /tmp and /var/log, so the caller is root
# there and owns the fixtures; case 4 also gets its own network namespace.
# Nothing on the host changes. Cases 1 and 4 need the et package (etserver and
# its unit); without it they are skipped with a note.
#
# Usage: test-server-settings.sh   (KEEP=1 keeps the work directory)
# Exit status: 0 when every case passes, 1 otherwise.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
cookbook=$(cd "$here/.." && pwd)
cfg=$cookbook/files/et.cfg
dropin=$cookbook/files/et.service.d/50-setup.conf
ETSERVER=/usr/bin/etserver

unshare -r -m true 2>/dev/null || { echo "FAIL cannot create a user + mount namespace (unshare -r -m)"; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/et-settings.XXXXXX")
if [ -n "${KEEP:-}" ]; then
  echo "work dir kept: $work"
else
  trap 'rm -rf "$work"' EXIT
fi

fails=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
skip() { printf 'skip %s\n' "$1"; }
check() { # check NAME EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi
}

# The package's unit, or empty when et is not installed.
unit=""
for u in /usr/lib/systemd/system/et.service /lib/systemd/system/et.service; do
  if [ -f "$u" ]; then unit=$u; break; fi
done

# --- 1. systemd accepts the drop-in --------------------------------------------
# verify DIR: systemd-analyze's complaints about DIR/et.service and its drop-ins.
verify() {
  systemd-analyze verify "$1/et.service" 2>&1 | grep -F "$1/" || true
}
if [ -z "$unit" ] || [ ! -x "$ETSERVER" ] || ! command -v systemd-analyze >/dev/null; then
  skip "1: no et.service, etserver or systemd-analyze on this host"
else
  mkdir -p "$work/unit/et.service.d" "$work/unit-bad/et.service.d"
  cp "$unit" "$work/unit/et.service"
  cp "$dropin" "$work/unit/et.service.d/50-setup.conf"
  out=$(verify "$work/unit")
  check "1: systemd-analyze verify reports nothing about et.service or the drop-in" "" "$out"
  cp "$unit" "$work/unit-bad/et.service"
  sed -e 's/^TasksMax=/TasksMaks=/' -e 's/^MemoryMax=4G$/MemoryMax=4GiBB/' "$dropin" \
    > "$work/unit-bad/et.service.d/50-setup.conf"
  out=$(verify "$work/unit-bad")
  if printf '%s\n' "$out" | grep -q "Unknown key 'TasksMaks'" &&
    printf '%s\n' "$out" | grep -q "Invalid memory limit '4GiBB'"; then
    pass "1: negative control: a misspelt key and a bad memory size are reported"
  else
    fail "1: negative control: systemd-analyze did not report the broken copy: $out"
  fi
fi

# --- 2. et.cfg, read as SimpleIni reads it ---------------------------------------
# ini SECTION KEY FILE: the value of KEY in [SECTION]: comments start with ; or
# #, and spaces around the name and the value are dropped.
ini() {
  awk -v s="$1" -v k="$2" '
    /^[ \t]*[;#]/ { next }
    /^[ \t]*\[/ { sec = $0; gsub(/^[ \t]*\[|\][ \t]*$/, "", sec); next }
    sec == s && index($0, "=") {
      name = substr($0, 1, index($0, "=") - 1); val = substr($0, index($0, "=") + 1)
      gsub(/^[ \t]+|[ \t]+$/, "", name); gsub(/^[ \t]+|[ \t]+$/, "", val)
      if (name == k) { print val; exit }
    }' "$3"
}
check "2: [Debug] telemetry" "false" "$(ini Debug telemetry "$cfg")"
check "2: [Debug] logdirectory" "/var/log/et" "$(ini Debug logdirectory "$cfg")"
check "2: [Networking] port stays 2022" "2022" "$(ini Networking port "$cfg")"
printf '[Networking]\ntelemetry = false\nlogdirectory = /var/log/et\n[Debug]\nverbose = 0\n' > "$work/misplaced.cfg"
check "2: negative control: the keys under [Networking] are not [Debug]'s" "|" \
  "$(ini Debug telemetry "$work/misplaced.cfg")|$(ini Debug logdirectory "$work/misplaced.cfg")"

# --- 3. the ExecStartPre -----------------------------------------------------------
pre=$(sed -n 's/^ExecStartPre=-//p' "$dropin")
[ -n "$pre" ] || fail "3: the drop-in has no ExecStartPre=- line"

# in_root TMP VARLOG [NET] -- CMD...: run CMD as root of a user + mount
# namespace in which TMP is /tmp and VARLOG is /var/log (and, with NET, a fresh
# network namespace). FOREIGN=NAME in the environment binds /etc/passwd over
# /tmp/NAME: a file there that root of the namespace does not own (the host's
# root owns it, unmapped), standing in for another user's file.
in_root() {
  local t=$1 l=$2 flags=-rm
  shift 2
  if [ "$1" = NET ]; then flags=-rmn; shift; fi
  shift # --
  # /var/log first: the work directory itself may be under /tmp.
  unshare "$flags" /bin/sh -c 'mount --bind "$2" /var/log && mount --bind "$1" /tmp &&
    { [ -z "${FOREIGN:-}" ] || mount --bind /etc/passwd "/tmp/$FOREIGN"; } &&
    shift 2 && exec "$@"' sh "$t" "$l" "$@"
}
# run_pre TMP VARLOG: the ExecStartPre's command line, split the way systemd
# splits it (plain words and one single-quoted argument, which sh splits the
# same way), run as root.
run_pre() {
  local t=$1 l=$2
  eval "set -- $pre"
  FOREIGN=etserver-foreign.log in_root "$t" "$l" -- "$@" 2>&1
}

T=$work/pre/tmp L=$work/pre/varlog
mkdir -p "$T/etserver-dir.log" "$L"
: > "$T/etserver-foreign.log"
day=$((24 * 60 * 60))
mk() { # mk PATH MODE AGE_SECONDS
  : > "$1"
  chmod "$2" "$1"
  touch -d "@$(($(date +%s) - $3))" "$1"
}
mk "$T/etserver-2026-01-01_00-00-00.000000_1.log" 0600 $((15 * day))
mk "$T/etserver-2026-01-02_00-00-00.000000_2.log" 0644 $((13 * day))
mk "$T/etserver-stderr-2026-01-02_00-00-00.000000_2.log" 0600 60
mk "$T/other.log" 0600 $((20 * day))
mk "$T/link-target" 0600 60
ln -s link-target "$T/etserver-link.log"
out=$(run_pre "$T" "$L")
check "3: the ExecStartPre prints nothing" "" "$out"
check "3: /var/log/et is created 0700" "700" "$(stat -c %a "$L/et" 2>/dev/null)"
check "3: the 13-day log moved out of /tmp, still 0644 (inside a 0700 directory)" "644" \
  "$(stat -c %a "$L/et/etserver-2026-01-02_00-00-00.000000_2.log" 2>/dev/null)"
check "3: the new stderr log moved out of /tmp" "yes" \
  "$([ -f "$L/et/etserver-stderr-2026-01-02_00-00-00.000000_2.log" ] && echo yes || echo no)"
check "3: the 15-day log is gone from both places" "no no" \
  "$([ -e "$T/etserver-2026-01-01_00-00-00.000000_1.log" ] && echo yes || echo no) $([ -e "$L/et/etserver-2026-01-01_00-00-00.000000_1.log" ] && echo yes || echo no)"
check "3: /tmp keeps another user's file, other.log, the symlink and the directory, and only them" \
  "etserver-dir.log etserver-foreign.log etserver-link.log link-target other.log" \
  "$(ls "$T" | tr '\n' ' ' | sed 's/ $//')"
check "3: the symlink still points at its target" "link-target" "$(readlink "$T/etserver-link.log")"
# The foreign file is a bind mount, so a move cannot take it out of /tmp; a
# copy in /var/log/et is what shows that one was attempted.
check "3: nothing of another user's file reaches /var/log/et" "no" \
  "$([ -e "$L/et/etserver-foreign.log" ] && echo yes || echo no)"

mk "$L/et/etserver-2025-12-01_00-00-00.000000_9.log" 0600 $((20 * day))
mk "$L/et/notes.txt" 0600 $((20 * day))
run_pre "$T" "$L" > /dev/null
check "3: second run: /var/log/et loses the 20-day etserver log and keeps notes.txt" \
  "etserver-2026-01-02_00-00-00.000000_2.log etserver-stderr-2026-01-02_00-00-00.000000_2.log notes.txt" \
  "$(ls "$L/et" | tr '\n' ' ' | sed 's/ $//')"
check "3: second run: /tmp is unchanged" \
  "etserver-dir.log etserver-foreign.log etserver-link.log link-target other.log" \
  "$(ls "$T" | tr '\n' ' ' | sed 's/ $//')"
chmod 0755 "$L/et"
run_pre "$T" "$L" > /dev/null
check "3: a 0755 /var/log/et goes back to 0700" "700" "$(stat -c %a "$L/et")"

# --- 4. a start the way systemd makes it -----------------------------------------
# start CFG TMP VARLOG: ExecStartPre, then etserver with the drop-in's
# environment and CFG, for 1.5 s; the fifo and HOME live in the fixture /tmp.
start() {
  local c=$1 t=$2 l=$3
  local envs
  envs=$(sed -n 's/^Environment=//p' "$dropin")
  mkdir -p "$t/home"
  eval "set -- $pre"
  in_root "$t" "$l" NET -- /bin/sh -c '
    c=$1; envs=$2; shift 2
    "$@" || exit 1
    env -i PATH=/usr/bin:/bin HOME=/tmp/home $envs "'"$ETSERVER"'" --cfgfile="$c" \
      --serverfifo=/tmp/etserver.idpasskey.fifo > /dev/null 2>&1 &
    p=$!; sleep 1.5; kill "$p"; wait "$p" 2>/dev/null; exit 0' sh "$c" "$envs" "$@"
}
logs_in() { # logs_in DIR: etserver's log files in DIR, as "mode name" lines
  find "$1" -maxdepth 1 -type f -name 'etserver-*.log' -printf '%m %f\n' 2>/dev/null | sort
}
if [ ! -x "$ETSERVER" ]; then
  skip "4: no $ETSERVER on this host"
else
  T=$work/start/tmp L=$work/start/varlog
  mkdir -p "$T" "$L"
  start "$cfg" "$T" "$L"
  got=$(logs_in "$L/et")
  if [ "$(printf '%s\n' "$got" | grep -c '^600 etserver-[0-9]')" = 1 ] &&
    [ "$(printf '%s\n' "$got" | grep -c '^600 etserver-stderr-')" = 1 ] &&
    [ "$(printf '%s\n' "$got" | wc -l)" = 2 ]; then
    pass "4: etserver's log and stderr files are in /var/log/et, 0600"
  else
    fail "4: expected one log and one stderr file, 0600, in /var/log/et; got: ${got:-none}"
  fi
  check "4: /var/log/et is 0700" "700" "$(stat -c %a "$L/et" 2>/dev/null)"
  check "4: no etserver log in /tmp" "" "$(logs_in "$T")"
  if grep -q 'Listening on 0.0.0.0:2022' "$L"/et/etserver-[0-9]*.log 2>/dev/null; then
    pass "4: etserver started from et.cfg (listening on 2022)"
  else
    fail "4: the log does not show etserver listening on 2022"
  fi

  # Negative control: the package's et.cfg (upstream's [Debug] section).
  T=$work/control/tmp L=$work/control/varlog
  mkdir -p "$T" "$L"
  printf '[Networking]\nport = 2022\n[Debug]\nverbose = 0\nsilent = 0\nlogsize = 20971520\ntelemetry = true\nlogdirectory = /tmp\n' \
    > "$T/package-et.cfg"
  start /tmp/package-et.cfg "$T" "$L"
  check "4: negative control: with the package's et.cfg the logs go to /tmp" "2" "$(logs_in "$T" | wc -l)"
fi

if [ "$fails" -eq 0 ]; then
  echo "PASS all etserver settings cases"
  exit 0
fi
echo "FAIL $fails check(s)"
exit 1
