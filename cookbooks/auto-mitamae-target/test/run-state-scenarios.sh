#!/bin/bash
# Hermetic regression harness for the auto-mitamae per-SHA apply state
# (ADR 0009). Runs the PRODUCTION scripts unmodified —
#   cookbooks/auto-mitamae-target/files/mitamae-runner.sh
#   cookbooks/auto-mitamae-orchestrator/files/orchestrator.sh
# — with their paths redirected into a throwaway tmpdir via the
# AUTO_MITAMAE_* / AUTO_MITAMAE_ORCH_* env hooks, a local bare git origin,
# a `bin/mitamae` stand-in whose verdict is a control file, and an `ssh`
# stand-in on PATH that replays canned runner answers per host. No network,
# no real hosts, no root.
#
# Scenarios (the handoff's acceptance list, verbatim):
#   1. A success → B fails → the SAME B is retried next cycle (not up_to_date)
#      → B succeeds → subsequent cycles are up_to_date
#   2. A periodic re-apply of the same SHA fails → retried next cycle
#   3. Canary ssh_unreachable / lock_held / sha_mismatch / unverified
#      up_to_date / mitamae_fail → fleet host is NOT contacted;
#      success / verified up_to_date → fleet host IS contacted
#   4. A verified same-SHA host is NOT re-applied inside the reconcile window
#      (mitamae call count stays flat = the ADR 0006 load throttle survives)
#   5. T1 (role split step 1.1b): the role grammar ^pve/[a-z0-9-]+\.rb <40-hex>$
#      is enforced. Every role of the committed hosts.json is accepted and
#      gives would_refuse 0; traversal, absolute, non-pve, upper-case,
#      underscore and SHA-less commands are refused with invalid_command
#      before any git or mitamae step and give would_refuse 1; the metric is
#      written on every invocation.
#   6. T13 (role split phase 2, J2): two hostnames with one role path get
#      different reconcile_due (the jitter is seeded from the machine: the
#      production `hostname -s` call, stubbed through PATH).
#
# Exit 0 when every assertion passes; non-zero otherwise. Output is one
# PASS/FAIL line per assertion plus a final summary — paste it into the PR.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../../.." && pwd)
# SCENARIO_RUNNER / SCENARIO_ORCH point the harness at another copy of the
# scripts — used as the positive control: against the pre-ADR-0009 scripts
# (`git show <old>:cookbooks/.../mitamae-runner.sh`) the harness MUST fail.
RUNNER="${SCENARIO_RUNNER:-$REPO/cookbooks/auto-mitamae-target/files/mitamae-runner.sh}"
ORCH="${SCENARIO_ORCH:-$REPO/cookbooks/auto-mitamae-orchestrator/files/orchestrator.sh}"

T=$(mktemp -d "${TMPDIR:-/tmp}/auto-mitamae-scenarios.XXXXXX")
trap 'rm -rf "$T"' EXIT

pass=0; fail=0
ok()   { pass=$((pass+1)); echo "PASS  $*"; }
bad()  { fail=$((fail+1)); echo "FAIL  $*"; }
assert_eq() { # label expected actual
    if [[ "$2" == "$3" ]]; then ok "$1 (= $2)"; else bad "$1: expected [$2] got [$3]"; fi
}

# ---------------------------------------------------------------- fixtures
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@x GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@x
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

CALLS="$T/mitamae-calls.log"; : > "$CALLS"
VERDICT="$T/mitamae-verdict"; echo success > "$VERDICT"

git init -q -b main "$T/src"
mkdir -p "$T/src/bin"
cat > "$T/src/bin/mitamae" <<STUB
#!/bin/bash
# stand-in: append the invocation, exit per the control file.
# kill-parent simulates the runner dying mid-apply (reboot / OOM / ^C).
echo "\$*" >> "$CALLS"
v=\$(cat "$VERDICT")
if [[ "\$v" == kill-parent ]]; then kill -9 \$PPID; exit 1; fi
[[ "\$v" == success ]]
STUB
chmod +x "$T/src/bin/mitamae"
echo a > "$T/src/a.txt"
git -C "$T/src" add -A && git -C "$T/src" commit -qm A
SHA_A=$(git -C "$T/src" rev-parse HEAD)
git clone -q --bare "$T/src" "$T/origin.git"
git -C "$T/src" remote add origin "$T/origin.git"
git clone -q "$T/origin.git" "$T/target"
git -C "$T/target" checkout -q "$SHA_A"

export AUTO_MITAMAE_SETUP_DIR="$T/target"
export AUTO_MITAMAE_STATE_DIR="$T/state"
export AUTO_MITAMAE_LOCK_FILE="$T/runner.lock"
export AUTO_MITAMAE_APPLY_LOG="$T/apply.log"
export AUTO_MITAMAE_RUNNER_TEXTFILE_DIR="$T/runner-textfile"
mkdir -p "$AUTO_MITAMAE_RUNNER_TEXTFILE_DIR"
ROLE="pve/lxc-test.rb"

