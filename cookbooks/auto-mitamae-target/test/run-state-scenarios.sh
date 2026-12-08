#!/bin/bash
# Hermetic regression harness for the auto-mitamae per-SHA apply state
# (ADR 0009). Runs the PRODUCTION scripts unmodified —
#   cookbooks/auto-mitamae-target/files/mitamae-runner.sh
#   cookbooks/auto-mitamae-orchestrator/files/orchestrator.sh
# — with their paths redirected into a throwaway tmpdir via the
# AUTO_MITAMAE_* / AUTO_MITAMAE_ORCH_* env hooks, a local bare git origin,
# a `bin/mitamae` stand-in whose verdict is a control file, a `hostname`
# stand-in that answers -s and -I from the environment, and an `ssh` stand-in on
# PATH that replays canned runner answers per host. No network, no real hosts,
# no root.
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
#      is enforced. Every entry recipe pve/*.rb is accepted and gives
#      would_refuse 0; traversal, absolute, non-pve, upper-case, underscore and
#      SHA-less commands, and malformed converge and probe-stdin commands, are
#      refused with invalid_command before any git or mitamae step and give
#      would_refuse 1; the metric is written on every invocation.
#   6. T13 (role split phase 2, J2): two hostnames with one role path get
#      different reconcile_due (the jitter is seeded from the machine: the
#      production `hostname -s` call, stubbed through PATH).
#   7. T5-1 (role split phase 5): `converge <sha> <key>` with the inventory body
#      on stdin converges only what fleet/pin.json of that SHA names, on the
#      machine the key names, and never while hosts.json still has a row for
#      the machine; a legacy command runs only on its own row's machine; every
#      refusal comes before mitamae.
#   8. T5-2: `probe-stdin` hashes stdin and touches nothing else.
#   9. T5-3: the orchestrator takes push set and canary from the pinned inventory
#      and hosts.json from the SHA it pushes; what it does when the pin, the
#      body, the mirror or the rows cannot be used; and one cycle in which the
#      ssh stand-in runs the production runner.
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
# The same for the two tools the runner calls from the checkout.
VERIFY="${SCENARIO_VERIFY:-$REPO/bin/fleet-verify}"
SELF="${SCENARIO_SELF:-$REPO/bin/fleet-self}"

T=$(mktemp -d "${TMPDIR:-/tmp}/auto-mitamae-scenarios.XXXXXX")
trap 'rm -rf "$T"' EXIT

pass=0; fail=0
ok()   { pass=$((pass+1)); echo "PASS  $*"; }
bad()  { fail=$((fail+1)); echo "FAIL  $*"; }
assert_eq() { # label expected actual
    if [[ "$2" == "$3" ]]; then ok "$1 (= $2)"; else bad "$1: expected [$2] got [$3]"; fi
}

digest() { sha256sum < "$1" | cut -d' ' -f1; }
field() { tr ' ' '\n' <<<"$2" | sed -n "s/^$1=//p"; }   # every value of token $1 in status line $2
pin_json() { # version, body, pin schema
    jq -n --argjson version "$1" --arg sha256 "$(digest "$2")" --argjson bytes "$(wc -c < "$2")" --argjson schema "$3" '
        {format: "fleet-pin", pin_schema: 1, home_monitor_commit: ("0" * 40),
         inventory: {parameter: "/host-registry/inventory", version: $version, sha256: $sha256, bytes: $bytes, schema: $schema}}'
}

# ---------------------------------------------------------------- fixtures
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@x GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@x
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

CALLS="$T/mitamae-calls.log"; : > "$CALLS"
VERDICT="$T/mitamae-verdict"; echo success > "$VERDICT"

# This machine, as `hostname` describes it: the production calls are
# `hostname -s` and `hostname -I`.
mkdir -p "$T/hostbin"
cat > "$T/hostbin/hostname" <<'STUB'
#!/bin/bash
case "$1" in
    -s) echo "$FAKE_HOSTNAME" ;;
    -I) [ "$FAKE_ADDRESSES" != fail ] || exit 1; echo "$FAKE_ADDRESSES " ;;
    *) exit 64 ;;
esac
STUB
chmod +x "$T/hostbin/hostname"
export PATH="$T/hostbin:$PATH"
ROWED=198.51.100.10     # an address with hosts.json rows
ROWLESS=198.51.100.77   # an address without one
export FAKE_HOSTNAME=host-a FAKE_ADDRESSES="$ROWED fd00::10"

git init -q -b main "$T/src"
mkdir -p "$T/src/bin"
cat > "$T/src/bin/mitamae" <<STUB
#!/bin/bash
# stand-in: append the invocation, exit per the control file.
# kill-parent simulates the runner dying mid-apply (reboot / OOM / ^C).
echo "\$*" >> "$CALLS"
printf '%s\n' "profile=\$AWS_PROFILE" "inventory=\$FLEET_INVENTORY" "machine=\$FLEET_MACHINE" \\
    "digest=\$(sha256sum "\$FLEET_INVENTORY" 2>/dev/null | cut -d' ' -f1)" > "$T/mitamae-env"
