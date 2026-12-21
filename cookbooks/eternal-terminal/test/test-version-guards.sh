#!/usr/bin/env bash
# Version guards of cookbooks/eternal-terminal (linux.rb, darwin.rb), and that
# linux.rb, not darwin.rb, installs the TCP 2022 port guard on every distro
# (the guard's behaviour is test-port-guard.sh's job). For the guard's setting,
# node[:eternal_terminal][:port_guard][:allowed_sources]: the default stages the
# default sets, a node JSON that sets one site changes the staged file and keeps
# the other sites, and a bad prefix stops the converge before any resource runs.
# For etserver's settings (files/et.cfg and files/et.service.d/50-setup.conf):
# linux.rb stages each setting line and installs the pair only where et.service
# exists, and a copy of either file with one setting line removed, bound over
# the real file, fails the check for that line (test-server-settings.sh checks
# what the files do).
#
# Runs the real mitamae binary in --dry-run against the real recipes, once per
# scenario, and checks which upgrade resources would run. Each run happens in a
# user + mount namespace (`unshare -r -m`) whose /etc/os-release is bind-mounted
# from a fixture, so one Linux host exercises the ubuntu, debian and arch
# branches; HOME is a fixture directory. Package tools are stand-ins on PATH
# that answer from environment variables:
#
#   dpkg-query, apt-cache  FAKE_DEB_INSTALLED (empty = not installed),
#                          FAKE_DEB_CANDIDATE ("(none)" = no candidate)
#   pacman                 FAKE_PAC_OWNER (package owning /usr/bin/etserver,
#                          empty = none), FAKE_PAC_INSTALLED, FAKE_PAC_SYNC
#                          (empty = not in the sync database)
#   vercmp                 dpkg --compare-versions, standing in for pacman's
#                          vercmp: no Arch host or image is used here, so the
#                          Arch rows check the guard logic, not vercmp itself
#   brew                   `brew tap` prints FAKE_BREW_TAPS
#   sudo                   runs the command as the caller (in the namespace the
#                          real sudo cannot run, and nothing here is applied)
#   systemctl              `is-active` succeeds; `cat et.service` succeeds
#                          unless FAKE_NO_ET_UNIT is set (the package's unit)
#   sysctl                 `-n hw.ncpu` (host-profile reads it on darwin)
#
# dpkg --compare-versions itself is the real one, so the apt rows need dpkg on
# the host. darwin.rb is dry-run on Linux with a node JSON that sets
# node[:platform] to darwin and node[:homebrew][:prefix] to a fixture prefix
# holding opt/et -> ../Cellar/et/<version> and the keg's INSTALL_RECEIPT.json;
# sort, readlink and grep are the host's own (GNU here, BSD on a Mac).
#
# Usage: test-version-guards.sh   (MITAMAE=<path> to choose the binary,
#        KEEP=1 to keep the work directory and the per-scenario logs)
# Exit status: 0 when every scenario matches, 1 otherwise.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
MITAMAE=${MITAMAE:-}
if [ -z "$MITAMAE" ]; then
  for m in "$repo/bin/mitamae" "$HOME/ManagedProjects/setup/bin/mitamae"; do
    if [ -x "$m" ]; then MITAMAE=$m; break; fi
  done
fi
[ -x "${MITAMAE:-}" ] || { echo "FAIL no mitamae binary (set MITAMAE)"; exit 1; }
command -v dpkg >/dev/null || { echo "FAIL dpkg is needed for dpkg --compare-versions"; exit 1; }
unshare -r -m true 2>/dev/null || { echo "FAIL cannot create a user + mount namespace (unshare -r -m)"; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/et-guards.XXXXXX")
if [ -n "${KEEP:-}" ]; then
  echo "work dir kept: $work"
else
  trap 'rm -rf "$work"' EXIT
fi
stubs=$work/stubs
mkdir -p "$stubs" "$work/out"

cat > "$stubs/dpkg-query" <<'STUB'
#!/bin/sh
# dpkg-query -W [-f=FORMAT | -f FORMAT] et
fmt='${binary:Package}\t${Version}\n'
while [ $# -gt 0 ]; do
  case $1 in
    -W) shift ;;
    -f) fmt=$2; shift 2 ;;
    -f=*|--showformat=*) fmt=${1#*=}; shift ;;
    *) pkg=$1; shift ;;
  esac
