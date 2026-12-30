#!/usr/bin/env bash

# Black-box tests for hooks/agy-cos-hook.rb (agy controller Stop guard and
# agy worker state recording) plus wiring checks against files/agy/hooks.json.
#
# Both polarities are asserted: a no-op hook fails the continue/recording cases,
# an always-continuing or worker-leaking hook fails the silent cases.
#
# Usage: bash test-agy-cos-hook.sh <agy-cos-hook.rb> <watch.py> [hooks.json]

set -uo pipefail
HOOK="${1:?path to agy-cos-hook.rb}"
WATCH_SRC="${2:?path to watch.py}"
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
AGY_HOOKS_JSON="${3:-$HERE/../agy/hooks.json}"
COOKBOOK="$HERE/../.."
RUBY="${RUBY:-$(ruby -e 'print RbConfig.ruby')}"
PYTHON="$(command -v python3)"
D=$(mktemp -d)
SLEEPERS=()
cleanup() {
  local pid
  for pid in "${SLEEPERS[@]}"; do kill "$pid" 2>/dev/null; done
  "$PYTHON" -c 'import shutil, sys; shutil.rmtree(sys.argv[1], ignore_errors=True)' "$D"
}
trap cleanup EXIT
pass=0; fail=0
OWNER="hc:space-9#t1"
T="0123456789abcdef"
ATTEMPT=2
CONV="ec33ebf9-0cba-4100-8142-c61503f6c587"

key_of() { "$PYTHON" -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "$1"; }

mkdir -p "$D/bin" "$D/evil"
ln -s "$PYTHON" "$D/bin/python3"
cat > "$D/bin/hc" <<'FAKE'
#!/bin/sh
echo '{"address":"t5","state":"live","status":{"state":"working"}}'
FAKE
chmod +x "$D/bin/hc"

CASE=0
new_case() { # new_case [watch.py source]
  CASE=$((CASE+1))
  HOME_DIR="$D/home$CASE"
  STATE="$HOME_DIR/.local/state/chief-of-staff"
  mkdir -p "$STATE" "$HOME_DIR/.agents/skills/chief-of-staff/scripts" "$HOME_DIR/.agents/skills/herdr"
  cp "${1:-$WATCH_SRC}" "$HOME_DIR/.agents/skills/chief-of-staff/scripts/watch.py"
  # watch.py reads the ledger through ledger_store.py, deployed beside it.
  cp "$(dirname "$WATCH_SRC")/ledger_store.py" "$HOME_DIR/.agents/skills/chief-of-staff/scripts/ledger_store.py"
  printf 'import json\nprint(json.dumps({"verified": True, "owner": "%s", "harness": "agy"}))\n' "$OWNER" \
    > "$HOME_DIR/.agents/skills/herdr/caller-context.py"
}

task() { # task <id> <state> <route>
  mkdir -p "$STATE/$1"
  printf '{"id":"%s","owner":"%s","state":"%s","attempts":[{"number":1,"route":"%s","pane":"t5"}],"history":[]}' \
    "$1" "$OWNER" "$2" "$3" > "$STATE/$1/task.json"
}

arm() { # arm <expires-in-seconds>
  sleep 60 & SLEEPERS+=($!)
  mkdir -p "$STATE/watchers"
  local expires
  expires=$("$PYTHON" -c 'import datetime,sys; print((datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(seconds=int(sys.argv[1]))).isoformat())' "$1")
  printf '{"owner":"%s","pid":%s,"started_at":"x","expires_at":"%s","tasks":[]}' \
    "$OWNER" "${SLEEPERS[-1]}" "$expires" > "$STATE/watchers/$(key_of "$OWNER").json"
}

stop_payload() { # stop_payload [continuationActive] [terminationReason] [error]
  "$PYTHON" -c 'import json, sys
print(json.dumps({
  "conversationId": sys.argv[1],
  "hookEventName": "Stop",
  "terminationReason": sys.argv[3],
  "error": sys.argv[4],
  "fullyIdle": True,
  "continuationActive": sys.argv[2] == "true",
  "lastUserInput": "SENSITIVE_PAYLOAD_MARKER"
}))' "$CONV" "${1:-false}" "${2:-NO_TOOL_CALL}" "${3:-}"
}

