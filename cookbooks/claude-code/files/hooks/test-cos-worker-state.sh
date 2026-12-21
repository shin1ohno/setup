#!/usr/bin/env bash

# Black-box tests for hooks/cos-worker-state.rb.  Each case runs the hook under
# a scrubbed environment with a host-shaped payload on stdin (field names from
# the Claude Code 2.1.330 hook input schemas) against a throwaway state
# directory, then asserts what state-<n>.json and events-<n>.jsonl hold.
#
# Both polarities are covered on purpose: a no-op fails the recording cases, a
# version that writes without its variables, creates the task directory or
# follows a symlink fails the inert and refusal cases, and a version that copies
# worker text verbatim fails the cleaning cases.  The last section checks the
# settings.json and cookbook wiring and runs the registered command under
# environments that try to change what Ruby loads.
#
# Usage: bash test-cos-worker-state.sh <path-to-hook.rb> [settings.json]

set -uo pipefail
HOOK="${1:?path to cos-worker-state.rb}"
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SETTINGS="${2:-$HERE/../settings.json}"
COOKBOOK="$HERE/../.."
# Resolved before HOME changes: a version-manager shim breaks under a throwaway HOME.
RUBY="${RUBY:-$(ruby -e 'print RbConfig.ruby')}"
D=$(mktemp -d)
trap 'chmod -R u+w "$D"; rm -rf "$D"' EXIT
pass=0; fail=0

TASK=0123456789abcdef
ATTEMPT=2
mkdir -p "$D/home" "$D/evil"

check() { # check <name> <condition result 0|1> [detail]
  if [ "$2" = 0 ]; then
    pass=$((pass+1)); printf 'ok   %s\n' "$1"
  else
    fail=$((fail+1)); printf 'FAIL %s :: %s\n' "$1" "${3:-}"
  fi
}

CASE=0
new_case() { # new_case -> fresh state dir with the task directory
  CASE=$((CASE+1))
  STATE="$D/state$CASE"
  mkdir -p "$STATE/$TASK"
  SF="$STATE/$TASK/state-$ATTEMPT.json"
  EF="$STATE/$TASK/events-$ATTEMPT.jsonl"
}

hook() { # hook <payload> KEY=VALUE... ; runs the hook with only those variables set
  local payload=$1; shift
  printf '%s' "$payload" | env -i PATH=/usr/bin:/bin HOME="$D/home" "$@" \
    "$RUBY" --disable-gems -E UTF-8 "$HOOK" >"$D/out" 2>"$D/err"
  HOOK_RC=$?
  HOOK_OUT=$(cat "$D/out")
}

fire() { # fire <payload> [KEY=VALUE overrides...] ; with the valid worker env
  local payload=$1; shift
  hook "$payload" "COS_WORKER_TASK_ID=$TASK" "COS_WORKER_ATTEMPT=$ATTEMPT" "COS_STATE_DIR=$STATE" "$@"
}

# The expression is always a literal written in this file, never data.
jget() { # jget <file> <ruby expression over d> ; prints the value, "ERR" if unreadable
  "$RUBY" -rjson -e 'd = JSON.parse(File.read(ARGV[0])); v = eval(ARGV[1]); print(v.is_a?(String) ? v : JSON.generate(v))' \
    "$1" "$2" 2>/dev/null || printf 'ERR'
}

files_in() { find "$1" -type f -o -type l 2>/dev/null | wc -l | tr -d ' '; }

quiet() { [ "$HOOK_RC" = 0 ] && [ -z "$HOOK_OUT" ]; }

PR_BASH='{"session_id":"3f1c0d2e-5a4b-4c3d-9e8f-001122334455","transcript_path":"/tmp/none.jsonl","cwd":"/tmp","permission_mode":"default","hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"git push origin feat/x","description":"Push"},"permission_suggestions":[]}'
NOTE_PERM='{"session_id":"3f1c0d2e-5a4b-4c3d-9e8f-001122334455","hook_event_name":"Notification","message":"Claude needs your permission to use Bash","notification_type":"permission_prompt"}'
NOTE_IDLE='{"session_id":"3f1c0d2e-5a4b-4c3d-9e8f-001122334455","hook_event_name":"Notification","message":"Claude is waiting for your input","notification_type":"idle_prompt"}'
STOP_FAIL='{"session_id":"3f1c0d2e-5a4b-4c3d-9e8f-001122334455","hook_event_name":"StopFailure","error":"rate_limit","error_details":"429 Too Many Requests"}'
SESSION_END='{"session_id":"3f1c0d2e-5a4b-4c3d-9e8f-001122334455","hook_event_name":"SessionEnd","reason":"prompt_input_exit"}'
bash_ok() { # bash_ok <command> <stdout> ; a PostToolUse(Bash) payload
  "$RUBY" -rjson -e 'print JSON.generate("session_id" => "3f1c0d2e-5a4b-4c3d-9e8f-001122334455", "hook_event_name" => "PostToolUse",
    "tool_name" => "Bash", "tool_input" => {"command" => ARGV[0]}, "tool_use_id" => "toolu_01",
    "tool_response" => {"stdout" => ARGV[1], "stderr" => "", "interrupted" => false, "isImage" => false})' "$1" "$2"
}
bash_fail() { # bash_fail <command> <error> ; a PostToolUseFailure(Bash) payload
  "$RUBY" -rjson -e 'print JSON.generate("session_id" => "3f1c0d2e-5a4b-4c3d-9e8f-001122334455", "hook_event_name" => "PostToolUseFailure",
    "tool_name" => "Bash", "tool_input" => {"command" => ARGV[0]}, "tool_use_id" => "toolu_02", "error" => ARGV[1], "is_interrupt" => false)' "$1" "$2"
}

# --- inert outside a CoS worker ----------------------------------------------

new_case
hook "$PR_BASH"
[ "$(files_in "$STATE")" = 0 ] && quiet; check "no CoS variables: no files" $? "files=$(files_in "$STATE") rc=$HOOK_RC"

new_case
hook "$PR_BASH" "COS_WORKER_TASK_ID=$TASK" "COS_STATE_DIR=$STATE"
[ "$(files_in "$STATE")" = 0 ] && quiet; check "missing COS_WORKER_ATTEMPT: no files" $?