v=\$(cat "$VERDICT")
if [[ "\$v" == kill-parent ]]; then kill -9 \$PPID; exit 1; fi
[[ "\$v" == success ]]
STUB
chmod +x "$T/src/bin/mitamae"
echo a > "$T/src/a.txt"
# One row per entry recipe of the repository and for the two test roles, all on
# this machine's address; and one row of another machine.
ROWS="$T/src/cookbooks/auto-mitamae-orchestrator/files/hosts.json"
mkdir -p "$(dirname "$ROWS")"
for f in pve/lxc-test.rb pve/lxc-other.rb "$REPO"/pve/*.rb; do basename "$f"; done | jq -nR --arg ip "$ROWED" '
    [inputs | {host: $ip, user: "root", role: "pve/\(.)", label: (rtrimstr(".rb") | ltrimstr("lxc-"))}]
    + [{host: "198.51.100.12", user: "root", role: "pve/lxc-elsewhere.rb", label: "elsewhere"}]' > "$ROWS"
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
export AUTO_MITAMAE_FLEET_DIR="$T/fleet"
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
O="$T/orch"; mkdir -p "$O/textfile" "$O/bin" "$O/ssm" "$O/etc"
CONTACT="$O/contacted.log"; PUSHES="$O/pushes.log"
CANARY_REPLY="$O/canary.invalid.reply"   # must match the ssh stub: <host>.reply
# ssh stand-in: the LAST argv is the command; the host is the "user@host" argv
# before it. Replies come from a per-host file; missing file = ssh error with no
# status line (→ ssh_unreachable in the orchestrator). Logs the command and the
# digest of the stdin it got.
cat > "$O/bin/ssh" <<'STUB'
#!/bin/bash
host=""
for a in "$@"; do case "$a" in *@*) host="$a";; esac; done
echo "$host" >> "$ORCH_CONTACT_LOG"
cat > "$ORCH_REPLY_DIR/stdin"
echo "${host#*@} ${*: -1} stdin=$(sha256sum < "$ORCH_REPLY_DIR/stdin" | cut -d' ' -f1)" >> "$ORCH_PUSH_LOG"
if [[ -x "$ORCH_REPLY_DIR/${host#*@}.runner" ]]; then exec "$ORCH_REPLY_DIR/${host#*@}.runner" "${@: -1}" < "$ORCH_REPLY_DIR/stdin"; fi
f="$ORCH_REPLY_DIR/${host#*@}.reply"
[[ -f "$ORCH_REPLY_DIR/${host#*@}.sleep" ]] && sleep 3
if [[ -f "$f" ]]; then cat "$f"; exit "$(cat "$f.rc" 2>/dev/null || echo 0)"; fi
echo "ssh: connect to host ${host#*@}: No route to host" >&2
exit 255
STUB
# aws stand-in: one envelope file per parameter version.
cat > "$O/bin/aws" <<'STUB'
#!/bin/bash
echo "$*" >> "$ORCH_REPLY_DIR/aws.log"
[[ -e "$ORCH_REPLY_DIR/ssm/down" ]] && { echo "Could not connect to the endpoint URL" >&2; exit 255; }
[[ "$1 $2 $3" == "ssm get-parameter --name" && "$4" == /host-registry/inventory:* ]] || exit 252
cat "$ORCH_REPLY_DIR/ssm/${4##*:}" 2>/dev/null || { echo "ParameterVersionNotFound" >&2; exit 254; }
STUB
chmod +x "$O/bin/ssh" "$O/bin/aws"
export ORCH_CONTACT_LOG="$CONTACT" ORCH_PUSH_LOG="$PUSHES" ORCH_REPLY_DIR="$O"

# The setup repository the orchestrator mirrors: hosts.json and the pin.
OSRC="$O/src"; OROWS="$OSRC/cookbooks/auto-mitamae-orchestrator/files/hosts.json"
git init -q -b main "$OSRC"; git init -q -b main --bare "$O/origin.git"; git -C "$OSRC" remote add origin "$O/origin.git"
mkdir -p "$(dirname "$OROWS")" "$OSRC/fleet" "$OSRC/roles" "$OSRC/bin"
OVERSION=10
row() { # label [canary]
    jq -nc --arg l "$1" --arg c "${2:-}" '{host: "\($l).invalid", user: "root", role: "pve/lxc-\($l).rb", label: $l} + if $c == "" then {} else {canary: true} end'
}
machine() { # key, ring, extra jq on the entry
    jq -nc --arg k "$1" --arg ring "$2" "{key: \$k, value: ({kind: \"lxc\", ip: \"\\(\$k).invalid\", managed: true, state: \"active\", ring: \$ring,
        hostnames: [\$k], converge: {mode: \"push\", user: \"root\"}, roles: []} | ${3:-.})}"
}
envelope() { jq -n --arg body "$(gzip -nc "$1" | base64 -w0)" --arg sha256 "$(digest "$1")" '{body: $body, encoding: "gzip+base64", format: "fleet-inventory", schema: 3, sha256: $sha256}'; }
set_rows() { printf '%s\n' "$@" | jq -s . > "$OROWS"; }     # row objects
set_machines() { # machine entries: a new inventory version, published to SSM and pinned
    OVERSION=$((OVERSION + 1)); OBODY="$O/body-$OVERSION.json"
    printf '%s\n' "$@" | jq -sc --argjson schema "${OSCHEMA:-3}" '{machines: from_entries, schema: $schema, source: {}}' > "$OBODY"
    ODIGEST=$(digest "$OBODY")
    envelope "$OBODY" > "$O/ssm/$OVERSION"
    pin_json "$OVERSION" "$OBODY" "${OSCHEMA:-3}" > "$OSRC/fleet/pin.json"
}
expect_sha() { printf 'setup_main_head_commit_info{commit="%s"} 1\nsetup_main_head_check_status{result="%s"} 1\n' "$1" "${2:-ok}" > "$O/textfile/drift-checker.prom"; }
commit_orch() { # commits the tree, makes it the expected SHA and lets every fleet host succeed on it
    git -C "$OSRC" add -A; git -C "$OSRC" commit -q --allow-empty -m "${1:-tree}"; git -C "$OSRC" push -q origin main
    EXP=$(git -C "$OSRC" rev-parse HEAD); expect_sha "$EXP"
    local h
    for h in fleet canary2; do echo "status=success sha=$EXP drift=0 duration=1 old=$EXP verified_sha=$EXP ts=now" > "$O/$h.invalid.reply"; done
}
set_rows "$(row canary canary)" "$(row fleet)"
set_machines "$(machine canary canary)" "$(machine fleet default)"
commit_orch

orch() {
    PATH="$O/bin:$PATH" \
    AUTO_MITAMAE_ORCH_LOCK_FILE="$O/orch.lock" \
    AUTO_MITAMAE_ORCH_TEXTFILE_DIR="$O/textfile" \
    AUTO_MITAMAE_ORCH_FLEET_DIR="$O/fleet" \
    AUTO_MITAMAE_ORCH_HOLD_FILE="$O/etc/hold" \
    AUTO_MITAMAE_ORCH_SETUP_SHA_FILE="$O/etc/orchestrator-sha" \
    AUTO_MITAMAE_ORCH_SETUP_URL="${ORIGIN_URL:-$O/origin.git}" \
    AUTO_MITAMAE_ORCH_SSH_KEY="$O/nokey" \
    AUTO_MITAMAE_ORCH_SSH_KNOWN_HOSTS="$O/known" \
        bash "$ORCH" >"$O/orch.out" 2>"$O/orch.err" </dev/null
}
run_orch() { # canary reply text (empty = unreachable), rc
    : > "$CONTACT"; : > "$PUSHES"; : > "$O/aws.log"
    if [[ -n "$1" ]]; then echo "$1" > "$CANARY_REPLY"; echo "${2:-0}" > "$CANARY_REPLY.rc"; else rm -f "$CANARY_REPLY" "$CANARY_REPLY.rc"; fi
    orch
    ORC=$?
}
contacted() { sed 's/.*@//; s/\.invalid$//' "$CONTACT" | paste -sd' '; }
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

# review F1: the push set is validated — no active canary, malformed rows → refuse the cycle, contact nobody
refused_cycle() { # label
    run_orch "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now" 0
    assert_eq "$1 → nobody contacted, cycle refused (exit 1)" "0 1" "$(wc -l < "$CONTACT" | tr -d ' ') $ORC"
}
set_machines "$(machine canary default)" "$(machine fleet default)"; commit_orch "no canary"
refused_cycle "s3/F1 inventory without a canary (the canary row does not count)"
set_machines "$(machine canary canary '.state = "draining"')" "$(machine fleet default)"; commit_orch "draining canary"
refused_cycle "s3/F1 inventory whose only canary is draining"
set_machines "$(machine canary canary)" "$(machine fleet default)"
echo '[ {"host": "canary.invalid", "user": "root", "role": "pve/lxc-canary.rb", "label": "canary", "canary": true' > "$OROWS"; commit_orch "malformed rows"
refused_cycle "s3/F1 malformed hosts.json"

# multi-canary aggregation: fail beats hold beats pass
set_rows "$(row canary canary)" "$(row canary2 canary)" "$(row fleet)"
set_machines "$(machine canary canary)" "$(machine canary2 canary)" "$(machine fleet default)"
commit_orch "two canaries"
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
  orch ) &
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

# review D5: an empty push set, an address used twice, an empty hosts.json and bad rows are refused
set_machines "$(machine canary canary '.converge.mode = "manual"')" "$(machine fleet default '.state = "planned"')"; commit_orch "empty push set"
refused_cycle "s3/D5 empty inventory push set"
set_machines "$(machine canary canary)" "$(machine fleet default '.ip = "canary.invalid"')"; commit_orch "shared ip"
refused_cycle "s3/D5 two push machines with one ip"
set_machines "$(machine canary canary)" "$(machine fleet default 'del(.converge.user)')"; set_rows "$(row canary canary)"; commit_orch "no user"
refused_cycle "s3/D5 push machine without a user"
set_machines "$(machine canary canary)" "$(machine fleet default)"
: > "$OROWS"; commit_orch "empty file"
refused_cycle "s3/D5 hosts.json without a document"
set_rows "$(row canary canary)" "$(row fleet | jq -c '.canary = "true"')"; commit_orch "string canary"
refused_cycle "s3/D5 string canary"
set_rows "$(row canary canary)" "$(row fleet | jq -c '.host = "canary.invalid"')"; commit_orch "duplicate host"
refused_cycle "s3/D5 duplicate row host"
set_rows "$(row canary canary)" "$(row fleet | jq -c '.label = "fleet\"} 1"')"; commit_orch "label is no key"
refused_cycle "s3/D5 row label that is no machine key"
set_rows "$(row canary canary)" "$(row fleet | jq -c '.role = ""')"; commit_orch "empty role"
refused_cycle "s3/D5 row with an empty role"

# ---------------------------------------------------------------- scenario 5
echo "== scenario 5 (T1): narrow role grammar, enforced"
RT="$AUTO_MITAMAE_RUNNER_TEXTFILE_DIR"
PROM="$RT/auto-mitamae-runner.prom"
would_refuse() { awk '$1 == "auto_mitamae_runner_grammar_would_refuse" {print $2}' "$PROM" 2>/dev/null; }
grammar_ts() { awk '$1 == "auto_mitamae_runner_grammar_timestamp_seconds" {print $2}' "$PROM" 2>/dev/null; }
run_cmd() { # raw SSH_ORIGINAL_COMMAND -> prints status line; exit code lands in $T/rc
    local out
    out=$(SSH_ORIGINAL_COMMAND="$1" bash "$RUNNER" 2>"$T/runner.err"); echo $? > "$T/rc"
    echo "$out"
}
echo success > "$VERDICT"

# Every entry recipe passes the narrow grammar. The recipes, not the rows of the
# committed hosts.json: those leave one by one in role split phase 5.
roles_checked=0; saw_pve_host=0
while IFS= read -r r; do
    rm -f "$PROM"
    t0=$(date +%s)
    out=$(run_cmd "$r $SHA_B")
    assert_eq "s5 entry $r → would_refuse 0" 0 "$(would_refuse)"
    assert_eq "s5 entry $r → still converges" success "$(status_of "$out")"
    # A second same-SHA call must throttle: the state-file role sanitizer
    # accepts every live role (else that host converges every cycle).
    out=$(run_cmd "$r $SHA_B")
    assert_eq "s5 entry $r → second call up_to_date" up_to_date "$(status_of "$out")"
    assert_eq "s5 entry $r → up_to_date verified for the SHA" "$SHA_B" "$(grep -oE 'verified_sha=[a-f0-9]+' <<<"$out" | cut -d= -f2)"
    ts_v=$(grammar_ts)
    if [[ "$ts_v" =~ ^[0-9]+$ && "$ts_v" -ge "$t0" ]]; then ok "s5 $r timestamp is fresh"; else bad "s5 $r timestamp [$ts_v] older than $t0"; fi
    roles_checked=$((roles_checked+1))
    [[ "$r" == pve/pve-host.rb ]] && saw_pve_host=1
done < <(for f in "$REPO"/pve/*.rb; do echo "pve/$(basename "$f")"; done)
# Positive control on the fixture itself: an empty or wrong glob would make the
# loop above vacuous.
if [[ "$roles_checked" -ge 18 ]]; then ok "s5 checked $roles_checked entry recipes"; else bad "s5 only $roles_checked entry recipes checked"; fi
assert_eq "s5 the entry recipes include the PVE host's" 1 "$saw_pve_host"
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
key64=$(printf 'a%.0s' {1..64})
for c in "pve/lxc-a.rb" "pve/lxc-a.rb ${SHA_B:0:39}" "pve/lxc-a.rb $SHA_B extra" "" \
         "converge" "converge $SHA_B" "converge ${SHA_B:0:39} host-a" "converge $SHA_B Host-A" "converge $SHA_B 1host" \
         "converge $SHA_B host_a" "converge $SHA_B $key64" "converge $SHA_B host-a extra" "converge host-a $SHA_B" \
         "probe-stdin x" " probe-stdin" "probe"; do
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
out_a=$(FAKE_HOSTNAME="$HA" AUTO_MITAMAE_RECONCILE_INTERVAL_SEC=0 AUTO_MITAMAE_RECONCILE_JITTER_SEC=$JSPAN run_runner "$SHA_B")
seed_state
out_b=$(FAKE_HOSTNAME="$HB" AUTO_MITAMAE_RECONCILE_INTERVAL_SEC=0 AUTO_MITAMAE_RECONCILE_JITTER_SEC=$JSPAN run_runner "$SHA_B")
exp_a=success; [[ "$D" -lt "$ja" ]] && exp_a=up_to_date
exp_b=success; [[ "$D" -lt "$jb" ]] && exp_b=up_to_date
assert_eq "s6 $HA (jitter $ja, success ${D}s ago)" "$exp_a" "$(status_of "$out_a")"
assert_eq "s6 $HB (jitter $jb, success ${D}s ago)" "$exp_b" "$(status_of "$out_b")"
[[ "$exp_a" != "$exp_b" ]] && ok "s6 one role, two machines → different reconcile_due" || bad "s6 fixture does not separate the hosts"

# ---------------------------------------------------------------- scenario 7
echo "== scenario 7 (T5-1): converge <sha> <key> from the pinned inventory body"
FIXTURE="$REPO/test/fleet/fixtures/inventory-synthetic.json"
PIN="$T/src/fleet/pin.json"
CATALOG="$T/src/roles/catalog.json"
RTMP="$T/runner-tmp"; mkdir -p "$RTMP"
set_pin() { mkdir -p "$(dirname "$PIN")"; pin_json "$@" > "$PIN"; }
publish() { # commit the source tree and push it to the fixture's origin/main
    git -C "$T/src" add -A; git -C "$T/src" commit -q --allow-empty -m "$1"; git -C "$T/src" push -q origin main
    SHA=$(git -C "$T/src" rev-parse HEAD)
}
run_conv() { # stdin file, key
    local out
    out=$(FAKE_ADDRESSES="${ADDRESSES-$ROWLESS}" TMPDIR="$RTMP" SSH_ORIGINAL_COMMAND="converge $SHA $2" bash "$RUNNER" 2>"$T/runner.err" <"$1")
    echo $? > "$T/rc"
    echo "$out"
}
refused() { # label, status, status line; and mitamae did not run since $before
    assert_eq "s7 $1 → $2" "$2" "$(status_of "$3")"
    assert_eq "s7 $1 → exit 1, mitamae not run" "1 $before" "$(rc_last) $(calls)"
}
# 10 MB on a pipe. The marker appears only when a reader took all of it.
endless() { head -c 10000000 /dev/zero 2>/dev/null && : > "$T/drained"; }
drained() { if [[ -e "$T/drained" ]]; then echo drained; else echo "cut short"; fi; }
reconcile_now() { AUTO_MITAMAE_RECONCILE_INTERVAL_SEC=0 AUTO_MITAMAE_RECONCILE_JITTER_SEC=0 "$@"; }

BODY="$T/body-7.json"; cp "$FIXTURE" "$BODY"
DIGEST=$(digest "$BODY")
CACHE="$T/fleet/inventory-7.json"
install -m 755 "$VERIFY" "$T/src/bin/fleet-verify"
install -m 755 "$SELF" "$T/src/bin/fleet-self"
mkdir -p "$(dirname "$CATALOG")"; echo '{"inventory_schemas": [3]}' > "$CATALOG"
set_pin 7 "$BODY" 3
publish "pin version 7"
echo success > "$VERDICT"

# Nothing cached yet, so an ssh without stdin (`ssh -n`) has no body to use.
before=$(calls)
out=$(run_conv /dev/null host-a); refused "empty stdin, no cache" inventory_missing "$out"

out=$(run_conv "$BODY" host-a)
assert_eq "s7 body on stdin → success" success "$(status_of "$out")"
assert_eq "s7 the answer names inventory, machine, source and the proof" "$DIGEST host-a stdin $DIGEST $SHA" \
    "$(field inventory "$out") $(field machine "$out") $(field source "$out") $(field verified_inventory "$out") $(field verified_sha "$out")"
assert_eq "s7 mitamae ran converge.rb" "local converge.rb" "$(tail -1 "$CALLS")"
assert_eq "s7 converge.rb got the profile, the cached body and the key" \
    "profile=pve-bootstrap-ssm inventory=$CACHE machine=host-a digest=$DIGEST" "$(paste -sd' ' "$T/mitamae-env")"
assert_eq "s7 the cached body is world-readable" 644 "$(stat -c %a "$CACHE")"
assert_eq "s7 the state names the form, the inventory and the machine" "converge $DIGEST host-a" \
    "$(sed -n 's/^last_success_\(role\|inventory\|machine\)=//p' "$T/state/apply-state" | paste -sd' ')"
assert_eq "s7 no temp file is left" 0 "$(find "$RTMP" "$T/fleet" -type f ! -path "$CACHE" | wc -l | tr -d ' ')"

before=$(calls)
out=$(run_conv "$BODY" host-a)
assert_eq "s7 the next cycle is up_to_date with the proof" "up_to_date $DIGEST $SHA" \
    "$(status_of "$out") $(field verified_inventory "$out") $(field verified_sha "$out")"
assert_eq "s7 up_to_date did not run mitamae" "$before" "$(calls)"

# up_to_date needs every part of the proof.
cp "$T/state/apply-state" "$T/good-state"
for edit in "s/^last_success_inventory=.*/last_success_inventory=$(printf '0%.0s' {1..64})/" "s/^last_success_machine=.*/last_success_machine=host-b/" \
            "s/^last_success_role=.*/last_success_role=pve\/lxc-test.rb/" "s/^last_success_sha=.*/last_success_sha=$SHA_B/" \
            "/^last_success_inventory=/d" "/^last_success_machine=/d"; do
    sed "$edit" "$T/good-state" > "$T/state/apply-state"
    out=$(run_conv "$BODY" host-a)
    assert_eq "s7 state after '${edit:0:40}' → converges" success "$(status_of "$out")"