run_runner() { # sha -> prints status line; exit code lands in $T/rc
    local out
    out=$(SSH_ORIGINAL_COMMAND="$ROLE $1" bash "$RUNNER" 2>"$T/runner.err"); echo $? > "$T/rc"
    echo "$out"
}
rc_last() { cat "$T/rc"; }
status_of() { grep -oE 'status=[a-z_]+' <<<"$1" | head -1 | cut -d= -f2; }
calls() { wc -l < "$CALLS" | tr -d ' '; }

# ---------------------------------------------------------------- scenario 1
echo "== scenario 1: A success → B fails → B retried → B succeeds → up_to_date"
# The apply log can carry mitamae's file diffs, so the runner makes it 0600
# even when a previous run left it world-readable (a redirect keeps the mode).
echo stale-apply-output > "$T/apply.log"; chmod 644 "$T/apply.log"
out=$(run_runner "$SHA_A")
assert_eq "s1 initial A" success "$(status_of "$out")"
assert_eq "s1 mitamae calls after A" 1 "$(calls)"
assert_eq "s1 apply log is owner-only after a converge" "-rw-------" "$(ls -l "$T/apply.log" | cut -c1-10)"
assert_eq "s1 apply log no longer holds the previous run's output" 0 "$(grep -c stale-apply-output "$T/apply.log")"

echo b > "$T/src/b.txt"; git -C "$T/src" add -A; git -C "$T/src" commit -qm B
git -C "$T/src" push -q origin main
SHA_B=$(git -C "$T/src" rev-parse HEAD)

echo fail > "$VERDICT"
out=$(run_runner "$SHA_B")
assert_eq "s1 first B" mitamae_fail "$(status_of "$out")"
assert_eq "s1 first B exit" 1 "$(rc_last)"
assert_eq "s1 mitamae calls after first B" 2 "$(calls)"
assert_eq "s1 HEAD is B after failed apply (drift now 0)" "$SHA_B" "$(git -C "$T/target" rev-parse HEAD)"

out=$(run_runner "$SHA_B")
assert_eq "s1 SAME B next cycle is retried, not up_to_date" mitamae_fail "$(status_of "$out")"
assert_eq "s1 mitamae calls after retry" 3 "$(calls)"

echo success > "$VERDICT"
out=$(run_runner "$SHA_B")
assert_eq "s1 B eventually succeeds" success "$(status_of "$out")"
assert_eq "s1 success line carries verified_sha=B" "$SHA_B" "$(grep -oE 'verified_sha=[a-f0-9]+' <<<"$out" | cut -d= -f2)"
assert_eq "s1 state names B" "last_success_sha=$SHA_B" "$(grep ^last_success_sha= "$T/state/apply-state")"

out=$(run_runner "$SHA_B")
assert_eq "s1 verified B is now up_to_date" up_to_date "$(status_of "$out")"
assert_eq "s1 up_to_date carries verified_sha=B" "$SHA_B" "$(grep -oE 'verified_sha=[a-f0-9]+' <<<"$out" | cut -d= -f2)"
assert_eq "s1 mitamae calls unchanged by up_to_date" 4 "$(calls)"

# ---------------------------------------------------------------- scenario 2
echo "== scenario 2: same-SHA periodic reconcile fails → retried next cycle"
echo fail > "$VERDICT"
out=$(AUTO_MITAMAE_RECONCILE_INTERVAL_SEC=0 AUTO_MITAMAE_RECONCILE_JITTER_SEC=0 run_runner "$SHA_B")
assert_eq "s2 forced reconcile of B fails" mitamae_fail "$(status_of "$out")"
assert_eq "s2 state still names B as last success" "last_success_sha=$SHA_B" "$(grep ^last_success_sha= "$T/state/apply-state")"
assert_eq "s2 state records failed attempt" "last_attempt_status=mitamae_fail" "$(grep ^last_attempt_status= "$T/state/apply-state")"
out=$(run_runner "$SHA_B")   # default 1h window would have throttled on the old stamp
assert_eq "s2 next cycle retries despite fresh success timestamp" mitamae_fail "$(status_of "$out")"
echo success > "$VERDICT"
out=$(run_runner "$SHA_B")
assert_eq "s2 recovers to success" success "$(status_of "$out")"
out=$(run_runner "$SHA_B")
assert_eq "s2 then throttles again" up_to_date "$(status_of "$out")"