new_case
hook "$PR_BASH" "COS_WORKER_ATTEMPT=$ATTEMPT" "COS_STATE_DIR=$STATE"
[ "$(files_in "$STATE")" = 0 ] && quiet; check "missing COS_WORKER_TASK_ID: no files" $?

NL=$'\n'
for v in '../escape' '0123456789ABCDEF' '0123456789abcde' '0123456789abcdef0' "0123456789abcdef${NL}" '$(touch PWNED)'; do
  new_case; mkdir -p "$STATE/$v" 2>/dev/null
  fire "$PR_BASH" "COS_WORKER_TASK_ID=$v"
  [ "$(files_in "$STATE")" = 0 ] && quiet; rc=$?; check "bad task id $(printf '%q' "$v"): no files" $rc "files=$(files_in "$STATE")"
done
for v in 0 01 1000 x "2${NL}"; do
  new_case
  fire "$PR_BASH" "COS_WORKER_ATTEMPT=$v"
  [ "$(files_in "$STATE")" = 0 ] && quiet; rc=$?; check "bad attempt $(printf '%q' "$v"): no files" $rc
done
new_case
fire "$PR_BASH" "COS_STATE_DIR=relative/dir"
[ "$(files_in "$STATE")" = 0 ] && quiet; check "relative COS_STATE_DIR: no files" $?
[ ! -e PWNED ]; check "nothing was executed from a value" $?

CASE=$((CASE+1)); STATE="$D/state$CASE"; mkdir -p "$STATE"
fire "$PR_BASH"
[ ! -e "$STATE/$TASK" ] && quiet; check "missing task directory: not created" $? "$(ls -la "$STATE")"

CASE=$((CASE+1)); STATE="$D/state$CASE"; mkdir -p "$STATE" "$D/elsewhere$CASE"; ln -s "$D/elsewhere$CASE" "$STATE/$TASK"
fire "$PR_BASH"
[ "$(files_in "$D/elsewhere$CASE")" = 0 ] && quiet; check "symlinked task directory: nothing written" $?

# --- ledger root without COS_STATE_DIR (plan-v2 4.4, step S6) -----------------

# The HOME layouts of the ledger move. The state file must land in the task
# directory of the ledger deskstack's ledger_store finds, and nowhere else. A
# hook pinned to ~/.local/state/chief-of-staff fails "new only" and "named"; one
# that skips the client config fails "named"; one that skips the two-place check
# writes in "two ledgers" or "dangling".
LCASE=0
layout() { # layout <name> -> fresh HOME $LHOME; $LTASK is the task directory the hook must use ("" for none)
  LCASE=$((LCASE+1)); LHOME="$D/lhome$LCASE"; local st="$LHOME/.local/state"
  mkdir -p "$st"
  case "$1" in
    legacy)   mkdir -p "$st/chief-of-staff/$TASK"; LTASK="$st/chief-of-staff/$TASK" ;;
    aliased)  mkdir -p "$st/chief-of-staff/$TASK" "$st/deskstack"; ln -s ../chief-of-staff "$st/deskstack/ledger"
              LTASK="$st/chief-of-staff/$TASK" ;;
    moved)    mkdir -p "$st/deskstack/ledger/$TASK"; ln -s deskstack/ledger "$st/chief-of-staff"
              LTASK="$st/deskstack/ledger/$TASK" ;;
    new-only) mkdir -p "$st/deskstack/ledger/$TASK"; LTASK="$st/deskstack/ledger/$TASK" ;;
    named)    mkdir -p "$st/chief-of-staff/$TASK" "$LHOME/elsewhere/$TASK" "$LHOME/.config/cos-ledger"
              printf '{"schema": 1, "ledger_root": "%s"}\n' "$LHOME/elsewhere" > "$LHOME/.config/cos-ledger/config.json"
              LTASK="$LHOME/elsewhere/$TASK" ;;
    two)      mkdir -p "$st/chief-of-staff/$TASK" "$st/deskstack/ledger/$TASK"; LTASK="" ;;
    dangling) mkdir -p "$st/chief-of-staff/$TASK" "$st/deskstack"; ln -s ../nowhere "$st/deskstack/ledger"; LTASK="" ;;
    bad-conf) mkdir -p "$st/chief-of-staff/$TASK" "$LHOME/.config/cos-ledger"
              printf '{"ledger_root": ' > "$LHOME/.config/cos-ledger/config.json"; LTASK="" ;;
  esac
}
written_in() { # written_in <home> ; every state-<n>.json under it, one path per line
  find "$1" -name "state-$ATTEMPT.json" -type f 2>/dev/null | sort
}

for name in legacy aliased moved new-only named; do
  layout "$name"
  hook "$PR_BASH" "HOME=$LHOME" "COS_WORKER_TASK_ID=$TASK" "COS_WORKER_ATTEMPT=$ATTEMPT"
  [ "$(written_in "$LHOME")" = "$LTASK/state-$ATTEMPT.json" ] \
    && [ "$(jget "$LTASK/state-$ATTEMPT.json" 'd["status"]')" = blocked ] && quiet
  check "no COS_STATE_DIR, layout $name: the state lands in the located ledger only" $? "written=$(written_in "$LHOME")"
done
for name in two dangling bad-conf; do
  layout "$name"
  hook "$PR_BASH" "HOME=$LHOME" "COS_WORKER_TASK_ID=$TASK" "COS_WORKER_ATTEMPT=$ATTEMPT"
  [ -z "$(written_in "$LHOME")" ] && quiet; check "no COS_STATE_DIR, layout $name: refused, nothing written" $? \
    "written=$(written_in "$LHOME") out=$HOOK_OUT"
done
layout aliased
hook "$PR_BASH" "HOME=$LHOME" "COS_WORKER_TASK_ID=$TASK" "COS_WORKER_ATTEMPT=$ATTEMPT" \
  "COS_STATE_DIR=$LHOME/.local/state/chief-of-staff"
