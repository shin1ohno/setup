#!/usr/bin/env bash
# amdgpu-dpm.sh - read or set power_dpm_force_performance_level on every
# amdgpu-driven DRM card. Shipped by setup/cookbooks/amdgpu-dpm.
#
#   amdgpu-dpm.sh check <level>   exit 0 when every amdgpu card is at <level>
#                                 (also when there is no amdgpu card), exit 1
#                                 when at least one is not
#   amdgpu-dpm.sh apply <level>   write <level> to every amdgpu card that is
#                                 not at it yet
#   amdgpu-dpm.sh list            print "<card> <level>" per amdgpu card
#
# AMDGPU_DPM_SYSFS overrides the sysfs root (default /sys), for the hermetic
# test in cookbooks/amdgpu-dpm/test/.
set -euo pipefail

sysfs="${AMDGPU_DPM_SYSFS:-/sys}"
mode="${1:-}"
level="${2:-}"

case "$mode" in
  check|apply)
    case "$level" in
      auto|low|high) ;;
      *) echo "amdgpu-dpm: level must be auto, low or high, got '$level'" >&2; exit 2 ;;
    esac
    ;;
  list) ;;
  *) echo "usage: $0 check|apply <level> | list" >&2; exit 2 ;;
esac

# Each card's control file, amdgpu cards only. Connector nodes
# (card1-DP-1, ...) have no power_dpm_force_performance_level under their
# device link, so the -e test drops them.
amdgpu_controls() {
  local f dev drv
  for f in "$sysfs"/class/drm/card*/device/power_dpm_force_performance_level; do
    [ -e "$f" ] || continue
    dev="${f%/power_dpm_force_performance_level}"
    drv="$(readlink -f "$dev/driver" 2>/dev/null || true)"
    [ "${drv##*/}" = amdgpu ] || continue
    printf '%s\n' "$f"
  done
}

rc=0
while IFS= read -r f; do
  current="$(cat "$f")"
  card="${f%/device/power_dpm_force_performance_level}"
  card="${card##*/}"
  case "$mode" in
    list) printf '%s %s\n' "$card" "$current" ;;
    check) [ "$current" = "$level" ] || rc=1 ;;
    apply)
      if [ "$current" != "$level" ]; then
        printf '%s\n' "$level" > "$f"
        echo "amdgpu-dpm: $card $current -> $level"
      fi
      ;;
  esac
done < <(amdgpu_controls)
exit "$rc"
