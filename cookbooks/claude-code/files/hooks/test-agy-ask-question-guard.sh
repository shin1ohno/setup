#!/usr/bin/env bash
set -uo pipefail

HOOK="${1:?path to agy-ask-question-guard.rb}"
AGY_HOOKS_JSON="${2:?path to hooks.json}"
RUBY="${RUBY:-$(ruby -e 'print RbConfig.ruby')}"
D=$(mktemp -d)
trap 'rm -rf "$D"' EXIT
PASS=0
FAIL=0

check() {
  if [ "$2" -eq 0 ]; then
    PASS=$((PASS + 1)); printf 'ok   %s\n' "$1"
  else
    FAIL=$((FAIL + 1)); printf 'FAIL %s :: %s\n' "$1" "${3:-}"
  fi
}

run_case() {
  local name="$1" content="$2" calls="${3:-[]}" continuation="${4:-false}" reason="${5:-NO_TOOL_CALL}"
  local transcript="$D/$name.jsonl" payload="$D/$name.payload"
  CONTENT="$content" CALLS="$calls" ruby -rjson -e 'puts JSON.generate({"type"=>"PLANNER_RESPONSE", "content"=>ENV.fetch("CONTENT"), "tool_calls"=>JSON.parse(ENV.fetch("CALLS"))})' >"$transcript"
  TRANSCRIPT="$transcript" CONTINUATION="$continuation" TERMINATION="$reason" ruby -rjson -e 'puts JSON.generate({"transcriptPath"=>ENV.fetch("TRANSCRIPT"), "continuationActive"=>ENV.fetch("CONTINUATION")=="true", "terminationReason"=>ENV.fetch("TERMINATION")})' >"$payload"
  OUT=$("$RUBY" --disable-gems "$HOOK" <"$payload")
}

expect_continue() {
  local name="$1"
  printf '%s' "$OUT" | ruby -rjson -e 'd=JSON.parse(STDIN.read); abort unless d == {"decision"=>"continue", "reason"=>"The last response presents choices without calling ask_question. Call ask_question now; do not end this turn with a prose menu."}'
  check "$name" $? "out=$OUT"
}

expect_silent() {
  [ "$OUT" = "{}" ]
  check "$1" $? "out=$OUT"
}

run_case classic $'SENSITIVE_TRANSCRIPT_MARKER\nどちらで進めますか。\n\n- A\n- B\n\nどちらを選びますか。'
expect_continue "classic prose menu continues"
case "$OUT" in *SENSITIVE_TRANSCRIPT_MARKER*) leak=1;; *) leak=0;; esac
check "continue output has no transcript leakage" "$leak" "out=$OUT"
run_case japanese_prompt $'恒久修正と現在の `mini` の扱いについて方針を選んでください。\n\n（まだオーナー側で実行していただくコマンドはありません。選択後に必要に応じて手順を出します。）'
expect_continue "observed 方針を選んでください pattern continues"
run_case observed_check $'対策の進め方について確認します。\n\n（現時点でオーナー側に実行していただくコマンドはありません。）'
expect_continue "observed 進め方について確認します pattern continues"
run_case earlier_paragraph_prompt $'方針について確認します。\n\n補足です。\n\n修正を適用し、完了しました。'
expect_silent "earlier paragraph choice prompt with normal completion stays silent"
run_case tool_call "どちらで進めますか。" '[{"name":"ask_question","args":{}}]'
expect_silent "ask_question call stays silent"
run_case ordinary "説明です。設定はこの値です。"
expect_silent "ordinary explanatory text stays silent"
run_case one_list $'- one factual item\n説明です。'
expect_silent "single list stays silent"
run_case continuation $'方針を選んでください。\n\n（注記）' '[]' true
expect_silent "continuationActive stays silent"
run_case wrong_reason $'方針を選んでください。' '[]' false ERROR
expect_silent "non-NO_TOOL_CALL stays silent"
printf '{' | "$RUBY" --disable-gems "$HOOK" >"$D/malformed-payload.out"
OUT=$(cat "$D/malformed-payload.out")
expect_silent "malformed payload JSON stays silent"
printf '{' >"$D/malformed.jsonl"
TRANSCRIPT="$D/malformed.jsonl" ruby -rjson -e 'puts JSON.generate({"transcriptPath"=>ENV.fetch("TRANSCRIPT"), "terminationReason"=>"NO_TOOL_CALL"})' >"$D/malformed.payload"
OUT=$("$RUBY" --disable-gems "$HOOK" <"$D/malformed.payload")
expect_silent "malformed transcript stays silent"
printf '{"transcriptPath":"%s","terminationReason":"NO_TOOL_CALL"}\n' "$D/missing.jsonl" | "$RUBY" --disable-gems "$HOOK" >"$D/missing.out"
OUT=$(cat "$D/missing.out")
expect_silent "missing transcript stays silent"

printf '%s' "$OUT" | grep -qE 'SENSITIVE|secret|方針' && leak=1 || leak=0
check "output has no transcript leakage" "$leak" "out=$OUT"

HOOK_JSON="$AGY_HOOKS_JSON" ruby -rjson -e '
  d = JSON.parse(File.read(ENV.fetch("HOOK_JSON")))
  stop = d.values.flat_map { |v| v.fetch("Stop", []) }
  guard = stop.select { |h| h["command"].include?("agy-ask-question-guard.rb") }
  abort unless guard.size == 1
  abort unless guard[0]["command"].include?("ruby-shim --disable-gems")
  abort unless d.fetch("cos-controller-watch").fetch("Stop").first["command"].include?("agy-cos-hook.rb --event stop --role controller")
  abort unless d.fetch("cos-worker-state").fetch("Stop").first["command"].include?("agy-cos-hook.rb --event stop --role worker")
  abort unless d.fetch("cos-worker-state").fetch("PostToolUse").first.fetch("hooks").first["command"].include?("agy-cos-hook.rb --event post-tool-use --role worker")
'
check "hooks.json wiring preserves existing CoS handlers" $?

printf '\n%d/%d cases passed\n' "$PASS" "$((PASS + FAIL))"
[ "$FAIL" -eq 0 ]