[ "$(written_in "$LHOME")" = "$LTASK/state-$ATTEMPT.json" ] && quiet
check "COS_STATE_DIR naming the old place is still accepted" $? "written=$(written_in "$LHOME")"
layout new-only; mkdir -p "$D/given$LCASE/$TASK"
hook "$PR_BASH" "HOME=$LHOME" "COS_WORKER_TASK_ID=$TASK" "COS_WORKER_ATTEMPT=$ATTEMPT" "COS_STATE_DIR=$D/given$LCASE"
[ -f "$D/given$LCASE/$TASK/state-$ATTEMPT.json" ] && [ -z "$(written_in "$LHOME")" ] && quiet
check "COS_STATE_DIR wins over the located ledger" $? "written=$(written_in "$LHOME")"

# --- dialogs ------------------------------------------------------------------

new_case
fire "$PR_BASH"
[ "$(jget "$SF" 'd["status"]')" = blocked ] && [ "$(jget "$SF" 'd["blocked"]["tool"]')" = Bash ] \
  && [ "$(jget "$SF" 'd["blocked"]["command"]')" = "git push origin feat/x" ] && quiet
check "PermissionRequest: blocked with the exact command" $? "$(cat "$SF" 2>&1) out=$HOOK_OUT"
[ "$(jget "$SF" 'd["task_id"]')" = "$TASK" ] && [ "$(jget "$SF" 'd["attempt"]')" = 2 ] \
  && [ "$(jget "$SF" 'd["session_id"]')" = 3f1c0d2e-5a4b-4c3d-9e8f-001122334455 ]
check "state names the task, attempt and session" $?
[ "$(stat -c %a "$SF" 2>/dev/null || stat -f %Lp "$SF")" = 600 ]; check "state file is private (0600)" $?
[ "$(wc -l < "$EF" | tr -d ' ')" = 1 ] && [ "$(jget "$EF" 'd["event"]')" = PermissionRequest ]
check "one event line appended" $? "$(cat "$EF" 2>&1)"
fire "$NOTE_PERM"
[ "$(jget "$SF" 'd["blocked"]["command"]')" = "git push origin feat/x" ] && [ "$(wc -l < "$EF" | tr -d ' ')" = 2 ]
check "a later permission notice keeps the exact command" $? "$(cat "$SF")"

new_case
fire "$NOTE_PERM"
[ "$(jget "$SF" 'd["status"]')" = blocked ] && [ "$(jget "$SF" 'd["blocked"]["tool"]')" = Bash ] \
  && [ "$(jget "$SF" 'd["blocked"]["command"]')" = null ]
check "permission notice alone: blocked, tool from the message" $? "$(cat "$SF")"

new_case
fire '{"session_id":"3f1c0d2e-5a4b-4c3d-9e8f-001122334455","hook_event_name":"PermissionRequest","tool_name":"AskUserQuestion","tool_input":{"questions":[{"question":"Which branch should I push?","header":"Branch","options":[]}]}}'
[ "$(jget "$SF" 'd["status"]')" = asking ] && [ "$(jget "$SF" 'd["asking"]["question"]')" = "Which branch should I push?" ] \
  && [ "$(jget "$SF" 'd["blocked"]')" = null ]
check "AskUserQuestion: asking with the question" $? "$(cat "$SF")"

new_case
fire '{"session_id":"3f1c0d2e-5a4b-4c3d-9e8f-001122334455","hook_event_name":"Notification","message":"MCP server wants input","notification_type":"elicitation_dialog"}'
[ "$(jget "$SF" 'd["status"]')" = asking ]; check "elicitation notice: asking" $? "$(cat "$SF")"

new_case
fire "$PR_BASH"; fire "$NOTE_IDLE"
[ "$(jget "$SF" 'd["status"]')" = idle ] && [ "$(jget "$SF" 'd["blocked"]')" = null ]
check "idle prompt after a dialog: idle, dialog cleared" $? "$(cat "$SF")"

new_case
fire '{"hook_event_name":"Notification","message":"Signed in","notification_type":"auth_success"}'
[ "$(jget "$SF" 'd["status"]')" = null ] && [ "$(wc -l < "$EF" | tr -d ' ')" = 1 ]
check "other notices are logged without a status" $? "$(cat "$SF")"

# --- errors and ends ----------------------------------------------------------

new_case
fire "$STOP_FAIL"
[ "$(jget "$SF" 'd["status"]')" = error ] && [ "$(jget "$SF" 'd["error"]["message"]')" = rate_limit ] \
  && [ "$(jget "$SF" 'd["error"]["details"]')" = "429 Too Many Requests" ] && quiet
check "StopFailure: error with its class and details" $? "$(cat "$SF")"
fire "$NOTE_IDLE"
[ "$(jget "$SF" 'd["status"]')" = error ]; check "a later idle prompt keeps the error" $? "$(cat "$SF")"

new_case
fire "$SESSION_END"
[ "$(jget "$SF" 'd["status"]')" = ended ] && [ "$(jget "$SF" 'd["ended"]["reason"]')" = prompt_input_exit ]
check "SessionEnd: ended with the reason" $? "$(cat "$SF")"

# --- milestones from Bash -----------------------------------------------------

new_case
fire "$PR_BASH"
fire "$(bash_ok 'git add a && git commit -m "x: y"' "$(printf '[feat/x 1a2b3c4] chief-of-staff: record worker state\n 2 files changed')")"
[ "$(jget "$SF" 'd["status"]')" = working ] && [ "$(jget "$SF" 'd["blocked"]')" = null ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["kind"]')" = commit ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["sha"]')" = 1a2b3c4 ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["subject"]')" = "chief-of-staff: record worker state" ]
check "git commit: working, subject and sha from the output" $? "$(cat "$SF")"

new_case
fire "$(bash_ok "$(printf "git commit -F - <<'EOF'\nhooks: heredoc subject\n\nbody\nEOF")" '')"
[ "$(jget "$SF" 'd["milestones"][-1]["subject"]')" = "hooks: heredoc subject" ]
check "git commit without output: subject from the heredoc" $? "$(cat "$SF")"

