#!/usr/bin/env bash

# Run the CoS retirement Stop hook (warn-cos-retirement-due.rb) under scrubbed
# environments with a private HOME. End-to-end cases copy the real skill scripts
# (watch.py, tasks.py and their siblings) into that HOME; `tasks.py retirable`
# then reads a fake `hc` that answers from a world file and task.json fixtures
# in the shapes of 2026-12-08 (plan 87a217115737471b, T34-T40), built by the
# World of test_retirable.py with the receipts, registry group, anchor and
# document placement-prune reads before it mutates (review e11d7ad4783b4811 B1:
# a row prune would refuse is never a block, turn after turn). Fake watch.py
# copies cover a failing, hanging and garbage-printing status. Both polarities
# are asserted: a no-op hook fails the block cases, an always-blocking one (or
# one that blocks on every retire row) fails the silent ones.
#
# Usage: bash test-warn-cos-retirement-due.sh <warn-cos-retirement-due.rb> <chief-of-staff scripts dir>

set -uo pipefail
HOOK="${1:?path to warn-cos-retirement-due.rb}"
SCRIPTS="${2:?path to the chief-of-staff scripts directory}"
RUBY="${RUBY:-$(ruby -e 'print RbConfig.ruby')}"
PYTHON="$(command -v python3)"
# Physical path: tasks.py names retire-worker.sh by its resolved path (macOS /var -> /private/var).
D=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$D"' EXIT
pass=0; fail=0
OWNER="hc:default#t4t"

mkdir -p "$D/bin"
ln -s "$PYTHON" "$D/bin/python3"
# A fast stand-in for hc: one `cat` of a pre-rendered answer per call, so the
# hook's 5 s budget is not spent starting interpreters on a loaded host.
cat > "$D/bin/hc" <<'FAKE'
#!/bin/sh
w=$FAKE_HC_WORLD
if [ -n "${FAKE_HC_FAIL:-}" ] || [ "${HC_SESSION:-default}" != default ]; then
  echo '{"error":{"kind":"transport","message":"injected"}}' >&2; exit 2
fi
case "$1 $2" in
  "server status") exec cat "$w/server.json" ;;
  "ls --all") exec cat "$w/ls.json" ;;
  "get --json") [ -f "$w/get-$3.json" ] && exec cat "$w/get-$3.json" ;;
  "connect --session") [ "$3" = default ] && exec python3 -I -S "$w/connect.py" "$w" ;;
esac
echo '{"error":{"kind":"not_found","message":"no terminal"}}' >&2
exit 3
FAKE
chmod +x "$D/bin/hc"

# world.py <home> <world dir> <spec>... ; spec is one of
#   worker:<address>:<task state>:<live|finished>:<status or ->:<owner address>[:bare]
#   outside:<address>:<parent>:<outcome or ->
# test_retirable.World writes the task, the hc answers (doc.json and connect.py for
# `hc connect`) and, unless bare, what placement-prune reads: creation and native
# receipts, the registry group and its live anchor. A bare worker has none of them
# (the review's recurring-block case), so prune refuses "missing creation receipt".
cat > "$D/world.py" <<'WORLD'
import sys
from pathlib import Path
home, out, specs = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[4:]
sys.path.insert(0, sys.argv[3])
from test_retirable import World
world = World(home.parent, home=home)
for address in ("t4t", "t4x"):
    world.controller(address)
for spec in specs:
    kind, address, *rest = spec.split(":")
    if kind == "outside":
        parent, outcome = rest
        world.outside(address, parent, outcome=None if outcome == "-" else outcome, name="cos-rs-oob-" + address)
        continue
    state, hc_state, status, owner_address, *flags = rest
    print(world.worker(address, state, "hc:default#" + owner_address, hc_state=hc_state,
                       status=None if status == "-" else status, receipts="bare" not in flags,
                       task_change=dict(worker_settled=True)))
world.export(out)
WORLD

