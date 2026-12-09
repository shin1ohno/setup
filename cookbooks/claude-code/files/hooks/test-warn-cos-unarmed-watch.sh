#!/usr/bin/env bash

# Run the CoS watcher guard hooks (warn-cos-unarmed-watch.rb, Stop, and the CoS
# section of post-compact-remind.rb) under scrubbed environments with a private
# HOME and state directory. The real watch.py answers `status` through a fake
# caller-context helper; fake watch.py copies cover a failing, hanging and
# garbage-printing status. Both polarities are asserted: a no-op hook fails the
# block cases, an always-blocking one fails the silent ones.
#
# Usage: bash test-warn-cos-unarmed-watch.sh <warn-cos-unarmed-watch.rb> <post-compact-remind.rb> <watch.py>

set -uo pipefail
STOP_HOOK="${1:?path to warn-cos-unarmed-watch.rb}"
COMPACT_HOOK="${2:?path to post-compact-remind.rb}"
WATCH_SRC="${3:?path to watch.py}"
RUBY="${RUBY:-$(ruby -e 'print RbConfig.ruby')}"
PYTHON="$(command -v python3)"
D=$(mktemp -d)
SLEEPERS=()
cleanup() {
  local pid
  for pid in "${SLEEPERS[@]}"; do kill "$pid" 2>/dev/null; done
  rm -rf "$D"
}
trap cleanup EXIT
pass=0; fail=0
OWNER="hc:space-9#t1"
# Portable digest: sha256sum is not on a stock macOS.
key_of() { "$PYTHON" -c 'import hashlib, sys; print(hashlib.sha256(sys.argv[1].encode()).hexdigest()[:16])' "$1"; }

mkdir -p "$D/bin"
ln -s "$PYTHON" "$D/bin/python3"
cat > "$D/bin/hc" <<'FAKE'
#!/bin/sh
echo '{"address":"t5","state":"live","status":{"state":"working"}}'
FAKE
chmod +x "$D/bin/hc"

CASE=0
new_case() { # new_case [watch.py source] -> fresh HOME and state directory
  CASE=$((CASE+1))
  HOME_DIR="$D/home$CASE"
  STATE="$HOME_DIR/.local/state/chief-of-staff"
  mkdir -p "$STATE" "$HOME_DIR/.agents/skills/chief-of-staff/scripts" "$HOME_DIR/.agents/skills/herdr"
  cp "${1:-$WATCH_SRC}" "$HOME_DIR/.agents/skills/chief-of-staff/scripts/watch.py"
  # watch.py reads the ledger through ledger_store.py, deployed beside it.
  cp "$(dirname "$WATCH_SRC")/ledger_store.py" "$HOME_DIR/.agents/skills/chief-of-staff/scripts/ledger_store.py"
  printf 'import json\nprint(json.dumps({"verified": True, "owner": "%s"}))\n' "$OWNER" \
    > "$HOME_DIR/.agents/skills/herdr/caller-context.py"
}

task() { # task <id> <state> <route>
  mkdir -p "$STATE/$1"
  printf '{"id":"%s","owner":"%s","state":"%s","attempts":[{"number":1,"route":"%s","pane":"t5"}],"history":[]}' \
    "$1" "$OWNER" "$2" "$3" > "$STATE/$1/task.json"
}

arm() { # arm <expires-in-seconds> ; a watcher record naming a live pid
  sleep 60 & SLEEPERS+=($!)
  mkdir -p "$STATE/watchers"
  local expires
  expires=$("$PYTHON" -c 'import datetime,sys; print((datetime.datetime.now(datetime.timezone.utc)+datetime.timedelta(seconds=int(sys.argv[1]))).isoformat())' "$1")
  printf '{"owner":"%s","pid":%s,"started_at":"x","expires_at":"%s","tasks":[]}' \
    "$OWNER" "${SLEEPERS[-1]}" "$expires" > "$STATE/watchers/$(key_of "$OWNER").json"
}

payload() { # payload [stop_hook_active]
  printf '{"session_id":"s","transcript_path":"/none","cwd":"/tmp","hook_event_name":"Stop","stop_hook_active":%s}' "${1:-false}"
}