done
printf 'last_success_sha=%s\nlast_success_role=%s\nlast_success_epoch=%s\nlast_attempt_sha=%s\nlast_attempt_status=success\nlast_attempt_epoch=1\n' \
    "$SHA" "$ROLE" "$(date +%s)" "$SHA" > "$T/state/apply-state"
out=$(run_conv "$BODY" host-a)
assert_eq "s7 a pre-phase-5 state file → converges" success "$(status_of "$out")"

# A failed converge is retried, and proves nothing.
echo fail > "$VERDICT"
out=$(reconcile_now run_conv "$BODY" host-a)
assert_eq "s7 failed converge: the body is named, not proven" "mitamae_fail $DIGEST " "$(status_of "$out") $(field inventory "$out") $(field verified_inventory "$out")"
echo success > "$VERDICT"
out=$(run_conv "$BODY" host-a)
assert_eq "s7 the next cycle retries it" success "$(status_of "$out")"

# Empty stdin: the cached body, if it is the pinned one, and the answer says so.
out=$(reconcile_now run_conv /dev/null host-a)
assert_eq "s7 empty stdin, valid cache → converges from the cache" "success cache $DIGEST" "$(status_of "$out") $(field source "$out") $(field inventory "$out")"
before=$(calls)
printf ' ' >> "$CACHE"
out=$(run_conv /dev/null host-a); refused "empty stdin, altered cache" inventory_missing "$out"
out=$(run_conv "$BODY" host-a)
assert_eq "s7 a good body replaces the altered cache" "$DIGEST" "$(digest "$CACHE")"

