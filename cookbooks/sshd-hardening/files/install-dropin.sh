#!/bin/sh
# install-dropin.sh STAGED DEST EXPECTED...
#
# Puts STAGED, an sshd_config drop-in, in place as DEST and reloads sshd, but
# only once sshd accepts the result:
#   1. STAGED on its own parses (sshd -t -f STAGED); otherwise DEST is not
#      touched.
#   2. With DEST in place, the whole configuration parses (sshd -t) and its
#      effective values (sshd -T) include every EXPECTED line. The second check
#      catches a file read earlier that sets the same keyword: sshd keeps the
#      first value it reads. If either fails, DEST goes back to what it was (or
#      away, if there was none) and sshd is not reloaded.
#   3. sshd reloads (try-reload-or-restart, which leaves a stopped sshd
#      stopped). A reload keeps every open session; ssh.service's own
#      ExecReload runs sshd -t first as well. If the reload fails, DEST goes
#      back as in step 2: the running sshd still has the old settings, and a
#      DEST that matched the staged file would make the converge's guard skip
#      every later attempt, leaving password login on.
# DEST is replaced by rename, so an sshd starting meanwhile reads the old file
# or the new one, never a partial one. Exits non-zero, with the reason on
# stderr, whenever the reload has not succeeded.
#
# Runs as root. SSHD (default /usr/sbin/sshd), SSHD_CONFIG (default
# /etc/ssh/sshd_config) and SSHD_HOSTKEY (a host key for every sshd call; the
# test's, since only root can read the real ones) choose what is checked.
set -eu

[ $# -ge 3 ] || { echo "usage: install-dropin.sh STAGED DEST EXPECTED..." >&2; exit 2; }
staged=$1
dest=$2
shift 2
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

# place FILE: FILE as DEST, root-owned 0644, by rename.
place() {
  install -d -m 0755 -o root -g root "$(dirname "$dest")"
  install -m 0644 -o root -g root "$1" "$dest.new.$$"
  mv -f "$dest.new.$$" "$dest"
}

restore() {
  if [ "$had_prev" = yes ]; then
    place "$work/prev"
  else
    rm -f "$dest"
  fi
}

place "$staged"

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
  printf 'install-dropin: %s\ninstall-dropin: %s put back as it was; sshd not reloaded.\n' "$problem" "$dest" >&2
  exit 1
fi

unit=ssh.service
systemctl cat "$unit" > /dev/null 2>&1 || unit=sshd.service
if ! out=$(systemctl try-reload-or-restart "$unit" 2>&1); then
  restore
  printf 'install-dropin: reloading %s failed:\n%s\ninstall-dropin: %s put back as it was; the next converge tries again.\n' \
    "$unit" "$out" "$dest" >&2
  exit 1
fi
echo "install-dropin: $dest in place; $unit reloaded."
