#!/bin/bash
# CT 120 check after an apt window (plan section 13, test T12). Not installed
# by the cookbook; the owner or the build's live check runs it inside CT 120:
#
#   apt-upgrades-check-homebridge --since <epoch|date> --active-before <ActiveEnterTimestamp>
#
# Passes (exit 0) only when
#   - `systemctl show -p ActiveEnterTimestamp homebridge` still equals the
#     value recorded before the window (no stop/start happened), and
#   - /var/lib/homebridge/homebridge.log has no "EADDRINUSE" or "Failed to
#     initialize Echonet" line stamped at or after --since.
# homebridge writes its application log there, not to the journal. Lines look
# like "\e[37m[12/7/2026, 6:12:01 AM]\e[39m ..." (ANSI colours, en-US locale,
# local time); a line without a stamp belongs to the stamped line before it.
# Exit 1 on a failed check, 2 on a usage or read error.
#
# HB_LOG and HB_ACTIVE (a fixed ActiveEnterTimestamp) exist for the tests.
set -u
log=${HB_LOG:-/var/lib/homebridge/homebridge.log}
since="" before=""
while [ $# -gt 0 ]; do
  case "$1" in
    --since) since=${2:-}; shift 2 ;;
    --active-before) before=${2:-}; shift 2 ;;
    *) echo "usage: $0 --since <epoch|date> --active-before <ActiveEnterTimestamp>" >&2; exit 2 ;;
  esac
done
[ -n "$since" ] && [ -n "$before" ] || { echo "usage: $0 --since <epoch|date> --active-before <ActiveEnterTimestamp>" >&2; exit 2; }
case "$since" in *[!0-9]*) since=$(date -d "$since" +%s) || exit 2 ;; esac
[ -r "$log" ] || { echo "FAIL cannot read $log" >&2; exit 2; }

rc=0
active=${HB_ACTIVE:-$(systemctl show -p ActiveEnterTimestamp --value homebridge)}
if [ "$active" = "$before" ]; then
  echo "ok   ActiveEnterTimestamp unchanged ($active)"
else
  echo "FAIL ActiveEnterTimestamp changed: before '$before', now '$active'"
  rc=1
fi

# Strip ANSI colours, turn each stamp into epoch seconds, print offending lines
# stamped at or after --since.
hits=$(sed -e 's/\x1b\[[0-9;]*m//g' "$log" | {
  t=0
  while IFS= read -r line; do
    if [[ "$line" =~ ^\[([0-9]{1,2}/[0-9]{1,2}/[0-9]{4}),\ ([0-9]{1,2}:[0-9]{2}:[0-9]{2}\ [AP]M)\] ]]; then
      t=$(date -d "${BASH_REMATCH[1]} ${BASH_REMATCH[2]}" +%s 2>/dev/null || echo 0)
    fi
    case "$line" in
      *EADDRINUSE*|*"Failed to initialize Echonet"*) [ "$t" -ge "$since" ] && printf '%s\n' "$line" ;;
    esac
  done
})
if [ -z "$hits" ]; then
  echo "ok   no EADDRINUSE / 'Failed to initialize Echonet' in $log since $(date -d "@$since" '+%F %T')"
else
  echo "FAIL $log since $(date -d "@$since" '+%F %T'):"
  printf '%s\n' "$hits" | sed 's/^/     /'
  rc=1
fi
exit "$rc"