# A body that is not the pinned one. The first has the pinned length.
sed 's/198\.51\.100\.11"/198.51.100.19"/' "$BODY" > "$T/body-altered.json"
assert_eq "s7 fixture: the altered body has the pinned length" "$(wc -c < "$BODY")" "$(wc -c < "$T/body-altered.json")"
head -c 1000 "$BODY" > "$T/body-truncated.json"
before=$(calls)
for b in altered truncated; do
    if cmp -s "$BODY" "$T/body-$b.json"; then bad "s7 fixture: body-$b.json equals the pinned body"; fi
    out=$(run_conv "$T/body-$b.json" host-a); refused "$b body" inventory_mismatch "$out"
    assert_eq "s7 $b body → the cache is untouched" "$DIGEST" "$(digest "$CACHE")"
done

# Size cap and stalled sender.
head -c 65537 /dev/zero > "$T/body-65537"
out=$(run_conv "$T/body-65537" host-a); refused "65,537 bytes" inventory_invalid "$out"
out=$(run_conv <(endless) host-a); refused "10 MB" inventory_invalid "$out"
assert_eq "s7 10 MB → the runner stops reading at the cap" "cut short" "$(drained)"
mkdir -p "$T/fast-timeout"
printf '#!/bin/bash\n[ "$1" = 30 ] || exit 64\nshift\nexec %s 1 "$@"\n' "$(command -v timeout)" > "$T/fast-timeout/timeout"; chmod +x "$T/fast-timeout/timeout"
out=$(PATH="$T/fast-timeout:$PATH" run_conv <(cat "$BODY"; sleep 4) host-a); refused "no end of input" inventory_invalid "$out"

# Identity: the key must be this machine's own.
out=$(FAKE_HOSTNAME=host-b run_conv "$BODY" host-a); refused "host-a's command on host-b" identity_mismatch "$out"
assert_eq "s7 the refusal names the machine" host-b "$(field self "$out")"
out=$(FAKE_HOSTNAME=stranger run_conv "$BODY" host-a); refused "a machine outside the inventory" identity_mismatch "$out"
assert_eq "s7 the refusal names no machine" none "$(field self "$out")"

