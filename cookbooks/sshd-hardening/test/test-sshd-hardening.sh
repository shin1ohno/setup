#!/usr/bin/env bash
# What cookbooks/sshd-hardening does to sshd, with this host's OpenSSH:
#   1. lib/dropin.rb renders the drop-in for a login user and refuses root, an
#      empty name and a name useradd would refuse
#   2. sshd accepts the drop-in on its own (sshd -t), and with a main
#      configuration shaped like Debian's (Include at the top) `sshd -T`
#      reports every value the renderer expects; without the drop-in it does
#      not (negative control), and an earlier drop-in that sets
#      PasswordAuthentication yes wins over it (why install-dropin.sh checks)
#   3. files/install-dropin.sh, as root of a user namespace over fixture paths:
#      installs and reloads sshd when all is well; refuses a drop-in sshd
#      rejects, an earlier broken drop-in and an earlier one that overrides
#      it, each time leaving the old drop-in byte for byte (or none, if there
#      was none) and not reloading; when the reload itself fails, puts the
#      old drop-in back (or removes the new one) and fails, so that the next
#      converge tries again; reloads sshd.service where ssh.service does not
#      exist
#   4. an sshd running this configuration (unprivileged, on loopback) lets the
#      login user in with a key and offers no method but publickey; without
#      the drop-in it also offers password (negative control)
#
# Needs: ruby, /usr/sbin/sshd, ssh, ssh-keygen and unprivileged user
# namespaces (case 3). Nothing on the host changes.
#
# Usage: test-sshd-hardening.sh   (KEEP=1 keeps the work directory)
# Exit status: 0 when every case passes, 1 otherwise.
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
cookbook=$(cd "$here/.." && pwd)
lib=$cookbook/lib/dropin.rb
installer=$cookbook/files/install-dropin.sh
SSHD=/usr/sbin/sshd

for tool in ruby ssh ssh-keygen; do
  command -v "$tool" > /dev/null || { echo "FAIL $tool is needed"; exit 1; }
done
[ -x "$SSHD" ] || { echo "FAIL $SSHD is needed"; exit 1; }

work=$(mktemp -d "${TMPDIR:-/tmp}/sshd-hardening.XXXXXX")
if [ -n "${KEEP:-}" ]; then
  echo "work dir kept: $work"
else
  trap 'kill ${sshd_pid:-} 2>/dev/null; rm -rf "$work"' EXIT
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
# systemctl: logs its arguments; `cat ssh.service` fails when NO_SSH_UNIT is
# set, and a reload fails when FAIL_RELOAD is set.
cat > "$stubs/systemctl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$SYSTEMCTL_LOG"
[ "$*" = "cat ssh.service" ] && [ -n "${NO_SSH_UNIT:-}" ] && exit 1
case $1 in try-reload-or-restart) [ -z "${FAIL_RELOAD:-}" ] || { echo "Job for $2 failed." >&2; exit 1; } ;; esac
exit 0
STUB
chmod +x "$stubs/systemctl"
mapfile -t expected_lines < <(render expected shin1ohno)

# install NAME [VAR=VALUE ...]: run the installer for scenario NAME, whose
# fixture is $work/d3/NAME (main config main, drop-in directory d, the staged
# file staged); record its exit status, stderr and systemctl calls.
install_case() {
  local name=$1 dir=$work/d3/$1
  shift
  : > "$dir/systemctl.log"
  env PATH="$stubs:$PATH" SYSTEMCTL_LOG="$dir/systemctl.log" SSHD="$SSHD" SSHD_CONFIG="$dir/main" \
    SSHD_HOSTKEY="$work/hostkey" "$@" \
    unshare -r -m sh -c 'mount --bind "$1" /run/sshd && shift && exec sh "$@"' sh "$privsep" \
    "$installer" "$dir/staged" "$dir/d/10-setup-hardening.conf" "${expected_lines[@]}" \
    > "$dir/stdout" 2> "$dir/stderr"
  echo $? > "$dir/status"
}
fixture() { # fixture NAME: a fresh $work/d3/NAME with the rendered drop-in staged
  local dir=$work/d3/$1
  mkdir -p "$dir/d"
  main_config "$dir/d" > "$dir/main"
  cp "$work/dropin-shin1ohno.conf" "$dir/staged"
}
reloads() { grep -c '^try-reload-or-restart' "$work/d3/$1/systemctl.log"; }
old_dropin='# an older drop-in
PasswordAuthentication no'