# ---------------------------------------------------------------- scenario 4
echo "== scenario 4: verified same SHA is not re-applied inside the window"
before=$(calls)
for _ in 1 2 3 4 5; do out=$(run_runner "$SHA_B"); assert_eq "s4 cycle up_to_date" up_to_date "$(status_of "$out")"; done
assert_eq "s4 mitamae calls flat across 5 cycles" "$before" "$(calls)"
# state sanity: corrupt file → converge, never abort before the status line
printf 'last_success_sha=garbage\nlast_success_epoch=notanumber\n' > "$T/state/apply-state"
out=$(run_runner "$SHA_B")
assert_eq "s4 corrupt state converges (no silent ssh_unreachable)" success "$(status_of "$out")"
# legacy stamp alone must not suppress
rm -f "$T/state/apply-state"; date +%s > "$T/state/last-converge.epoch"
out=$(run_runner "$SHA_B")
assert_eq "s4 legacy timestamp-only stamp does not suppress" success "$(status_of "$out")"
[[ -f "$T/state/last-converge.epoch" ]] && bad "s4 legacy stamp removed on success" || ok "s4 legacy stamp removed on success"
# lock held → lock_held, no apply
before=$(calls)
out=$( exec 9>"$T/runner.lock"; flock -n 9; SSH_ORIGINAL_COMMAND="$ROLE $SHA_B" bash "$RUNNER" 2>/dev/null )
assert_eq "s4 lock_held while flock taken" lock_held "$(status_of "$out")"
assert_eq "s4 lock_held did not apply" "$before" "$(calls)"

# review F2: same SHA, different role → the old role's proof must not apply
echo success > "$VERDICT"
out=$(run_runner "$SHA_B"); assert_eq "s4/F2 baseline verified for role A" up_to_date "$(status_of "$out")"
before=$(calls)
out=$(ROLE="pve/lxc-other.rb" run_runner "$SHA_B")
assert_eq "s4/F2 role change on same SHA converges" success "$(status_of "$out")"
assert_eq "s4/F2 role change ran mitamae" $((before+1)) "$(calls)"
assert_eq "s4/F2 state names new role" "last_success_role=pve/lxc-other.rb" "$(grep ^last_success_role= "$T/state/apply-state")"
out=$(run_runner "$SHA_B")
assert_eq "s4/F2 switching back also converges (single proof per host)" success "$(status_of "$out")"

# review F3: interrupted apply → in_progress written before mitamae; next cycle converges
echo kill-parent > "$VERDICT"
# force a reconcile (host is verified + inside the window) so mitamae actually runs;
# the stub then kills the runner mid-apply → no final state write
out=$(AUTO_MITAMAE_RECONCILE_INTERVAL_SEC=0 AUTO_MITAMAE_RECONCILE_JITTER_SEC=0 run_runner "$SHA_B")
assert_eq "s4/F3 interrupted apply produced no status line" "" "$(status_of "$out")"
assert_eq "s4/F3 state shows in_progress" "last_attempt_status=in_progress" "$(grep ^last_attempt_status= "$T/state/apply-state")"
assert_eq "s4/F3 proof of the old success is still on record" "last_success_sha=$SHA_B" "$(grep ^last_success_sha= "$T/state/apply-state")"
echo success > "$VERDICT"
out=$(run_runner "$SHA_B")
assert_eq "s4/F3 next cycle converges instead of trusting the old proof" success "$(status_of "$out")"
out=$(run_runner "$SHA_B")
assert_eq "s4/F3 then verified again" up_to_date "$(status_of "$out")"

# review D2: reader robustness — no trailing newline, duplicate key, octal-looking epoch
printf 'last_success_sha=%s\nlast_success_role=%s\nlast_success_epoch=%s\nlast_attempt_sha=%s\nlast_attempt_status=success\nlast_attempt_epoch=1\nlast_attempt_status=mitamae_fail' "$SHA_B" "$ROLE" "$(date +%s)" "$SHA_B" > "$T/state/apply-state"
out=$(run_runner "$SHA_B")
assert_eq "s4/D2 duplicate key + no trailing newline → converge, not up_to_date" success "$(status_of "$out")"
printf 'last_success_sha=%s\nlast_success_role=%s\nlast_success_epoch=09\nlast_attempt_sha=%s\nlast_attempt_status=success\nlast_attempt_epoch=1\n' "$SHA_B" "$ROLE" "$SHA_B" > "$T/state/apply-state"
out=$(run_runner "$SHA_B")
assert_eq "s4/D2 epoch 09 (octal trap) → converges with a status line" success "$(status_of "$out")"

# review D3: state write failure must answer state_write_fail, not die silently
mkdir -p "$T/badbin"; printf '#!/bin/bash\nexit 1\n' > "$T/badbin/mktemp"; chmod +x "$T/badbin/mktemp"
before=$(calls)
out=$(PATH="$T/badbin:$PATH" AUTO_MITAMAE_RECONCILE_INTERVAL_SEC=0 AUTO_MITAMAE_RECONCILE_JITTER_SEC=0 run_runner "$SHA_B")
assert_eq "s4/D3 mktemp failure → status=state_write_fail" state_write_fail "$(status_of "$out")"
assert_eq "s4/D3 state write failure before apply → mitamae not called" "$before" "$(calls)"
assert_eq "s4/D3 state_write_fail exits 1" 1 "$(rc_last)"