CASE=0
new_case() { # new_case [watch.py source] [world spec...] -> fresh HOME, skill copy and world
  CASE=$((CASE+1))
  HOME_DIR="$D/home$CASE"
  WORLD="$D/world$CASE"
  local skill="$HOME_DIR/.agents/skills/chief-of-staff/scripts" source="${1:-}"
  shift || true
  mkdir -p "$HOME_DIR/.local/state/chief-of-staff" "$skill" "$HOME_DIR/.agents/skills/herdr"
  find "$SCRIPTS" -maxdepth 1 -name '*.py' ! -name 'test_*' -exec cp {} "$skill/" \;
  cp "$SCRIPTS/retire-worker.sh" "$skill/"
  [ -n "$source" ] && cp "$source" "$skill/watch.py"
  # The caller-context helper notes each run in $HOME/resolved (review N2: the pre-filter skips it).
  printf 'import json, os\nopen(os.path.expanduser("~/resolved"), "a").write("resolve\\n")\nprint(json.dumps({"verified": True, "owner": "%s"}))\n' "$OWNER" \
    > "$HOME_DIR/.agents/skills/herdr/caller-context.py"
  TASK_IDS=$("$PYTHON" -B "$D/world.py" "$HOME_DIR" "$WORLD" "$SCRIPTS" "$@")
}

payload() { # payload [stop_hook_active]
  printf '{"session_id":"s","transcript_path":"/none","cwd":"/tmp","hook_event_name":"Stop","stop_hook_active":%s}' "${1:-false}"
}

run_hook() { # run_hook <hook> <stdin> KEY=VALUE... ; scrubbed env plus the given variables
  local hook="$1" input="$2"; shift 2
  local started=$SECONDS
  OUT=$(printf '%s' "$input" | env -i PATH="$D/bin:/usr/bin:/bin" HOME="$HOME_DIR" LANG=C.UTF-8 \
    FAKE_HC_WORLD="$WORLD" "$@" "$RUBY" "$hook" 2>&1)
  RC=$?
  ELAPSED=$((SECONDS-started))
}

check() { # check <name> <0|1> [detail]
  if [ "$2" = 0 ]; then
    pass=$((pass+1)); printf 'ok   %s\n' "$1"
  else
    fail=$((fail+1)); printf 'FAIL %s :: %s\n' "$1" "${3:-}"
  fi
}

expect_silent() { # expect_silent <name>
  [ "$RC" = 0 ] && [ -z "$OUT" ]; check "$1" $? "rc=$RC out=$OUT"
}

expect_block() { # expect_block <name> <expected fragment>... ; each fragment must be in the reason
  local ok=1 name="$1"
  shift
  if [ "$RC" = 0 ] && printf '%s' "$OUT" | "$PYTHON" -c '
import json, sys
data = json.load(sys.stdin)
reason = data["reason"]
assert data["decision"] == "block", data
for fragment in sys.argv[1:]:
    assert fragment in reason, (fragment, reason)
assert "Then end the turn." in reason, reason
' "$@"; then ok=0; fi
  check "$name" $ok "rc=$RC out=$OUT"
}

RETIRE="$D/home%d/.agents/skills/chief-of-staff/scripts/retire-worker.sh"
retire_command() { # retire_command <task id> <address> -> the command the hook must name
  printf "bash $RETIRE %s %s default %s" "$CASE" "$1" "$OWNER" "$2"
}

# Fakes: always one blocking row; failing, hanging, junk and wrong-shape status.
ROW='{"address": "t60", "class": "retire-now", "task_id": "0123456789abcdef", "task_state": "accepted", "command": "bash retire-worker.sh 0123456789abcdef hc:default#t4t default t60"}'
ALWAYS="{\"owner\": \"$OWNER\", \"retirement\": {\"due\": [\"t60\"], \"retire\": [$ROW]}}"
ALWAYS_WATCH="$D/always-watch.py"; printf 'print(%s)\n' "'$ALWAYS'" > "$ALWAYS_WATCH"
FAIL_WATCH="$D/fail-watch.py"; printf 'import sys\nprint(%s)\nsys.exit(1)\n' "'$ALWAYS'" > "$FAIL_WATCH"
HANG_WATCH="$D/hang-watch.py"; printf 'import time\ntime.sleep(30)\n' > "$HANG_WATCH"
JUNK_WATCH="$D/junk-watch.py"; printf 'print("not json {")\n' > "$JUNK_WATCH"
SHAPE_WATCH="$D/shape-watch.py"
printf 'print(%s)\n' "'{\"owner\": \"$OWNER\", \"retirement\": {\"retire\": [{\"address\": \"t60\", \"class\": \"retire-now\"}]}}'" > "$SHAPE_WATCH"
NULL_WATCH="$D/null-watch.py"; printf 'print(%s)\n' "'{\"owner\": \"$OWNER\", \"retirement\": null}'" > "$NULL_WATCH"
# A working cos-* child of t4t, so the hc ls pre-filter (N2) passes and the fake status decides.
CHILD="worker:t60:accepted:live:working:t4t"