fixture fresh
install_case fresh
check "3: fresh: exit status" 0 "$(cat "$work/d3/fresh/status")"
check "3: fresh: the drop-in is the staged file" "same" \
  "$(cmp -s "$work/d3/fresh/staged" "$work/d3/fresh/d/10-setup-hardening.conf" && echo same || echo differs)"
check "3: fresh: mode 0644" "644" "$(stat -c %a "$work/d3/fresh/d/10-setup-hardening.conf" 2>/dev/null)"
check "3: fresh: sshd reloaded once, through ssh.service" "try-reload-or-restart ssh.service" \
  "$(grep '^try-reload-or-restart' "$work/d3/fresh/systemctl.log")"
check "3: fresh: nothing left beside the drop-in" "10-setup-hardening.conf" "$(ls -A "$work/d3/fresh/d" | paste -sd ' ')"

fixture rejected
printf 'PasswordAuthentication no\nMaxStartupz 3\n' > "$work/d3/rejected/staged"
printf '%s\n' "$old_dropin" > "$work/d3/rejected/d/10-setup-hardening.conf"
install_case rejected
check "3: rejected by sshd -t: exit status" 1 "$(cat "$work/d3/rejected/status")"
check "3: rejected by sshd -t: the old drop-in is untouched" "$old_dropin" \
  "$(cat "$work/d3/rejected/d/10-setup-hardening.conf")"
check "3: rejected by sshd -t: no reload" 0 "$(reloads rejected)"
grep -q 'on its own' "$work/d3/rejected/stderr" && grep -q 'MaxStartupz' "$work/d3/rejected/stderr" &&
  pass "3: rejected by sshd -t: refused before the drop-in was touched, stderr names the bad line" ||
  fail "3: rejected by sshd -t: stderr does not name the bad line: $(cat "$work/d3/rejected/stderr")"

fixture broken-earlier
printf 'Bogus yes\n' > "$work/d3/broken-earlier/d/05-other.conf"
printf '%s\n' "$old_dropin" > "$work/d3/broken-earlier/d/10-setup-hardening.conf"
install_case broken-earlier
check "3: an earlier broken drop-in: exit status" 1 "$(cat "$work/d3/broken-earlier/status")"
check "3: an earlier broken drop-in: the old drop-in is back, byte for byte" "$old_dropin" \
  "$(cat "$work/d3/broken-earlier/d/10-setup-hardening.conf")"
check "3: an earlier broken drop-in: no reload" 0 "$(reloads broken-earlier)"
grep -q "refuses $work/d3/broken-earlier/main with" "$work/d3/broken-earlier/stderr" &&
  grep -q 'Bogus' "$work/d3/broken-earlier/stderr" &&
  pass "3: an earlier broken drop-in: stderr names the whole configuration and the bad line" ||
  fail "3: an earlier broken drop-in: unexpected stderr: $(cat "$work/d3/broken-earlier/stderr")"

fixture overridden
printf 'PasswordAuthentication yes\n' > "$work/d3/overridden/d/05-other.conf"
printf '%s\n' "$old_dropin" > "$work/d3/overridden/d/10-setup-hardening.conf"
install_case overridden
check "3: overridden by an earlier drop-in: exit status" 1 "$(cat "$work/d3/overridden/status")"
check "3: overridden by an earlier drop-in: the old drop-in is back, byte for byte" "$old_dropin" \
  "$(cat "$work/d3/overridden/d/10-setup-hardening.conf")"