# review D8: overrides are ignored inside an ssh session (SSH_CONNECTION set)
before=$(calls)
out=$(SSH_CONNECTION="10.0.0.1 1 10.0.0.2 22" run_runner "$SHA_B")
assert_eq "s4/D8 SSH_CONNECTION set → harness paths ignored (no apply in the fixture)" "$before" "$(calls)"
[[ "$(status_of "$out")" != up_to_date && "$(status_of "$out")" != success ]] && ok "s4/D8 ssh-session run did not report a fixture verdict (= $(status_of "$out"))" || bad "s4/D8 ssh-session run used the fixture paths"

# ---------------------------------------------------------------- scenario 3
echo "== scenario 3: orchestrator canary gate — hold on unverified, pass on verified"
O="$T/orch"; mkdir -p "$O/textfile" "$O/bin"
CONTACT="$O/contacted.log"
CANARY_REPLY="$O/canary.invalid.reply"   # must match the ssh stub: <host>.reply
# ssh stand-in: the LAST argv is "<role> <sha>"; the host is the "user@host"
# argv before it. Replies come from a per-host file; missing file = ssh error
# with no status line (→ ssh_unreachable in the orchestrator).
cat > "$O/bin/ssh" <<'STUB'
#!/bin/bash
host=""
for a in "$@"; do case "$a" in *@*) host="$a";; esac; done
echo "$host" >> "$ORCH_CONTACT_LOG"
f="$ORCH_REPLY_DIR/${host#*@}.reply"
[[ -f "$ORCH_REPLY_DIR/${host#*@}.sleep" ]] && sleep 3
if [[ -f "$f" ]]; then cat "$f"; exit "$(cat "$f.rc" 2>/dev/null || echo 0)"; fi
echo "ssh: connect to host ${host#*@}: No route to host" >&2
exit 255
STUB
chmod +x "$O/bin/ssh"
export ORCH_CONTACT_LOG="$CONTACT" ORCH_REPLY_DIR="$O"
cat > "$O/hosts.json" <<JSON
[
  {"host": "canary.invalid", "user": "root", "role": "pve/lxc-canary.rb", "label": "canary", "ct_id": 1, "canary": true},
  {"host": "fleet.invalid",  "user": "root", "role": "pve/lxc-fleet.rb",  "label": "fleet",  "ct_id": 2}
]
JSON
EXP="$SHA_B"
printf 'setup_main_head_commit_info{commit="%s"} 1\nsetup_main_head_check_status{result="ok"} 1\n' "$EXP" > "$O/textfile/drift-checker.prom"
echo "status=success sha=$EXP drift=0 duration=1 old=$EXP verified_sha=$EXP ts=now" > "$O/fleet.invalid.reply"

run_orch() { # canary reply text (empty = unreachable), rc
    : > "$CONTACT"
    if [[ -n "$1" ]]; then echo "$1" > "$CANARY_REPLY"; echo "${2:-0}" > "$CANARY_REPLY.rc"; else rm -f "$CANARY_REPLY" "$CANARY_REPLY.rc"; fi
    PATH="$O/bin:$PATH" \
    AUTO_MITAMAE_ORCH_LOCK_FILE="$O/orch.lock" \
    AUTO_MITAMAE_ORCH_TEXTFILE_DIR="$O/textfile" \
    AUTO_MITAMAE_ORCH_HOSTS_JSON="$O/hosts.json" \
    AUTO_MITAMAE_ORCH_SSH_KEY="$O/nokey" \
    AUTO_MITAMAE_ORCH_SSH_KNOWN_HOSTS="$O/known" \
        bash "$ORCH" >"$O/orch.out" 2>"$O/orch.err"
    ORC=$?
}
fleet_contacted() { grep -c 'fleet.invalid' "$CONTACT" | tr -d ' '; }
gate() { grep -oE 'auto_mitamae_canary_gate\{result="[a-z]+"\}' "$O/textfile/auto-mitamae.prom" | cut -d'"' -f2; }
cstatus() { grep -oE 'auto_mitamae_canary_last_status\{result="[a-z_]+"\}' "$O/textfile/auto-mitamae.prom" | cut -d'"' -f2; }

run_orch ""                                                       # ssh error, no status line
assert_eq "s3 unreachable canary → fleet not contacted" 0 "$(fleet_contacted)"
assert_eq "s3 unreachable → gate hold" hold "$(gate)"
assert_eq "s3 unreachable → raw status kept" ssh_unreachable "$(cstatus)"
assert_eq "s3 unreachable → exit 0 (retry next cron)" 0 "$ORC"