# --- T34: an accepted or cancelled task's worker blocks, naming the command --------

new_case "" "worker:t60:accepted:live:done:t4t"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_block "T34 blocks: accepted task, live done worker" "t60 (retire-now, task $TASK_IDS accepted)" "$(retire_command "$TASK_IDS" t60)"
[ -s "$HOME_DIR/resolved" ]; check "N2 control: with a cos-* child the caller is resolved" $?

new_case "" "worker:t50:cancelled:finished:-:t4t" "worker:t51:accepted:live:idle:t4t"
first=${TASK_IDS%%$'\n'*}; second=${TASK_IDS##*$'\n'}
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_block "T34 blocks: cancelled task, finished worker, and an idle one" \
  "t50 (retire-finished, task $first cancelled)" "$(retire_command "$first" t50)" "$(retire_command "$second" t51)"

# --- T35: reviewing and settled needs-user workers may still get a repair turn ----

new_case "" "worker:t61:reviewing:live:done:t4t" "worker:t62:needs-user:live:idle:t4t"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T35 silent: reviewing and settled needs-user workers"
env -i PATH="$D/bin:/usr/bin:/bin" HOME="$HOME_DIR" FAKE_HC_WORLD="$WORLD" HC_TERMINAL_ID=t4t \
  "$PYTHON" "$HOME_DIR/.agents/skills/chief-of-staff/scripts/watch.py" status --retirement-only > "$D/t35.json" 2>&1
"$PYTHON" -c '
import json, sys
rows = json.load(open(sys.argv[1]))["retirement"]["retire"]
assert sorted((r["address"], r["class"], r["task_state"]) for r in rows) == [
    ("t61", "retire-now", "reviewing"), ("t62", "retire-now", "needs-user")], rows
' "$D/t35.json"
check "T35 control: both rows are listed as retire-now" $? "$(cat "$D/t35.json")"

new_case "" "worker:t63:accepted:live:working:t4t" "worker:t64:accepted:live:done:t4x"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "silent: a working worker and another live controller's worker"

# --- B1: a row placement-prune would refuse never blocks, on any turn -------------

# The review's recurring-block case: a cancelled task's finished worker with no
# creation receipt. retire-worker.sh would fail in placement-prune, the worker
# would stay, and the next Stop would block again; the row is gate-blocked:prune.
new_case "" "worker:t50:cancelled:finished:-:t4t:bare"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "B1 silent: a worker prune would refuse (turn 1)"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "B1 silent: a worker prune would refuse (turn 2)"
env -i PATH="$D/bin:/usr/bin:/bin" HOME="$HOME_DIR" FAKE_HC_WORLD="$WORLD" HC_TERMINAL_ID=t4t \
  "$PYTHON" "$HOME_DIR/.agents/skills/chief-of-staff/scripts/tasks.py" retirable --owner "$OWNER" \
  --hc-session default > "$D/b1.json" 2>&1
"$PYTHON" -c '
import json, sys
report = json.load(open(sys.argv[1]))
rows = [r for r in report["terminals"] if r["address"] == "t50"]
assert [(r["class"], r["gate"]) for r in rows] == [("gate-blocked:prune", "prune")], rows
assert "missing creation receipt" in rows[0]["prune_refusal"], rows
assert rows[0]["next"].startswith("inspect; do not retire"), rows
assert report["retire"] == [], report["retire"]
' "$D/b1.json"
check "B1 control: the row is gate-blocked:prune with the refusal" $? "$(cat "$D/b1.json")"

# The same worker with its receipts blocks, so the silence above is the prune check.
new_case "" "worker:t50:cancelled:finished:-:t4t"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_block "B1 control: the same worker with receipts blocks" \
  "t50 (retire-finished, task $TASK_IDS cancelled)" "$(retire_command "$TASK_IDS" t50)"

# One refused and one ready worker: the block names only the ready one.
new_case "" "worker:t50:cancelled:finished:-:t4t:bare" "worker:t51:accepted:live:idle:t4t"
first=${TASK_IDS%%$'\n'*}; second=${TASK_IDS##*$'\n'}
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_block "B1 blocks only on the ready worker" "$(retire_command "$second" t51)"
case "$OUT" in *t50*) check "B1 the refused worker is not named" 1 "$OUT" ;; *) check "B1 the refused worker is not named" 0 ;; esac

