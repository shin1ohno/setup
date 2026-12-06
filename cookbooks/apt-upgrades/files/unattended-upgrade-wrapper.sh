#!/bin/sh
# Installed as /usr/local/lib/apt-upgrades/bin/unattended-upgrade by
# setup cookbooks/apt-upgrades. The apt-daily*.service drop-ins put this
# directory first on the unit PATH, so apt.systemd.daily (which calls
# `unattended-upgrade` by name and sets no PATH of its own) runs this instead
# of /usr/bin/unattended-upgrade. Interactive shells do not see it.
#
# apt.systemd.daily discards unattended-upgrade's exit code (the unit always
# ends with Result=success), so this records it: start, the PID and its start
# time (field 22 of /proc/<pid>/stat, so a PID reused after a reboot does not
# read as the same run), the arguments, then end and exit, in
#   /var/lib/apt-upgrades/install.last   (the install run, apt-daily-upgrade)
#   /var/lib/apt-upgrades/download.last  (--download-only, apt-daily)
# and nothing for --help, which apt.systemd.daily calls to probe for
# --download-only. It exits with unattended-upgrade's own code, so
# apt.systemd.daily behaves exactly as without it. A failed record write
# never stops the run. start_local/end_local are the same moments in the
# log's own format (local time, milliseconds), so the metric writer can cut
# exactly this run's lines out of unattended-upgrades.log even when another
# run logged in the same second.
real=${APT_UPGRADES_REAL:-/usr/bin/unattended-upgrade}
state=${APT_UPGRADES_STATE_DIR:-/var/lib/apt-upgrades}

kind=install
for a in "$@"; do
  case "$a" in
    --help|-h) exec "$real" "$@" ;;
    --download-only) kind=download ;;
  esac
done

rec="$state/$kind.last"
mkdir -p "$state" 2>/dev/null
pid_start=$(sed 's/.*) //' "/proc/$$/stat" 2>/dev/null | cut -d' ' -f20)
{
  printf 'start=%s\n' "$(date +%s)"
  printf 'start_local=%s\n' "$(date '+%Y-%m-%d %H:%M:%S,%3N')"
  printf 'pid=%s\n' "$$"
  printf 'pid_start=%s\n' "$pid_start"
  printf 'args=%s\n' "$*"
} > "$rec.tmp" 2>/dev/null && mv -f "$rec.tmp" "$rec" 2>/dev/null

"$real" "$@"
rc=$?

{
  cat "$rec"
  printf 'end_local=%s\n' "$(date '+%Y-%m-%d %H:%M:%S,%3N')"
  printf 'end=%s\n' "$(date +%s)"
  printf 'exit=%s\n' "$rc"
} > "$rec.tmp" 2>/dev/null && mv -f "$rec.tmp" "$rec" 2>/dev/null
exit "$rc"
