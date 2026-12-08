#!/usr/bin/env bash

# Run the CoS retirement Stop hook (warn-cos-retirement-due.rb) under scrubbed
# environments with a private HOME. End-to-end cases copy the real skill scripts
# (watch.py, tasks.py and their siblings) into that HOME; `tasks.py retirable`
# then reads a fake `hc` that answers from a world file and task.json fixtures
# in the shapes of 2026-12-08 (plan 87a217115737471b, T34-T40). Fake watch.py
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
if [ -n "${FAKE_HC_FAIL:-}" ] || [ "${HC_SESSION:-}" != default ]; then
  echo '{"error":{"kind":"transport","message":"injected"}}' >&2; exit 2
fi
case "$1 $2" in
  "server status") exec cat "$w/server.json" ;;
  "ls --all") exec cat "$w/ls.json" ;;
  "get --json") [ -f "$w/get-$3.json" ] && exec cat "$w/get-$3.json" ;;
esac
echo '{"error":{"kind":"not_found","message":"no terminal"}}' >&2
exit 3
FAKE
chmod +x "$D/bin/hc"

# world.py <home> <world dir> <spec>... ; spec is one of
#   worker:<address>:<task state>:<live|finished>:<status>:<owner address>
#   outside:<address>:<parent>:<outcome or ->
# Task and terminal fields copy the t4z record and its `hc get --json` (2026-12-08).
cat > "$D/world.py" <<'WORLD'
import json, sys
from pathlib import Path
home, out, specs = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3:]
out.mkdir()
core, root = "291cd54140af2eec23eac1c73622cc15", home / ".local/state/chief-of-staff"
terminals, clock = {}, 1796664000000
for address in ("t4t", "t4x"):
    terminals[address] = dict(address=address, name=None, keep=True, parent=None, state="live", argv=["/usr/bin/zsh"],
                              status={"app": "claude-code", "state": "working"}, created_ms=clock, labels={})
for index, spec in enumerate(specs):
    kind, address, *rest = spec.split(":")
    clock += 1000
    if kind == "outside":
        parent, outcome = rest
        labels = {"cos.ledger": "outside", "cos.task": "730a45bb056846a9"}
        if outcome != "-":
            labels["cos.outcome"] = outcome
        terminals[address] = dict(address=address, name="cos-rs-oob-%d" % index, keep=False, parent=parent,
                                  state="live", status={"app": "codex", "state": "done"}, created_ms=clock,
                                  labels=labels, argv=["env", "codex", "--no-daemon"])
        continue
    state, hc_state, status, owner_address = rest
    task_id = "aad0201b8d7744%02x" % index
    name = "cos-agy-trust-%s-1" % task_id[:8]
    owner = "hc:default#" + owner_address
    allocation = task_id * 2
    member = dict(allocation_id=allocation, role="worker", task_id=task_id, attempt=1, creator_owner=owner,
                  target=dict(route="hc", session="default", socket_or_core=core, machine_id=None),
                  agent_name=name, pane=address, terminal_id=address, core_id=core, created_ms=clock,
                  parent=owner_address, creation_receipt=str(root / task_id / "placement-1" / (allocation + ".json")))
    attempt = dict(number=1, route="hc", pane=address, agent=name, requested_model="opus", model="opus",
                   observed_model="claude-opus-5-5", effort="high", observed_effort="high",
                   observed_session="0bd6908c-fed8-4dd0-9956-8ce05d7f695b", placement=member)
    task = dict(id=task_id, owner=owner, state=state, envelope_receipt="abee6ffdab344386b9a2e1d16cd14307",
                worker_settled=True, attempts=[attempt], history=[])
    (root / task_id).mkdir(parents=True)
    (root / task_id / "task.json").write_text(json.dumps(task, indent=2))
    terminals[address] = dict(
        address=address, name=name, keep=False, parent=owner_address, state=hc_state, created_ms=clock,
        status={"app": "claude-code", "state": status} if hc_state == "live" else None,
        labels={"cos.allocation": allocation, "herdr.tab": "cos-tab-" + allocation},
        argv=["/usr/bin/env", "-u", "COS_CONTROLLER_PANE", "COS_WORKER_TASK_ID=" + task_id, "COS_WORKER_ATTEMPT=1",
              "COS_STATE_DIR=" + str(root), "claude", "--name", name])
    print(task_id)
ls = [dict(address=t["address"], state=t["state"], name=t["name"], parent=t["parent"],
           status=(t["status"] or {}).get("state")) for t in terminals.values()]
(out / "server.json").write_text(json.dumps({"core": {"id": core}}))
(out / "ls.json").write_text(json.dumps(dict(hidden_finished=0, machines=[], terminals=ls)))
for address, detail in terminals.items():
    (out / ("get-%s.json" % address)).write_text(json.dumps(detail))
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
  printf 'import json\nprint(json.dumps({"verified": True, "owner": "%s"}))\n' "$OWNER" \
    > "$HOME_DIR/.agents/skills/herdr/caller-context.py"
  TASK_IDS=$("$PYTHON" "$D/world.py" "$HOME_DIR" "$WORLD" "$@")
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

# --- T34: an accepted or cancelled task's worker blocks, naming the command --------

new_case "" "worker:t60:accepted:live:done:t4t"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_block "T34 blocks: accepted task, live done worker" "t60 (retire-now, task $TASK_IDS accepted)" "$(retire_command "$TASK_IDS" t60)"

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

new_case "$ALWAYS_WATCH"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_block "control: the always-blocking fake status blocks" "bash retire-worker.sh 0123456789abcdef"

new_case "$FAIL_WATCH"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: status exits non-zero"

new_case "$HANG_WATCH"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: status hangs"
cut=1; [ "$ELAPSED" -le 8 ] && cut=0
check "T38 fails open: hang is cut at about 5 s" "$cut" "elapsed=${ELAPSED}s"

new_case "$JUNK_WATCH"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: status prints bad JSON"

new_case "$SHAPE_WATCH"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: a retire row without a command"

new_case "$NULL_WATCH"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: retirement null"

new_case "" "worker:t60:accepted:live:done:t4t"
run_hook "$HOOK" "$(payload)" HC_TERMINAL_ID=t4t FAKE_HC_FAIL=1
expect_silent "T38 fails open: hc unreachable"

new_case "" "worker:t60:accepted:live:done:t4t"
run_hook "$HOOK" "not json" HC_TERMINAL_ID=t4t
expect_silent "T38 fails open: bad hook payload"

PARTIAL="$D/partial"; mkdir -p "$PARTIAL"; cp "$HOOK" "$PARTIAL/warn-cos-retirement-due.rb"
new_case "$ALWAYS_WATCH"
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