# --- N2: one hc ls first; no cos-* child of this terminal -> no caller resolution --

new_case "" "worker:t64:accepted:live:done:t4x"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "N2 silent: no cos-* terminal has this terminal as its parent"
[ ! -e "$HOME_DIR/resolved" ]; check "N2 the caller is never resolved" $? "$(cat "$HOME_DIR/resolved" 2>&1)"

# The fake helper resolves t4t whatever the terminal is, so only the pre-filter keeps
# t4x (no cos-* child) from being blocked on t4t's worker.
new_case "" "worker:t60:accepted:live:done:t4t"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4x
expect_silent "N2 silent: the pre-filter reads the hc parent, not the resolved owner"

# A terminal missing from the list (another session) cannot be answered by it: full check.
new_case "" "worker:t60:accepted:live:done:t4t"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t99
expect_block "N2 full check: this terminal is not in the hc list" "$(retire_command "$TASK_IDS" t60)"

# --- T36, T37: worker sessions and stop_hook_active ------------------------------

new_case "" "worker:t60:accepted:live:done:t4t"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t COS_WORKER_TASK_ID="$TASK_IDS"
expect_silent "T36 silent: worker session"

new_case "" "worker:t60:accepted:live:done:t4t"
run_hook "$HOOK" "$(payload true)" HC_TERMINAL_ID=t4t
expect_silent "T37 silent: stop_hook_active"

new_case "" "worker:t60:accepted:live:done:t4t"
run_hook "$HOOK" "$(payload)"
expect_silent "silent: no hc or Herdr environment"

# --- T38: fails open --------------------------------------------------------------

new_case "$ALWAYS_WATCH" "$CHILD"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_block "control: the always-blocking fake status blocks" "bash retire-worker.sh 0123456789abcdef"

new_case "$FAIL_WATCH" "$CHILD"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: status exits non-zero"

new_case "$HANG_WATCH" "$CHILD"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: status hangs"
cut=1; [ "$ELAPSED" -le 8 ] && cut=0
check "T38 fails open: hang is cut at about 5 s" "$cut" "elapsed=${ELAPSED}s"

new_case "$JUNK_WATCH" "$CHILD"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: status prints bad JSON"

new_case "$SHAPE_WATCH" "$CHILD"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: a retire row without a command"

new_case "$NULL_WATCH" "$CHILD"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: retirement null"

new_case "" "worker:t60:accepted:live:done:t4t"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t FAKE_HC_FAIL=1
expect_silent "T38 fails open: hc unreachable"

new_case "" "worker:t60:accepted:live:done:t4t"
run_hook "$HOOK" "not json" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: bad hook payload"

PARTIAL="$D/partial"; mkdir -p "$PARTIAL"; cp "$HOOK" "$PARTIAL/warn-cos-retirement-due.rb"
new_case "$ALWAYS_WATCH" "$CHILD"
run_hook "$PARTIAL/warn-cos-retirement-due.rb" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: helper file missing"

new_case "" "worker:t60:accepted:live:done:t4t"
mv "$HOME_DIR/.agents/skills/chief-of-staff/scripts/tasks.py" "$HOME_DIR/tasks.py.moved"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: tasks.py missing beside watch.py"

# --- T39, T40: outside-the-ledger workers -----------------------------------------

new_case "" "outside:t57:t4t:accepted"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_block "T39 blocks: retire-outside" "t57 (retire-outside, outside the ledger)" \
  "retire-worker.sh --outside $OWNER default t57"

new_case "" "outside:t56:t4t:-" "outside:t58:t4x:accepted"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T40 silent: outside-open and another controller's outside worker"

echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