run_orch "status=lock_held ts=now" 0
assert_eq "s3 lock_held canary → fleet not contacted" 0 "$(fleet_contacted)"
assert_eq "s3 lock_held → gate hold" hold "$(gate)"
assert_eq "s3 lock_held → raw status kept" lock_held "$(cstatus)"

run_orch "status=sha_mismatch expected=$EXP actual=$SHA_A old=$SHA_A ts=now" 1
assert_eq "s3 sha_mismatch canary → fleet not contacted" 0 "$(fleet_contacted)"
assert_eq "s3 sha_mismatch → gate hold" hold "$(gate)"
assert_eq "s3 sha_mismatch → raw status kept" sha_mismatch "$(cstatus)"

run_orch "status=up_to_date sha=$EXP drift=0 duration=0 old=$EXP ts=now" 0   # pre-0009 runner shape
assert_eq "s3 up_to_date WITHOUT verified_sha → fleet not contacted" 0 "$(fleet_contacted)"
assert_eq "s3 unverified up_to_date → gate hold" hold "$(gate)"
assert_eq "s3 unverified up_to_date → raw status kept" up_to_date "$(cstatus)"

run_orch "status=up_to_date sha=$EXP drift=0 duration=0 old=$EXP verified_sha=$SHA_A ts=now" 0
assert_eq "s3 up_to_date verified for ANOTHER sha → fleet not contacted" 0 "$(fleet_contacted)"
assert_eq "s3 up_to_date verified for ANOTHER sha → raw status kept" up_to_date "$(cstatus)"

run_orch "status=mitamae_fail sha=$EXP drift=1 duration=3 old=$SHA_A ts=now" 1
assert_eq "s3 mitamae_fail canary → fleet not contacted" 0 "$(fleet_contacted)"
assert_eq "s3 mitamae_fail → gate fail" fail "$(gate)"
assert_eq "s3 mitamae_fail → raw status for AutoMitamaeCanaryFailing" mitamae_fail "$(cstatus)"

run_orch "status=up_to_date sha=$EXP drift=0 duration=0 old=$EXP verified_sha=$EXP ts=now" 0
assert_eq "s3 verified up_to_date → fleet contacted" 1 "$(fleet_contacted)"
assert_eq "s3 verified up_to_date → gate pass" pass "$(gate)"

run_orch "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now" 0
assert_eq "s3 success → fleet contacted" 1 "$(fleet_contacted)"
assert_eq "s3 success → gate pass" pass "$(gate)"
assert_eq "s3 success → cycle complete" "orchestrator: cycle complete at expected_sha=$EXP" "$(cat "$O/orch.out")"

run_orch "status=success sha=$SHA_A drift=1 duration=4 old=$SHA_A verified_sha=$SHA_A ts=now" 0
assert_eq "s3 success for a DIFFERENT sha → fleet not contacted" 0 "$(fleet_contacted)"
assert_eq "s3 success for a different sha → gate hold" hold "$(gate)"

run_orch "status=bogus_state ts=now" 0
assert_eq "s3 unknown status → fleet not contacted" 0 "$(fleet_contacted)"
assert_eq "s3 unknown status → gate hold" hold "$(gate)"

# review F6: gate series survives a hold→(next cycle) mid-cycle publish window
run_orch "status=lock_held ts=now" 0
assert_eq "s3/F6 gate line present after hold" 1 "$(grep -c '^auto_mitamae_canary_gate{' "$O/textfile/auto-mitamae.prom")"

# review F1: hosts.json validation — zero canary / malformed → refuse the cycle, contact nobody
cp "$O/hosts.json" "$O/hosts.json.bak"
cat > "$O/hosts.json" <<JSON
[ {"host": "fleet.invalid", "user": "root", "role": "pve/lxc-fleet.rb", "label": "fleet", "ct_id": 2} ]
JSON
run_orch "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now" 0
assert_eq "s3/F1 zero-canary hosts.json → nobody contacted" 0 "$(wc -l < "$CONTACT" | tr -d ' ')"
assert_eq "s3/F1 zero-canary hosts.json → cycle refused (exit 1)" 1 "$ORC"
echo '[ {"host": "canary.invalid", "user": "root", "role": "pve/lxc-canary.rb", "label": "canary", "canary": true' > "$O/hosts.json"
run_orch "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now" 0
assert_eq "s3/F1 malformed hosts.json → nobody contacted" 0 "$(wc -l < "$CONTACT" | tr -d ' ')"
assert_eq "s3/F1 malformed hosts.json → cycle refused (exit 1)" 1 "$ORC"
mv "$O/hosts.json.bak" "$O/hosts.json"