# hosts.json decides the form.
out=$(ADDRESSES="10.0.0.1 $ROWED" run_conv "$BODY" host-a); refused "converge while the machine has a row" legacy_row_present "$out"
for a in "" fail; do
    out=$(ADDRESSES="$a" run_conv "$BODY" host-a); refused "converge, hostname -I gives [$a]" identity_mismatch "$out"
    assert_eq "s7 converge, hostname -I gives [$a] → names no machine" none "$(field self "$out")"
    out=$(FAKE_ADDRESSES="$a" run_cmd "$ROLE $SHA"); refused "legacy, hostname -I gives [$a]" identity_mismatch "$out"
done
for r in pve/lxc-elsewhere.rb pve/lxc-no-row.rb; do
    out=$(run_cmd "$r $SHA"); refused "'$r' on a machine without that row" identity_mismatch "$out"
done
out=$(FAKE_ADDRESSES="198.51.100.1 198.51.100.100" run_cmd "$ROLE $SHA"); refused "a legacy command, address only a prefix of the row's" identity_mismatch "$out"
out=$(run_cmd "$ROLE $SHA")
assert_eq "s7 a legacy command for the machine's own row still converges" success "$(status_of "$out")"
assert_eq "s7 a legacy answer has no inventory token" "" "$(field inventory "$out")$(field machine "$out")$(field source "$out")$(field verified_inventory "$out")"
out=$(run_conv "$BODY" host-a)
assert_eq "s7 the legacy proof does not count for converge" success "$(status_of "$out")"

# Local failures still answer.
touch "$T/not-a-dir"
before=$(calls)
out=$(AUTO_MITAMAE_FLEET_DIR="$T/not-a-dir/fleet" run_conv "$BODY" host-a); refused "cache not writable" state_write_fail "$out"
out=$(PATH="$T/badbin:$PATH" run_conv "$BODY" host-a); refused "no temp file for stdin" state_write_fail "$out"

# Commits whose pin, catalog or rows cannot be used.
echo '{"inventory_schemas": [3, 4]}' > "$CATALOG"; set_pin 8 "$BODY" 4; publish "pin schema 4, body schema 3"
out=$(run_conv "$BODY" host-a); refused "body schema differs from the pin's, both accepted" inventory_unsupported "$out"
echo '{"inventory_schemas": [3]}' > "$CATALOG"
jq -c '.schema = "3"' "$BODY" > "$T/body-schema-text.json"
set_pin 8 "$T/body-schema-text.json" 3; publish "body schema is text"
out=$(run_conv "$T/body-schema-text.json" host-a); refused "a body whose schema is the text 3" inventory_unsupported "$out"
jq -c '.schema = 4' "$BODY" > "$T/body-schema4.json"
set_pin 9 "$T/body-schema4.json" 4; publish "pin and body schema 4"
out=$(run_conv "$T/body-schema4.json" host-a); refused "schema 4, catalog accepts 3" inventory_unsupported "$out"
echo '{"inventory_schemas": [3, 4]}' > "$CATALOG"; publish "catalog accepts 4"
out=$(run_conv "$T/body-schema4.json" host-a)
assert_eq "s7 schema 4 once the catalog accepts it → success" success "$(status_of "$out")"

set_pin 7 "$BODY" 3; cp "$PIN" "$T/good-pin.json"
before=$(calls)
for edit in 'del(.inventory.sha256)' '.inventory.sha256 |= ascii_upcase' '.inventory.bytes = "7"' '.inventory.version = 0' '.inventory.parameter = "/host-registry/devices"' \
            '.pin_schema = 2' '.format = "other"' '.inventory.schema = null' '[.]'; do
    jq "$edit" "$T/good-pin.json" > "$PIN"; publish "malformed pin"
    out=$(run_conv "$BODY" host-a); refused "pin after '$edit'" pin_missing "$out"
done
echo '{' > "$PIN"; publish "pin is not JSON"
out=$(run_conv "$BODY" host-a); refused "pin is not JSON" pin_missing "$out"
git -C "$T/src" rm -q --cached fleet/pin.json; mv "$PIN" "$T/removed-pin.json"; publish "no pin"
out=$(run_conv "$BODY" host-a); refused "no pin" pin_missing "$out"

mkdir -p "$(dirname "$PIN")"; cp "$T/good-pin.json" "$PIN"; cp "$ROWS" "$T/good-rows.json"
echo '[' > "$ROWS"; publish "hosts.json is not JSON"
out=$(run_conv "$BODY" host-a); refused "converge, unreadable hosts.json" identity_mismatch "$out"
out=$(run_cmd "$ROLE $SHA"); refused "legacy, unreadable hosts.json" identity_mismatch "$out"
for rows in '[]' absent; do
    if [[ "$rows" == absent ]]; then mv "$ROWS" "$T/removed-rows.json"; else echo "$rows" > "$ROWS"; fi
    publish "hosts.json $rows"
    before=$(calls)
    out=$(run_cmd "$ROLE $SHA"); refused "legacy, hosts.json $rows" identity_mismatch "$out"
    out=$(ADDRESSES="$ROWED" run_conv "$BODY" host-a)
    assert_eq "s7 converge, hosts.json $rows → success" success "$(status_of "$out")"
done
cp "$T/good-rows.json" "$ROWS"; mv "$T/src/bin/fleet-verify" "$T/removed-verify"; publish "no fleet-verify"
before=$(calls)
out=$(run_conv "$BODY" host-a); refused "a checkout without bin/fleet-verify" inventory_invalid "$out"
printf '#!/bin/bash\necho "status=ok inventory=%s version=7 source=stdin machine=host-b"\n' "$DIGEST" > "$T/src/bin/fleet-verify"
chmod +x "$T/src/bin/fleet-verify"; publish "fleet-verify accepts another machine"
out=$(run_conv "$BODY" host-a); refused "a verdict for another machine" inventory_invalid "$out"
mv "$T/removed-verify" "$T/src/bin/fleet-verify"; publish "restored"
out=$(run_conv "$BODY" host-a)
assert_eq "s7 the restored tree converges" success "$(status_of "$out")"

# ---------------------------------------------------------------- scenario 8
echo "== scenario 8 (T5-2): probe-stdin under a forced command"
# As through sshd: SSH_CONNECTION is set, so no fixture path applies.
probe() { SSH_CONNECTION="10.0.0.1 1 10.0.0.2 22" TMPDIR="$RTMP" SSH_ORIGINAL_COMMAND=probe-stdin bash "$RUNNER" 2>"$T/runner.err" <"$1"; echo $? > "$T/rc"; }
head -c 65536 /dev/zero > "$T/body-65536"
before=$(calls); state_before=$(digest "$T/state/apply-state"); head_before=$(git -C "$T/target" rev-parse HEAD)
for f in "$BODY" "$T/body-65536" /dev/null; do
    out=$(probe "$f")
    assert_eq "s8 probe of $(basename "$f")" "probe $(sha256sum < "$f" | cut -d' ' -f1) $(wc -c < "$f") 0" \
        "$(status_of "$out") $(field sha256 "$out") $(field bytes "$out") $(rc_last)"