run_hook() { # run_hook <hook> <stdin> KEY=VALUE... ; scrubbed env plus the given variables
  local hook="$1" input="$2"; shift 2
  local started=$SECONDS
  OUT=$(printf '%s' "$input" | env -i PATH="$D/bin:/usr/bin:/bin" HOME="$HOME_DIR" LANG=C.UTF-8 \
    "$@" "$RUBY" "$hook" 2>&1)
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

expect_block() { # expect_block <name> <task id>
  local ok=1
  if [ "$RC" = 0 ] && printf '%s' "$OUT" | "$PYTHON" -c '
import json, sys
data = json.load(sys.stdin)
reason = data["reason"]
assert data["decision"] == "block", data
assert sys.argv[1] + " attempt 1 (hc)" in reason, reason
assert "python3 ~/.agents/skills/chief-of-staff/scripts/watch.py run --owner '"'"'" + sys.argv[2] + "'"'"'" in reason, reason
assert "run_in_background" in reason and "end the turn" in reason, reason
' "$2" "$OWNER"; then ok=0; fi
  check "$1" $ok "rc=$RC out=$OUT"
}

# Unguarded and unarmed JSON: a hook that skipped one of its guards would block on it.
UNGUARDED_JSON='{"owner": "hc:x#t1", "live": [], "unguarded": [{"task": "0123456789abcdef", "attempt": 1, "route": "hc"}], "armed": false}'
ALWAYS_WATCH="$D/always-watch.py"; printf 'print(%s)\n' "'$UNGUARDED_JSON'" > "$ALWAYS_WATCH"
FAIL_WATCH="$D/fail-watch.py";  printf 'import sys\nprint(%s)\nsys.exit(1)\n' "'$UNGUARDED_JSON'" > "$FAIL_WATCH"
HANG_WATCH="$D/hang-watch.py";  printf 'import time\ntime.sleep(30)\n' > "$HANG_WATCH"
JUNK_WATCH="$D/junk-watch.py";  printf 'print("not json {")\n' > "$JUNK_WATCH"
SHAPE_WATCH="$D/shape-watch.py"; printf 'print(%s)\n' "'{\"owner\": \"x\", \"unguarded\": [{\"task\": 5}], \"armed\": false}'" > "$SHAPE_WATCH"
T=0123456789abcdef

# --- Stop hook ----------------------------------------------------------------

new_case; task $T running hc
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
expect_block "blocks: unguarded hc attempt, no watcher" $T

new_case; task $T starting herdr1
run_hook "$STOP_HOOK" "$(payload)" HERDR_ENV=1 HERDR_PANE_ID=w1:p1
herdr_block=1
if [ "$RC" = 0 ] && printf '%s' "$OUT" | grep -q '"decision":"block"'; then herdr_block=0; fi
check "blocks under a HERDR_* environment too" "$herdr_block" "rc=$RC out=$OUT"

new_case; task $T running hc; arm 600
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
expect_silent "silent: watcher armed"

new_case; task $T running hc; arm -5
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
expect_block "blocks: watcher record expired" $T

new_case; task $T running hc
run_hook "$STOP_HOOK" "$(payload true)" HC_TERMINAL_ID=t1
expect_silent "silent: stop_hook_active"

new_case; task $T running agent
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
expect_silent "silent: only agent-route attempts live"

new_case; task $T needs-user hc; task fedcba9876543210 reviewing hc
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
expect_silent "silent: needs-user and reviewing tasks"

new_case; task $T running hc
run_hook "$STOP_HOOK" "$(payload)"
expect_silent "silent: no hc or Herdr environment"

new_case; task $T running hc
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1 COS_WORKER_TASK_ID=$T
expect_silent "silent: worker session"

new_case "$ALWAYS_WATCH"
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
control=1
if [ "$RC" = 0 ] && printf '%s' "$OUT" | grep -q '"decision":"block"'; then control=0; fi
check "control: the always-unguarded fake status blocks" "$control" "rc=$RC out=$OUT"

new_case "$ALWAYS_WATCH"; rm -rf "$STATE"
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
expect_silent "silent: no state directory"

new_case "$FAIL_WATCH"; task $T running hc
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
expect_silent "fails open: status exits non-zero"

new_case "$HANG_WATCH"; task $T running hc
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
expect_silent "fails open: status hangs"
cut=1; [ "$ELAPSED" -le 8 ] && cut=0
check "fails open: hang is cut at about 5 s" "$cut" "elapsed=${ELAPSED}s"

new_case "$JUNK_WATCH"; task $T running hc
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
expect_silent "fails open: status prints bad JSON"

new_case "$SHAPE_WATCH"; task $T running hc
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
expect_silent "fails open: status JSON of the wrong shape"

new_case; task $T running hc
run_hook "$STOP_HOOK" "not json" HC_TERMINAL_ID=t1
expect_silent "fails open: bad hook payload"

# A partial deploy: the hook without its cos-watch-status.rb helper.
PARTIAL="$D/partial"; mkdir -p "$PARTIAL"
cp "$STOP_HOOK" "$PARTIAL/warn-cos-unarmed-watch.rb"; cp "$COMPACT_HOOK" "$PARTIAL/post-compact-remind.rb"
new_case; task $T running hc
run_hook "$PARTIAL/warn-cos-unarmed-watch.rb" "$(payload)" HC_TERMINAL_ID=t1
expect_silent "fails open: helper file missing"

new_case; OWNER="hc:other#t7"; task $T running hc; OWNER="hc:space-9#t1"
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
expect_silent "silent: only another owner's attempt is unguarded"

# The arm command shell-quotes the owner: a single quote becomes '\''.
SAVED_OWNER="$OWNER"; OWNER="hc:sp'ace#t1"
new_case; task $T running hc
run_hook "$STOP_HOOK" "$(payload)" HC_TERMINAL_ID=t1
printf '%s' "$OUT" | "$PYTHON" -c '
import json, sys
reason = json.load(sys.stdin)["reason"]
assert "watch.py run --owner '"'"'hc:sp'"'"'\\'"'"''"'"'ace#t1'"'"'\n" in reason, reason
'
check "blocks: owner with a single quote is shell-quoted" $? "rc=$RC out=$OUT"
OWNER="$SAVED_OWNER"

# --- post-compact CoS section --------------------------------------------------

new_case
run_hook "$COMPACT_HOOK" ""
BASE="$OUT"
printf '%s' "$BASE" | grep -q '^REMINDER after compaction'; check "post-compact: base reminder printed" $? "$BASE"

new_case; task $T running hc
run_hook "$COMPACT_HOOK" "" HC_TERMINAL_ID=t1
{ [ "${OUT#"$BASE"}" != "$OUT" ] && printf '%s' "$OUT" | grep -q "^CoS: live worker attempts owned by $OWNER: $T attempt 1 (hc)" \
  && printf '%s' "$OUT" | grep -q 'Arm the watcher before writing any reply' \
  && printf '%s' "$OUT" | grep -qF "python3 ~/.agents/skills/chief-of-staff/scripts/watch.py run --owner '$OWNER'"; }
check "post-compact: CoS section when unguarded" $? "$OUT"

new_case; task $T running hc; arm 600
run_hook "$COMPACT_HOOK" "" HC_TERMINAL_ID=t1
[ "$RC" = 0 ] && [ "$OUT" = "$BASE" ]
check "post-compact: base text only (watcher armed)" $? "rc=$RC out=$OUT"

new_case; task $T running hc
run_hook "$PARTIAL/post-compact-remind.rb" "" HC_TERMINAL_ID=t1
[ "$RC" = 0 ] && [ "$OUT" = "$BASE" ]
check "post-compact: base text only (helper file missing)" $? "rc=$RC out=$OUT"

for spec in "agent-only:running agent:" "needs-user:needs-user hc:" "no-env:running hc:none" \
            "fail:running hc:$FAIL_WATCH" "hang:running hc:$HANG_WATCH" "junk:running hc:$JUNK_WATCH"; do
  name=${spec%%:*}; rest=${spec#*:}; states=${rest%%:*}; source=${rest#*:}
  state=${states% *}; route=${states#* }
  if [ "$source" = none ] || [ -z "$source" ]; then new_case; else new_case "$source"; fi
  task "$T" "$state" "$route"
  if [ "$source" = none ]; then run_hook "$COMPACT_HOOK" ""; else run_hook "$COMPACT_HOOK" "" HC_TERMINAL_ID=t1; fi
  [ "$RC" = 0 ] && [ "$OUT" = "$BASE" ] && [ "$ELAPSED" -le 8 ]
  check "post-compact: base text only ($name)" $? "rc=$RC elapsed=${ELAPSED}s out=$OUT"
done

echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
