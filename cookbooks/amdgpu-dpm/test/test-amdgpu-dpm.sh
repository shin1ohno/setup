#!/usr/bin/env bash
# Hermetic test of cookbooks/amdgpu-dpm/files/amdgpu-dpm.sh against a fake
# sysfs tree: two amdgpu cards, one connector node and one card on another
# driver. Run: bash cookbooks/amdgpu-dpm/test/test-amdgpu-dpm.sh
set -euo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/files/amdgpu-dpm.sh"
root="$(mktemp -d)"
trap 'rm -r "$root"' EXIT
export AMDGPU_DPM_SYSFS="$root"

fail() { echo "FAIL: $*" >&2; exit 1; }

mk_card() { # <card> <pci> <driver> <level>
  local pci="$root/devices/$2"
  mkdir -p "$pci" "$root/bus/pci/drivers/$3" "$root/class/drm/$1"
  ln -s "$root/bus/pci/drivers/$3" "$pci/driver"
  printf '%s\n' "$4" > "$pci/power_dpm_force_performance_level"
  ln -s "$pci" "$root/class/drm/$1/device"
}

# No card at all: check passes, apply writes nothing.
bash "$script" check low || fail "check with no card"

mk_card card1 0000:02:00.0 amdgpu auto
mk_card card2 0000:06:00.0 amdgpu low
mk_card card0 0000:00:02.0 i915 auto
# Connector node: its device link is the card minor, which has no attribute.
mkdir -p "$root/class/drm/card1-DP-1"
ln -s "$root/class/drm/card1" "$root/class/drm/card1-DP-1/device"

bash "$script" check low && fail "check passed with card1 at auto"
[ "$(bash "$script" list)" = "card1 auto
card2 low" ] || fail "list: $(bash "$script" list)"

bash "$script" apply low > /dev/null
bash "$script" check low || fail "check after apply"
[ "$(cat "$root/devices/0000:02:00.0/power_dpm_force_performance_level")" = low ] || fail "card1 not low"
[ "$(cat "$root/devices/0000:00:02.0/power_dpm_force_performance_level")" = auto ] || fail "i915 card touched"

# Idempotent: a second apply prints nothing.
[ -z "$(bash "$script" apply low)" ] || fail "second apply wrote"

# First card matches, second card diverges: check must still fail.
printf 'auto\n' > "$root/devices/0000:06:00.0/power_dpm_force_performance_level"
bash "$script" check low && fail "check passed with card1=low card2=auto"

bash "$script" apply medium 2>/dev/null && fail "accepted an unknown level"
rc=0
bash "$script" check medium 2>/dev/null || rc=$?
[ "$rc" -eq 2 ] || fail "check medium exited $rc, expected 2"
echo "amdgpu-dpm: all tests passed"