done
if [ -z "${FAKE_DEB_INSTALLED:-}" ]; then
  echo "dpkg-query: no packages found matching ${pkg:-et}" >&2
  exit 1
fi
printf "$(printf '%s' "$fmt" | sed -e "s/\${Status}/install ok installed/g" \
  -e "s/\${Version}/$FAKE_DEB_INSTALLED/g" -e "s/\${binary:Package}/et/g")"
STUB

cat > "$stubs/apt-cache" <<'STUB'
#!/bin/sh
[ "$1" = policy ] || exit 1
echo "et:"
echo "  Installed: ${FAKE_DEB_INSTALLED:-(none)}"
echo "  Candidate: ${FAKE_DEB_CANDIDATE:-(none)}"
STUB

cat > "$stubs/pacman" <<'STUB'
#!/bin/sh
case $1 in
  -Qqo) [ -n "${FAKE_PAC_OWNER:-}" ] || exit 1; echo "$FAKE_PAC_OWNER" ;;
  -Qo) [ -n "${FAKE_PAC_OWNER:-}" ] || exit 1; echo "$2 is owned by $FAKE_PAC_OWNER $FAKE_PAC_INSTALLED" ;;
  -Q) [ -n "${FAKE_PAC_OWNER:-}" ] && [ "$2" = "$FAKE_PAC_OWNER" ] || exit 1
      echo "$FAKE_PAC_OWNER $FAKE_PAC_INSTALLED" ;;
  -Si) [ -n "${FAKE_PAC_SYNC:-}" ] || { echo "error: package '$2' was not found" >&2; exit 1; }
       printf 'Repository      : extra\nName            : %s\nVersion         : %s\n' "$2" "$FAKE_PAC_SYNC" ;;
  *) exit 1 ;;
esac
STUB

cat > "$stubs/vercmp" <<'STUB'
#!/bin/sh
if dpkg --compare-versions "$1" lt "$2"; then echo -1
elif dpkg --compare-versions "$1" gt "$2"; then echo 1
else echo 0; fi
STUB

cat > "$stubs/brew" <<'STUB'
#!/bin/sh
[ "$1" = tap ] && { [ -n "${FAKE_BREW_TAPS:-}" ] && printf '%s\n' $FAKE_BREW_TAPS; exit 0; }
exit 1
STUB

cat > "$stubs/sudo" <<'STUB'
#!/bin/sh
while [ $# -gt 0 ]; do
  case $1 in
    --) shift; break ;;
    -u|-g) shift 2 ;;
    -*) shift ;;
    *) break ;;
  esac
done
exec "$@"
STUB

cat > "$stubs/systemctl" <<'STUB'
#!/bin/sh
[ "$1" = is-active ] && exit 0
[ "$*" = "cat et.service" ] && [ -z "${FAKE_NO_ET_UNIT:-}" ] && exit 0
exit 1
STUB