done
out=$(probe "$T/body-65537")
assert_eq "s8 65,537 bytes → inventory_invalid" "inventory_invalid 1" "$(status_of "$out") $(rc_last)"
out=$(probe <(endless))
assert_eq "s8 10 MB → inventory_invalid, and the runner stops reading at the cap" "inventory_invalid 1 cut short" "$(status_of "$out") $(rc_last) $(drained)"
out=$( exec 9>"$T/runner.lock"; flock -n 9; TMPDIR="$RTMP" SSH_ORIGINAL_COMMAND=probe-stdin bash "$RUNNER" 2>/dev/null <"$BODY" )
assert_eq "s8 a probe does not wait for the lock" probe "$(status_of "$out")"
assert_eq "s8 no mitamae, no state, no checkout, no temp file" "$before $state_before $head_before 0" \
    "$(calls) $(digest "$T/state/apply-state") $(git -C "$T/target" rev-parse HEAD) $(find "$RTMP" -type f | wc -l | tr -d ' ')"

# ---------------------------------------------------------------- scenario 9
echo "== scenario 9 (T5-3): orchestrator from the pinned inventory"
FPROM="$O/textfile/fleet-inventory.prom"; APROM="$O/textfile/auto-mitamae.prom"
NO_STDIN=$(digest /dev/null)
metric() { sed -n "s/^$1 //p" "$FPROM"; }                       # value of an exact series
on() { sed -nE "s/^$1\{result=\"([a-z_]+)\"\} 1\$/\1/p" "$FPROM" | paste -sd' '; }   # results that are 1
series() { grep -E "^$1\{" "$2" | paste -sd' '; }
legacy_ok() { echo "status=success sha=$EXP drift=1 duration=4 old=$SHA_A verified_sha=$EXP ts=now"; }
conv_ok() { echo "status=success sha=$EXP drift=1 duration=4 old=$SHA_A inventory=${2:-$ODIGEST} machine=${1:-canary} source=${3:-stdin} verified_sha=$EXP verified_inventory=${2:-$ODIGEST} ts=now"; }
age_textfile() { if [[ -f "$FPROM" ]]; then sed -i 's/^\(fleet_orchestrator_cycle_timestamp_seconds\) .*/\1 1/' "$FPROM"; fi; }
fresh_textfile() { [[ "$(metric fleet_orchestrator_cycle_timestamp_seconds)" -ge "$t0" ]] && echo fresh || echo stale; }
cycle() { age_textfile; t0=$(date +%s); run_orch "$@"; }

ALL_MACHINES=("$(machine canary canary)" "$(machine fleet default)" "$(machine newhost default '.state = "draining"')"
    "$(machine planned default '.state = "planned"')" "$(machine manual default '.converge = {mode: "manual"}')" "$(machine unmanaged canary '.managed = false')")
CANARY_ROWS=("$(row canary canary)" "$(row fleet)")
fixture() { # rows of the tree (set_rows arguments), and the machines above on a new version
    set_rows "$@"; set_machines "${ALL_MACHINES[@]}"; commit_orch
    conv_ok newhost > "$O/newhost.invalid.reply"
}
SETUP_SHA=$(printf 'a%.0s' {1..40}); echo "$SETUP_SHA" > "$O/etc/orchestrator-sha"

# Row present → legacy command, no stdin; row absent → converge with the body.
echo '{"inventory_schemas": [3, 4]}' > "$OSRC/roles/catalog.json"   # newer than the installed orchestrator
fixture "${CANARY_ROWS[@]}"
cycle "$(legacy_ok)"
assert_eq "s9 mixed cycle: command and stdin per machine" \
    "canary.invalid pve/lxc-canary.rb $EXP stdin=$NO_STDIN fleet.invalid pve/lxc-fleet.rb $EXP stdin=$NO_STDIN newhost.invalid converge $EXP newhost stdin=$ODIGEST" "$(paste -sd' ' "$PUSHES")"
assert_eq "s9 mixed cycle: pin, inventory, push set, hold" "ok ok 3 0" \
    "$(on fleet_pin_status) $(on fleet_inventory_status) $(metric fleet_push_set_size) $(metric fleet_hold)"
assert_eq "s9 fleet_pin_info is the pin" "fleet_pin_info{version=\"$OVERSION\",sha256=\"$ODIGEST\",schema=\"3\"} 1" "$(series fleet_pin_info "$FPROM")"
assert_eq "s9 accepted_schemas is the installed list, not the catalogue's at the SHA" \
    "fleet_orchestrator_info{accepted_schemas=\"3\",setup_sha=\"$SETUP_SHA\"} 1" "$(series fleet_orchestrator_info "$FPROM")"
assert_eq "s9 no orphan and no identity series" "" "$(series 'fleet_(legacy_row_orphan|identity_mismatch)' "$FPROM")"
assert_eq "s9 grammar per host" 'auto_mitamae_last_apply_grammar{host="canary",form="legacy"} 1 auto_mitamae_last_apply_grammar{host="fleet",form="legacy"} 1 auto_mitamae_last_apply_grammar{host="newhost",form="converge"} 1' \
    "$(series auto_mitamae_last_apply_grammar "$APROM")"
assert_eq "s9 inventory info for the converge host only" "auto_mitamae_last_apply_inventory_info{host=\"newhost\",inventory=\"$ODIGEST\",source=\"stdin\"} 1" \
    "$(series auto_mitamae_last_apply_inventory_info "$APROM")"
assert_eq "s9 the textfile is world-readable, no temp file is left" "644 0" "$(stat -c %a "$FPROM") $(find "$O/textfile" "$O/fleet" -maxdepth 1 -name '*.tmp.*' | wc -l | tr -d ' ')"
assert_eq "s9 the body is fetched by version" "ssm get-parameter --name /host-registry/inventory:$OVERSION --query Parameter.Value --output text --profile pve-bootstrap-ssm --region ap-northeast-1" "$(cat "$O/aws.log")"
cycle "$(legacy_ok)"
assert_eq "s9 the next cycle uses the cached body" "0 ok" "$(wc -l < "$O/aws.log" | tr -d ' ') $(on fleet_inventory_status)"
touch "$O/ssm/down"; cycle "$(legacy_ok)"
assert_eq "s9 SSM down with a cache hit → normal cycle" "canary fleet newhost ok" "$(contacted) $(on fleet_inventory_status)"
rm -f "$O/ssm/down"

# The canary is the inventory's; hosts.json needs none.
for rows in no-canary-row empty absent; do
    case "$rows" in
        no-canary-row) fixture "$(row fleet)" ;;
        empty)  fixture; echo '[]' > "$OROWS"; commit_orch; conv_ok newhost > "$O/newhost.invalid.reply" ;;
        absent) mv "$OROWS" "$O/removed-rows"; commit_orch; conv_ok newhost > "$O/newhost.invalid.reply" ;;
    esac
    if [[ "$rows" != no-canary-row ]]; then conv_ok fleet > "$O/fleet.invalid.reply"; fi
    cycle "$(conv_ok)"
    assert_eq "s9 hosts.json $rows → normal cycle, converge canary first" "canary.invalid converge $EXP canary stdin=$ODIGEST|canary fleet newhost|pass" "$(head -1 "$PUSHES")|$(contacted)|$(gate)"
done