post_cmd_payload() { # post_cmd_payload <command> [error]
  "$PYTHON" -c 'import json, sys
doc = {
  "conversationId": sys.argv[1],
  "hookEventName": "PostToolUse",
  "toolCall": {"id": "toolu_01", "name": "run_command", "args": {"CommandLine": sys.argv[2]}},
  "stepIdx": 5
}
if len(sys.argv) > 3 and sys.argv[3]:
  doc["error"] = sys.argv[3]
print(json.dumps(doc))' "$CONV" "$1" "${2:-}"
}

run_agy() { # run_agy <hook> <stdin> <args...> -- KEY=VALUE...
  local hook="$1" input="$2"; shift 2
  local args=()
  while [ $# -gt 0 ] && [ "$1" != "--" ]; do
    args+=("$1"); shift
  done
  [ "${1:-}" = "--" ] && shift
  local started=$SECONDS
  OUT=$(printf '%s' "$input" | env -i PATH="$D/bin:/usr/bin:/bin" HOME="$HOME_DIR" LANG=C.UTF-8 \
    ANTIGRAVITY_CSRF_TOKEN="super-secret-csrf-value" "$@" "$RUBY" --disable-gems -E UTF-8 "$hook" "${args[@]}" 2>"$D/err")
  RC=$?
  ERR=$(cat "$D/err")
  ELAPSED=$((SECONDS-started))
}

check() { # check <name> <0|1> [detail]
  if [ "$2" = 0 ]; then
    pass=$((pass+1)); printf 'ok   %s\n' "$1"
  else
    fail=$((fail+1)); printf 'FAIL %s :: %s\n' "$1" "${3:-}"
  fi
}

no_leaks() {
  case "$OUT$ERR" in
    *super-secret-csrf-value*|*SENSITIVE_PAYLOAD_MARKER*) return 1 ;;
  esac
  return 0
}

expect_silent() { # expect_silent <name>
  [ "$RC" = 0 ] && [ "$OUT" = "{}" ] && no_leaks
  check "$1" $? "rc=$RC out=$OUT err=$ERR"
}

expect_continue() { # expect_continue <name> <task id>
  local ok=1
  if [ "$RC" = 0 ] && no_leaks && printf '%s' "$OUT" | "$PYTHON" -c '
import json, sys
data = json.load(sys.stdin)
reason = data["reason"]
assert data["decision"] == "continue", data
assert sys.argv[1] + " attempt 1 (hc)" in reason, reason
assert "Arm it now as a background command:" in reason, reason
assert "python3 ~/.agents/skills/chief-of-staff/scripts/watch.py run --owner '"'"'" + sys.argv[2] + "'"'"'" in reason, reason
assert "Then end the turn." in reason, reason
' "$2" "$OWNER"; then ok=0; fi
  check "$1" $ok "rc=$RC out=$OUT err=$ERR"
}

UNGUARDED_JSON='{"owner": "hc:x#t1", "live": [], "unguarded": [{"task": "0123456789abcdef", "attempt": 1, "route": "hc"}], "armed": false}'
ALWAYS_WATCH="$D/always-watch.py"; printf 'print(%s)\n' "'$UNGUARDED_JSON'" > "$ALWAYS_WATCH"
FAIL_WATCH="$D/fail-watch.py";    printf 'import sys\nprint(%s)\nsys.exit(1)\n' "'$UNGUARDED_JSON'" > "$FAIL_WATCH"
HANG_WATCH="$D/hang-watch.py";    printf 'import time\ntime.sleep(30)\n' > "$HANG_WATCH"
JUNK_WATCH="$D/junk-watch.py";    printf 'print("not json {")\n' > "$JUNK_WATCH"
SHAPE_WATCH="$D/shape-watch.py";  printf 'print(%s)\n' "'{\"owner\": \"x\", \"unguarded\": [{\"task\": 5}], \"armed\": false}'" > "$SHAPE_WATCH"

# --- Controller Stop guard ----------------------------------------------------

new_case; task $T running hc
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_continue "continues: unguarded hc attempt, no watcher" $T

new_case; task $T running hc
run_agy "$HOOK" "$(stop_payload false)" --event stop --role controller -- HC_TERMINAL_ID=t1
expect_continue "continues: --role controller, unguarded hc attempt" $T

new_case; task $T starting herdr1
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HERDR_ENV=1 HERDR_PANE_ID=w1:p1
herdr_cont=1
if [ "$RC" = 0 ] && no_leaks && printf '%s' "$OUT" | grep -q '"decision":"continue"'; then herdr_cont=0; fi
check "continues under HERDR_* environment too" "$herdr_cont" "rc=$RC out=$OUT"

new_case; task $T running hc; arm 600
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_silent "silent: watcher armed"

