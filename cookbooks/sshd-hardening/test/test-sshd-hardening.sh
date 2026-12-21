#!/usr/bin/env bash
# What cookbooks/sshd-hardening does to sshd, with this host's OpenSSH:
#   1. lib/dropin.rb renders the drop-in for a login user and refuses root, an
#      empty name and a name useradd would refuse
#   2. sshd accepts the drop-in on its own (sshd -t), and with a main
#      configuration shaped like Debian's (Include at the top) `sshd -T`
#      reports every value the renderer expects; without the drop-in it does
#      not (negative control), and an earlier drop-in that sets
#      PasswordAuthentication yes wins over it (why install-dropin.sh checks)
#   3. files/install-dropin.sh, as root of a user namespace over fixture paths,
#      with stand-ins for systemctl and journalctl:
#      - where ssh.socket is active it restarts ssh.service and does not
#        reload (the stand-in's reload does to sshd what a reload does to a
#        socket-activated sshd on Debian 13: it exits with "Cannot bind any
#        address"); where ssh.socket is not active it reloads (negative
#        control); it reloads sshd.service where ssh.service does not exist,
#        and a stopped sshd stays stopped
#      - it refuses a drop-in sshd rejects, an earlier broken drop-in and an
#        earlier one that overrides it, each time leaving the old drop-in byte
#        for byte (or none, if there was none) and leaving sshd alone
#      - when the reload kills sshd (pro-dev's failure on 2026-12-22), the
#        restart fails, sshd is not running after the restart, or the reload
#        fails, it puts the old drop-in back (or removes the new one), restarts
#        sshd on it where sshd is down or was restarted, and fails
#      - --check, the cookbook's guard, finds nothing to do only after a run
#        that got sshd to take the drop-in: not after a failed run, not after
#        a run cut off with the drop-in already in place, and not once the
#        staged file changes
#   4. an sshd running this configuration (unprivileged, on loopback) lets the
#      login user in with a key and offers no method but publickey; without
#      the drop-in it also offers password (negative control); an sshd that
#      binds its own port survives SIGHUP (a reload) and then uses the drop-in
#   5. the same sshd started the way systemd starts it from ssh.socket: SIGHUP
#      ends it with "Cannot bind any address" (pro-dev's reload), an open
#      session outlives it, and a new sshd on the same socket (a restart)
#      offers only publickey while the session stays open
#
# Needs: ruby, /usr/sbin/sshd, ssh, ssh-keygen and unprivileged user
# namespaces (case 3). Nothing on the host changes.
#
# Usage: test-sshd-hardening.sh   (KEEP=1 keeps the work directory;
#   INSTALLER=FILE runs case 3 against FILE instead of files/install-dropin.sh)
# Exit status: 0 when every case passes, 1 otherwise.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
cookbook=$(cd "$here/.." && pwd)
lib=$cookbook/lib/dropin.rb
installer=${INSTALLER:-$cookbook/files/install-dropin.sh}
SSHD=/usr/sbin/sshd

for tool in ruby ssh ssh-keygen; do
  command -v "$tool" > /dev/null || { echo "FAIL $tool is needed"; exit 1; }