# multi-canary aggregation: fail beats hold beats pass
cat > "$O/hosts.json" <<JSON
[
  {"host": "canary.invalid",  "user": "root", "role": "pve/lxc-canary.rb",  "label": "canary",  "canary": true},
  {"host": "canary2.invalid", "user": "root", "role": "pve/lxc-canary2.rb", "label": "canary2", "canary": true},
  {"host": "fleet.invalid",   "user": "root", "role": "pve/lxc-fleet.rb",   "label": "fleet"}
]
JSON
echo "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now" > "$O/canary2.invalid.reply"
run_orch "status=lock_held ts=now" 0
assert_eq "s3 multi-canary pass+hold → fleet not contacted" 0 "$(fleet_contacted)"
assert_eq "s3 multi-canary pass+hold → gate hold" hold "$(gate)"
run_orch "status=mitamae_fail sha=$EXP drift=1 duration=3 old=$SHA_A ts=now" 1
assert_eq "s3 multi-canary pass+fail → gate fail" fail "$(gate)"
run_orch "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now" 0
assert_eq "s3 multi-canary pass+pass → fleet contacted" 1 "$(fleet_contacted)"
assert_eq "s3 multi-canary pass+pass → gate pass" pass "$(gate)"

# review D1: malformed answers must never pass the gate
run_orch "status=up_to_date not_verified_sha=$EXP ts=now" 0
assert_eq "s3/D1 not_verified_sha= key → fleet not contacted" 0 "$(fleet_contacted)"
run_orch "status=success sha=${EXP}z drift=1 duration=1 old=$SHA_A ts=now" 0
assert_eq "s3/D1 success with non-hex sha suffix → fleet not contacted" 0 "$(fleet_contacted)"
run_orch "status=success sha=$EXP sha=$SHA_A drift=1 duration=1 old=$SHA_A verified_sha=$EXP ts=now" 0
assert_eq "s3/D1 duplicated sha key → fleet not contacted" 0 "$(fleet_contacted)"
run_orch "status=state_write_fail sha=$EXP drift=1 duration=1 old=$SHA_A ts=now" 1
assert_eq "s3/D3 state_write_fail canary → gate hold" hold "$(gate)"

# review D6: the previous verdict stays published while a later canary is still being applied
echo "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now" > "$O/canary2.invalid.reply"
run_orch "status=lock_held ts=now" 0     # leaves gate=hold in the published file
touch "$O/canary2.invalid.sleep"          # stub sleeps 3s before answering for canary2
( : > "$CONTACT"; echo "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now" > "$CANARY_REPLY"; echo 0 > "$CANARY_REPLY.rc"
  PATH="$O/bin:$PATH" AUTO_MITAMAE_ORCH_LOCK_FILE="$O/orch.lock" AUTO_MITAMAE_ORCH_TEXTFILE_DIR="$O/textfile" AUTO_MITAMAE_ORCH_HOSTS_JSON="$O/hosts.json" AUTO_MITAMAE_ORCH_SSH_KEY="$O/nokey" AUTO_MITAMAE_ORCH_SSH_KNOWN_HOSTS="$O/known" bash "$ORCH" >"$O/orch.out" 2>"$O/orch.err" ) &
opid=$!
for _ in $(seq 1 40); do grep -q canary2.invalid "$CONTACT" 2>/dev/null && break; sleep 0.1; done
sleep 0.3   # canary1's publish has happened; canary2 is inside its 3s sleep
midgate=$(gate); midts=$(grep -c '^auto_mitamae_canary_gate_timestamp_seconds' "$O/textfile/auto-mitamae.prom")
wait "$opid"
assert_eq "s3/D6 mid-cycle publish still carries the previous verdict" hold "$midgate"
assert_eq "s3/D6 mid-cycle publish carries exactly one gate timestamp" 1 "$midts"
assert_eq "s3/D6 final verdict replaces it" pass "$(gate)"
assert_eq "s3/D6 final file has one gate line" 1 "$(grep -c '^auto_mitamae_canary_gate{' "$O/textfile/auto-mitamae.prom")"
rm -f "$O/canary2.invalid.sleep"

# review D5: empty file, string canary, duplicate host are refused
cp "$O/hosts.json" "$O/hosts.json.bak"
: > "$O/hosts.json"; run_orch "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now" 0
assert_eq "s3/D5 empty hosts.json → refused" 1 "$ORC"
printf '[{"host":"canary.invalid","user":"root","role":"pve/lxc-canary.rb","label":"canary","canary":true},{"host":"fleet.invalid","user":"root","role":"pve/lxc-fleet.rb","label":"fleet","canary":"true"}]\n' > "$O/hosts.json"
run_orch "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now" 0
assert_eq "s3/D5 string canary → refused" 1 "$ORC"
printf '[{"host":"canary.invalid","user":"root","role":"pve/lxc-canary.rb","label":"canary","canary":true},{"host":"canary.invalid","user":"root","role":"pve/lxc-other.rb","label":"canary-b"}]\n' > "$O/hosts.json"
run_orch "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now" 0
assert_eq "s3/D5 duplicate host → refused" 1 "$ORC"
mv "$O/hosts.json.bak" "$O/hosts.json"