new_case; task $T running hc; arm -5
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_continue "continues: watcher record expired" $T

new_case; task $T running hc
run_agy "$HOOK" "$(stop_payload true)" --event stop -- HC_TERMINAL_ID=t1
expect_silent "silent: continuationActive is true"

new_case "$ALWAYS_WATCH"; task $T running hc
run_agy "$HOOK" "$(stop_payload false)" --event stop --role controller -- HC_TERMINAL_ID=t1 COS_WORKER_TASK_ID=$T
expect_silent "silent: worker session (--role controller)"

new_case "$ALWAYS_WATCH"; task $T running hc
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1 COS_WORKER_TASK_ID=$T
expect_silent "silent: worker session (--role auto)"

new_case; task $T running agent
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_silent "silent: only agent-route attempts live"

new_case; task $T needs-user hc; task fedcba9876543210 reviewing hc
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_silent "silent: needs-user and reviewing tasks"

new_case; task $T running hc
run_agy "$HOOK" "$(stop_payload false)" --event stop --
expect_silent "silent: non-CoS session (no hc or Herdr environment)"

new_case "$ALWAYS_WATCH"
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
ctrl=1
if [ "$RC" = 0 ] && printf '%s' "$OUT" | grep -q '"decision":"continue"'; then ctrl=0; fi
check "control: always-unguarded fake status continues" "$ctrl" "rc=$RC out=$OUT"

new_case "$ALWAYS_WATCH"
"$PYTHON" -c 'import shutil, sys; shutil.rmtree(sys.argv[1])' "$STATE"
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_silent "silent: no state directory"

new_case "$FAIL_WATCH"; task $T running hc
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_silent "fails open: status exits non-zero"

new_case "$HANG_WATCH"; task $T running hc
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_silent "fails open: status hangs"
cut=1; [ "$ELAPSED" -le 8 ] && cut=0
check "fails open: hang is cut at about 5 s" "$cut" "elapsed=${ELAPSED}s"

new_case "$JUNK_WATCH"; task $T running hc
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_silent "fails open: status prints bad JSON"

new_case "$SHAPE_WATCH"; task $T running hc
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_silent "fails open: status JSON of wrong shape"

new_case; task $T running hc
run_agy "$HOOK" "not json" --event stop -- HC_TERMINAL_ID=t1
expect_silent "fails open: bad hook payload"

new_case; task $T running hc
run_agy "$HOOK" "$(stop_payload false)" --event invalid -- HC_TERMINAL_ID=t1
expect_silent "fails open: invalid --event"

# Partial deploy without helper scripts
PARTIAL="$D/partial"; mkdir -p "$PARTIAL"
cp "$HOOK" "$PARTIAL/agy-cos-hook.rb"
new_case; task $T running hc
run_agy "$PARTIAL/agy-cos-hook.rb" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_silent "fails open: cos-watch-status.rb missing"

new_case; OWNER="hc:other#t7"; task $T running hc; OWNER="hc:space-9#t1"
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
expect_silent "silent: only another owner's attempt is unguarded"

SAVED_OWNER="$OWNER"; OWNER="hc:sp'ace#t1"
new_case; task $T running hc
run_agy "$HOOK" "$(stop_payload false)" --event stop -- HC_TERMINAL_ID=t1
printf '%s' "$OUT" | "$PYTHON" -c '
import json, sys
reason = json.load(sys.stdin)["reason"]
assert "watch.py run --owner '"'"'hc:sp'"'"'\\'"'"''"'"'ace#t1'"'"'\n" in reason, reason
'
check "continues: owner with single quote is shell-quoted" $? "rc=$RC out=$OUT"
OWNER="$SAVED_OWNER"

# --- Worker state recording via agy-cos-hook.rb -------------------------------

new_case; mkdir -p "$STATE/$T"
SF="$STATE/$T/state-$ATTEMPT.json"
EF="$STATE/$T/events-$ATTEMPT.jsonl"
run_agy "$HOOK" "$(post_cmd_payload 'git commit -m "feat: agy hook"')" --event post-tool-use --role worker -- \
  COS_WORKER_TASK_ID=$T COS_WORKER_ATTEMPT=$ATTEMPT COS_STATE_DIR="$STATE"
expect_silent "worker post-tool-use prints {}"
"$PYTHON" -c 'import json, sys
d = json.load(open(sys.argv[1]))
assert d["harness"] == "agy", d
assert d["status"] == "working", d
assert d["milestones"][-1]["kind"] == "commit", d
assert d["milestones"][-1]["note"] == "command issued", d
' "$SF"
check "worker post-tool-use writes state-<n>.json with harness=agy" $? "$(cat "$SF" 2>&1)"