# A converge canary must prove SHA, body and machine. fleet still has its row: a
# held canary holds the legacy machines too.
fixture "$(row fleet)"
OTHER=$(printf 'b%.0s' {1..64})
canary_case() { # label, expected gate, reply
    run_orch "$3"
    assert_eq "s9 converge canary: $1 → $2" "$2 $([[ "$2" == pass ]] && echo "canary fleet newhost" || echo canary)" "$(gate) $(contacted)"
}
utd="status=up_to_date sha=$EXP drift=0 duration=0 old=$EXP verified_sha=$EXP inventory=$ODIGEST machine=canary source=stdin"
canary_case "up_to_date with the proof" pass "$utd verified_inventory=$ODIGEST ts=now"
canary_case "up_to_date without verified_inventory" hold "$utd ts=now"
canary_case "up_to_date verified for another body" hold "$utd verified_inventory=$OTHER ts=now"
canary_case "success with another body" hold "$(conv_ok canary "$OTHER")"
canary_case "success for another machine" hold "$(conv_ok fleet)"
canary_case "success without inventory tokens" hold "$(legacy_ok)"
canary_case "success for another SHA" hold "$(conv_ok | sed "s/$EXP/$SHA_A/g")"
canary_case "a repeated machine token" hold "$(conv_ok) machine=canary"
canary_case "a malformed inventory token" hold "$(conv_ok canary "${ODIGEST}0")"
assert_eq "s9 a malformed inventory token is dropped from the metrics" "" "$(series auto_mitamae_last_apply_inventory_info "$APROM")"
run_orch "$(conv_ok canary "" network)"
assert_eq "s9 an unknown source is dropped from the metrics" "" "$(series auto_mitamae_last_apply_inventory_info "$APROM" | grep 'host="canary"')"
run_orch "$(conv_ok canary "" cache)"
assert_eq "s9 source=cache is published" 1 "$(grep -c '^auto_mitamae_last_apply_inventory_info{host="canary",.*source="cache"} 1$' "$APROM")"
for st in pin_missing inventory_mismatch inventory_missing inventory_unsupported inventory_invalid identity_mismatch legacy_row_present; do
    run_orch "status=$st drift=0 old=$EXP ts=now" 1
    assert_eq "s9 canary $st → the cycle aborts" "fail $st canary" "$(gate) $(cstatus) $(contacted)"
done

# fleet_identity_mismatch stays until the machine passes the check.
run_orch "status=identity_mismatch self=other drift=0 old=$EXP ts=now" 1
assert_eq "s9 runner identity_mismatch is published" 1 "$(metric 'fleet_identity_mismatch{host="canary"}')"
run_orch "status=lock_held ts=now"
assert_eq "s9 an answer from before the check keeps it" 1 "$(metric 'fleet_identity_mismatch{host="canary"}')"
run_orch "$(conv_ok)"
assert_eq "s9 a success clears it" "" "$(series fleet_identity_mismatch "$FPROM")"
fixture "${CANARY_ROWS[@]}"; echo "status=identity_mismatch self=other drift=0 old=$EXP ts=now" > "$O/newhost.invalid.reply"; cycle "$(legacy_ok)"
echo '{"format": "fleet-pin"}' > "$OSRC/fleet/pin.json"; commit_orch; cycle "$(legacy_ok)"
assert_eq "s9 a converge machine keeps it while the rows alone are pushed" "canary fleet 1" "$(contacted) $(metric 'fleet_identity_mismatch{host="newhost"}')"
set_machines "$(machine canary canary)" "$(machine fleet default)"; commit_orch; cycle "$(legacy_ok)"
assert_eq "s9 a machine that left the push set loses it" "canary fleet " "$(contacted) $(series fleet_identity_mismatch "$FPROM")"

# Rows that contradict the inventory.
fixture "$(row canary canary)" "$(row fleet | jq -c '.host = "elsewhere.invalid"')" "$(row manual)" "$(row gone)"
cycle "$(legacy_ok)"
assert_eq "s9 row host differs from the inventory ip → pushed to neither" "canary newhost" "$(contacted)"
assert_eq "s9 … and reported" 'auto_mitamae_last_apply_status{host="fleet",result="identity_mismatch"} 1|1' \
    "$(grep 'last_apply_status{host="fleet"' "$APROM")|$(metric 'fleet_identity_mismatch{host="fleet"}')"
assert_eq "s9 rows outside the push set are orphans, not pushed" 'fleet_legacy_row_orphan{label="manual"} 1 fleet_legacy_row_orphan{label="gone"} 1' "$(series fleet_legacy_row_orphan "$FPROM")"
fixture "$(row canary canary | jq -c '.host = "elsewhere.invalid"')" "$(row fleet)"
cycle "$(legacy_ok)"
assert_eq "s9 the canary's row differs → the cycle aborts, nobody contacted" "fail identity_mismatch " "$(gate) $(cstatus) $(contacted)"