new_case
fire "$(bash_ok 'gh pr create --base main --title t --body-file -' "$(printf 'Creating pull request\nhttps://github.com/o/r/pull/1234\n')")"
[ "$(jget "$SF" 'd["milestones"][-1]["kind"]')" = pr ] && [ "$(jget "$SF" 'd["milestones"][-1]["url"]')" = https://github.com/o/r/pull/1234 ]
check "gh pr create: the PR URL" $? "$(cat "$SF")"

new_case
fire "$(bash_fail 'bash cookbooks/claude-code/files/hooks/test-cos-worker-state.sh x.rb' "$(printf 'Exit code 3\nFAIL something')")"
[ "$(jget "$SF" 'd["milestones"][-1]["kind"]')" = test-failed ] && [ "$(jget "$SF" 'd["milestones"][-1]["exit_code"]')" = 3 ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["command"]')" = "bash cookbooks/claude-code/files/hooks/test-cos-worker-state.sh x.rb" ]
check "failing test command: command and exit code" $? "$(cat "$SF")"

new_case
fire "$(bash_fail 'ls /nope' 'Exit code 2')"
fire "$(bash_ok 'cargo test' 'test result: ok')"
fire "$(bash_ok 'git status' '[feat/x 1a2b3c4] not a commit')"
[ "$(jget "$SF" 'd["milestones"].size')" = 0 ] && [ "$(jget "$SF" 'd["status"]')" = working ]
check "a failing non-test, a passing test and git status are no milestones" $? "$(cat "$SF")"

new_case
fire '{"hook_event_name":"PostToolUse","tool_name":"Edit","tool_input":{"file_path":"/x"},"tool_response":{}}'
[ "$(files_in "$STATE")" = 0 ] && quiet; check "a non-Bash PostToolUse writes nothing" $?
fire '{"hook_event_name":"Stop","stop_hook_active":false,"last_assistant_message":"done"}'
[ "$(files_in "$STATE")" = 0 ]; check "an unregistered event writes nothing" $?

new_case
for i in $(seq 1 25); do
  fire "$(bash_ok "git commit -m m$i" "[main abc$(printf '%04d' "$i")] subject $i")"
done
[ "$(jget "$SF" 'd["milestones"].size')" = 20 ] && [ "$(jget "$SF" 'd["milestones"][0]["subject"]')" = "subject 6" ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["subject"]')" = "subject 25" ]
check "milestones keep the last 20" $? "size=$(jget "$SF" 'd["milestones"].size')"

new_case
for i in $(seq 1 10); do
  ( fire "$(bash_ok "git commit -m p$i" "[main def$(printf '%04d' "$i")] parallel $i")" ) &
done
wait
[ "$(jget "$SF" 'd["milestones"].size')" = 10 ] && [ "$(wc -l < "$EF" | tr -d ' ')" = 10 ]
check "10 concurrent events lose no milestone" $? "size=$(jget "$SF" 'd["milestones"].size') events=$(wc -l < "$EF")"
[ "$(find "$STATE/$TASK" -name '.*tmp' | wc -l | tr -d ' ')" = 0 ]; check "no temp files are left behind" $?

# --- worker text is cleaned ---------------------------------------------------

new_case
fire '{"hook_event_name":"PermissionRequest","tool_name":"Bash","tool_input":{"command":"git push\u001b[31m origin\u0007 main\u202e\u2066\u200b\u0000\nrm -rf x\u001b]0;title\u0007\u0085done\uDB40\uDC41"}}'
got=$(jget "$SF" 'd["blocked"]["command"]')
[ "$got" = "git push origin main rm -rf x done" ]; check "escapes, controls, bidi and zero-width removed; newline is a space" $? "got=$(printf '%q' "$got")"
"$RUBY" -rjson -e '
  walk = ->(v) { v.is_a?(Hash) ? v.values.flat_map(&walk) : v.is_a?(Array) ? v.flat_map(&walk) : [v] }
  bad = /[\u0000-\u001f\u007f-\u009f\u061c\u200b-\u200f\u202a-\u202e\u2060-\u2069\ufeff\u{e0000}-\u{e007f}]/
  exit(walk.(JSON.parse(File.read(ARGV[0]))).grep(String).none? { |s| s.match?(bad) } ? 0 : 1)' "$SF"
check "no control or bidi character anywhere in the state file" $?

new_case
long=$("$RUBY" -e 'print "x" + "\u3042" * 200')
fire "$("$RUBY" -rjson -e 'print JSON.generate("hook_event_name" => "PermissionRequest", "tool_name" => "Bash", "tool_input" => {"command" => ARGV[0]})' "$long")"
"$RUBY" -rjson -e 'c = JSON.parse(File.read(ARGV[0]))["blocked"]["command"]; exit(c.bytesize <= 300 && c.valid_encoding? && c.bytesize >= 295 && c.end_with?("\u3042") ? 0 : 1)' "$SF"
check "a long value is cut to 300 bytes on a character boundary" $? "$(jget "$SF" 'd["blocked"]["command"].bytesize')"

# --- refusals and caps --------------------------------------------------------

new_case
printf 'keep' > "$STATE/victim"; ln -s "$STATE/victim" "$SF"
fire "$PR_BASH"
[ -L "$SF" ] && [ "$(cat "$STATE/victim")" = keep ] && quiet; check "symlinked state file: refused, target untouched" $? "$(ls -la "$STATE/$TASK")"

new_case
printf 'keep' > "$STATE/victim"; ln -s "$STATE/victim" "$EF"
fire "$PR_BASH"
[ -L "$EF" ] && [ "$(cat "$STATE/victim")" = keep ]; check "symlinked event log: refused, target untouched" $?

new_case
"$RUBY" -e 'File.write(ARGV[0], ("x" * 1023 + "\n") * 255 + "x" * 1000 + "\n")' "$EF"
before=$(wc -c < "$EF" | tr -d ' ')
fire "$PR_BASH"
after=$(wc -c < "$EF" | tr -d ' ')
[ "$before" = "$after" ] && [ "$(jget "$SF" 'd["status"]')" = blocked ]
check "event log stops at 256 KiB while the state still updates" $? "before=$before after=$after"
new_case
"$RUBY" -e 'File.write(ARGV[0], "x" * (200 * 1024))' "$EF"
fire "$PR_BASH"
[ "$(wc -c < "$EF" | tr -d ' ')" -gt $((200 * 1024)) ]; check "event log under the cap still grows" $?

# --- never fails the worker's turn --------------------------------------------

for p in 'not json' '' '[]' '{"hook_event_name":42}'; do
  new_case
  fire "$p"
  quiet && [ "$(files_in "$STATE")" = 0 ]; rc=$?; check "stdin $(printf '%q' "$p"): exit 0, no output, no files" $rc "rc=$HOOK_RC out=$HOOK_OUT"
done
new_case
printf '{not json' > "$SF"
fire "$PR_BASH"
[ "$(jget "$SF" 'd["status"]')" = blocked ] && quiet; check "a corrupt state file is replaced" $?

new_case
chmod 555 "$STATE/$TASK"
fire "$PR_BASH"
chmod 755 "$STATE/$TASK"
[ "$HOOK_RC" = 0 ] && [ -z "$HOOK_OUT" ]; check "unwritable task dir: exit 0, no stdout" $? "rc=$HOOK_RC out=$HOOK_OUT"

# --- wiring -------------------------------------------------------------------

WIRING=$("$RUBY" -rjson -e '
  hooks = JSON.parse(File.read(ARGV[0]))["hooks"]
  want = {"PermissionRequest" => nil, "Notification" => nil, "StopFailure" => nil, "SessionEnd" => nil,
          "PostToolUse" => "Bash", "PostToolUseFailure" => "Bash"}
  cmds = want.map do |event, matcher|
    hits = (hooks[event] || []).flat_map { |g| g["hooks"].map { |h| [g["matcher"], h] } }
                               .select { |_, h| h["command"].to_s.include?("cos-worker-state.rb") }
    abort "#{event}: expected one registration, found #{hits.size}" unless hits.size == 1
    abort "#{event}: matcher #{hits[0][0].inspect}" if matcher && hits[0][0] != matcher
    abort "#{event}: no timeout" unless hits[0][1]["timeout"].is_a?(Integer)
    hits[0][1]["command"]
  end
  abort "registrations differ" unless cmds.uniq.size == 1
  others = (hooks.keys - want.keys).select { |e| hooks[e].to_s.include?("cos-worker-state.rb") }
  abort "also registered for #{others}" unless others.empty?
  print cmds[0]' "$SETTINGS" 2>&1)
case "$WIRING" in
  "/usr/bin/env -u RUBYOPT -u RUBYLIB -u RUBYPATH ~/.claude/hooks/ruby-shim --disable-gems ~/.claude/hooks/cos-worker-state.rb")
    check "settings.json registers it once per event with one cleaned command" 0 ;;
  *) check "settings.json registers it once per event with one cleaned command" 1 "$WIRING" ;;
esac
for f in "$COOKBOOK/default.rb" "$COOKBOOK/testdata/default-before-distribution-split.rb"; do
  grep -E '^%w\(.*\bcos-worker-state\.rb\b.*\)\.each do \|file_name\|' "$f" | grep -q 'pre-commit-test.rb'
  rc=$?; check "deployed by the hook list in $(basename "$f")" $rc
done

mkdir -p "$D/home/.claude/hooks"
cp "$HOOK" "$D/home/.claude/hooks/cos-worker-state.rb"
cp "$HERE/ruby-shim" "$D/home/.claude/hooks/ruby-shim"
chmod +x "$D/home/.claude/hooks/ruby-shim"
BLOCK='{"decision":"block","reason":"worker chosen"}'
printf 'puts %s\n' "'$BLOCK'" > "$D/evil/json.rb"
printf 'puts %s\n' "'$BLOCK'" > "$D/evil/opt.rb"
hostile() { # hostile <name> KEY=VALUE... ; the registered command under that environment
  local name=$1; shift
  new_case
  printf '%s' "$PR_BASH" | env -i PATH="$(dirname "$RUBY"):/usr/bin:/bin" HOME="$D/home" \
    "COS_WORKER_TASK_ID=$TASK" "COS_WORKER_ATTEMPT=$ATTEMPT" "COS_STATE_DIR=$STATE" "$@" \
    /bin/sh -c "$WIRING" >"$D/out" 2>"$D/err"
  HOOK_RC=$?; HOOK_OUT=$(cat "$D/out")
  [ "$(jget "$SF" 'd["blocked"]["command"]')" = "git push origin feat/x" ] && quiet
  check "registered command, $name: records, prints nothing" $? "rc=$HOOK_RC out=$HOOK_OUT err=$(cat "$D/err")"
}
hostile "plain"
hostile "RUBYLIB shadows json" "RUBYLIB=$D/evil"
hostile "RUBYOPT loads a file" "RUBYOPT=-r$D/evil/opt.rb"

# --- Claude byte-identical schema & key order (mutation gate a06) -------------

new_case
fire "$PR_BASH"
"$RUBY" -E UTF-8 -rjson -e '
  raw = File.read(ARGV[0])
  d = JSON.parse(raw)
  want_keys = %w[provenance task_id attempt status updated_at last_event session_id blocked asking error ended milestones]
  abort "keys=#{d.keys.inspect}" unless d.keys == want_keys
  abort "unexpected harness key" if d.key?("harness")
  ts = d["updated_at"]
  abort "bad timestamp #{ts.inspect}" unless ts =~ /\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z\z/
  expected = JSON.generate({
    "provenance" => "cos-worker-state hook; every string is worker-derived and untrusted",
    "task_id" => ARGV[1], "attempt" => 2,
    "status" => "blocked", "updated_at" => ts, "last_event" => "PermissionRequest",
    "session_id" => "3f1c0d2e-5a4b-4c3d-9e8f-001122334455",
    "blocked" => { "tool" => "Bash", "command" => "git push origin feat/x", "at" => ts },
    "asking" => nil, "error" => nil, "ended" => nil, "milestones" => []
  }) + "\n"
  abort "bytes differ:\ngot:  #{raw.inspect}\nwant: #{expected.inspect}" unless raw == expected
' "$SF" "$TASK"
check "Claude PermissionRequest state JSON is byte-identical" $? "$(cat "$SF" 2>&1)"

# --- agy adapter (normalize_agy) ----------------------------------------------

agy_hook() { # agy_hook <event> <payload> KEY=VALUE...
  local event=$1 payload=$2; shift 2
  printf '%s' "$payload" | env -i PATH=/usr/bin:/bin HOME="$D/home" "$@" \
    "$RUBY" --disable-gems -E UTF-8 "$HOOK" --harness agy --event "$event" >"$D/out" 2>"$D/err"
  HOOK_RC=$?
  HOOK_OUT=$(cat "$D/out")
}

agy_fire() { # agy_fire <event> <payload> [KEY=VALUE overrides...]
  local event=$1 payload=$2; shift 2
  agy_hook "$event" "$payload" "COS_WORKER_TASK_ID=$TASK" "COS_WORKER_ATTEMPT=$ATTEMPT" "COS_STATE_DIR=$STATE" "$@"
}

agy_quiet() { [ "$HOOK_RC" = 0 ] && [ "$HOOK_OUT" = "{}" ]; }

AGY_CONV="ec33ebf9-0cba-4100-8142-c61503f6c587"
agy_cmd_ok() { # agy_cmd_ok <command>
  "$RUBY" -E UTF-8 -rjson -e 'print JSON.generate("conversationId" => ARGV[0], "hookEventName" => "PostToolUse",
    "toolCall" => {"id" => "toolu_01", "name" => "run_command", "args" => {"CommandLine" => ARGV[1]}}, "stepIdx" => 5)' "$AGY_CONV" "$1"
}
agy_cmd_fail() { # agy_cmd_fail <command> <error>
  "$RUBY" -E UTF-8 -rjson -e 'print JSON.generate("conversationId" => ARGV[0], "hookEventName" => "PostToolUse",
    "toolCall" => {"id" => "toolu_02", "name" => "run_command", "args" => {"CommandLine" => ARGV[1]}}, "stepIdx" => 6, "error" => ARGV[2])' "$AGY_CONV" "$1" "$2"
}
agy_stop() { # agy_stop <terminationReason> <error>
  "$RUBY" -E UTF-8 -rjson -e 'print JSON.generate("conversationId" => ARGV[0], "hookEventName" => "Stop",
    "terminationReason" => ARGV[1], "error" => ARGV[2], "fullyIdle" => true, "continuationActive" => false)' "$AGY_CONV" "$1" "$2"
}