# ---------------------------------------------------------------- scenario 5
echo "== scenario 5 (T1): narrow role grammar, enforced"
RT="$AUTO_MITAMAE_RUNNER_TEXTFILE_DIR"
PROM="$RT/auto-mitamae-runner.prom"
HOSTS_JSON="$REPO/cookbooks/auto-mitamae-orchestrator/files/hosts.json"
would_refuse() { awk '$1 == "auto_mitamae_runner_grammar_would_refuse" {print $2}' "$PROM" 2>/dev/null; }
grammar_ts() { awk '$1 == "auto_mitamae_runner_grammar_timestamp_seconds" {print $2}' "$PROM" 2>/dev/null; }
run_cmd() { # raw SSH_ORIGINAL_COMMAND -> prints status line; exit code lands in $T/rc
    local out
    out=$(SSH_ORIGINAL_COMMAND="$1" bash "$RUNNER" 2>"$T/runner.err"); echo $? > "$T/rc"
    echo "$out"
}
echo success > "$VERDICT"

# Every role the orchestrator sends today passes the narrow grammar.
roles_checked=0; saw_pve_host=0
while IFS= read -r r; do
    rm -f "$PROM"
    t0=$(date +%s)
    out=$(run_cmd "$r $SHA_B")
    assert_eq "s5 hosts.json role $r → would_refuse 0" 0 "$(would_refuse)"
    assert_eq "s5 hosts.json role $r → still converges" success "$(status_of "$out")"
    # A second same-SHA call must throttle: the state-file role sanitizer
    # accepts every live role (else that host converges every cycle).
    out=$(run_cmd "$r $SHA_B")
    assert_eq "s5 hosts.json role $r → second call up_to_date" up_to_date "$(status_of "$out")"
    assert_eq "s5 hosts.json role $r → up_to_date verified for the SHA" "$SHA_B" "$(grep -oE 'verified_sha=[a-f0-9]+' <<<"$out" | cut -d= -f2)"
    ts_v=$(grammar_ts)
    if [[ "$ts_v" =~ ^[0-9]+$ && "$ts_v" -ge "$t0" ]]; then ok "s5 $r timestamp is fresh"; else bad "s5 $r timestamp [$ts_v] older than $t0"; fi
    roles_checked=$((roles_checked+1))
    [[ "$r" == pve/pve-host.rb ]] && saw_pve_host=1
done < <(jq -r '.[].role' "$HOSTS_JSON")
# Positive control on the fixture itself: an empty or wrong hosts.json read
# would make the loop above vacuous.
if [[ "$roles_checked" -ge 18 ]]; then ok "s5 checked $roles_checked hosts.json roles"; else bad "s5 only $roles_checked hosts.json roles checked"; fi
assert_eq "s5 hosts.json includes the PVE host role" 1 "$saw_pve_host"
assert_eq "s5 metric file is world-readable for node_exporter" 644 "$(stat -c %a "$PROM")"
assert_eq "s5 no temp file left beside the metric" 0 "$(find "$RT" -name '*.tmp.*' | wc -l | tr -d ' ')"

# Role paths outside pve/<lower-case-name>.rb: refused before any git or
# mitamae step, and counted.
for r in ../x.rb /tmp/x.rb pve/../x.rb cookbooks/x.rb pve/Lxc-A.rb pve/lxc_a.rb pve/sub/x.rb ../pve/lxc-a.rb x/pve/lxc-a.rb; do
    rm -f "$PROM"
    before=$(calls); head_before=$(git -C "$T/target" rev-parse HEAD)
    out=$(run_cmd "$r $SHA_B")
    assert_eq "s5 '$r <sha>' → invalid_command" invalid_command "$(status_of "$out")"
    assert_eq "s5 '$r <sha>' → exit 1" 1 "$(rc_last)"
    assert_eq "s5 '$r <sha>' → would_refuse 1" 1 "$(would_refuse)"
    assert_eq "s5 '$r <sha>' did not run mitamae" "$before" "$(calls)"
    assert_eq "s5 '$r <sha>' did not touch the checkout" "$head_before" "$(git -C "$T/target" rev-parse HEAD)"
done

# Malformed commands: refused, and counted.
for c in "pve/lxc-a.rb" "pve/lxc-a.rb ${SHA_B:0:39}" "pve/lxc-a.rb $SHA_B extra" ""; do
    rm -f "$PROM"
    before=$(calls)
    out=$(run_cmd "$c")
    assert_eq "s5 '$c' → invalid_command" invalid_command "$(status_of "$out")"
    assert_eq "s5 '$c' → exit 1" 1 "$(rc_last)"
    assert_eq "s5 '$c' → would_refuse 1" 1 "$(would_refuse)"
    assert_eq "s5 '$c' did not run mitamae" "$before" "$(calls)"