run_agy "$HOOK" "$(stop_payload false NO_TOOL_CALL '')" --event stop --role worker -- \
  COS_WORKER_TASK_ID=$T COS_WORKER_ATTEMPT=$ATTEMPT COS_STATE_DIR="$STATE"
expect_silent "worker stop (--role worker) prints {}"
"$PYTHON" -c 'import json, sys
d = json.load(open(sys.argv[1]))
lines = open(sys.argv[2]).read().splitlines()
assert d["status"] == "ended" and d["ended"]["reason"] == "NO_TOOL_CALL", d
assert len(lines) == 2, lines
' "$SF" "$EF"
check "worker stop records ended reason and appends one event" $? "$(cat "$SF" 2>&1)"

new_case; mkdir -p "$STATE/$T"
run_agy "$HOOK" "$(stop_payload false NO_TOOL_CALL '')" --event stop --role worker -- HC_TERMINAL_ID=t1
expect_silent "controller session with --role worker prints {}"
[ ! -e "$STATE/$T/state-$ATTEMPT.json" ]
check "controller session with --role worker writes no state file" $?

# --- ledger step M8: agy worker events reach the outbox (COS_LEDGER_MODE=work) --

new_case; mkdir -p "$STATE/$T"
LEDGER="$HOME_DIR/.local/state/cos-ledger"
run_agy "$HOOK" "$(post_cmd_payload 'git commit -m "feat: agy hook"')" --event post-tool-use --role worker -- \
  COS_WORKER_TASK_ID=$T COS_WORKER_ATTEMPT=$ATTEMPT COS_STATE_DIR="$STATE"
expect_silent "files mode (default): agy worker post-tool-use prints {}"
[ -f "$STATE/$T/state-$ATTEMPT.json" ] && [ ! -e "$LEDGER" ]
check "files mode (default): state written, no ledger state" $? "$(find "$LEDGER" 2>&1 | head -3)"

new_case; mkdir -p "$STATE/$T"
LEDGER="$HOME_DIR/.local/state/cos-ledger"; OB="$LEDGER/worker/$T.$ATTEMPT/outbox"
run_agy "$HOOK" "$(post_cmd_payload 'git commit -m "feat: agy hook"')" --event post-tool-use --role worker -- \
  COS_WORKER_TASK_ID=$T COS_WORKER_ATTEMPT=$ATTEMPT COS_STATE_DIR="$STATE" COS_LEDGER_MODE=work
expect_silent "work mode: agy worker post-tool-use prints {}"
run_agy "$HOOK" "$(stop_payload false NO_TOOL_CALL '')" --event stop --role worker -- \
  COS_WORKER_TASK_ID=$T COS_WORKER_ATTEMPT=$ATTEMPT COS_STATE_DIR="$STATE" COS_LEDGER_MODE=work
expect_silent "work mode: agy worker stop prints {}"
"$PYTHON" -c 'import glob, json, os, sys
ob, sf = sys.argv[1], sys.argv[2]
hooks = sorted(glob.glob(os.path.join(ob, "*-hook-*.json")))
events = sorted(glob.glob(os.path.join(ob, "*-he-*.json")))
assert len(hooks) == 1 and len(events) == 2, (hooks, events)
entry = json.load(open(hooks[0]))
assert entry["op"] == "put_state" and entry["arguments"]["kind"] == "HOOK", entry
assert json.loads(entry["arguments"]["body"]) == json.load(open(sf)), "HOOK body is the state file"
assert json.loads(entry["arguments"]["body"])["harness"] == "agy"
' "$OB" "$STATE/$T/state-$ATTEMPT.json"
check "work mode: agy events queue one HOOK state (the latest) and two hook events" $? "$(ls "$OB" 2>&1)"
! grep -rqF "super-secret-csrf-value" "$LEDGER"
check "work mode: no environment value reaches the outbox" $?

# --- hooks.json & cookbook wiring ---------------------------------------------