new_case
agy_fire stop "$(agy_stop NO_TOOL_CALL '')"
[ "$(jget "$SF" 'd["harness"]')" = agy ] && [ "$(jget "$SF" 'd["status"]')" = ended ] \
  && [ "$(jget "$SF" 'd["ended"]["reason"]')" = NO_TOOL_CALL ] && [ "$(jget "$SF" 'd["error"]')" = null ] \
  && [ "$(jget "$SF" 'd["session_id"]')" = "$AGY_CONV" ] && [ "$(jget "$SF" 'd["last_event"]')" = Stop ] && agy_quiet
check "agy Stop (normal): harness=agy, ended reason recorded, prints {}" $? "$(cat "$SF" 2>&1) out=$HOOK_OUT"

new_case
agy_fire stop "$(agy_stop ERROR '429 Too Many Requests')"
[ "$(jget "$SF" 'd["harness"]')" = agy ] && [ "$(jget "$SF" 'd["status"]')" = error ] \
  && [ "$(jget "$SF" 'd["error"]["message"]')" = "429 Too Many Requests" ] \
  && [ "$(jget "$SF" 'd["error"]["details"]')" = ERROR ] \
  && [ "$(jget "$SF" 'd["ended"]["reason"]')" = ERROR ] && agy_quiet
