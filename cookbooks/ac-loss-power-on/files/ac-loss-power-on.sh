#!/usr/bin/env bash
# ac-loss-power-on.sh - read or set what the Intel PCH does when mains power
# comes back after an outage. Shipped by setup/cookbooks/ac-loss-power-on.
#
#   ac-loss-power-on.sh check <on|off>   exit 0 when the chipset is at that
#                                        state, 1 when it is not
#   ac-loss-power-on.sh apply <on|off>   write it if needed and read it back
#   ac-loss-power-on.sh show             print the raw byte and the state
#
# The setting is bit 0 (AFTERG3_EN) of GEN_PMCON_3, offset A4h of the LPC
# bridge at 00:1f.0: 0 = boot when power returns, 1 = stay off. Only that bit
# is masked in (`0:1`), because the same byte also holds the SLP_S4# stretch
# bits, which the firmware sets and which must stay as they are.
#
# Later chipsets moved the register, so the script refuses (exit 3) any
# device that is not a C600/X79 LPC bridge instead of writing to an unknown one.
#
# AC_LOSS_SYSFS and AC_LOSS_SETPCI override the sysfs root and the setpci
# command, for the hermetic test in cookbooks/ac-loss-power-on/test/.
set -euo pipefail

sysfs="${AC_LOSS_SYSFS:-/sys}"
setpci="${AC_LOSS_SETPCI:-setpci}"
slot="0000:00:1f.0"
mode="${1:-}"
want="${2:-}"

case "$mode" in
  check|apply)
    case "$want" in
      on|off) ;;
      *) echo "ac-loss-power-on: state must be on or off, got '$want'" >&2; exit 2 ;;
    esac
    ;;
  show) ;;
  *) echo "usage: $0 check|apply <on|off> | show" >&2; exit 2 ;;
esac

id="$(cat "$sysfs/bus/pci/devices/$slot/vendor" 2>/dev/null || true):$(cat "$sysfs/bus/pci/devices/$slot/device" 2>/dev/null || true)"
case "$id" in
  0x8086:0x1d40|0x8086:0x1d41) ;; # C600/X79 series chipset LPC Controller
  *) echo "ac-loss-power-on: $slot is '$id', not a C600/X79 LPC bridge; nothing done" >&2; exit 3 ;;
esac

read_byte() {
  local v
  v="$("$setpci" -s "$slot" a4.b)"
  # A failed config read comes back as ff, or as no hex byte at all.
  if ! [[ "$v" =~ ^[0-9a-fA-F]{2}$ ]] || [ "${v,,}" = ff ]; then
    echo "ac-loss-power-on: cannot read $slot a4.b (got '$v')" >&2
    return 4
  fi
  printf '%s\n' "$v"
}

state_of() { if (( 0x$1 & 1 )); then echo off; else echo on; fi; }

byte="$(read_byte)"
state="$(state_of "$byte")"

case "$mode" in
  show) echo "a4.b=$byte power-on-after-ac-loss=$state" ;;
  check) [ "$state" = "$want" ] ;;
  apply)
    [ "$state" = "$want" ] && exit 0
    if [ "$want" = on ]; then bit=0; else bit=1; fi
    "$setpci" -s "$slot" "a4.b=$bit:1"
    after="$(read_byte)"
    if [ "$(state_of "$after")" != "$want" ]; then
      echo "ac-loss-power-on: wrote $want but a4.b reads $after" >&2
      exit 5
    fi
    echo "ac-loss-power-on: a4.b $byte -> $after ($want)"
    ;;
esac
