#!/bin/bash
# Retire one settled hc worker in the safe order (references/hc-route.md, "Cleanup"):
#   bash retire-worker.sh <task-id> <owner> <hc-session> <terminal-address>
# hc kill -> wait until finished -> tasks.py placement-prune -> hc rm -> hc get not_found.
# It stops at the first failure. A prune that exits non-zero, prints no JSON
# object or prints an `error` key never reaches `hc rm`: the terminal stays
# `finished` with its allocation intact, so the refusal can be fixed and the
# prune retried. tasks.py is the sibling file in this directory.
# RETIRE_WORKER_WAIT_S bounds the wait for `finished` (default 20 seconds).
set -u

if [ "$#" -ne 4 ]; then
  echo "usage: retire-worker.sh <task-id> <owner> <hc-session> <terminal-address>" >&2
  exit 2
fi
task=$1; owner=$2; session=$3; address=$4
case "$task" in
  ''|*[!0-9a-f]*) echo "refused: task id must be lowercase hex: $task" >&2; exit 2 ;;
esac
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd) || exit 2
tasks_py=$here/tasks.py
wait_s=${RETIRE_WORKER_WAIT_S:-20}
case "$wait_s" in ''|*[!0-9]*) wait_s=20 ;; esac
export HC_SESSION=$session

# Prints "<state> <status> <name>" for a live or finished terminal, "not_found"
# when hc reports it absent, and "unreadable" for anything else.
read_terminal() {
  local out rc
  out=$(hc get --json "$address" 2>&1); rc=$?
  printf '%s' "$out" | python3 -c '
import json, sys
rc = int(sys.argv[1])
try:
    data = json.load(sys.stdin)
except ValueError:
    print("unreadable"); sys.exit(0)
if not isinstance(data, dict):
    print("unreadable"); sys.exit(0)
error = data.get("error")
if rc != 0 or error is not None:
    kind = error.get("kind") if isinstance(error, dict) else None
    print("not_found" if kind == "not_found" else "unreadable"); sys.exit(0)
status = data.get("status")
status = status.get("state") if isinstance(status, dict) else None
fields = [data.get("state"), status, data.get("name")]
print(" ".join(f if isinstance(f, str) and f and " " not in f else "-" for f in fields))
' "$rc"
}

before=$(read_terminal)
echo "before: $before"
read -r state status name <<< "$before"
task8=${task:0:8}
name_re="^cos-([a-z][a-z0-9]*(-[a-z0-9]+)*-)?(${task}|${task8})-([1-9][0-9]{0,2})$"
match_name() { local LC_ALL=C; [[ $1 =~ $2 ]]; }
if ! match_name "${name:-}" "$name_re"; then
  echo "refused: terminal $address is not named cos-$task-<attempt> or cos-<slug>-$task8-<attempt>; nothing changed" >&2
  exit 1
fi
case "$state $status" in
  "live done"|"live idle"|"finished "*) ;;
  *) echo "refused: terminal $address is not settled ($state $status); nothing changed" >&2; exit 1 ;;
esac

if [ "$state" != finished ]; then
  hc kill "$address" > /dev/null 2>&1 || echo "hc kill exited non-zero; checking state" >&2
  end=$((SECONDS + wait_s))
  while :; do
    read -r state _ <<< "$(read_terminal)"
    [ "$state" = finished ] && break
    [ "$SECONDS" -ge "$end" ] && break
    sleep 1
  done
  echo "after kill: $state"
  if [ "$state" != finished ]; then
    echo "stopped: $address did not reach finished within ${wait_s}s; not pruned, not removed" >&2
    exit 1
  fi
fi

# Keep the prune exit status: never join this with `;` or a pipe.
prune_out=$(python3 "$tasks_py" placement-prune "$task" --owner "$owner" --hc-session "$session" 2>&1)
prune_rc=$?
echo "placement-prune (exit $prune_rc): $prune_out"
if [ "$prune_rc" -ne 0 ]; then
  echo "stopped: placement-prune exited $prune_rc; $address left finished, not removed" >&2
  exit 1
fi
if ! printf '%s' "$prune_out" | python3 -c '
import json, sys
data = json.load(sys.stdin)
sys.exit(0 if isinstance(data, dict) and "error" not in data else 1)
' 2>/dev/null; then
  echo "stopped: placement-prune returned an error or no JSON object; $address left finished, not removed" >&2
  exit 1
fi

if ! hc rm "$address"; then
  echo "stopped: hc rm $address exited non-zero" >&2
  exit 1
fi
after=$(read_terminal)
echo "after rm: $after"
if [ "$after" != not_found ]; then
  echo "stopped: hc get $address does not report not_found after hc rm" >&2
  exit 1
fi
echo "retired: $address (task $task)"
