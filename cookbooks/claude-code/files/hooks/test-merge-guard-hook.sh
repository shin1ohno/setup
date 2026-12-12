#!/usr/bin/env bash

# Black-box tests for hooks/merge-guard.rb, the PreToolUse (Bash) hook that
# refuses a pull-request merge whose guards (a)-(d) of "Merge Execution
# Default" do not hold. Usage: test-merge-guard-hook.sh <hooks dir> (the dir
# holding merge-guard.rb and git-command.rb).
#
# Every case pipes a Bash tool payload to the hook as ruby-shim runs it (ruby
# -E UTF-8) with PATH holding only a fake gh, which answers from per-case
# files and logs each call. Guards: each of (a) pending / failed / missing
# required check, (a) with no required check configured, (b) stacked PR with
# --delete-branch, (c) mergeStateStatus UNKNOWN (and recovering), (d)
# unresolved and over-100 review threads refuses naming that guard; all
# holding passes silently. gh errors: a failing call, a timeout, garbage
# output and gh missing from PATH each refuse (fail-closed by decision).
# Command shapes: compound, wrapped, subshell, $(...), bash -c / eval /
# heredoc, nested strings, ssh, xargs, gh option orders, quoting tricks, gh
# aliases, REST and GraphQL merges are found; data mentions and other gh
# calls are not. Every case asserts stdout is empty (the hook never prints a
# permission decision) and that the hook never ran a merge itself.

set -u
umask 022

HOOKS=${1:?usage: test-merge-guard-hook.sh <hooks dir>}
HOOK="$(cd "$HOOKS" && pwd)/merge-guard.rb"
RUBY=$(ruby -e 'print RbConfig.ruby')
T=$(mktemp -d "${TMPDIR:-/tmp}/merge-guard-test.XXXXXX")
FAKEBIN="$T/bin"
EMPTYBIN="$T/empty"
mkdir -p "$FAKEBIN" "$EMPTYBIN" "$T/home" "$T/cwd"
pass=0
fail=0