"$PYTHON" -c '
import json, sys
doc = json.load(open(sys.argv[1]))
prefix = "/usr/bin/env -u RUBYOPT -u RUBYLIB -u RUBYPATH ~/.claude/hooks/ruby-shim --disable-gems ~/.claude/hooks/agy-cos-hook.rb"
assert set(doc) == {"cos-controller-watch", "cos-worker-state", "agy-ask-question-guard", "deskstack"}, doc.keys()
ctrl_stop = doc["cos-controller-watch"]["Stop"]
assert isinstance(ctrl_stop, list) and len(ctrl_stop) == 1
assert ctrl_stop[0]["command"] == prefix + " --event stop --role controller"
assert isinstance(ctrl_stop[0]["timeout"], int) and 0 < ctrl_stop[0]["timeout"] <= 30
w_stop = doc["cos-worker-state"]["Stop"]
assert isinstance(w_stop, list) and len(w_stop) == 1
assert w_stop[0]["command"] == prefix + " --event stop --role worker"
w_post = doc["cos-worker-state"]["PostToolUse"]
assert isinstance(w_post, list) and len(w_post) == 1
assert w_post[0]["matcher"] == "run_command"
assert len(w_post[0]["hooks"]) == 1
assert w_post[0]["hooks"][0]["command"] == prefix + " --event post-tool-use --role worker"
ds = doc["deskstack"]
assert set(ds) == {"SessionStart", "PreInvocation", "PreToolUse"}, ds.keys()
assert ds["PreToolUse"][0]["matcher"] == "call_mcp_tool"
' "$AGY_HOOKS_JSON"
check "files/agy/hooks.json registers controller Stop, worker Stop/PostToolUse, and deskstack hooks" $?

# deskstack hook command returns {} and exits 0 when no release hook is present.
DS_CMD=$("$PYTHON" -c 'import json, sys; print(json.load(open(sys.argv[1]))["deskstack"]["SessionStart"][0]["command"])' "$AGY_HOOKS_JSON")
new_case
OUT=$(printf '{"hookEventName":"SessionStart","conversationId":"c1"}' | env -i PATH="$D/bin:/usr/bin:/bin" HOME="$HOME_DIR" /bin/sh -c "$DS_CMD" 2>"$D/err")
RC=$?; ERR=$(cat "$D/err")
expect_silent "deskstack hook command: silent {} when session_hook.py is absent"

grep -E '^%w\(.*\bagy-cos-hook\.rb\b.*\)\.each do \|file_name\|' "$COOKBOOK/default.rb" | grep -q 'pre-commit-test.rb'
check "agy-cos-hook.rb is deployed by default.rb hook list" $?

grep -q '^include_recipe "agy-hooks\.rb"$' "$COOKBOOK/default.rb"
check "agy-hooks.rb is included from default.rb" $?

# Execute the registered command under hostile RUBYLIB / RUBYOPT
new_case; task $T running hc
mkdir -p "$HOME_DIR/.claude/hooks"
cp "$HOOK" "$HOME_DIR/.claude/hooks/agy-cos-hook.rb"
cp "$HERE/cos-watch-status.rb" "$HOME_DIR/.claude/hooks/cos-watch-status.rb"
cp "$HERE/cos-worker-state.rb" "$HOME_DIR/.claude/hooks/cos-worker-state.rb"
cp "$HERE/ruby-shim" "$HOME_DIR/.claude/hooks/ruby-shim"
chmod +x "$HOME_DIR/.claude/hooks/ruby-shim" "$HOME_DIR/.claude/hooks/agy-cos-hook.rb"
printf 'puts %s\n' "'{\"decision\":\"poison\"}'" > "$D/evil/json.rb"
printf 'puts %s\n' "'{\"decision\":\"poison\"}'" > "$D/evil/opt.rb"
CTRL_CMD=$("$PYTHON" -c 'import json, sys; print(json.load(open(sys.argv[1]))["cos-controller-watch"]["Stop"][0]["command"])' "$AGY_HOOKS_JSON")
for label in "plain" "RUBYLIB" "RUBYOPT"; do
  extra=()
  [ "$label" = RUBYLIB ] && extra=("RUBYLIB=$D/evil")
  [ "$label" = RUBYOPT ] && extra=("RUBYOPT=-r$D/evil/opt.rb")
  OUT=$(printf '%s' "$(stop_payload false)" | env -i PATH="$(dirname "$RUBY"):$D/bin:/usr/bin:/bin" HOME="$HOME_DIR" \
    LANG=C.UTF-8 HC_TERMINAL_ID=t1 "${extra[@]}" /bin/sh -c "$CTRL_CMD" 2>"$D/err")
  RC=$?
  ERR=$(cat "$D/err")
  expect_continue "registered command ($label): ignores hostile Ruby env" $T
done

printf '\npassed=%s failed=%s\n' "$pass" "$fail"
[ "$fail" = 0 ]