done
[ -x "$SSHD" ] || { echo "FAIL $SSHD is needed"; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/sshd-hardening.XXXXXX")
if [ -n "${KEEP:-}" ]; then
  echo "work dir kept: $work"
else
  # Case 5's session and socket holder too, should the script stop early.
  trap 'kill ${sshd_pid:-} ${sockunit_PID:-} 2>/dev/null
    ssh -S "$work/d5/ctl" -O exit x > /dev/null 2>&1; rm -rf "$work"' EXIT
fi

fails=0
pass() { printf 'ok   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1"; fails=$((fails + 1)); }
check() { # check NAME EXPECTED ACTUAL
  if [ "$2" = "$3" ]; then pass "$1"; else fail "$1: expected '$2', got '$3'"; fi
}

# render WHAT USER: the renderer's dropin text or expected lines, under CRuby.
render() {
  ruby -e 'eval(File.read(ARGV[0])); r = SshdHardening.send(ARGV[1], ARGV[2]); puts(r.is_a?(Array) ? r : r)' \
    "$lib" "$1" "$2"
}
me=$(id -un)
ssh-keygen -q -t ed25519 -N '' -f "$work/hostkey" -C test-host
ssh-keygen -q -t ed25519 -N '' -f "$work/userkey" -C test-user

# --- 1. the renderer ---------------------------------------------------------------
render dropin shin1ohno > "$work/dropin-shin1ohno.conf"
check "1: the drop-in's settings" \
  "PasswordAuthentication no|KbdInteractiveAuthentication no|AuthenticationMethods publickey|PermitRootLogin prohibit-password|AllowUsers root shin1ohno|MaxStartups 10:30:60|LoginGraceTime 20" \
  "$(grep -v '^#' "$work/dropin-shin1ohno.conf" | paste -sd '|')"
for bad in root "" "Bad user" "x;y"; do
  if render dropin "$bad" > /dev/null 2>&1; then
    fail "1: the renderer accepts the login user '$bad'"
  else
    pass "1: the renderer refuses the login user '$bad'"
  fi
done

# --- 2. sshd's view of it ----------------------------------------------------------
# A main configuration shaped like Debian 13's /etc/ssh/sshd_config: the
# Include first, then its own settings. $1 is the drop-in directory.
main_config() {
  cat <<EOF
Include $1/*.conf
KbdInteractiveAuthentication no
UsePAM yes
X11Forwarding yes
PrintMotd no
AcceptEnv LANG LC_* COLORTERM NO_COLOR
Subsystem	sftp	/usr/lib/openssh/sftp-server
EOF
}
effective() { # effective MAIN: sshd -T's lines for MAIN
  "$SSHD" -T -f "$1" -h "$work/hostkey" 2>&1
}
missing() { # missing MAIN USER: the expected lines sshd -T does not report
  local eff
  eff=$(effective "$1")
  render expected "$2" | while IFS= read -r line; do
    printf '%s\n' "$eff" | grep -qxF -- "$line" || printf '%s;' "$line"
  done
}

if out=$("$SSHD" -t -f "$work/dropin-shin1ohno.conf" -h "$work/hostkey" 2>&1); then
  pass "2: sshd -t accepts the drop-in on its own"
else
  fail "2: sshd -t refuses the drop-in on its own: $out"
fi
mkdir -p "$work/d2/with" "$work/d2/without" "$work/d2/earlier"
main_config "$work/d2/with" > "$work/d2/main-with"
main_config "$work/d2/without" > "$work/d2/main-without"
main_config "$work/d2/earlier" > "$work/d2/main-earlier"
cp "$work/dropin-shin1ohno.conf" "$work/d2/with/10-setup-hardening.conf"
cp "$work/dropin-shin1ohno.conf" "$work/d2/earlier/10-setup-hardening.conf"
printf 'PasswordAuthentication yes\n' > "$work/d2/earlier/05-other.conf"
check "2: sshd -T reports every expected value" "" "$(missing "$work/d2/main-with" shin1ohno)"
case $(missing "$work/d2/main-without" shin1ohno) in
  *"passwordauthentication no;"*"maxstartups 10:30:60;"*) pass "2: negative control: without the drop-in they are missing" ;;
  *) fail "2: negative control: without the drop-in sshd -T still reports the drop-in's values" ;;
esac
check "2: an earlier drop-in setting PasswordAuthentication yes wins" "passwordauthentication no;" \
  "$(missing "$work/d2/main-earlier" shin1ohno)"
# The same with this host's own sshd_config, when it is readable.
if [ -r /etc/ssh/sshd_config ] && grep -q '^Include /etc/ssh/sshd_config.d/\*\.conf' /etc/ssh/sshd_config; then
  mkdir -p "$work/d2/host"
  sed "s|^Include /etc/ssh/sshd_config.d/\*\.conf|Include $work/d2/host/*.conf|" /etc/ssh/sshd_config > "$work/d2/main-host"
  cp "$work/dropin-shin1ohno.conf" "$work/d2/host/10-setup-hardening.conf"
  check "2: with this host's sshd_config too" "" "$(missing "$work/d2/main-host" shin1ohno)"
fi

# --- 3. install-dropin.sh ------------------------------------------------------------
# As root, sshd -t insists that /run/sshd is root's and not group- or
# world-writable; the host's belongs to the real root, whom the namespace
# does not map. A 0755 directory of ours, bound over it, is root's in there.
unshare -r -m true 2>/dev/null || { echo "FAIL cannot create a user + mount namespace (unshare -r -m)"; exit 1; }
stubs=$work/stubs
privsep=$work/privsep
mkdir -p "$stubs" "$privsep"
chmod 0755 "$privsep"
# systemctl stand-in: logs each call to $SYSTEMCTL_LOG and keeps ssh.service's
# state (active, or failed once its sshd is gone) in $SYSTEMCTL_STATE; what
# sshd would log goes to $SYSTEMCTL_JOURNAL, which the journalctl stand-in
# prints.
#   NO_SSH_UNIT=1         `cat ssh.service` fails (a host that has sshd.service)
#   SOCKET=active         ssh.socket is active, and a reload does to sshd what
#                         it does to Debian 13's socket-activated sshd (case 5):
#                         sshd exits 255 with "Cannot bind any address" and the
#                         reload fails
#   SOCKET=hidden         the same sshd, but `is-active ssh.socket` says no
#   FAIL_RELOAD=1         a reload fails and sshd keeps running
#   FAIL_RESTART="N..."   restart number N fails and leaves sshd failed
#   DIES_AFTER_RESTART=N  restart number N succeeds, then sshd exits
cat > "$stubs/systemctl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$SYSTEMCTL_LOG"
case $1 in
  cat) [ "$2" = ssh.service ] && [ -n "${NO_SSH_UNIT:-}" ] && exit 1 ;;
  is-active)
    [ "$2" = --quiet ] && shift
    if [ "$2" = ssh.socket ]; then [ "${SOCKET:-}" = active ]; else [ "$(cat "$SYSTEMCTL_STATE")" = active ]; fi
    exit ;;
  try-reload-or-restart)
    [ "$(cat "$SYSTEMCTL_STATE")" = active ] || exit 0
    if [ -n "${SOCKET:-}" ]; then
      echo failed > "$SYSTEMCTL_STATE"
      printf '%s\n' 'Received SIGHUP; restarting.' 'fatal: Cannot bind any address.' \
        "$2: Main process exited, code=exited, status=255/EXCEPTION" >> "$SYSTEMCTL_JOURNAL"
      echo "Job for $2 failed because the control process exited with error code." >&2
      exit 1
    fi
    [ -z "${FAIL_RELOAD:-}" ] || { echo "Job for $2 failed." >&2; exit 1; } ;;
  restart)
    n=$(grep -c '^restart ' "$SYSTEMCTL_LOG")
    case " ${FAIL_RESTART:-} " in
      *" $n "*)
        echo failed > "$SYSTEMCTL_STATE"
        echo "Job for $2 failed because the control process exited with error code." >&2
        exit 1 ;;
    esac
    case " ${DIES_AFTER_RESTART:-} " in
      *" $n "*) echo failed > "$SYSTEMCTL_STATE"; exit 0 ;;
    esac
    echo active > "$SYSTEMCTL_STATE" ;;
esac
exit 0
STUB
printf '#!/bin/sh\ncat "$SYSTEMCTL_JOURNAL"\n' > "$stubs/journalctl"
chmod +x "$stubs/systemctl" "$stubs/journalctl"
mapfile -t expected_lines < <(render expected shin1ohno)

# install_case NAME [VAR=VALUE ...]: run the installer for scenario NAME, whose
# fixture is $work/d3/NAME (main config main, drop-in directory d, the staged
# file staged, the stand-ins' state and journal); record its exit status,
# stdout, stderr and systemctl calls.
install_case() {
  local name=$1 dir=$work/d3/$1
  shift
  : > "$dir/systemctl.log"
  env PATH="$stubs:$PATH" SYSTEMCTL_LOG="$dir/systemctl.log" SYSTEMCTL_STATE="$dir/state" \
    SYSTEMCTL_JOURNAL="$dir/journal" SSHD="$SSHD" SSHD_CONFIG="$dir/main" SSHD_HOSTKEY="$work/hostkey" "$@" \
    unshare -r -m sh -c 'mount --bind "$1" /run/sshd && shift && exec sh "$@"' sh "$privsep" \
    "$installer" "$dir/staged" "$dir/d/10-setup-hardening.conf" "${expected_lines[@]}" \
    > "$dir/stdout" 2> "$dir/stderr"
  echo $? > "$dir/status"
}
# fixture NAME [OLD]: a fresh $work/d3/NAME with the rendered drop-in staged,
# OLD (if given) as the drop-in in place, and a running sshd.
fixture() {
  local dir=$work/d3/$1
  mkdir -p "$dir/d"
  main_config "$dir/d" > "$dir/main"
  cp "$work/dropin-shin1ohno.conf" "$dir/staged"
  [ $# -lt 2 ] || printf '%s\n' "$2" > "$dir/d/10-setup-hardening.conf"
  echo active > "$dir/state"
  : > "$dir/journal"
}
status() { cat "$work/d3/$1/status"; }
dropin() { cat "$work/d3/$1/d/10-setup-hardening.conf" 2> /dev/null || echo "(none)"; }
placed() { cmp -s "$work/d3/$1/staged" "$work/d3/$1/d/10-setup-hardening.conf" && echo same || echo differs; }
calls() { grep -c "^$2 " "$work/d3/$1/systemctl.log"; } # calls NAME VERB: how often systemctl VERB ran
sshd_state() { echo "$(calls "$1" restart) restart(s), sshd $(cat "$work/d3/$1/state")"; }
# applies NAME: the restart and reload calls, one per line.
applies() { grep -E '^(restart|try-reload-or-restart|reload) ' "$work/d3/$1/systemctl.log"; }
# guard NAME: what the cookbook's guard, install-dropin.sh --check, returns
# (0: nothing to do; the converge skips the installer).
guard() { sh "$installer" --check "$work/d3/$1/staged" "$work/d3/$1/d/10-setup-hardening.conf"; echo $?; }
said() { # said NAME TEXT: the installer's stderr contains TEXT
  grep -qF -- "$2" "$work/d3/$1/stderr" && echo yes || { echo "no; stderr: $(cat "$work/d3/$1/stderr")"; }
}
old_dropin='# an older drop-in
PasswordAuthentication no'

# Socket activation, as on pro-dev: a restart and no reload.
fixture socket "$old_dropin"
install_case socket SOCKET=active
check "3: socket-activated: exit status" 0 "$(status socket)"
check "3: socket-activated: the drop-in is the staged file" same "$(placed socket)"
check "3: socket-activated: mode 0644" "644" "$(stat -c %a "$work/d3/socket/d/10-setup-hardening.conf" 2>/dev/null)"
check "3: socket-activated: ssh.service restarted once, never reloaded" "restart ssh.service" "$(applies socket)"
check "3: socket-activated: sshd runs" "1 restart(s), sshd active" "$(sshd_state socket)"
check "3: socket-activated: the guard finds nothing left to do" 0 "$(guard socket)"
printf '# a new line\n' >> "$work/d3/socket/staged"
check "3: socket-activated: once the staged file changes, the guard runs the installer" 1 "$(guard socket)"

# Without ssh.socket: a reload (the negative control for the restart).
fixture fresh
install_case fresh
check "3: fresh, no ssh.socket: exit status" 0 "$(status fresh)"
check "3: fresh, no ssh.socket: the drop-in is the staged file" same "$(placed fresh)"
check "3: fresh, no ssh.socket: mode 0644" "644" "$(stat -c %a "$work/d3/fresh/d/10-setup-hardening.conf" 2>/dev/null)"
check "3: fresh, no ssh.socket: sshd reloaded once through ssh.service, not restarted" \
  "try-reload-or-restart ssh.service" "$(applies fresh)"
check "3: fresh, no ssh.socket: nothing left beside the drop-in" "10-setup-hardening.conf" "$(ls -A "$work/d3/fresh/d" | paste -sd ' ')"
check "3: fresh, no ssh.socket: the guard finds nothing left to do" 0 "$(guard fresh)"

# pro-dev on 2026-12-22: ssh.socket active and a reload. The stand-in hides
# the socket from the installer, so that it reloads, as the installer did
# before it looked for ssh.socket.
fixture reload-kills "$old_dropin"
install_case reload-kills SOCKET=hidden
check "3: the reload kills sshd (pro-dev): exit status" 1 "$(status reload-kills)"
check "3: the reload kills sshd (pro-dev): stderr shows the journal's line" yes \
  "$(said reload-kills 'fatal: Cannot bind any address.')"
check "3: the reload kills sshd (pro-dev): the old drop-in is back, byte for byte" "$old_dropin" "$(dropin reload-kills)"
check "3: the reload kills sshd (pro-dev): sshd restarted on it" "1 restart(s), sshd active" "$(sshd_state reload-kills)"
check "3: the reload kills sshd (pro-dev): the guard lets the next converge try again" 1 "$(guard reload-kills)"

fixture restart-fails "$old_dropin"
install_case restart-fails SOCKET=active FAIL_RESTART=1
check "3: the restart fails: exit status" 1 "$(status restart-fails)"
check "3: the restart fails: the old drop-in is back, byte for byte" "$old_dropin" "$(dropin restart-fails)"
check "3: the restart fails: sshd restarted again, on the old drop-in" "2 restart(s), sshd active" "$(sshd_state restart-fails)"
check "3: the restart fails: stderr says so" yes "$(said restart-fails 'restarting ssh.service failed')"
check "3: the restart fails: the guard lets the next converge try again" 1 "$(guard restart-fails)"

fixture restart-fails-new
install_case restart-fails-new SOCKET=active FAIL_RESTART=1
check "3: the restart fails, no old drop-in: exit status" 1 "$(status restart-fails-new)"
check "3: the restart fails, no old drop-in: none is left" "(none)" "$(dropin restart-fails-new)"
check "3: the restart fails, no old drop-in: sshd restarted again" "2 restart(s), sshd active" "$(sshd_state restart-fails-new)"

fixture restart-dies "$old_dropin"
install_case restart-dies SOCKET=active DIES_AFTER_RESTART=1
check "3: sshd is gone after the restart: exit status" 1 "$(status restart-dies)"
check "3: sshd is gone after the restart: stderr says so" yes \
  "$(said restart-dies 'ssh.service is not running after the restart')"
check "3: sshd is gone after the restart: the old drop-in is back, byte for byte" "$old_dropin" "$(dropin restart-dies)"
check "3: sshd is gone after the restart: sshd restarted again" "2 restart(s), sshd active" "$(sshd_state restart-dies)"

fixture restart-fails-twice "$old_dropin"
install_case restart-fails-twice SOCKET=active FAIL_RESTART="1 2"
check "3: the restart on the old drop-in fails too: exit status" 1 "$(status restart-fails-twice)"
check "3: the restart on the old drop-in fails too: the old drop-in is back" "$old_dropin" "$(dropin restart-fails-twice)"
check "3: the restart on the old drop-in fails too: stderr says so" yes \
  "$(said restart-fails-twice 'restarting ssh.service on it failed as well')"
check "3: the restart on the old drop-in fails too: stderr names the socket" yes \
  "$(said restart-fails-twice 'ssh.socket still holds port 22')"

fixture reload-fails "$old_dropin"
install_case reload-fails FAIL_RELOAD=1
check "3: the reload fails: exit status" 1 "$(status reload-fails)"
check "3: the reload fails: it was tried once" 1 "$(calls reload-fails try-reload-or-restart)"
check "3: the reload fails: the old drop-in is back, byte for byte" "$old_dropin" "$(dropin reload-fails)"
check "3: the reload fails: sshd kept running and was not restarted" "0 restart(s), sshd active" "$(sshd_state reload-fails)"
check "3: the reload fails: stderr says so" yes "$(said reload-fails 'reloading ssh.service failed')"
check "3: the reload fails: the guard lets the next converge try again" 1 "$(guard reload-fails)"

fixture reload-fails-new
install_case reload-fails-new FAIL_RELOAD=1
check "3: the reload fails, no old drop-in: exit status" 1 "$(status reload-fails-new)"
check "3: the reload fails, no old drop-in: none is left" "" "$(ls -A "$work/d3/reload-fails-new/d")"

# A run cut off after it put the drop-in in place: the file matches, but sshd
# never took it.
fixture interrupted
cp "$work/d3/interrupted/staged" "$work/d3/interrupted/d/10-setup-hardening.conf"
check "3: a run cut off with the drop-in in place: the guard runs the installer again" 1 "$(guard interrupted)"
install_case interrupted SOCKET=active
check "3: a run cut off with the drop-in in place: the next run restarts sshd" "restart ssh.service" "$(applies interrupted)"
check "3: a run cut off with the drop-in in place: then the guard finds nothing to do" 0 "$(guard interrupted)"

# The refusals leave sshd alone, also where ssh.socket is active.
fixture rejected "$old_dropin"
printf 'PasswordAuthentication no\nMaxStartupz 3\n' > "$work/d3/rejected/staged"
install_case rejected SOCKET=active
check "3: rejected by sshd -t: exit status" 1 "$(status rejected)"
check "3: rejected by sshd -t: the old drop-in is untouched" "$old_dropin" "$(dropin rejected)"
check "3: rejected by sshd -t: sshd left alone" "" "$(applies rejected)"
grep -q 'on its own' "$work/d3/rejected/stderr" && grep -q 'MaxStartupz' "$work/d3/rejected/stderr" &&
  pass "3: rejected by sshd -t: refused before the drop-in was touched, stderr names the bad line" ||
  fail "3: rejected by sshd -t: stderr does not name the bad line: $(cat "$work/d3/rejected/stderr")"

fixture broken-earlier "$old_dropin"
printf 'Bogus yes\n' > "$work/d3/broken-earlier/d/05-other.conf"
install_case broken-earlier SOCKET=active
check "3: an earlier broken drop-in: exit status" 1 "$(status broken-earlier)"
check "3: an earlier broken drop-in: the old drop-in is back, byte for byte" "$old_dropin" "$(dropin broken-earlier)"
check "3: an earlier broken drop-in: sshd left alone" "" "$(applies broken-earlier)"
grep -q "refuses $work/d3/broken-earlier/main with" "$work/d3/broken-earlier/stderr" &&
  grep -q 'Bogus' "$work/d3/broken-earlier/stderr" &&
  pass "3: an earlier broken drop-in: stderr names the whole configuration and the bad line" ||
  fail "3: an earlier broken drop-in: unexpected stderr: $(cat "$work/d3/broken-earlier/stderr")"

fixture overridden "$old_dropin"
printf 'PasswordAuthentication yes\n' > "$work/d3/overridden/d/05-other.conf"
install_case overridden SOCKET=active
check "3: overridden by an earlier drop-in: exit status" 1 "$(status overridden)"
check "3: overridden by an earlier drop-in: the old drop-in is back, byte for byte" "$old_dropin" "$(dropin overridden)"
check "3: overridden by an earlier drop-in: sshd left alone" "" "$(applies overridden)"
check "3: overridden by an earlier drop-in: stderr names the value sshd does not use" yes \
  "$(said overridden 'missing: passwordauthentication no')"

fixture overridden-new
printf 'PasswordAuthentication yes\n' > "$work/d3/overridden-new/d/05-other.conf"
install_case overridden-new SOCKET=active
check "3: overridden, no old drop-in: exit status" 1 "$(status overridden-new)"
check "3: overridden, no old drop-in: none is left" "05-other.conf" "$(ls -A "$work/d3/overridden-new/d" | paste -sd ' ')"
check "3: overridden, no old drop-in: stderr names the value sshd does not use" yes \
  "$(said overridden-new 'missing: passwordauthentication no')"
check "3: overridden, no old drop-in: sshd left alone" "" "$(applies overridden-new)"

fixture sshd-unit
install_case sshd-unit NO_SSH_UNIT=1
check "3: no ssh.service: exit status" 0 "$(status sshd-unit)"
check "3: no ssh.service: reloads sshd.service" "try-reload-or-restart sshd.service" "$(applies sshd-unit)"

fixture stopped
echo inactive > "$work/d3/stopped/state"
install_case stopped
check "3: a stopped sshd, no ssh.socket: exit status" 0 "$(status stopped)"
check "3: a stopped sshd, no ssh.socket: it stays stopped" "0 restart(s), sshd inactive" "$(sshd_state stopped)"
grep -q 'is stopped and reads it when it starts' "$work/d3/stopped/stdout" &&
  pass "3: a stopped sshd, no ssh.socket: stdout says when the drop-in takes effect" ||
  fail "3: a stopped sshd, no ssh.socket: unexpected stdout: $(cat "$work/d3/stopped/stdout")"

# --- 4. a real sshd ------------------------------------------------------------------
# An unprivileged sshd can only let its own user in, so the drop-in is rendered
# for this user. Test settings sit between the Include and the Debian lines:
# sshd keeps the first value, and an unprivileged sshd needs UsePAM no.
port=$((32022 + $$ % 1000))
cp "$work/userkey.pub" "$work/authorized_keys"
serve_config() { # serve_config DIR: the main configuration, drop-ins in DIR/d
  echo "Include $1/d/*.conf"
  printf 'Port %s\nListenAddress 127.0.0.1\nHostKey %s\nPidFile %s\n' "$port" "$work/hostkey" "$1/sshd.pid"
  printf 'AuthorizedKeysFile %s\nStrictModes no\nUsePAM no\n' "$work/authorized_keys"
  main_config "$1/d" | sed 1d
}
# listening LOG N: wait until sshd has logged "Server listening" N times.
listening() {
  local i
  for i in $(seq 50); do
    [ "$(grep -c 'Server listening' "$1")" -ge "$2" ] && return 0
    sleep 0.1
  done
  return 1
}
# serve NAME DROPIN_OR_EMPTY: start sshd for scenario NAME; sets sshd_pid.
serve() {
  local dir=$work/d4/$1
  mkdir -p "$dir/d"
  [ -z "$2" ] || cp "$2" "$dir/d/10-setup-hardening.conf"
  serve_config "$dir" > "$dir/main"
  "$SSHD" -D -e -f "$dir/main" 2> "$dir/sshd.log" &
  sshd_pid=$!
  local i
  for i in $(seq 50); do
    (exec 3<> "/dev/tcp/127.0.0.1/$port") 2> /dev/null && return 0
    sleep 0.1
  done
  fail "4: $1: sshd did not listen on $port: $(cat "$dir/sshd.log")"
  return 1
}
stop() { kill "$sshd_pid" 2> /dev/null; wait "$sshd_pid" 2> /dev/null; sshd_pid=; }
client() { # client SSH_OPTIONS... -- COMMAND...: ssh to the test sshd as this user
  local opts=()
  while [ "$1" != -- ]; do opts+=("$1"); shift; done
  shift
  ssh -F /dev/null -p "$port" -o BatchMode=yes -o ConnectTimeout=5 -o IdentitiesOnly=yes \
    -o UserKnownHostsFile="$work/known_hosts" -o StrictHostKeyChecking=accept-new "${opts[@]}" \
    "$me@127.0.0.1" "$@"
}
methods() { # methods: the methods sshd offers before any is tried
  # ssh ends its debug lines with CR LF.
  client -v -o PreferredAuthentications=none -o PubkeyAuthentication=no -- true 2>&1 | tr -d '\r' |
    sed -n 's/.*Authentications that can continue: //p' | head -n 1
}

render dropin "$me" > "$work/dropin-me.conf"
if serve hardened "$work/dropin-me.conf"; then
  check "4: hardened: a key logs the user in" "in" "$(client -i "$work/userkey" -- echo in 2> /dev/null)"
  check "4: hardened: the only method offered is publickey" "publickey" "$(methods)"
  stop
fi
if serve default ""; then
  check "4: negative control: without the drop-in password is offered too" "publickey,password" "$(methods)"
  # A reload where sshd binds its own port: on SIGHUP it executes itself
  # again, binds the port again and reads the drop-in.
  cp "$work/dropin-me.conf" "$work/d4/default/d/10-setup-hardening.conf"
  kill -HUP "$sshd_pid"
  if listening "$work/d4/default/sshd.log" 2; then
    check "4: SIGHUP, no socket activation: sshd keeps running" yes "$(kill -0 "$sshd_pid" 2> /dev/null && echo yes)"
    check "4: SIGHUP, no socket activation: then it offers only publickey" "publickey" "$(methods)"
  else
    fail "4: SIGHUP, no socket activation: sshd did not listen again: $(cat "$work/d4/default/sshd.log")"
  fi
  stop
fi

# --- 5. a real sshd under socket activation ----------------------------------------
# systemd's part, played by a small Ruby process on the same port: it holds a
# listening socket, as ssh.socket holds port 22, and on "start" runs sshd with
# that socket as fd 3 and LISTEN_FDS and LISTEN_PID set, as systemd starts
# ssh.service; Debian's sshd then serves that socket instead of binding one.
# "wait" prints how that sshd ended. ssh.service's reload is a SIGHUP to sshd;
# its restart, with KillMode=process, is a SIGTERM to that sshd alone and a new
# start on the same socket.
unit_rb='
require "socket"
server = TCPServer.new("127.0.0.1", Integer(ARGV.shift))
log = ARGV.shift
$stdout.sync = true
pid = nil
while (line = $stdin.gets)
  case line.chomp
  when "start"
    pid = fork do
      ENV["LISTEN_FDS"] = "1"
      ENV["LISTEN_PID"] = Process.pid.to_s
      exec(*ARGV, 3 => server, :in => File::NULL, :out => File::NULL, :err => [log, "a"])
    end
    puts pid
  when "wait"
    _, st = Process.wait2(pid)
    puts(st.exitstatus || "signal #{st.termsig}")
  end
end'
if ! grep -q LISTEN_FDS "$SSHD"; then
  echo "skip 5: $SSHD does not take a listening socket from systemd"
else
  dir=$work/d5
  mkdir -p "$dir/d"
  serve_config "$dir" > "$dir/main"
  : > "$dir/sshd.log"
  coproc sockunit { exec ruby -e "$unit_rb" "$port" "$dir/sshd.log" "$SSHD" -D -e -f "$dir/main"; }
  # unit start|wait: tell the socket holder; its answer lands in $reply.
  unit() {
    reply=
    [ -n "${sockunit[1]:-}" ] || return 1
    echo "$1" >&"${sockunit[1]}" && read -r -t 10 reply <&"${sockunit[0]}"
  }
  alive() { client -S "$dir/ctl" -o PreferredAuthentications=none -- echo alive 2> /dev/null; }

  unit start
  sshd_pid=$reply
  if listening "$dir/sshd.log" 1; then
    check "5: socket-activated: without the drop-in password is offered too" "publickey,password" "$(methods)"
    client -i "$work/userkey" -o ControlMaster=yes -o ControlPath="$dir/ctl" -o ControlPersist=no -N -f -- \
      < /dev/null > /dev/null 2> "$dir/master.log"
    check "5: socket-activated: a session is open" alive "$(alive)"
    cp "$work/dropin-me.conf" "$dir/d/10-setup-hardening.conf"
    kill -HUP "$sshd_pid"
    unit wait
    check "5: reload (SIGHUP): sshd exits 255" 255 "$reply"
    check "5: reload (SIGHUP): restarting, sshd cannot bind any address" "Cannot bind any address." \
      "$(tr -d '\r' < "$dir/sshd.log" | sed -n '/Received SIGHUP; restarting\./{n;p;}')"
    check "5: reload (SIGHUP): the open session outlives that sshd" alive "$(alive)"
    unit start
    sshd_pid=$reply
    listening "$dir/sshd.log" 2
    check "5: a new sshd on the socket offers only publickey" "publickey" "$(methods)"
    kill -TERM "$sshd_pid"
    unit wait
    check "5: restart, stopping: the listening sshd exits 0" 0 "$reply"
    unit start
    sshd_pid=$reply
    listening "$dir/sshd.log" 3
    check "5: restart, starting: sshd offers only publickey" "publickey" "$(methods)"
    check "5: restart: the session opened before the reload is still open" alive "$(alive)"
    client -S "$dir/ctl" -O exit -- > /dev/null 2>&1
    check "5: negative control: the closed session does not answer" "" "$(alive)"
  else
    fail "5: socket-activated: sshd did not start on the socket: $(cat "$dir/sshd.log")"
  fi
  kill "$sshd_pid" 2> /dev/null
  [ -z "$sshd_pid" ] || unit wait
  sshd_pid=
  kill ${sockunit_PID:-} 2> /dev/null
fi

if [ "$fails" -eq 0 ]; then
  echo "PASS all sshd-hardening cases"
  exit 0
fi
echo "FAIL $fails check(s)"
exit 1
