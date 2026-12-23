#!/usr/bin/env bash
# Hermetic test of cookbooks/ac-loss-power-on/files/ac-loss-power-on.sh against
# a fake sysfs tree and a fake setpci that keeps one byte in a file.
# Run: bash cookbooks/ac-loss-power-on/test/test-ac-loss-power-on.sh
set -euo pipefail

script="$(cd "$(dirname "$0")/.." && pwd)/files/ac-loss-power-on.sh"
root="$(mktemp -d)"
trap 'rm -r "$root"' EXIT
dev="$root/sys/bus/pci/devices/0000:00:1f.0"
mkdir -p "$dev"
export AC_LOSS_SYSFS="$root/sys" AC_LOSS_SETPCI="$root/setpci" FAKE="$root"

fail() { echo "FAIL: $*" >&2; exit 1; }
rc_of() { local rc=0; "$@" > "$root/out" 2>&1 || rc=$?; echo "$rc"; }

# setpci -s <slot> a4.b          prints the byte
# setpci -s <slot> a4.b=<v>:<m>  read-modify-write, like the real one
cat > "$root/setpci" <<'FAKE_SETPCI'
#!/usr/bin/env bash
set -euo pipefail
[ "$1" = -s ] && [ "$2" = 0000:00:1f.0 ] || exit 9
case "$3" in
  a4.b) cat "$FAKE/byte" ;;
  a4.b=*:*)
    echo "$3" >> "$FAKE/writes"
    [ -e "$FAKE/locked" ] && exit 0
    v="${3#a4.b=}"; m="${v#*:}"; v="${v%:*}"
    printf '%02x\n' $(( (0x$(cat "$FAKE/byte") & ~0x$m & 0xff) | (0x$v & 0x$m) )) > "$FAKE/byte.new"
    mv "$FAKE/byte.new" "$FAKE/byte"
    ;;
  *) exit 9 ;;
esac
FAKE_SETPCI
chmod +x "$root/setpci"

echo 0x8086 > "$dev/vendor"
echo 0x1d41 > "$dev/device"

# The value measured on pro: 09 = stay off, with SLP_S4# stretch enabled.
echo 09 > "$root/byte"
[ "$(bash "$script" show)" = "a4.b=09 power-on-after-ac-loss=off" ] || fail "show at 09"
[ "$(rc_of bash "$script" check on)" = 1 ] || fail "check on passed at 09"
bash "$script" check off || fail "check off at 09"

bash "$script" apply on > /dev/null
[ "$(cat "$root/byte")" = 08 ] || fail "apply on gave $(cat "$root/byte"), expected 08 (bit 3 kept)"
bash "$script" check on || fail "check on after apply"

# Idempotent: no second write.
[ -z "$(bash "$script" apply on)" ] || fail "second apply printed"
[ "$(wc -l < "$root/writes")" -eq 1 ] || fail "second apply wrote"

# Rollback restores the measured value.
bash "$script" apply off > /dev/null
[ "$(cat "$root/byte")" = 09 ] || fail "rollback gave $(cat "$root/byte"), expected 09"

# A write that does not stick is an error, not a success.
touch "$root/locked"
[ "$(rc_of bash "$script" apply on)" = 5 ] || fail "locked register not reported"
rm "$root/locked"

# Unreadable config space, and every device but the known bridge, are refused
# without a write.
: > "$root/writes"
echo ff > "$root/byte"
[ "$(rc_of bash "$script" apply on)" = 4 ] || fail "ff accepted"
echo 09 > "$root/byte"
echo 0xa143 > "$dev/device"
[ "$(rc_of bash "$script" apply on)" = 3 ] || fail "unknown device accepted"
rm "$dev/vendor" "$dev/device"
[ "$(rc_of bash "$script" apply on)" = 3 ] || fail "missing device accepted"
[ ! -s "$root/writes" ] || fail "wrote to a refused device"

[ "$(rc_of bash "$script" apply maybe)" = 2 ] || fail "accepted an unknown state"
echo "ac-loss-power-on: all tests passed"