cat > "$FAKEBIN/gh" <<'FAKE'
#!/bin/bash
# Fake gh: answers from $FAKE_GH_DIR/<key>[.<n>].out, exit code <key>.rc,
# stderr <key>.err, delay <key>.sleep; logs every argv to calls.log.
d="${FAKE_GH_DIR:?}"
printf '%s%s\n' "${GH_HOST:+[GH_HOST=$GH_HOST] }" "$*" >> "$d/calls.log"
case "$1 $2" in
  "pr view")
    key=view
    for a in "$@"; do [ "$a" = mergeStateStatus ] && key=view-mss; done ;;
  "pr list") key=list ;;
  "api graphql") key=graphql ;;
  "alias list") key=alias ;;
  api*)
    case "$*" in
      *rules/branches/*) key=rules ;;
      */branches/*) key=branch ;;
      *) key=other ;;
    esac ;;
  *) key=other ;;
esac
c=0
[ -f "$d/$key.count" ] && c=$(<"$d/$key.count")
c=$((c + 1))
printf '%s\n' "$c" > "$d/$key.count"
f="$d/$key.$c.out"
[ -f "$f" ] || f="$d/$key.out"
[ -f "$d/$key.sleep" ] && /bin/sleep "$(<"$d/$key.sleep")"
[ -f "$d/$key.err" ] && printf '%s\n' "$(<"$d/$key.err")" >&2
[ -f "$f" ] && printf '%s' "$(<"$f")"
rc=0
[ -f "$d/$key.rc" ] && rc=$(<"$d/$key.rc")
exit "$rc"
FAKE
chmod 755 "$FAKEBIN/gh"

CHECK_OK='{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T00:00:00Z","completedAt":"2026-01-01T00:01:00Z"}'
STATUS_OK='{"__typename":"StatusContext","context":"policy-bot","state":"SUCCESS","startedAt":"2026-01-01T00:00:00Z"}'
EXTRA_FAIL='{"__typename":"CheckRun","name":"extra","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-01-01T00:00:00Z","completedAt":"2026-01-01T00:01:00Z"}'

view_json() { # $1: mergeStateStatus, $2: rollup items
  printf '{"number":42,"url":"https://github.com/o/r/pull/42","state":"OPEN","headRefName":"feat/x","baseRefName":"main","mergeStateStatus":"%s","statusCheckRollup":[%s]}' "$1" "$2"
}
threads_json() { # $1: nodes, $2: hasNextPage
  printf '{"data":{"repository":{"pullRequest":{"reviewThreads":{"pageInfo":{"hasNextPage":%s},"nodes":[%s]}}}}}' "${2:-false}" "$1"
}

# scenario NAME: a fresh fake-gh answer dir where every guard holds; the
# caller then edits files in $S to break one guard.
scenario() {
  S="$T/s-$1"
  mkdir -p "$S"
  view_json CLEAN "$CHECK_OK,$STATUS_OK,$EXTRA_FAIL" > "$S/view.out"
  printf '{"mergeStateStatus":"CLEAN"}' > "$S/view-mss.out"
  printf '%s\n%s\n' '{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"lint"}]}}' \
    '{"type":"deletion"}' > "$S/rules.out"
  printf '{"name":"main","protected":true,"protection":{"required_status_checks":{"contexts":["policy-bot"],"checks":[{"context":"policy-bot"}]}}}' > "$S/branch.out"
  printf '[]' > "$S/list.out"
  threads_json '{"isResolved":true,"path":"a.rb"}' > "$S/graphql.out"
  # shellcheck disable=SC2016 # gh's own $1 placeholder, kept literal
  printf 'co: pr checkout\nm: pr merge --squash\nsm: !gh pr merge "$1" --admin\n' > "$S/alias.out"
  : > "$S/calls.log"
}

payload() {
  "$RUBY" -rjson -e 'print JSON.generate({"tool_name" => "Bash", "cwd" => ARGV[1], "tool_input" => {"command" => ARGV[0]}})' "$1" "$T/cwd"
}

# run_hook CMD [PATH]: sets OUT, ERR, RC.
run_hook() {
  local p="${2:-$FAKEBIN}"
  payload "$1" > "$T/payload.json"
  env -i HOME="$T/home" PATH="$p" FAKE_GH_DIR="$S" MERGE_GUARD_UNKNOWN_TRIES="${TRIES:-3}" \
    MERGE_GUARD_UNKNOWN_SLEEP=0 MERGE_GUARD_BUDGET="${BUDGET:-30}" TMPDIR="$T" \
    "$RUBY" -E UTF-8 "$HOOK" < "$T/payload.json" > "$T/out" 2> "$T/err"
  RC=$?
  OUT=$(<"$T/out")
  ERR=$(<"$T/err")
}

ok() { pass=$((pass + 1)); printf 'ok   %s\n' "$1"; }
ng() {
  fail=$((fail + 1))
  printf 'FAIL %s (rc=%s)\n' "$1" "$RC"
  printf '     stderr: %s\n' "$(printf '%s' "$ERR" | head -5)"
  [ -n "$OUT" ] && printf '     stdout: %s\n' "$OUT"
}

# check NAME CONDITION...: records a plain assertion (no hook run).
check() {
  local name=$1
  shift
  if "$@"; then ok "$name"; else RC=-; ERR=$(<"$S/calls.log"); ng "$name"; fi
}
logged() { grep -q "$1" "$S/calls.log"; }
not_logged() { ! grep -q "$1" "$S/calls.log"; }
count_is() { [ "$(grep -c "$1" "$S/calls.log")" -eq "$2" ]; }

# Invariants of every run: nothing on stdout (no permission decision), and
# the hook itself never ran a merge or a write.
invariants() {
  if [ -n "$OUT" ]; then return 1; fi
  if grep -Eq '^pr merge|-X PUT|--method PUT|--method=PUT|mutation' "$S/calls.log"; then return 1; fi
  return 0
}

# expect_refuse NAME CMD PATTERN...: exit 2 and stderr naming each pattern.
expect_refuse() {
  local name=$1 cmd=$2
  shift 2
  run_hook "$cmd" "${XPATH:-$FAKEBIN}"
  local good=1
  [ "$RC" -eq 2 ] || good=0
  for pat in "$@"; do printf '%s' "$ERR" | grep -Fq -- "$pat" || good=0; done
  invariants || good=0
  if [ "$good" -eq 1 ]; then ok "$name"; else ng "$name"; fi
}

# expect_allow NAME CMD: exit 0, silent.
expect_allow() {
  run_hook "$2" "${XPATH:-$FAKEBIN}"
  if [ "$RC" -eq 0 ] && [ -z "$ERR" ] && invariants; then ok "$1"; else ng "$1"; fi
}

M='gh pr merge 42 -R o/r --squash'

echo '== guards: all hold'
scenario pass
expect_allow 'all guards hold: plain merge' "$M"
expect_allow 'all guards hold: --delete-branch, no stacked PR' "$M --delete-branch"
check 'guard (b) consulted with --delete-branch' logged '^pr list'
check 'guard (d) uses the reviewThreads GraphQL query' logged 'reviewThreads(first:100)'
scenario pass-nob
expect_allow 'no --delete-branch: guard (b) not run' "$M"
check 'guard (b) skipped without --delete-branch' not_logged '^pr list'
scenario dup
view_json CLEAN '{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"FAILURE","startedAt":"2026-01-01T00:00:00Z","completedAt":"2026-01-01T00:01:00Z"},{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS","startedAt":"2026-01-01T01:00:00Z","completedAt":"2026-01-01T01:01:00Z"},'"$STATUS_OK" > "$S/view.out"
expect_allow 'guard (a): a re-run that passed supersedes the older failure' "$M"
scenario skipped
view_json CLEAN '{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SKIPPED"},'"$STATUS_OK" > "$S/view.out"
expect_allow 'guard (a): SKIPPED required check passes (GitHub semantics)' "$M"

echo '== guard (a)'
scenario a-pending
view_json CLEAN '{"__typename":"CheckRun","name":"lint","status":"IN_PROGRESS","conclusion":""},'"$STATUS_OK" > "$S/view.out"
expect_refuse 'guard (a): required check in progress' "$M" 'guard (a)' "'lint' is IN_PROGRESS"
scenario a-failed
view_json CLEAN '{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"FAILURE"},'"$STATUS_OK" > "$S/view.out"
expect_refuse 'guard (a): required check failed' "$M" 'guard (a)' "'lint' is FAILURE"
scenario a-status
view_json CLEAN "$CHECK_OK"',{"__typename":"StatusContext","context":"policy-bot","state":"PENDING"}' > "$S/view.out"
expect_refuse 'guard (a): required status context (legacy protection) pending' "$M" 'guard (a)' "'policy-bot' is PENDING"
scenario a-missing
printf '%s\n' '{"type":"required_status_checks","parameters":{"required_status_checks":[{"context":"lint"},{"context":"hooks-regression"}]}}' > "$S/rules.out"
expect_refuse 'guard (a): known required check not yet in the rollup' "$M" 'guard (a)' "'hooks-regression' has not reported yet"
scenario a-norequired
: > "$S/rules.out"
printf '{"name":"main","protected":false}' > "$S/branch.out"
expect_refuse 'guard (a): no required check configured, a failing check refuses' "$M" 'guard (a)' 'no required check is configured' "'extra' is FAILURE"
scenario a-norequired-ok
: > "$S/rules.out"
printf '{"name":"main","protected":false}' > "$S/branch.out"
view_json CLEAN "$CHECK_OK" > "$S/view.out"
expect_allow 'guard (a): no required check configured, all checks passed' "$M"

echo '== guard (b)'
scenario b-stacked
printf '[{"number":43},{"number":44}]' > "$S/list.out"
expect_refuse 'guard (b): stacked PRs with --delete-branch' "$M --delete-branch" 'guard (b)' '#43, #44' "'feat/x'"
scenario b-stacked-short
printf '[{"number":43}]' > "$S/list.out"
expect_refuse 'guard (b): -d inside a short cluster (-sd)' 'gh pr merge -sd 42 -R o/r' 'guard (b)' '#43'
scenario b-stacked-nod
printf '[{"number":43}]' > "$S/list.out"
expect_allow 'guard (b): stacked PRs without --delete-branch pass' "$M"

echo '== guard (c)'
scenario c-unknown
view_json UNKNOWN "$CHECK_OK,$STATUS_OK" > "$S/view.out"
printf '{"mergeStateStatus":"UNKNOWN"}' > "$S/view-mss.out"
expect_refuse 'guard (c): mergeStateStatus stays UNKNOWN' "$M" 'guard (c)' 'still UNKNOWN after 3 reads'
check 'guard (c): UNKNOWN re-read a bounded number of times (2 more)' count_is 'mergeStateStatus$' 2
scenario c-recover
view_json UNKNOWN "$CHECK_OK,$STATUS_OK" > "$S/view.out"
printf '{"mergeStateStatus":"UNKNOWN"}' > "$S/view-mss.1.out"
printf '{"mergeStateStatus":"CLEAN"}' > "$S/view-mss.2.out"
expect_allow 'guard (c): UNKNOWN that resolves on re-read passes' "$M"
scenario c-missing
printf '{"number":42,"url":"https://github.com/o/r/pull/42","state":"OPEN","headRefName":"feat/x","baseRefName":"main","statusCheckRollup":[%s]}' "$CHECK_OK,$STATUS_OK" > "$S/view.out"
printf '{}' > "$S/view-mss.out"
expect_refuse 'guard (c): mergeStateStatus absent' "$M" 'guard (c)' 'still missing'

echo '== guard (d)'
scenario d-open
threads_json '{"isResolved":false,"path":"x.rb"},{"isResolved":true,"path":"y.rb"}' > "$S/graphql.out"
expect_refuse 'guard (d): unresolved review thread' "$M" 'guard (d)' '1 unresolved' 'x.rb'
scenario d-more
threads_json '{"isResolved":true,"path":"x.rb"}' true > "$S/graphql.out"
expect_refuse 'guard (d): over 100 threads cannot be confirmed' "$M" 'guard (d)' 'more than 100 threads'
scenario d-garbage
printf '{"errors":[{"message":"x"}]}' > "$S/graphql.out"
expect_refuse 'guard (d): GraphQL answer without reviewThreads' "$M" 'guard (d) could not be verified'

echo '== several guards fail at once'
scenario multi
view_json UNKNOWN '{"__typename":"CheckRun","name":"lint","status":"QUEUED"},'"$STATUS_OK" > "$S/view.out"
printf '{"mergeStateStatus":"UNKNOWN"}' > "$S/view-mss.out"
printf '[{"number":43}]' > "$S/list.out"
threads_json '{"isResolved":false,"path":"x.rb"}' > "$S/graphql.out"
expect_refuse 'all of (a)-(d) named together' "$M -d" 'guard (a)' 'guard (b)' 'guard (c)' 'guard (d)'

echo '== gh errors (fail-closed)'
scenario e-view
echo 1 > "$S/view.rc"; echo 'HTTP 502: Bad Gateway' > "$S/view.err"
expect_refuse 'gh error reading the PR refuses' "$M" 'could not be read' 'fail-closed' 'HTTP 502'
scenario e-rules
echo 1 > "$S/rules.rc"; echo 'HTTP 403' > "$S/rules.err"
expect_refuse 'gh error reading required checks refuses guard (a)' "$M" 'guard (a) could not be verified' 'HTTP 403'
scenario e-list
echo 1 > "$S/list.rc"
expect_refuse 'gh error listing stacked PRs refuses guard (b)' "$M -d" 'guard (b) could not be verified'
scenario e-mss
view_json UNKNOWN "$CHECK_OK,$STATUS_OK" > "$S/view.out"
echo 1 > "$S/view-mss.rc"
expect_refuse 'gh error re-reading mergeStateStatus refuses guard (c)' "$M" 'guard (c) could not be verified'
scenario e-graphql
echo 1 > "$S/graphql.rc"; echo 'gh: Could not resolve to a PullRequest' > "$S/graphql.err"
expect_refuse 'gh error in the GraphQL query refuses guard (d)' "$M" 'guard (d) could not be verified'
scenario e-garbage
printf 'not json' > "$S/view.out"
expect_refuse 'garbage from gh refuses' "$M" 'not JSON'
scenario e-timeout
echo 5 > "$S/graphql.sleep"
BUDGET=2 expect_refuse 'gh timeout (time budget) refuses' "$M" 'guard (d) could not be verified' 'timed out'
scenario e-nogh
XPATH="$EMPTYBIN" expect_refuse 'gh missing from PATH refuses' "$M" 'gh is not on PATH'
scenario e-nogh-other
XPATH="$EMPTYBIN" expect_allow 'gh missing: a non-merge command is untouched' 'gh pr view 42'

echo '== command shapes found (scenario: guard (d) fails)'
scenario shapes
threads_json '{"isResolved":false,"path":"x.rb"}' > "$S/graphql.out"
while IFS= read -r c; do
  [ -z "$c" ] && continue
  expect_refuse "found: $c" "$c" 'guard (d)'
done <<'CASES'
gh pr merge 42 -R o/r
gh pr merge 42
cd /tmp && gh pr merge 42 -R o/r
git status; gh pr merge 42 -R o/r
false || gh pr merge 42 -R o/r
env GH_DEBUG= gh pr merge 42 -R o/r
GH_PAGER=cat gh pr merge 42 -R o/r
command gh pr merge 42 -R o/r
\gh pr merge 42 -R o/r
/usr/bin/gh pr merge 42 -R o/r
timeout 60 gh pr merge 42 -R o/r
nohup gh pr merge 42 -R o/r
nice -n 5 gh pr merge 42 -R o/r
sudo -u me gh pr merge 42 -R o/r
(gh pr merge 42 -R o/r)
{ gh pr merge 42 -R o/r; }
echo "$(gh pr merge 42 -R o/r)"
x=`gh pr merge 42 -R o/r`
bash -c 'gh pr merge 42 -R o/r'
sh -c "cd /tmp && gh pr merge 42 -R o/r"
zsh -c 'gh pr merge 42 -R o/r'
eval "gh pr merge 42 -R o/r"
flock /tmp/l -c 'gh pr merge 42 -R o/r'
ssh host gh pr merge 42 -R o/r
ssh host 'gh pr merge 42 -R o/r'
f() { gh pr merge 42 -R o/r; }; f
gh -R o/r pr merge 42
gh pr -R o/r merge 42
gh pr merge --repo=o/r 42
gh pr merge --repo o/r 42 --auto
gh pr merge 42 -R o/r --admin
gh pr merge https://github.com/o/r/pull/42
g""h pr merge 42 -R o/r
gh "pr" 'merge' 42 -R o/r
gh m 42 -R o/r
gh api -X PUT repos/o/r/pulls/42/merge
gh api --method=PUT repos/o/r/pulls/42/merge -f merge_method=squash
gh api repos/o/r/pulls/42/merge -X put
exec gh pr merge 42 -R o/r
su - me -c 'gh pr merge 42 -R o/r'
watch -n 5 'gh pr merge 42 -R o/r'
printf 'gh pr merge 42 -R o/r\n' | bash
G=g; ${G}h pr merge 42 -R o/r
$'\x67h' pr merge 42 -R o/r
g\h pr merge 42 -R o/r
X="pr merge"; gh $X 42 -R o/r
GH_REPO=o/r gh pr merge 42
CASES
scenario heredoc
threads_json '{"isResolved":false,"path":"x.rb"}' > "$S/graphql.out"
expect_refuse 'found: bash reading a heredoc script' "bash <<'EOF'
gh pr merge 42 -R o/r
EOF" 'guard (d)'
expect_refuse 'found: && split across lines' 'true &&
  gh pr merge 42 -R o/r' 'guard (d)'
expect_refuse 'found: two merges, each checked' 'gh pr merge 41 -R o/r && gh pr merge 42 -R o/r' 'o/r#42: guard (d)'

echo '== refused outright or for an unknowable target'
scenario outright
expect_refuse 'GraphQL mergePullRequest refused' "gh api graphql -f query='mutation{mergePullRequest(input:{pullRequestId:\"x\"}){clientMutationId}}'" 'GraphQL mergePullRequest'
expect_refuse 'shell gh alias that merges refused' 'gh sm 42' "gh alias 'sm'"
expect_refuse 'xargs supplying the PR refused' 'echo 42 | xargs gh pr merge -R o/r' 'surrounding command may supply one'
# shellcheck disable=SC2016 # the hook must see the unexpanded variable
expect_refuse 'unknown directory and no -R refused' 'cd "$UNSET_DIR_X" && gh pr merge 42' 'cannot tell which repository'
expect_refuse 'nested string with no -R refused' "flock /tmp/l -c 'gh pr merge 42'" 'cannot tell which repository'
# shellcheck disable=SC2016 # the hook must see the unexpanded variable
expect_refuse 'non-static PR selector refused' 'gh pr merge "$UNSET_N" -R o/r' 'not static'
expect_refuse 'unparseable command naming gh and merge refused' 'gh pr merge 42 -R o/r "unterminated' 'could not be parsed'
expect_refuse 'alias defined and used in one command refused' "gh alias set mm 'pr merge' && gh mm 42 -R o/r" 'gh alias set'
expect_allow 'alias that merges defined alone passes (its later use is found)' "gh alias set mm 'pr merge'"
scenario ghhost
expect_allow "the command's GH_HOST reaches the guard's PR read" 'GH_HOST=ghe.example.com gh pr merge 42 -R o/r'
check "GH_HOST logged on the guard's pr view call" logged '^\[GH_HOST=ghe.example.com\] pr view'
scenario alias-err
echo 1 > "$S/alias.rc"
expect_refuse 'gh alias list failing for an unknown command refused' 'gh zz 42' 'alias could not be resolved'

echo '== not a merge (scenario: every guard fails)'
scenario notmerge
view_json UNKNOWN '{"__typename":"CheckRun","name":"lint","status":"QUEUED"}' > "$S/view.out"
printf '[{"number":43}]' > "$S/list.out"
threads_json '{"isResolved":false,"path":"x.rb"}' > "$S/graphql.out"
while IFS= read -r c; do
  [ -z "$c" ] && continue
  expect_allow "ignored: $c" "$c"
done <<'CASES'
ls -la
git status && git log --oneline -3
gh pr view 42
gh pr checks 42 --watch
gh pr list --state open
gh pr merge 42 --disable-auto
gh pr merge --help
gh co 42
gh api repos/o/r/pulls/42/merge
gh api graphql -f query='query{viewer{login}}'
echo gh pr merge 42
printf '%s\n' "gh pr merge 42"
grep -rn "gh pr merge" docs/
git commit -m "docs: explain gh pr merge 42"
gh pr create --title t --body "then run gh pr merge 42 --squash"
gh issue comment 5 --body "merge with: gh pr merge 42"
echo "unterminated
CASES
if grep -q . "$S/calls.log" && grep -vq '^alias list' "$S/calls.log"; then
  RC=-; ERR=$(<"$S/calls.log"); ng 'non-merge commands make no guard gh call'
else
  ok 'non-merge commands make no guard gh call'
fi

printf '\n%d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