cat > "$stubs/sysctl" <<'STUB'
#!/bin/sh
[ "$*" = "-n hw.ncpu" ] && { echo 8; exit 0; }
exit 1
STUB
chmod +x "$stubs"/*

for id in debian ubuntu arch; do
  printf 'ID=%s\n' "$id" > "$work/os-release.$id"
done

fails=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }

# converge NAME DISTRO COOKBOOK [VAR=VALUE ...]: dry-run one scenario into
# $work/out/NAME.log and return mitamae's exit status. DISTRO picks the
# fixture os-release; $work/node.NAME.json, if present, is the node JSON.
# BIND=SRC:DST among the VAR=VALUE pairs bind-mounts SRC over DST in the
# namespace (a mutant of a repository file).
converge() {
  local name=$1 distro=$2 cookbook=$3
  shift 3
  local home=$work/home.$name
  mkdir -p "$home"
  local node_json=()
  if [ -f "$work/node.$name.json" ]; then node_json=(-j "$work/node.$name.json"); fi
  env -i PATH="$stubs:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    HOME="$home" USER="$(id -un)" LANG=C.UTF-8 COOKBOOK="$cookbook" "$@" \
    unshare -r -m /bin/sh -c 'mount --bind "$1" /etc/os-release &&
      { [ -z "${BIND:-}" ] || mount --bind "${BIND%%:*}" "${BIND#*:}"; } &&
      cd "$2" && shift 2 && exec "$@"' \
    sh "$work/os-release.$distro" "$repo" "$MITAMAE" local test-cookbook.rb --dry-run "${node_json[@]}" \
    > "$work/out/$name.log" 2>&1
}

# run NAME DISTRO COOKBOOK [VAR=VALUE ...]: a scenario whose converge succeeds.
run() {
  local rc=0
  converge "$@" || rc=$?
  if [ "$rc" -ne 0 ]; then
    fail "$1: mitamae exited $rc (log: $work/out/$1.log)"
    sed 's/^/     /' "$work/out/$1.log" | tail -20
    return 1
  fi
}

# run_fails NAME DISTRO COOKBOOK [VAR=VALUE ...]: a scenario whose converge
# must fail.
run_fails() {
  if converge "$@"; then
    fail "$1: mitamae should fail (log: $work/out/$1.log)"
    return 1
  fi
}

# stages NAME TEXT / does_not_stage NAME TEXT: whether the dry-run diff of a
# staged file (et-port-guard.nft, et.cfg, the et.service drop-in) adds a line
# that contains TEXT.
staged() {
  grep -F -- "+$2" "$work/out/$1.log" | grep -qv -- '+++'
}
stages() {
  if staged "$1" "$2"; then
    pass "$1: the staged file adds: $2"
  else
    fail "$1: the staged file should add: $2 (log: $work/out/$1.log)"
  fi
}
does_not_stage() {
  if staged "$1" "$2"; then
    fail "$1: the staged file should not add: $2 (log: $work/out/$1.log)"
  else
    pass "$1: the staged file does not add: $2"
  fi
}

# would_run NAME RESOURCE / would_not_run NAME RESOURCE: whether the dry-run
# log shows RESOURCE (e.g. 'execute[upgrade et to 7.1.1 or later]') executing.
would_run() {
  if grep -qF "$2 executed will change from 'false' to 'true'" "$work/out/$1.log"; then
    pass "$1: $2 runs"
  else
    fail "$1: $2 should run (log: $work/out/$1.log)"
  fi
}
would_not_run() {
  if grep -qF "$2 executed will change" "$work/out/$1.log"; then
    fail "$1: $2 should not run (log: $work/out/$1.log)"
  else
    pass "$1: $2 does not run"
  fi
}
# notifies NAME RESOURCE TARGET: the line after RESOURCE executing is its own
# notification of TARGET. (darwin.rb has other notifiers of the etserver
# reload, the plist copy and the dependency installs, and on Linux they always
# fire, so the darwin rows check the upgrade's own notification, not whether
# the reload runs at all.)
notifies() {
  if grep -A1 -F "$2 executed will change from 'false' to 'true'" "$work/out/$1.log" |
    grep -qF "Notifying run to execute resource '$3' (immediately)"; then
    pass "$1: $2 notifies $3"
  else
    fail "$1: $2 should notify $3 (log: $work/out/$1.log)"
  fi
}

APT_UP='execute[upgrade et to 7.1.1 or later]'
APT_REFRESH='execute[apt-get update for the et 7.1.1 upgrade]'
APT_WARN='local_ruby_block[warn: et stays below 7.1.1]'
PAC_UP='execute[upgrade eternal-terminal to 7.1.1 or later]'
PAC_WARN='local_ruby_block[warn: eternal-terminal stays below 7.1.1]'
RESTART='execute[restart etserver after the et upgrade]'
MAC_UP='execute[upgrade et to 7.1.1 or later from homebrew/core]'
MAC_UNTAP='execute[untap MisterTea/et]'
GUARD_UNIT='execute[install et-port-guard.service]'
GUARD_RULES='execute[install /etc/et-port-guard.nft]'
TAB=$(printf '\t')
V4_DEFAULT="${TAB}${TAB}elements = { 127.0.0.0/8, 100.64.0.0/10, 192.168.1.0/24 }"
V6_DEFAULT="${TAB}${TAB}elements = { ::1, fd7a:115c:a1e0::/48, fd97:b085:767d::/64 }"

# --- apt (debian-et and the Launchpad PPA) ------------------------------------
L=eternal-terminal::linux
run apt-7.0.0-candidate-7.1.1 debian $L FAKE_DEB_INSTALLED=7.0.0-trixie1 FAKE_DEB_CANDIDATE=7.1.1-trixie1 && {
  would_run apt-7.0.0-candidate-7.1.1 "$APT_UP"
  notifies apt-7.0.0-candidate-7.1.1 "$APT_UP" 'restart etserver after the et upgrade'
  would_run apt-7.0.0-candidate-7.1.1 "$RESTART"
  would_not_run apt-7.0.0-candidate-7.1.1 "$APT_REFRESH"
  would_not_run apt-7.0.0-candidate-7.1.1 "$APT_WARN"
}
run apt-7.1.1 debian $L FAKE_DEB_INSTALLED=7.1.1-trixie1 FAKE_DEB_CANDIDATE=7.1.1-trixie1 && {
  would_run apt-7.1.1 "$GUARD_UNIT"
  would_run apt-7.1.1 "$GUARD_RULES"
  stages apt-7.1.1 "$V4_DEFAULT"
  stages apt-7.1.1 "$V6_DEFAULT"
  stages apt-7.1.1 "#   office             (none)"
  would_not_run apt-7.1.1 "$APT_UP"
  would_not_run apt-7.1.1 "$APT_REFRESH"
  would_not_run apt-7.1.1 "$APT_WARN"
  would_not_run apt-7.1.1 "$RESTART"
}
# A local build with no Debian revision sits exactly at the minimum.
run apt-exactly-7.1.1 debian $L FAKE_DEB_INSTALLED=7.1.1 FAKE_DEB_CANDIDATE=7.1.1-trixie1 && {
  would_not_run apt-exactly-7.1.1 "$APT_UP"
  would_not_run apt-exactly-7.1.1 "$RESTART"
}
run apt-7.2.0 debian $L FAKE_DEB_INSTALLED=7.2.0-trixie1 FAKE_DEB_CANDIDATE=7.2.0-trixie1 && {
  would_not_run apt-7.2.0 "$APT_UP"
  would_not_run apt-7.2.0 "$RESTART"
}
run apt-absent debian $L FAKE_DEB_INSTALLED= FAKE_DEB_CANDIDATE=7.1.1-trixie1 && {
  would_not_run apt-absent "$APT_UP"
  would_not_run apt-absent "$APT_REFRESH"
  would_not_run apt-absent "$APT_WARN"
}
run ppa-noble-7.0.0 ubuntu $L FAKE_DEB_INSTALLED=7.0.0-noble1 FAKE_DEB_CANDIDATE=7.1.1-noble1 && {
  would_run ppa-noble-7.0.0 "$GUARD_UNIT"
  would_run ppa-noble-7.0.0 "$GUARD_RULES"
  would_run ppa-noble-7.0.0 "$APT_UP"
  would_run ppa-noble-7.0.0 "$RESTART"
}
# questing: the PPA has only 7.0.0 for it.
run ppa-questing-7.0.0 ubuntu $L FAKE_DEB_INSTALLED=7.0.0-questing1 FAKE_DEB_CANDIDATE=7.0.0-questing1 && {
  would_run ppa-questing-7.0.0 "$APT_REFRESH"
  would_run ppa-questing-7.0.0 "$APT_WARN"
  would_not_run ppa-questing-7.0.0 "$APT_UP"
  would_not_run ppa-questing-7.0.0 "$RESTART"
}
run ppa-no-candidate ubuntu $L FAKE_DEB_INSTALLED=7.0.0-noble1 'FAKE_DEB_CANDIDATE=(none)' && {
  would_run ppa-no-candidate "$APT_WARN"
  would_not_run ppa-no-candidate "$APT_UP"
}

# --- the port guard's setting ----------------------------------------------------
# One site set in the node JSON: the office prefixes join the sets, and
# home_lan and itm_site keep their defaults (node.reverse_merge! is per site).
printf '%s\n' '{"eternal_terminal": {"port_guard": {"allowed_sources": {"office": ["10.20.0.0/16", "2001:db8:20::/48"]}}}}' \
  > "$work/node.guard-office.json"
run guard-office debian $L FAKE_DEB_INSTALLED=7.1.1-trixie1 FAKE_DEB_CANDIDATE=7.1.1-trixie1 && {
  stages guard-office "${TAB}${TAB}elements = { 127.0.0.0/8, 100.64.0.0/10, 192.168.1.0/24, 10.20.0.0/16 }"
  stages guard-office "${TAB}${TAB}elements = { ::1, fd7a:115c:a1e0::/48, fd97:b085:767d::/64, 2001:db8:20::/48 }"
  stages guard-office "#   home_lan           192.168.1.0/24 fd97:b085:767d::/64"
  stages guard-office "#   itm_site           192.168.1.0/24"
  does_not_stage guard-office "$V4_DEFAULT"
  would_run guard-office "$GUARD_RULES"
}
# A site set to [] is dropped; here both LAN sites, so 192.168.1.0/24 goes.
printf '%s\n' '{"eternal_terminal": {"port_guard": {"allowed_sources": {"home_lan": [], "itm_site": []}}}}' \
  > "$work/node.guard-no-lan.json"
run guard-no-lan debian $L FAKE_DEB_INSTALLED=7.1.1-trixie1 FAKE_DEB_CANDIDATE=7.1.1-trixie1 &&
  stages guard-no-lan "${TAB}${TAB}elements = { 127.0.0.0/8, 100.64.0.0/10 }"
# A bad prefix: the render raises while linux.rb compiles, so mitamae stops
# before running any resource; nothing is staged, installed or loaded.
printf '%s\n' '{"eternal_terminal": {"port_guard": {"allowed_sources": {"office": ["10.20.0.0/16", "10.20.0.0/33"]}}}}' \
  > "$work/node.guard-bad-prefix.json"
run_fails guard-bad-prefix debian $L FAKE_DEB_INSTALLED=7.1.1-trixie1 FAKE_DEB_CANDIDATE=7.1.1-trixie1 && {
  if grep -qF 'et-port-guard: office: "10.20.0.0/33": length must be 8 to 32' "$work/out/guard-bad-prefix.log"; then
    pass "guard-bad-prefix: the error names the site, the prefix and the reason"
  else
    fail "guard-bad-prefix: no error naming the prefix (log: $work/out/guard-bad-prefix.log)"
  fi
  if grep -qE 'will change|diff:' "$work/out/guard-bad-prefix.log"; then
    fail "guard-bad-prefix: a resource ran before the converge stopped (log: $work/out/guard-bad-prefix.log)"
  else
    pass "guard-bad-prefix: no resource runs"
  fi
}

# --- etserver's settings ---------------------------------------------------------
SETTINGS='execute[install etserver settings and restart etserver]'
CFG=cookbooks/eternal-terminal/files/et.cfg
DROPIN=cookbooks/eternal-terminal/files/et.service.d/50-setup.conf
# FILE|LINE: a line the staged copy of FILE must add. The values come from the
# requirement (telemetry off, logs in a root-only /var/log/et pruned after 14
# days, ceilings on the unit), not from the files.
settings=(
  "$CFG|telemetry = false"
  "$CFG|logdirectory = /var/log/et"
  "$DROPIN|Environment=ET_NO_TELEMETRY=1"
  "$DROPIN|TasksMax=64"
  "$DROPIN|MemoryMax=1G"
  "$DROPIN|LimitNOFILE=1024"
  "$DROPIN|ExecStartPre=-/bin/sh -c 'install -d -m 0700 -o root -g root /var/log/et && find /tmp -maxdepth 1 -type f -user root -name \"etserver-*.log\" -exec mv -t /var/log/et {} + && find /var/log/et -maxdepth 1 -type f -name \"etserver-*.log\" -mmin +20160 -delete'"
)
run et-settings debian $L FAKE_DEB_INSTALLED=7.1.1-trixie1 FAKE_DEB_CANDIDATE=7.1.1-trixie1 && {
  would_run et-settings "$SETTINGS"
  for s in "${settings[@]}"; do stages et-settings "${s#*|}"; done
}
# No et.service (et is not installed): neither file is placed, nothing restarts.
run et-settings-no-unit debian $L FAKE_NO_ET_UNIT=1 FAKE_DEB_INSTALLED= FAKE_DEB_CANDIDATE=7.1.1-trixie1 &&
  would_not_run et-settings-no-unit "$SETTINGS"
# Mutants: FILE without LINE, bound over the real FILE, must fail LINE's check.
i=0
for s in "${settings[@]}"; do
  i=$((i + 1))
  file=${s%%|*} line=${s#*|} name=et-settings-mutant-$i
  grep -vxF -- "$line" "$repo/$file" > "$work/mutant.$i"
  if cmp -s "$work/mutant.$i" "$repo/$file"; then
    fail "$name: $file has no line: $line"
    continue
  fi
  run "$name" debian $L BIND="$work/mutant.$i:$repo/$file" \
    FAKE_DEB_INSTALLED=7.1.1-trixie1 FAKE_DEB_CANDIDATE=7.1.1-trixie1 || continue
  if staged "$name" "$line"; then
    fail "$name: the check still passes with this line removed from $file: $line"
  else
    pass "$name: removing this line from $file fails its check: $line"
  fi
done

# --- pacman --------------------------------------------------------------------
run pac-7.0.0-sync-7.1.1 arch $L FAKE_PAC_OWNER=eternal-terminal FAKE_PAC_INSTALLED=7.0.0-1 FAKE_PAC_SYNC=7.1.1-1 && {
  would_run pac-7.0.0-sync-7.1.1 "$PAC_UP"
  notifies pac-7.0.0-sync-7.1.1 "$PAC_UP" 'restart etserver after the et upgrade'
  would_run pac-7.0.0-sync-7.1.1 "$RESTART"
  would_not_run pac-7.0.0-sync-7.1.1 "$PAC_WARN"
}
run pac-aur-7.0.0 arch $L FAKE_PAC_OWNER=eternalterminal FAKE_PAC_INSTALLED=7.0.0-1 FAKE_PAC_SYNC= && {
  would_run pac-aur-7.0.0 "$PAC_WARN"
  would_not_run pac-aur-7.0.0 "$PAC_UP"
  would_not_run pac-aur-7.0.0 "$RESTART"
}
run pac-7.1.1 arch $L FAKE_PAC_OWNER=eternalterminal FAKE_PAC_INSTALLED=7.1.1-1 FAKE_PAC_SYNC= && {
  would_run pac-7.1.1 "$GUARD_UNIT"
  would_run pac-7.1.1 "$GUARD_RULES"
  would_not_run pac-7.1.1 "$PAC_UP"
  would_not_run pac-7.1.1 "$PAC_WARN"
  would_not_run pac-7.1.1 "$RESTART"
}
run pac-exactly-7.1.1 arch $L FAKE_PAC_OWNER=eternal-terminal FAKE_PAC_INSTALLED=7.1.1 FAKE_PAC_SYNC=7.1.1-1 && {
  would_not_run pac-exactly-7.1.1 "$PAC_UP"
  would_not_run pac-exactly-7.1.1 "$RESTART"
}
run pac-absent arch $L FAKE_PAC_OWNER= FAKE_PAC_SYNC=7.1.1-1 && {
  would_not_run pac-absent "$PAC_UP"
  would_not_run pac-absent "$PAC_WARN"
}

# --- Homebrew ------------------------------------------------------------------
# mac NAME TAP VERSION: a fixture prefix whose et keg VERSION came from TAP
# (TAP empty = et not installed).
mac() {
  local name=$1 tap=$2 version=$3 prefix=$work/brew.$1
  mkdir -p "$prefix/opt" "$prefix/Cellar/et"
  if [ -n "$tap" ]; then
    mkdir -p "$prefix/Cellar/et/$version"
    printf '{\n  "installed_on_request": true,\n  "source": {\n    "tap": "%s",\n    "spec": "stable"\n  }\n}\n' \
      "$tap" > "$prefix/Cellar/et/$version/INSTALL_RECEIPT.json"
    ln -s "../Cellar/et/$version" "$prefix/opt/et"
  fi
  printf '{"platform": "darwin", "homebrew": {"prefix": "%s", "machine": "arm64"}}\n' "$prefix" > "$work/node.$name.json"
}
D=eternal-terminal::darwin
mac mac-tap-6.2.11 mistertea/et 6.2.11_2
run mac-tap-6.2.11 debian $D FAKE_BREW_TAPS=mistertea/et && {
  would_run mac-tap-6.2.11 "$MAC_UP"
  notifies mac-tap-6.2.11 "$MAC_UP" 'reload etserver daemon'
  would_not_run mac-tap-6.2.11 "$MAC_UNTAP"
}
mac mac-tap-7.0.0 mistertea/et 7.0.0_2
run mac-tap-7.0.0 debian $D FAKE_BREW_TAPS=mistertea/et && would_run mac-tap-7.0.0 "$MAC_UP"
mac mac-core-7.1.1 homebrew/core 7.1.1_1
run mac-core-7.1.1 debian $D FAKE_BREW_TAPS=mistertea/et && {
  would_not_run mac-core-7.1.1 "$MAC_UP"
  would_run mac-core-7.1.1 "$MAC_UNTAP"
}
mac mac-core-7.1.1-untapped homebrew/core 7.1.1_1
run mac-core-7.1.1-untapped debian $D FAKE_BREW_TAPS= && {
  would_not_run mac-core-7.1.1-untapped "$GUARD_UNIT"
  would_not_run mac-core-7.1.1-untapped "$GUARD_RULES"
  would_not_run mac-core-7.1.1-untapped "$MAC_UP"
  would_not_run mac-core-7.1.1-untapped "$MAC_UNTAP"
}
mac mac-core-7.0.5 homebrew/core 7.0.5
run mac-core-7.0.5 debian $D FAKE_BREW_TAPS= && would_run mac-core-7.0.5 "$MAC_UP"
mac mac-core-7.10.0 homebrew/core 7.10.0
run mac-core-7.10.0 debian $D FAKE_BREW_TAPS= && would_not_run mac-core-7.10.0 "$MAC_UP"
# A tap keg at the minimum is left alone, and so is the tap.
mac mac-tap-7.1.1 mistertea/et 7.1.1
run mac-tap-7.1.1 debian $D FAKE_BREW_TAPS=mistertea/et && {
  would_not_run mac-tap-7.1.1 "$MAC_UP"
  would_not_run mac-tap-7.1.1 "$MAC_UNTAP"
}
mac mac-absent "" ""
run mac-absent debian $D FAKE_BREW_TAPS= && {
  would_not_run mac-absent "$MAC_UP"
  would_not_run mac-absent "$MAC_UNTAP"
}

if [ "$fails" -eq 0 ]; then
  echo "PASS all eternal-terminal version guard scenarios"
  exit 0
fi
echo "FAIL $fails check(s)"
exit 1