# An unusable inventory: the rows alone, gated by their canary row; without one, nobody.
break_inventory() { # condition, after fixture()
    case "$1" in
        digest_mismatch) envelope "$O/body-11.json" > "$O/ssm/$OVERSION" ;;
        garbage)         echo "not an envelope" > "$O/ssm/$OVERSION" ;;
        version_gone)    mv "$O/ssm/$OVERSION" "$O/ssm/gone-$OVERSION" ;;
        ssm_down)        touch "$O/ssm/down" ;;
        altered_cache)   touch "$O/ssm/down"; { cat "$OBODY"; echo; } > "$O/fleet/inventory-$OVERSION.json" ;;
        schema)          OSCHEMA=4 set_machines "${ALL_MACHINES[@]}"; commit_orch ;;
        schema_cached)   OSCHEMA=4 set_machines "${ALL_MACHINES[@]}"; commit_orch; cp "$OBODY" "$O/fleet/inventory-$OVERSION.json" ;;
        schema_of_pin)   pin_json "$OVERSION" "$OBODY" 4 > "$OSRC/fleet/pin.json"; commit_orch ;;
        schema_text)     OSCHEMA='"3"' set_machines "${ALL_MACHINES[@]}"; pin_json "$OVERSION" "$OBODY" 3 > "$OSRC/fleet/pin.json"; commit_orch ;;
        pin_absent)      mv "$OSRC/fleet/pin.json" "$O/removed-pin"; commit_orch ;;
        pin_invalid)     echo '{"format": "fleet-pin"}' > "$OSRC/fleet/pin.json"; commit_orch ;;
    esac
}
while read -r condition pin inventory; do
    inventory=${inventory#-}
    fixture "${CANARY_ROWS[@]}"; break_inventory "$condition"; cycle "$(legacy_ok)"
    assert_eq "s9 $condition, canary row → the rows alone" "canary.invalid pve/lxc-canary.rb $EXP fleet.invalid pve/lxc-fleet.rb $EXP|pass|0" "$(sed 's/ stdin=.*//' "$PUSHES" | paste -sd' ')|$(gate)|$ORC"
    assert_eq "s9 $condition → metrics" "$pin|$inventory||fresh" "$(on fleet_pin_status)|$(on fleet_inventory_status)|$(metric fleet_push_set_size)|$(fresh_textfile)"
    [[ "$condition" == *cache* ]] || assert_eq "s9 $condition → no body is cached" "" "$(find "$O/fleet" -name "inventory-$OVERSION.json*")"
    run_orch "status=mitamae_fail sha=$EXP drift=1 duration=3 old=$SHA_A ts=now" 1
    assert_eq "s9 $condition, canary row fails → fleet not contacted" "canary fail" "$(contacted) $(gate)"
    rm -f "$O/ssm/down"
    fixture "$(row fleet)"; break_inventory "$condition"; cycle "$(conv_ok)"
    assert_eq "s9 $condition, no canary row → nobody contacted" "|$pin|$inventory|0|fresh" "$(contacted)|$(on fleet_pin_status)|$(on fleet_inventory_status)|$ORC|$(fresh_textfile)"
    rm -f "$O/ssm/down"
done <<'CONDITIONS'
digest_mismatch ok digest_mismatch
garbage ok digest_mismatch
version_gone ok fetch_failed
ssm_down ok fetch_failed
altered_cache ok fetch_failed
schema ok schema_unsupported
schema_cached ok schema_unsupported
schema_of_pin ok schema_unsupported
schema_text ok schema_unsupported
pin_absent missing -
pin_invalid invalid -
CONDITIONS
fixture "${CANARY_ROWS[@]}"
echo tampered > "$O/fleet/inventory-$OVERSION.json"; cycle "$(legacy_ok)"
assert_eq "s9 an altered cache is fetched again" "ok $ODIGEST" "$(on fleet_inventory_status) $(digest "$O/fleet/inventory-$OVERSION.json")"

# The mirror: no fetch for a SHA it holds; a SHA it cannot get skips the cycle.
ORIGIN_URL="$O/no-such-origin.git" cycle "$(legacy_ok)"
assert_eq "s9 origin unreachable, SHA in the mirror → normal cycle" "canary fleet newhost ok" "$(contacted) $(on fleet_pin_status)"
for rows in canary-row no-canary-row; do
    if [[ "$rows" == canary-row ]]; then fixture "${CANARY_ROWS[@]}"; else fixture "$(row fleet)"; fi
    ORIGIN_URL="$O/no-such-origin.git" cycle "$(legacy_ok)"
    assert_eq "s9 origin unreachable, new SHA, $rows → skipped, nobody contacted" "|fetch_failed||0|fresh" "$(contacted)|$(on fleet_pin_status)|$(on fleet_inventory_status)|$ORC|$(fresh_textfile)"
done
mv "$O/fleet/setup.git" "$O/lost-mirror.git"; cycle "$(conv_ok)"
assert_eq "s9 a lost mirror is made again" "canary fleet newhost ok" "$(contacted) $(on fleet_pin_status)"
# A damaged one is not a tree without hosts.json: the machines with a row would get `converge`.
for lost in files/hosts.json files; do
    fixture "${CANARY_ROWS[@]}" "$(row "lost-${#lost}")"; cycle "$(legacy_ok)"     # a new blob and tree, fetched as loose objects
    object=$(git -C "$OSRC" rev-parse "$EXP:cookbooks/auto-mitamae-orchestrator/$lost"); object="$O/fleet/setup.git/objects/${object:0:2}/${object:2}"
    mv "$object" "$O/lost-object"
    refused_cycle "s9 the mirror lost the object of $lost"
    mv "$O/lost-object" "$object"; cycle "$(legacy_ok)"
    assert_eq "s9 … and with it again → normal cycle" "canary fleet newhost ok" "$(contacted) $(on fleet_pin_status)"
done

# Cycles that end early still say they ran, and keep the last known state.
state_before=$(series 'fleet_(pin|inventory)_[a-z]+' "$FPROM")
touch "$O/etc/hold"; cycle "$(conv_ok)"
assert_eq "s9 hold file → nobody contacted" "|1|0|fresh" "$(contacted)|$(metric fleet_hold)|$ORC|$(fresh_textfile)"
assert_eq "s9 hold file → the last state is kept" "$state_before 3" "$(series 'fleet_(pin|inventory)_[a-z]+' "$FPROM") $(metric fleet_push_set_size)"
rm -f "$O/etc/hold"
expect_sha "$EXP" api_failure; cycle "$(conv_ok)"
assert_eq "s9 drift-checker failure → skipped, timestamp written, state kept" "|0|fresh|$state_before" "$(contacted)|$(metric fleet_hold)|$(fresh_textfile)|$(series 'fleet_(pin|inventory)_[a-z]+' "$FPROM")"
expect_sha "$EXP"
set_machines "$(machine fleet default)"; commit_orch "no canary"; cycle "$(conv_ok)"
assert_eq "s9 refused cycle → timestamp written" "|1|fresh" "$(contacted)|$ORC|$(fresh_textfile)"

# The pinned version and the two newest others stay in the cache.
for v in 1 2 3; do echo x > "$O/fleet/inventory-$v.json"; done
echo keep > "$O/fleet/applied.json"
fixture "${CANARY_ROWS[@]}"; cycle "$(legacy_ok)"
assert_eq "s9 three bodies are kept, the pinned one among them" "3 yes keep" \
    "$(find "$O/fleet" -name 'inventory-*.json' | wc -l | tr -d ' ') $([[ -f "$O/fleet/inventory-$OVERSION.json" ]] && echo yes) $(cat "$O/fleet/applied.json")"

# Both production scripts in one cycle: the canary's ssh runs the real runner.
fixture "$(row fleet)"
cp "$T/src/bin/mitamae" "$VERIFY" "$SELF" "$OSRC/bin/"; mv "$OSRC/bin/$(basename "$VERIFY")" "$O/v"; mv "$OSRC/bin/$(basename "$SELF")" "$O/s"
install -m 755 "$O/v" "$OSRC/bin/fleet-verify"; install -m 755 "$O/s" "$OSRC/bin/fleet-self"
commit_orch "runnable tree"; conv_ok newhost > "$O/newhost.invalid.reply"
git clone -q "$O/origin.git" "$O/target"
cat > "$O/canary.invalid.runner" <<STUB
#!/bin/bash
FAKE_HOSTNAME=canary FAKE_ADDRESSES=198.51.100.50 TMPDIR="$RTMP" AUTO_MITAMAE_SETUP_DIR="$O/target" AUTO_MITAMAE_STATE_DIR="$O/state" \\
AUTO_MITAMAE_LOCK_FILE="$O/runner.lock" AUTO_MITAMAE_FLEET_DIR="$O/runner-fleet" SSH_ORIGINAL_COMMAND="\$1" exec bash "$RUNNER"
STUB
chmod +x "$O/canary.invalid.runner"; echo success > "$VERDICT"
for want in success up_to_date; do
    cycle ""
    assert_eq "s9 production runner answers $want → gate pass, fleet contacted" "$want pass canary fleet newhost" \
        "$(sed -nE 's/^auto_mitamae_last_apply_status\{host="canary",result="([a-z_]+)"\} 1$/\1/p' "$APROM") $(gate) $(contacted)"
done
assert_eq "s9 the runner applied the pinned body" "machine=canary digest=$ODIGEST" "$(sed -n '/^machine=/p;/^digest=/p' "$T/mitamae-env" | paste -sd' ')"

# ---------------------------------------------------------------- summary
echo
echo "auto-mitamae state scenarios: $pass passed, $fail failed (mitamae calls total: $(calls))"
[[ "$fail" -eq 0 ]]
