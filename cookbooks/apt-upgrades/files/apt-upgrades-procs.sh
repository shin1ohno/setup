# shellcheck shell=bash
# Installed as /usr/local/lib/apt-upgrades/procs.sh and sourced by both
# apt-upgrades-gate and apt-upgrades-metrics, so the two read one matcher.
#
# apt_upgrades_live_pids <kind>...   kind: unattended-upgrade | dpkg | apt-get
#   prints the PIDs of live processes of those kinds in PID 1's PID namespace.
#
# Why each part of the match:
#   - unattended-upgrade is matched on the full command line, anchored on the
#     interpreter and the script path. Its comm is "unattended-upgr", which the
#     permanent /usr/share/unattended-upgrades/unattended-upgrade-shutdown
#     helper of unattended-upgrades.service shares, so `pgrep -x` would see a
#     run forever; a path-less pattern also hits the helper and the wrapper.
#   - --ns 1 --nslist pid: on the PVE host a plain pgrep also sees every CT's
#     processes (19 cron vs 1 measured), so another CT's dpkg would count; on
#     CT 104 the same holds for processes inside its docker containers.
#   - pgrep --ns reads /proc/<pid>/ns/pid, which needs ptrace access. The
#     unattended-upgrade python process is not dumpable, so where root lacks
#     CAP_SYS_PTRACE (a default docker container) pgrep --ns silently drops it
#     (test T14). A process the namespace filter drops is therefore checked
#     again: when its ns link cannot be read, it counts as ours if its NSpid
#     line (world-readable /proc/<pid>/status) has as many entries as PID 1's,
#     i.e. it lives in the namespace of this /proc. Never fewer processes
#     than the plain namespace filter, so the gate fails closed.
#   returns 3 when pgrep itself failed (exit 2 or 3), so a caller can tell
#   "none alive" from "cannot see".
_apt_upgrades_pgrep() { # pgrep pattern arguments
  local ns all rc pid want n
  ns=$(pgrep --ns 1 --nslist pid "$@"); rc=$?
  [ "$rc" -le 1 ] || return 3
  all=$(pgrep "$@"); rc=$?
  [ "$rc" -le 1 ] || return 3
  want=$(awk '/^NSpid:/ { print NF - 1 }' /proc/1/status 2>/dev/null)
  [ -n "$ns" ] && printf '%s\n' "$ns"
  for pid in $all; do
    case " $(echo $ns) " in *" $pid "*) continue ;; esac
    readlink "/proc/$pid/ns/pid" >/dev/null 2>&1 && continue
    n=$(awk '/^NSpid:/ { print NF - 1 }' "/proc/$pid/status" 2>/dev/null)
    [ -n "$n" ] && [ "$n" = "$want" ] && echo "$pid"
  done
  return 0
}
apt_upgrades_live_pids() {
  local kind
  for kind in "$@"; do
    case "$kind" in
      unattended-upgrade) _apt_upgrades_pgrep -f '^/usr/bin/python3 /usr/bin/unattended-upgrade( |$)' || return 3 ;;
      dpkg) _apt_upgrades_pgrep -x dpkg || return 3 ;;
      apt-get) _apt_upgrades_pgrep -x apt-get || return 3 ;;
      *) echo "apt_upgrades_live_pids: unknown kind $kind" >&2; return 3 ;;
    esac
  done
  return 0
}

# apt_upgrades_pid_start <pid> [<proc root>]: field 22 (starttime, clock ticks
# after boot) of /proc/<pid>/stat, empty when the process is gone. The comm
# field may hold spaces and parentheses, so cut after the last ") ".
apt_upgrades_pid_start() {
  local stat
  stat=$(cat "${2:-/proc}/$1/stat" 2>/dev/null) || return 1
  stat=${stat##*) }
  # shellcheck disable=SC2086
  set -- $stat
  echo "${20}"
}