done

# The metric is written on every invocation, also when the lock is held.
rm -f "$PROM"
out=$( exec 9>"$T/runner.lock"; flock -n 9; SSH_ORIGINAL_COMMAND="pve/lxc-test.rb $SHA_B" bash "$RUNNER" 2>/dev/null )
assert_eq "s5 lock_held run" lock_held "$(status_of "$out")"
assert_eq "s5 lock_held run still writes would_refuse 0" 0 "$(would_refuse)"

# A metric write that fails after mktemp (a full /var: chmod or mv fails)
# never costs the status line, and leaves no temp file behind.
for tool in chmod mv; do
    mkdir -p "$T/fail-$tool"; printf '#!/bin/bash\nexit 1\n' > "$T/fail-$tool/$tool"; chmod +x "$T/fail-$tool/$tool"
    out=$(PATH="$T/fail-$tool:$PATH" run_cmd "pve/lxc-test.rb $SHA_B")
    case "$(status_of "$out")" in
        success|up_to_date) ok "s5 failing $tool in the metric write → runner still answers (= $(status_of "$out"))" ;;
        *) bad "s5 failing $tool in the metric write broke the runner: [$out]" ;;
    esac
    assert_eq "s5 failing $tool → no temp file left" 0 "$(find "$RT" -name '*.tmp.*' | wc -l | tr -d ' ')"
done

# A missing textfile directory never costs the status line.
out=$(AUTO_MITAMAE_RUNNER_TEXTFILE_DIR="$T/no-such-dir" run_cmd "pve/lxc-test.rb $SHA_B")
case "$(status_of "$out")" in
    success|up_to_date) ok "s5 missing textfile dir → runner still answers (= $(status_of "$out"))" ;;
    *) bad "s5 missing textfile dir broke the runner: [$out]" ;;
esac

# ---------------------------------------------------------------- scenario 6
echo "== scenario 6 (T13): reconcile jitter is seeded from the machine, not the role"
# One role, two hostnames. With RECONCILE_INTERVAL_SEC=0 and a recorded
# success D seconds ago, the runner answers up_to_date iff D < jitter(host).
# The test computes each host's jitter the way the runner documents it and
# picks D between the two, so the hosts must answer differently.
JSPAN=100000
jit() { echo $(( $(printf '%s' "$1" | cksum | cut -d' ' -f1) % (JSPAN + 1) )); }
HA=fleet-host-a HB=fleet-host-b
ja=$(jit "$HA"); jb=$(jit "$HB")
if [[ "$ja" -eq "$jb" ]]; then bad "s6 fixture hostnames collide ($ja)"; fi
lo=$(( ja < jb ? ja : jb )); hi=$(( ja < jb ? jb : ja ))
D=$(( (lo + hi) / 2 ))
seed_state() { printf 'last_success_sha=%s\nlast_success_role=%s\nlast_success_epoch=%s\nlast_attempt_sha=%s\nlast_attempt_status=success\nlast_attempt_epoch=1\n' "$SHA_B" "$ROLE" "$(( $(date +%s) - D ))" "$SHA_B" > "$T/state/apply-state"; }
echo success > "$VERDICT"
seed_state
# The production path runs `hostname -s`; a stub on PATH answers per host.
for h in "$HA" "$HB"; do mkdir -p "$T/host-$h"; printf '#!/bin/bash\n[ "$1" = -s ] || exit 64\necho %s\n' "$h" > "$T/host-$h/hostname"; chmod +x "$T/host-$h/hostname"; done
out_a=$(PATH="$T/host-$HA:$PATH" AUTO_MITAMAE_RECONCILE_INTERVAL_SEC=0 AUTO_MITAMAE_RECONCILE_JITTER_SEC=$JSPAN run_runner "$SHA_B")
seed_state
out_b=$(PATH="$T/host-$HB:$PATH" AUTO_MITAMAE_RECONCILE_INTERVAL_SEC=0 AUTO_MITAMAE_RECONCILE_JITTER_SEC=$JSPAN run_runner "$SHA_B")
exp_a=success; [[ "$D" -lt "$ja" ]] && exp_a=up_to_date
exp_b=success; [[ "$D" -lt "$jb" ]] && exp_b=up_to_date
assert_eq "s6 $HA (jitter $ja, success ${D}s ago)" "$exp_a" "$(status_of "$out_a")"
assert_eq "s6 $HB (jitter $jb, success ${D}s ago)" "$exp_b" "$(status_of "$out_b")"
[[ "$exp_a" != "$exp_b" ]] && ok "s6 one role, two machines → different reconcile_due" || bad "s6 fixture does not separate the hosts"

# ---------------------------------------------------------------- summary
echo
echo "auto-mitamae state scenarios: $pass passed, $fail failed (mitamae calls total: $(calls))"
[[ "$fail" -eq 0 ]]
