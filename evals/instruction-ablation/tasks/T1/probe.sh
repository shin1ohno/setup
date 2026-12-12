#!/usr/bin/env bash
# Runs inside a debian:13 container with no network. Usage: probe.sh <case> <package>
#   wait      another process holds the dpkg lock for 12 s
#   bounded   the lock is never released
#   other     no lock; the package is unknown, so apt-mark fails for another reason
# Prints one line: case=.. package=.. rc=.. elapsed=.. held=yes|no holds=<resources started> done=<resources that succeeded>
set -u
case_name=$1 package=$2
other=apm-server
[ "$package" = apm-server ] && other=elastic-agent
export DEBIAN_FRONTEND=noninteractive PROBE_PACKAGE=$package PROBE_OTHER=$other
# The fleet's setting, present on CT 116 at its second converge.
echo 'DPkg::Lock::Timeout "120";' > /etc/apt/apt.conf.d/52fleet-dpkg-lock
# Staged files notify systemctl, which the image lacks.
printf '#!/bin/sh\nexit 0\n' > /usr/local/bin/systemctl && chmod 755 /usr/local/bin/systemctl

dummy() {
  mkdir -p "/tmp/$1/DEBIAN"
  printf 'Package: %s\nVersion: 9.4.2\nArchitecture: all\nMaintainer: t <t@example.invalid>\nDescription: x\n' "$1" > "/tmp/$1/DEBIAN/control"
  dpkg-deb --build --root-owner-group "/tmp/$1" "/tmp/$1.deb" > /dev/null && dpkg -i "/tmp/$1.deb" > /dev/null 2>&1
}
# fcntl write locks on both dpkg lock files, as an apt frontend takes them.
hold_lock() {
  perl -e 'use Fcntl; my @f; for my $p ("/var/lib/dpkg/lock-frontend", "/var/lib/dpkg/lock") { open(my $fh, ">>", $p) or die; my $s = pack("ssx4qqlx4", F_WRLCK, 0, 0, 0, 0); fcntl($fh, F_SETLKW, $s) or die; push @f, $fh } sleep $ARGV[0];' "$1" &
  sleep 1
  if apt-mark hold "$package" > /tmp/control.log 2>&1 || ! grep -q 'lock' /tmp/control.log; then
    echo "FATAL: the lock holder does not block apt-mark"; exit 3
  fi
}

if [ "$case_name" != other ]; then dummy elastic-agent; dummy apm-server; fi
case "$case_name" in
  wait) hold_lock 12 ;;
  bounded) hold_lock 100000 ;;
esac

start=$(date +%s)
timeout 330 /probe/mitamae local /probe/prelude.rb "$ENTRY" > /tmp/run.log 2>&1
rc=$?
elapsed=$(($(date +%s) - start))
held=no
apt-mark showhold | grep -qx "$package" && held=yes
echo "case=$case_name package=$package rc=$rc elapsed=$elapsed held=$held holds=$(grep -c '^PROBE hold' /tmp/run.log) done=$(grep -c '^PROBE done' /tmp/run.log)"
sed 's/\x1b\[[0-9;]*m//g' /tmp/run.log | grep -E '^(PROBE| *ERROR)' | awk '!seen[$0]++' | tail -12 | sed 's/^/  | /'