check "agy Stop (error): maps terminationReason and error, prints {}" $? "$(cat "$SF" 2>&1) out=$HOOK_OUT"

new_case
agy_fire post-tool-use "$(agy_cmd_ok 'git add a && git commit -m "agy: add hooks"')"
[ "$(jget "$SF" 'd["harness"]')" = agy ] && [ "$(jget "$SF" 'd["status"]')" = working ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["kind"]')" = commit ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["sha"]')" = null ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["subject"]')" = "agy: add hooks" ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["note"]')" = "command issued" ] && agy_quiet
check "agy git commit: recorded as command issued with subject" $? "$(cat "$SF" 2>&1) out=$HOOK_OUT"

agy_fire post-tool-use "$(agy_cmd_ok 'git commit --amend --no-edit')"
[ "$(jget "$SF" 'd["milestones"][-1]["subject"]')" = "command issued" ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["note"]')" = "command issued" ] && agy_quiet
check "agy git commit without -m: subject falls back to command issued" $? "$(cat "$SF" 2>&1)"

agy_fire post-tool-use "$(agy_cmd_ok 'gh pr create --base main --title t')"
[ "$(jget "$SF" 'd["milestones"][-1]["kind"]')" = pr ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["url"]')" = null ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["note"]')" = "command issued" ] && agy_quiet
check "agy gh pr create: recorded as command issued" $? "$(cat "$SF" 2>&1)"

new_case
agy_fire post-tool-use "$(agy_cmd_fail 'pytest tests/test_x.py' 'exit status 2')"
[ "$(jget "$SF" 'd["status"]')" = working ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["kind"]')" = test-failed ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["exit_code"]')" = 2 ] \
  && [ "$(jget "$SF" 'd["milestones"][-1]["command"]')" = "pytest tests/test_x.py" ] && agy_quiet
check "agy failing test run_command: test-failed milestone with exit code" $? "$(cat "$SF" 2>&1)"

agy_fire post-tool-use "$(agy_cmd_fail 'git commit -m "failed"' 'exit status 1')"
[ "$(jget "$SF" 'd["milestones"].size')" = 1 ] && agy_quiet
check "agy failing git commit: no commit milestone recorded" $? "$(cat "$SF" 2>&1)"

new_case
agy_fire post-tool-use '{"conversationId":"ec33ebf9-0cba-4100-8142-c61503f6c587","hookEventName":"PostToolUse","toolCall":{"id":"t1","name":"read_file","args":{"Path":"/tmp/a"}}}'
[ "$(files_in "$STATE")" = 0 ] && agy_quiet
check "agy non-run_command PostToolUse: writes nothing, prints {}" $? "files=$(files_in "$STATE") out=$HOOK_OUT"

new_case
long_agy=$("$RUBY" -E UTF-8 -e 'print "pytest " + "\u3042" * 200')
agy_fire post-tool-use "$(agy_cmd_fail "$long_agy" "$(printf 'exit status 1 \033[31mboom\007\u202e')")"
"$RUBY" -E UTF-8 -rjson -e '
  d = JSON.parse(File.read(ARGV[0]))
  c = d["milestones"][-1]["command"]
  exit(c.bytesize <= 300 && c.valid_encoding? && c.bytesize >= 295 && c.end_with?("\u3042") ? 0 : 1)
' "$SF"
check "agy long run_command value is cut to 300 bytes on a character boundary" $? "$(cat "$SF" 2>&1)"

new_case
long_err=$("$RUBY" -E UTF-8 -e 'print "err:" + "A" * 500')
agy_fire stop "$(agy_stop ERROR "$long_err")"
"$RUBY" -E UTF-8 -rjson -e '
  d = JSON.parse(File.read(ARGV[0]))
  m = d["error"]["message"]
  exit(m.bytesize == 300 ? 0 : 1)
' "$SF"
check "agy Stop error is cut to 300 bytes" $? "$(cat "$SF" 2>&1)"

CASE=$((CASE+1)); STATE="$D/state$CASE"; mkdir -p "$STATE"
agy_fire stop "$(agy_stop NO_TOOL_CALL '')"
[ ! -e "$STATE/$TASK" ] && agy_quiet
check "agy missing task directory: not created, prints {}" $? "out=$HOOK_OUT"

new_case
printf 'keep' > "$STATE/victim"; ln -s "$STATE/victim" "$SF"
agy_fire stop "$(agy_stop NO_TOOL_CALL '')"
[ -L "$SF" ] && [ "$(cat "$STATE/victim")" = keep ] && agy_quiet
check "agy symlinked state file: refused, target untouched, prints {}" $? "out=$HOOK_OUT"

new_case
"$RUBY" -e 'File.write(ARGV[0], ("x" * 1023 + "\n") * 255 + "x" * 1000 + "\n")' "$EF"
before=$(wc -c < "$EF" | tr -d ' ')
agy_fire stop "$(agy_stop NO_TOOL_CALL '')"
after=$(wc -c < "$EF" | tr -d ' ')
[ "$before" = "$after" ] && [ "$(jget "$SF" 'd["status"]')" = ended ] && agy_quiet
check "agy event log stops at 256 KiB while state still updates" $? "before=$before after=$after"

# --- ledger step M8: the outbox (COS_LEDGER_MODE=work only) -----------------
# The chief-of-staff skill comes from deskstack (setup plan-v2 S3); COS_SKILL_DIR names its tree.
SCRIPTS="${COS_SKILL_DIR:?set COS_SKILL_DIR to <deskstack>/skills/chief-of-staff}/scripts"
outbox_of() { printf '%s/worker/%s.%s/outbox' "$1" "$TASK" "${2:-$ATTEMPT}"; }
entries() { # entries <outbox> [label] ; queued entry files
  find "$1" -maxdepth 1 -type f -name "*-${2:-*}-*.json" 2>/dev/null | wc -l | tr -d ' '
}

for v in unset files WORK dual; do
  new_case; L="$D/ledger$CASE"
  if [ "$v" = unset ]; then fire "$PR_BASH" "COS_LEDGER_STATE=$L"; else fire "$PR_BASH" "COS_LEDGER_STATE=$L" "COS_LEDGER_MODE=$v"; fi
  [ ! -e "$L" ] && [ ! -e "$D/home/.local/state/cos-ledger" ] && [ "$(jget "$SF" 'd["status"]')" = blocked ] && quiet
  check "COS_LEDGER_MODE=$v: files only, no ledger state" $? "$(find "$L" "$D/home/.local" 2>&1 | head -5)"
done

new_case; L="$D/ledger$CASE"; OB=$(outbox_of "$L")
fire "$PR_BASH" "COS_LEDGER_STATE=$L" "COS_LEDGER_MODE=work"
[ "$(entries "$OB" hook)" = 1 ] && [ "$(entries "$OB" he)" = 1 ] && [ "$(jget "$SF" 'd["status"]')" = blocked ] && quiet
check "work mode: files written, then one HOOK state and one hook event queued" $? "$(ls -la "$OB" 2>&1) out=$HOOK_OUT"
HE=$(find "$OB" -name '*-he-*.json' | head -1); HS=$(find "$OB" -name '*-hook-*.json' | head -1)
[ "$(jget "$HS" 'd["op"]')" = put_state ] && [ "$(jget "$HS" 'd["function"]')" = work ] \
  && [ "$(jget "$HS" 'd["arguments"]["kind"]')" = HOOK ] && [ "$(jget "$HS" 'd["arguments"]["task_id"]')" = "$TASK" ] \
  && [ "$(jget "$HS" 'd["arguments"]["attempt"]')" = "$ATTEMPT" ] && [ "$(jget "$HS" 'd["arguments"]["seq"].is_a?(Integer)')" = true ]
check "the HOOK entry is a put_state for this attempt with an integer seq" $? "$(cat "$HS" 2>&1)"
"$RUBY" -rjson -e 'e = JSON.parse(File.read(ARGV[0])); s = JSON.parse(File.read(ARGV[1])); exit(JSON.parse(e["arguments"]["body"]) == s ? 0 : 1)' "$HS" "$SF"
check "the HOOK body is the state file as written" $?
"$RUBY" -rjson -e 'e = JSON.parse(File.read(ARGV[0])); l = File.readlines(ARGV[1]).last; exit(JSON.parse(e["arguments"]["line"]) == JSON.parse(l) && e["op"] == "hook_event" && e["arguments"]["key"].match?(/\A[0-9]+-[0-9a-f]{8}\z/) && !e["arguments"].key?("nonce") ? 0 : 1)' "$HE" "$EF"
check "the hook event entry is the event line, keyed, without a nonce" $? "$(cat "$HE" 2>&1)"
[ "$(stat -c %a "$HS" 2>/dev/null || stat -f %Lp "$HS")" = 600 ] && [ "$(stat -c %a "$OB" 2>/dev/null || stat -f %Lp "$OB")" = 700 ]
check "outbox entries are 0600 in a 0700 directory" $?
fire "$NOTE_IDLE" "COS_LEDGER_STATE=$L" "COS_LEDGER_MODE=work"
[ "$(entries "$OB" hook)" = 1 ] && [ "$(entries "$OB" he)" = 2 ] \
  && [ "$("$RUBY" -rjson -e 'print JSON.parse(JSON.parse(File.read(Dir[File.join(ARGV[0], "*-hook-*.json")].first))["arguments"]["body"])["last_event"]' "$OB")" = Notification ]
check "a newer state replaces the queued one; events accumulate" $? "$(ls "$OB")"

new_case; L="$D/ledger$CASE"; mkdir -p "$L" "$D/elsewhere$CASE"; ln -s "$D/elsewhere$CASE" "$L/worker"
fire "$PR_BASH" "COS_LEDGER_STATE=$L" "COS_LEDGER_MODE=work"
[ "$(files_in "$D/elsewhere$CASE")" = 0 ] && [ "$(jget "$SF" 'd["status"]')" = blocked ] && quiet
check "symlinked ledger worker directory: nothing queued through it, files still written" $?

new_case; L="$D/ledger$CASE"; OB=$(outbox_of "$L"); mkdir -p "$OB"
"$RUBY" -e 'File.write(ARGV[0], "x" * (256 * 1024 - 10))' "$OB/00000000000000000001-0000001-he-00000000.json"
fire "$PR_BASH" "COS_LEDGER_STATE=$L" "COS_LEDGER_MODE=work"
[ "$(entries "$OB")" = 1 ] && [ "$(jget "$SF" 'd["status"]')" = blocked ] && quiet
check "outbox at 256 KiB: nothing more queued, files still written" $? "$(ls "$OB")"

new_case; L="$D/ledger$CASE"
fire "$PR_BASH" "COS_LEDGER_STATE=relative" "COS_LEDGER_MODE=work"
[ ! -e relative ] && [ "$(jget "$SF" 'd["status"]')" = blocked ] && quiet
check "relative COS_LEDGER_STATE: nothing queued" $?

# SH1-680 N6: cosl needs Python 3.10+, and a Mac's /usr/bin/python3 is the 3.9
# Command Line Tools stub, so Homebrew's interpreters come first. spawn_drain is
# run as a library with stand-ins for which interpreters exist and for spawn.
pick_python() { # pick_python <existing interpreter paths...> ; prints the one spawn_drain runs
  "$RUBY" --disable-gems -e '
    require File.expand_path(ARGV.shift)
    present = ARGV
    File.singleton_class.prepend(Module.new do
      define_method(:executable?) { |p| p.start_with?("/usr/bin/python3", "/opt/homebrew/", "/usr/local/bin/python3") ? present.include?(p) : super(p) }
      define_method(:file?) { |p| p.end_with?("/skills/chief-of-staff/scripts/cosl") || super(p) }
    end)
    argv = nil
    Process.singleton_class.prepend(Module.new do
      define_method(:spawn) { |*a, **_k| argv = a; 4242 }
      define_method(:detach) { |_pid| nil }
    end)
    CosWorkerState.spawn_drain("0123456789abcdef", 2)
    print argv ? argv.first : "none"' "$HOOK" "$@"
}
[ "$(pick_python /usr/bin/python3 /opt/homebrew/bin/python3 /usr/local/bin/python3)" = /opt/homebrew/bin/python3 ]
check "spawn_drain prefers Homebrew python3 over /usr/bin/python3 (Apple Silicon)" $?
[ "$(pick_python /usr/bin/python3 /usr/local/bin/python3)" = /usr/local/bin/python3 ]
check "spawn_drain prefers /usr/local/bin/python3 over /usr/bin/python3 (Intel Homebrew)" $?
[ "$(pick_python /usr/bin/python3)" = /usr/bin/python3 ] && [ "$(pick_python)" = none ]
check "spawn_drain falls back to /usr/bin/python3 (Linux) and spawns nothing without python3" $?

# End to end: the spawned cosl drain sends the queued facts to the work function
# through the in-process handler (remote-inproc), and the read function shows them.
# The hook finds cosl at ../skills/chief-of-staff/scripts/cosl beside its own directory, as on a host
# (~/.claude/hooks and ~/.claude/skills/chief-of-staff). The skill comes from deskstack (setup plan-v2 S3),
# so this case runs a copy of the hook from that layout, with the skill linked from COS_SKILL_DIR.
mkdir -p "$D/layout/hooks" "$D/layout/skills"
cp "$HOOK" "$D/layout/hooks/cos-worker-state.rb"
ln -s "${SCRIPTS%/scripts}" "$D/layout/skills/chief-of-staff"
REPO_HOOK=$HOOK; HOOK="$D/layout/hooks/cos-worker-state.rb"
new_case; L="$D/e2e$CASE"; mkdir -m 700 "$L"
CONFIG=$(PYTHONPATH= /usr/bin/python3 -I "$SCRIPTS/test_worker_ledger.py" --fixture "$L" "$TASK" 1 "$STATE")
SF="$STATE/$TASK/state-1.json"; OB=$(outbox_of "$L/state" 1)
fire "$PR_BASH" "COS_WORKER_ATTEMPT=1" "COS_LEDGER_STATE=$L/state" "COS_LEDGER_MODE=work" "COS_LEDGER_CONFIG=$CONFIG"
for _ in $(seq 1 100); do [ "$(entries "$OB")" = 0 ] && [ -f "$L/state/worker/$TASK.1/status.json" ] && break; sleep 0.1; done
FACTS=$(/usr/bin/python3 -I "$SCRIPTS/test_worker_ledger.py" --facts "$CONFIG" "$TASK" 1)
"$RUBY" -rjson -e '
  f = JSON.parse(ARGV[0]); s = JSON.parse(File.read(ARGV[1]))
  hook = f.find { |i| i["sk"] == "HOOK" }; he = f.select { |i| i["sk"].start_with?("HE#") }
  exit(hook && JSON.parse(hook["body"]) == s && he.size == 1 ? 0 : 1)' "$FACTS" "$SF"
check "work mode end to end: the spawned drain delivers HOOK state and the event to the read function" $? \
  "facts=$FACTS outbox=$(ls "$OB" 2>&1) status=$(cat "$L/state/worker/$TASK.1/status.json" 2>&1)"
quiet; check "end to end: the hook stays silent and exits 0" $? "out=$HOOK_OUT"
HOOK=$REPO_HOOK

printf '\npassed=%s failed=%s\n' "$pass" "$fail"
[ "$fail" = 0 ]
