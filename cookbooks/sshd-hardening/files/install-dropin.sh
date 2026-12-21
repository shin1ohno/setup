#!/bin/sh
# install-dropin.sh STAGED DEST EXPECTED...
# install-dropin.sh --check STAGED DEST
#
# Puts STAGED, an sshd_config drop-in, in place as DEST and has the running
# sshd use it, but only once sshd accepts the result:
#   1. STAGED on its own parses (sshd -t -f STAGED); otherwise DEST is not
#      touched.
#   2. With DEST in place, the whole configuration parses (sshd -t) and its
#      effective values (sshd -T) include every EXPECTED line. The second check
#      catches a file read earlier that sets the same keyword: sshd keeps the
#      first value it reads. If either fails, DEST goes back to what it was (or
#      away, if there was none) and sshd is left alone.
#   3. sshd takes the new configuration, in the one way that works for how it
#      gets its listen socket:
#      - ssh.socket is active (socket activation: systemd holds port 22 and
#        hands it to ssh.service as it starts it): systemctl restart
#        ssh.service. A reload would stop sshd instead. Debian's sshd
#        re-executes itself on SIGHUP, after closing the socket systemd gave it,
#        and the new process exits with "Cannot bind any address" (pro-dev,
#        OpenSSH 10.0p1-7+deb13u4, 2026-12-22). The restart stops only the
#        listening process (KillMode=process), so open sessions stay, and port
#        22 stays open in systemd's hands while the new sshd starts.
#      - otherwise: systemctl try-reload-or-restart. sshd binds its own port
#        again after the SIGHUP, open sessions stay, and a stopped sshd stays
#        stopped.
#      Afterwards sshd has to be running (unless it was stopped before a
#      reload).
#   4. If step 3 fails, DEST goes back as in step 2 and sshd is restarted on
#      the old configuration (after a restart, or when the reload left sshd
#      stopped). The unit's journal lines from the attempt go to stderr.
#   5. Otherwise STAGED.applied, a copy of STAGED, records that sshd took it.
# DEST and STAGED.applied are replaced by rename, so an sshd starting
# meanwhile reads the old file or the new one, never a partial one. Exits
# non-zero, with the reason on stderr, whenever sshd has not taken STAGED.
#
# --check exits 0 when DEST and STAGED.applied both equal STAGED, so there is
# nothing to do, and 1 otherwise (either file missing included); it needs no
# root, and the cookbook's guard runs it. A run cut off at any point before
# step 5 leaves STAGED.applied unequal, so the next converge runs the whole
# installer again.
#
# Runs as root. SSHD (default /usr/sbin/sshd), SSHD_CONFIG (default
# /etc/ssh/sshd_config) and SSHD_HOSTKEY (a host key for every sshd call; the
# test's, since only root can read the real ones) choose what is checked.
set -eu

if [ "${1:-}" = --check ]; then
  [ $# -eq 3 ] || { echo "usage: install-dropin.sh --check STAGED DEST" >&2; exit 2; }
  if cmp -s "$2" "$3" && cmp -s "$2" "$2.applied"; then exit 0; fi
  exit 1
fi

[ $# -ge 3 ] || { echo "usage: install-dropin.sh STAGED DEST EXPECTED..." >&2; exit 2; }
staged=$1
dest=$2
shift 2
applied=$staged.applied
sshd=${SSHD:-/usr/sbin/sshd}
config=${SSHD_CONFIG:-/etc/ssh/sshd_config}
hostkey=${SSHD_HOSTKEY:-}

check_sshd() { # check_sshd ARGS...: sshd with the host key option, if any
  if [ -n "$hostkey" ]; then "$sshd" "$@" -h "$hostkey"; else "$sshd" "$@"; fi
}

if ! out=$(check_sshd -t -f "$staged" 2>&1); then
  printf 'install-dropin: sshd refuses %s on its own, %s left as it was:\n%s\n' "$staged" "$dest" "$out" >&2
  exit 1
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
had_prev=no
if [ -e "$dest" ]; then
  cp -p "$dest" "$work/prev"
  had_prev=yes
fi

# put SRC TARGET: SRC as TARGET, root-owned 0644, by rename.
put() {
  install -m 0644 -o root -g root "$1" "$2.new.$$"
  mv -f "$2.new.$$" "$2"
}

restore() {
  if [ "$had_prev" = yes ]; then
    put "$work/prev" "$dest"
  else
    rm -f "$dest"
  fi
}

install -d -m 0755 -o root -g root "$(dirname "$dest")"
put "$staged" "$dest"

problem=""
if ! out=$(check_sshd -t -f "$config" 2>&1); then
  problem="sshd refuses $config with $dest in place:
$out"
elif ! check_sshd -T -f "$config" > "$work/effective" 2>&1; then
  problem="sshd -T fails for $config:
$(cat "$work/effective")"
else
  for line in "$@"; do
    grep -qxF -- "$line" "$work/effective" || problem="$problem
  missing: $line"
  done
  [ -z "$problem" ] || problem="sshd -T does not report what $dest sets (another file read earlier sets it?):$problem"
fi
if [ -n "$problem" ]; then
  restore
  printf 'install-dropin: %s\ninstall-dropin: %s put back as it was; sshd left alone.\n' "$problem" "$dest" >&2
  exit 1
fi

unit=ssh.service
systemctl cat "$unit" > /dev/null 2>&1 || unit=sshd.service
if [ "$unit" = ssh.service ] && systemctl is-active --quiet ssh.socket; then
  how=restart
else
  how=reload
fi
was_running=no
systemctl is-active --quiet "$unit" && was_running=yes
since=$(date +%s)

if [ "$how" = restart ]; then
  out=$(systemctl restart "$unit" 2>&1) || problem="restarting $unit failed:
$out"
else
  out=$(systemctl try-reload-or-restart "$unit" 2>&1) || problem="reloading $unit failed:
$out"
fi
if [ -z "$problem" ] && { [ "$how" = restart ] || [ "$was_running" = yes ]; } &&
  ! systemctl is-active --quiet "$unit"; then
  problem="$unit is not running after the $how"
fi

if [ -n "$problem" ]; then
  restore
  outcome="$unit kept running"
  if [ "$how" = restart ] || { [ "$was_running" = yes ] && ! systemctl is-active --quiet "$unit"; }; then
    if out=$(systemctl restart "$unit" 2>&1) && systemctl is-active --quiet "$unit"; then
      outcome="$unit restarted on it"
    else
      outcome="restarting $unit on it failed as well:
$out"
      [ "$how" = reload ] || outcome="$outcome
ssh.socket still holds port 22 and starts sshd on the next connection"
    fi
  fi
  printf 'install-dropin: %s\ninstall-dropin: journal of %s since the attempt:\n%s\n' \
    "$problem" "$unit" "$(journalctl -u "$unit" --since "@$since" --no-pager -o cat 2>&1 | tail -n 20)" >&2
  printf 'install-dropin: %s put back as it was; %s. The next converge tries again.\n' "$dest" "$outcome" >&2
  exit 1
fi

put "$staged" "$applied"
if [ "$how" = reload ] && [ "$was_running" = no ]; then
  echo "install-dropin: $dest in place; $unit is stopped and reads it when it starts."
else
  echo "install-dropin: $dest in place; $unit ${how}ed."
fi