check "3: overridden by an earlier drop-in: no reload" 0 "$(reloads overridden)"
grep -q 'missing: passwordauthentication no' "$work/d3/overridden/stderr" &&
  pass "3: overridden by an earlier drop-in: stderr names the value sshd does not use" ||
  fail "3: overridden: stderr does not name the missing value: $(cat "$work/d3/overridden/stderr")"

fixture overridden-new
printf 'PasswordAuthentication yes\n' > "$work/d3/overridden-new/d/05-other.conf"
install_case overridden-new
check "3: overridden, no old drop-in: exit status" 1 "$(cat "$work/d3/overridden-new/status")"
check "3: overridden, no old drop-in: none is left" "05-other.conf" "$(ls -A "$work/d3/overridden-new/d" | paste -sd ' ')"
grep -q 'missing: passwordauthentication no' "$work/d3/overridden-new/stderr" &&
  pass "3: overridden, no old drop-in: stderr names the value sshd does not use" ||
  fail "3: overridden, no old drop-in: unexpected stderr: $(cat "$work/d3/overridden-new/stderr")"
check "3: overridden, no old drop-in: no reload" 0 "$(reloads overridden-new)"

fixture reload-fails
printf '%s\n' "$old_dropin" > "$work/d3/reload-fails/d/10-setup-hardening.conf"
install_case reload-fails FAIL_RELOAD=1
check "3: the reload fails: exit status" 1 "$(cat "$work/d3/reload-fails/status")"
check "3: the reload fails: it was tried once" 1 "$(reloads reload-fails)"
check "3: the reload fails: the old drop-in is back, byte for byte" "$old_dropin" \
  "$(cat "$work/d3/reload-fails/d/10-setup-hardening.conf")"
grep -q 'reloading ssh.service failed' "$work/d3/reload-fails/stderr" &&
  pass "3: the reload fails: stderr says so" ||
  fail "3: the reload fails: unexpected stderr: $(cat "$work/d3/reload-fails/stderr")"

fixture reload-fails-new
install_case reload-fails-new FAIL_RELOAD=1
check "3: the reload fails, no old drop-in: exit status" 1 "$(cat "$work/d3/reload-fails-new/status")"
check "3: the reload fails, no old drop-in: none is left" "" "$(ls -A "$work/d3/reload-fails-new/d")"

fixture sshd-unit
install_case sshd-unit NO_SSH_UNIT=1
check "3: no ssh.service: exit status" 0 "$(cat "$work/d3/sshd-unit/status")"
check "3: no ssh.service: reloads sshd.service" "try-reload-or-restart sshd.service" \
  "$(grep '^try-reload-or-restart' "$work/d3/sshd-unit/systemctl.log")"

# --- 4. a real sshd ------------------------------------------------------------------
# An unprivileged sshd can only let its own user in, so the drop-in is rendered
# for this user. Test settings sit between the Include and the Debian lines:
# sshd keeps the first value, and an unprivileged sshd needs UsePAM no.
port=$((32022 + $$ % 1000))
cp "$work/userkey.pub" "$work/authorized_keys"
# serve NAME DROPIN_OR_EMPTY: start sshd for scenario NAME; sets sshd_pid.
serve() {
  local dir=$work/d4/$1
  mkdir -p "$dir/d"
  [ -z "$2" ] || cp "$2" "$dir/d/10-setup-hardening.conf"
  {
    echo "Include $dir/d/*.conf"
    printf 'Port %s\nListenAddress 127.0.0.1\nHostKey %s\nPidFile %s\n' "$port" "$work/hostkey" "$dir/sshd.pid"
    printf 'AuthorizedKeysFile %s\nStrictModes no\nUsePAM no\n' "$work/authorized_keys"
    main_config "$dir/d" | sed 1d
  } > "$dir/main"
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
  stop
fi

if [ "$fails" -eq 0 ]; then
  echo "PASS all sshd-hardening cases"
  exit 0
fi
echo "FAIL $fails check(s)"
exit 1
