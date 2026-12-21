#!/bin/bash
# T4 (role split phase 1, PR C): bin/bootstrap-lxc-creds with stand-ins for
# ssh, pct, aws, runuser and chown on PATH and a scratch directory as the
# target's filesystem (BOOTSTRAP_LXC_CREDS_TARGET_ROOT). No host, no AWS.
#
# Asserts: a bare <CT> call and a call without --stdin are refused; --stdin
# replaces only the named section; --expect-arn mismatch exits 2; sts is
# tried 3 times; --check-reads prints names only and exits 3 when an
# expected OK is DENIED or an expected DENIED is OK; --user writes that home
# with that owner and runs the checks as that user; --profile default writes
# [default] in config; --pve-host never calls pct; the pair never appears in
# any argv and no parameter value is ever printed; a failed seed (ARN
# mismatch, sts failure, read mismatch) leaves the previous pair in place and
# no staging profile behind. The pct stand-in runs the target with the PATH
# `pct exec` really sets (no /usr/local/bin), and the target's own stand-ins
# for aws, runuser and chown live in <target root>/usr/local/bin, where
# awscli v2 lives on the CTs.
#
# BOOTSTRAP_LXC_CREDS points the harness at another copy of the script (the
# mutation runs recorded in the PR).
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
TOOL="${BOOTSTRAP_LXC_CREDS:-$REPO/bin/bootstrap-lxc-creds}"

T=$(mktemp -d "${TMPDIR:-/tmp}/bootstrap-lxc-creds-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS  $*"; }
bad() { fail=$((fail+1)); echo "FAIL  $*"; }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1 (= $2)"; else bad "$1: expected [$2] got [$3]"; fi; }
assert_has() { if grep -qF -- "$2" "$3"; then ok "$1"; else bad "$1: [$2] not in $(basename "$3")"; fi; }
assert_lacks() { if grep -qF -- "$2" "$3"; then bad "$1: [$2] found in $(basename "$3")"; else ok "$1"; fi; }

AKID=AKIAFLEETTESTKEY0001
SAK=fleet+test/secret+value+that+must+never+leak
OLD_SAK=old+shared+secret+value
SECRET_VALUE=SUPERSECRETPARAMETERVALUE
mkdir -p "$T/bin" "$T/fs" "$T/target-bin"
cat > "$T/bin/ssh" <<'STUB'
#!/bin/bash
# ssh stand-in: log argv, then run the remote command locally.
printf 'ssh' >> "$FAKE_LOG"; printf ' %q' "$@" >> "$FAKE_LOG"; echo >> "$FAKE_LOG"
args=("$@"); [[ "${args[0]}" == -n ]] && { args=("${args[@]:1}"); exec </dev/null; exec bash -c "${args[1]}"; }
bash -c "${args[1]}" | tee -a "$FAKE_DIR/target-stdout"
exit "${PIPESTATUS[0]}"
STUB
cat > "$T/bin/pct" <<'STUB'
#!/bin/bash
printf 'pct' >> "$FAKE_LOG"; printf ' %q' "$1" "$2" "$3" "$4" >> "$FAKE_LOG"; echo >> "$FAKE_LOG"
case "$1" in
  status) if [[ -f "$FAKE_DIR/stopped" ]]; then echo "status: stopped"; else echo "status: running"; fi ;;
  exec) shift 3; exec env PATH=/usr/sbin:/usr/bin:/sbin:/bin "$@" ;;
esac
STUB
cat > "$T/target-bin/runuser" <<'STUB'
#!/bin/bash
echo "runuser $1 $2" >> "$FAKE_LOG"
shift 3; exec "$@"
STUB
cat > "$T/target-bin/chown" <<'STUB'
#!/bin/bash
echo "chown $*" >> "$FAKE_LOG"
STUB
cat > "$T/target-bin/aws" <<'STUB'
#!/bin/bash
# aws stand-in: the profile must exist in $HOME/.aws/credentials; sts answers
# $FAKE_ARN; ssm answers from $FAKE_DIR/allowed and $FAKE_DIR/missing.
printf 'aws' >> "$FAKE_LOG"; printf ' %q' "$@" >> "$FAKE_LOG"; echo " HOME=$HOME" >> "$FAKE_LOG"
prof=""; name=""; query=""
while [[ $# -gt 0 ]]; do
  case "$1" in --profile) prof="$2"; shift ;; --name) name="$2"; shift ;; --query) query="$2"; shift ;; esac; shift
done
grep -qx "\[$prof\]" "$HOME/.aws/credentials" 2>/dev/null || { echo "The config profile ($prof) could not be found" >&2; exit 255; }
if [[ -n "$name" ]]; then
  if grep -qx -- "$name" "$FAKE_DIR/missing" 2>/dev/null; then echo "An error occurred (ParameterNotFound) when calling the GetParameter operation" >&2; exit 254; fi
  if grep -qx -- "$name" "$FAKE_DIR/allowed" 2>/dev/null; then
    if [[ "$query" == Parameter.Name ]]; then echo "$name"; else printf '{"Parameter":{"Name":"%s","Value":"%s"}}\n' "$name" "$FAKE_SECRET"; fi
    exit 0
  fi
  echo "An error occurred (AccessDeniedException) when calling the GetParameter operation: User: $FAKE_ARN is not authorized" >&2; exit 254
fi
[[ -f "$FAKE_DIR/sts-fail" ]] && { echo "An error occurred (InvalidClientTokenId)" >&2; exit 254; }
[[ -f "$FAKE_DIR/sts-sleep" ]] && { touch "$FAKE_DIR/sts-started"; sleep "$(cat "$FAKE_DIR/sts-sleep")"; }
echo "$FAKE_ARN"
STUB
chmod +x "$T/bin/"* "$T/target-bin/"*
export FAKE_LOG="$T/calls.log" FAKE_DIR="$T" FAKE_SECRET="$SECRET_VALUE" STS_RETRY_SLEEP=0
export FAKE_ARN="arn:aws:iam::123456789012:user/fleet/pro-dev"
export BOOTSTRAP_LXC_CREDS_TARGET_ROOT="$T/fs"
printf '/ssh-keys/orchestrator/public\n/ssh-keys/devices/pro/private\n' > "$T/allowed"
: > "$T/missing"
cat > "$T/reads.txt" <<'R'
# pro-dev
OK /ssh-keys/orchestrator/public
OK /ssh-keys/devices/pro/private
DENIED /ssh-keys/orchestrator/private
R

reset_fs() {
  rm -rf "$T/fs"; mkdir -p "$T/fs/root/.aws" "$T/fs/home/shin1ohno" "$T/fs/usr/local/bin"
  cp "$T/target-bin/"* "$T/fs/usr/local/bin/"
  printf '[alertmanager]\naws_access_key_id = AKIAALERTMANAGER0001\naws_secret_access_key = am-secret\n[pve-bootstrap-ssm]\naws_access_key_id = AKIASHAREDKEYRMED001\naws_secret_access_key = %s\n' "$OLD_SAK" > "$T/fs/root/.aws/credentials"
  printf '[profile alertmanager]\nregion = ap-northeast-1\n[profile pve-bootstrap-ssm]\nregion = ap-northeast-1\n[profile default]\nregion = us-west-2\n' > "$T/fs/root/.aws/config"
  rm -f "$T/stopped" "$T/sts-fail" "$T/sts-sleep" "$T/sts-started"
  cp "$T/fs/root/.aws/config" "$T/config.before"
}
run() { : > "$FAKE_LOG"; : > "$T/target-stdout"; printf '%s\n%s\n' "$AKID" "$SAK" | PATH="$T/bin:$PATH" bash "$TOOL" "$@" > "$T/out" 2>&1; echo $? > "$T/rc"; }
rc() { cat "$T/rc"; }
section() { awk -v h="$2" '/^\[/{on=($0==h)} on' "$1"; }
argv_decoded() { grep -oE '[A-Za-z0-9+/]{40,}={0,2}' "$FAKE_LOG" | while read -r b; do base64 -d <<<"$b" 2>/dev/null; echo; done; }

echo "== refusals"
reset_fs
run 104
assert_eq "bare <CT> refused" 64 "$(rc)"
assert_eq "bare <CT> made no ssh call" 0 "$(grep -c '^ssh' "$FAKE_LOG")"
run --profile pve-bootstrap-ssm 104
assert_eq "no --stdin refused" 64 "$(rc)"
run --profile pve-bootstrap-ssm --stdin --pve-host 104
assert_eq "--pve-host with a CT id refused" 64 "$(rc)"
printf 'MAYBE /x\n' > "$T/badreads.txt"
run --profile pve-bootstrap-ssm --stdin --check-reads "$T/badreads.txt" 104
assert_eq "malformed read list refused before any write" 64 "$(rc)"
assert_eq "malformed read list: credentials untouched" 1 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"

echo "== seed a CT: named section only, identity, reads"
reset_fs
run --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/pro-dev --check-reads "$T/reads.txt" 104
assert_eq "seed exit" 0 "$(rc)"
assert_eq "new pair in [pve-bootstrap-ssm]" "$(printf '[pve-bootstrap-ssm]\naws_access_key_id = %s\naws_secret_access_key = %s' "$AKID" "$SAK")" "$(section "$T/fs/root/.aws/credentials" '[pve-bootstrap-ssm]')"
assert_eq "old shared secret gone" 0 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"
assert_has "[alertmanager] kept" "aws_secret_access_key = am-secret" "$T/fs/root/.aws/credentials"
assert_eq "config keeps [profile alertmanager]" 1 "$(grep -cx '\[profile alertmanager\]' "$T/fs/root/.aws/config")"
assert_eq "config has one [profile pve-bootstrap-ssm]" 1 "$(grep -cx '\[profile pve-bootstrap-ssm\]' "$T/fs/root/.aws/config")"
assert_eq "credentials mode 600" 600 "$(stat -c %a "$T/fs/root/.aws/credentials")"
assert_has "went through pct exec 104" "pct exec 104 --" "$FAKE_LOG"
assert_has "identity printed" "identity: $FAKE_ARN" "$T/out"
assert_has "expected OK reported" "read OK /ssh-keys/devices/pro/private" "$T/out"
assert_has "expected DENIED reported" "read DENIED /ssh-keys/orchestrator/private" "$T/out"
assert_has "reads asked for the name only" "--query Parameter.Name" "$FAKE_LOG"
assert_lacks "the access key id is in no argv" "$AKID" "$FAKE_LOG"
assert_lacks "the secret is in no argv" "$SAK" "$FAKE_LOG"
assert_lacks "the secret is never printed" "$SAK" "$T/out"
assert_lacks "no parameter value is printed" "$SECRET_VALUE" "$T/out"
argv_decoded > "$T/argv-decoded"
assert_has "the base64 scripts in argv decode (positive control)" "ACTION=stage" "$T/argv-decoded"
assert_lacks "the access key id is in no argv, not even base64-encoded" "$AKID" "$T/argv-decoded"
assert_lacks "the secret is in no argv, not even base64-encoded" "$SAK" "$T/argv-decoded"
assert_has "the target's check prints the ARN" "ARN $FAKE_ARN" "$T/target-stdout"
assert_eq "the target's check prints ARN or STS_FAIL, then one status and name per line, never a value" "" \
  "$(grep -vE '^(ARN [^ ]+|STS_FAIL|(OK|DENIED|MISSING|ERROR) /[^ ]+)$' "$T/target-stdout")"

assert_eq "no staging profile left after a good seed" 0 "$(grep -cE -- '-seed-[0-9a-f]{8}\]' "$T/fs/root/.aws/credentials" "$T/fs/root/.aws/config" | awk -F: '{s+=$2} END{print s}')"

echo "== ARN mismatch"
reset_fs
run --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/hydra 106
assert_eq "--expect-arn mismatch exits 2" 2 "$(rc)"
assert_has "mismatch named" "ARN mismatch" "$T/out"
assert_eq "config is byte-identical after the failed seed" "$(cat "$T/config.before")" "$(cat "$T/fs/root/.aws/config")"
assert_eq "ARN mismatch: the previous pair is still in place" 1 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"
assert_lacks "ARN mismatch: the wrong pair was not kept" "$AKID" "$T/fs/root/.aws/credentials"
assert_eq "ARN mismatch: no staging profile left" 0 "$(grep -cE -- '-seed-[0-9a-f]{8}\]' "$T/fs/root/.aws/config")"

echo "== read mismatches"
reset_fs
printf 'OK /ssh-keys/orchestrator/private\n' > "$T/r1.txt"
run --profile pve-bootstrap-ssm --stdin --check-reads "$T/r1.txt" 104
assert_eq "expected OK but DENIED exits 3" 3 "$(rc)"
assert_eq "config is byte-identical after the failed seed" "$(cat "$T/config.before")" "$(cat "$T/fs/root/.aws/config")"
assert_eq "read mismatch: the previous pair is still in place" 1 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"
assert_eq "read mismatch: no staging profile left" 0 "$(grep -cE -- '-seed-[0-9a-f]{8}\]' "$T/fs/root/.aws/credentials")"
printf 'DENIED /ssh-keys/devices/pro/private\n' > "$T/r2.txt"
run --profile pve-bootstrap-ssm --stdin --check-reads "$T/r2.txt" 104
assert_eq "expected DENIED but OK exits 3" 3 "$(rc)"
assert_eq "expected DENIED but OK: the previous pair is still in place" 1 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"
assert_lacks "no value printed on a mismatch" "$SECRET_VALUE" "$T/out"
echo /monitoring/nothing-here > "$T/missing"
printf 'OK /monitoring/nothing-here\n' > "$T/r3.txt"
run --profile pve-bootstrap-ssm --stdin --check-reads "$T/r3.txt" 104
assert_eq "expected OK but missing exits 3" 3 "$(rc)"
: > "$T/missing"

echo "== sts: three attempts, then not usable"
reset_fs; touch "$T/sts-fail"
run --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/pro-dev 104
assert_eq "unusable profile exits 2" 2 "$(rc)"
assert_eq "sts tried 3 times" 3 "$(grep -c 'aws sts get-caller-identity' "$FAKE_LOG")"
assert_eq "the target's check prints STS_FAIL alone" STS_FAIL "$(cat "$T/target-stdout")"
assert_eq "config is byte-identical after the failed seed" "$(cat "$T/config.before")" "$(cat "$T/fs/root/.aws/config")"
assert_eq "sts failure: the previous pair is still in place" 1 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"
assert_eq "sts failure: no staging profile left" 0 "$(grep -cE -- '-seed-[0-9a-f]{8}\]' "$T/fs/root/.aws/credentials")"

echo "== --user writes that home with that owner"
reset_fs
run --profile pve-bootstrap-ssm --stdin --user shin1ohno --expect-arn user/fleet/pro-dev --check-reads "$T/reads.txt" 104
assert_eq "--user exit" 0 "$(rc)"
assert_has "user credentials written" "aws_access_key_id = $AKID" "$T/fs/home/shin1ohno/.aws/credentials"
assert_eq "root credentials untouched" 1 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"
assert_has "chown to the user" "chown shin1ohno: $T/fs/home/shin1ohno/.aws" "$FAKE_LOG"
assert_has "checks run as the user" "runuser -u shin1ohno" "$FAKE_LOG"
assert_has "aws ran with the user's HOME" "HOME=$T/fs/home/shin1ohno" "$FAKE_LOG"

echo "== --profile default writes [default] in config"
reset_fs
run --profile default --stdin 109
assert_eq "default exit" 0 "$(rc)"
assert_eq "config has [default]" 1 "$(grep -cx '\[default\]' "$T/fs/root/.aws/config")"
assert_eq "the old [profile default] header is gone" 0 "$(grep -cx '\[profile default\]' "$T/fs/root/.aws/config")"
assert_has "credentials has [default]" "[default]" "$T/fs/root/.aws/credentials"
assert_eq "[pve-bootstrap-ssm] untouched" 1 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"

echo "== --pve-host"
reset_fs
FAKE_ARN="arn:aws:iam::123456789012:user/fleet/pve-host" run --profile pve-bootstrap-ssm --stdin --pve-host --expect-arn user/fleet/pve-host
assert_eq "--pve-host exit" 0 "$(rc)"
assert_lacks "--pve-host never calls pct" "pct " "$FAKE_LOG"
assert_has "--pve-host wrote root's profile" "aws_access_key_id = $AKID" "$T/fs/root/.aws/credentials"

echo "== two runs on one CT, home and profile never interleave"
reset_fs; echo 3 > "$T/sts-sleep"
( printf '%s\n%s\n' "$AKID" "$SAK" | PATH="$T/bin:$PATH" bash "$TOOL" --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/pro-dev 104 > "$T/outA" 2>&1; echo $? > "$T/rcA" ) &
pidA=$!
for _ in $(seq 1 50); do [[ -f "$T/sts-started" ]] && break; sleep 0.1; done
printf '%s\n%s\n' AKIAOTHERPAIR0000002 other-secret | PATH="$T/bin:$PATH" bash "$TOOL" --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/pro-dev 104 > "$T/outB" 2>&1; echo $? > "$T/rcB"
wait "$pidA"
rm -f "$T/sts-sleep"
assert_eq "second run while the first holds the lease → refused" 75 "$(cat "$T/rcB")"
assert_has "the refusal names the other run" "another seed of [pve-bootstrap-ssm] for root holds the lease" "$T/outB"
assert_has "the refusal says when the lease may be stale" "the lease is stale: it expires after 900s" "$T/outB"
assert_eq "the first run completes" 0 "$(cat "$T/rcA")"
assert_has "the first run's pair is the one in place" "aws_access_key_id = $AKID" "$T/fs/root/.aws/credentials"
assert_lacks "the second run's pair was never written" "AKIAOTHERPAIR0000002" "$T/fs/root/.aws/credentials"
assert_eq "the lease is released" 0 "$(find "$T/fs/var/lock" -name '*.lease' | wc -l | tr -d ' ')"

echo "== promote refuses when its staging section is gone"
reset_fs; echo 3 > "$T/sts-sleep"
( printf '%s\n%s\n' "$AKID" "$SAK" | PATH="$T/bin:$PATH" bash "$TOOL" --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/pro-dev 104 > "$T/outA" 2>&1; echo $? > "$T/rcA" ) &
pidA=$!
for _ in $(seq 1 50); do [[ -f "$T/sts-started" ]] && break; sleep 0.1; done
awk '/^\[/{skip=($0 ~ /-seed-[0-9a-f]+\]$/)} !skip' "$T/fs/root/.aws/credentials" > "$T/cred.tmp" && cat "$T/cred.tmp" > "$T/fs/root/.aws/credentials"
wait "$pidA"
assert_eq "promote without its staging section → exit 70" 70 "$(cat "$T/rcA")"
assert_eq "[pve-bootstrap-ssm] untouched (the previous pair)" 1 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"
assert_has "the operator is told nothing was replaced" "was not replaced" "$T/outA"

echo "== promote refuses when another run took the lease over"
reset_fs; echo 3 > "$T/sts-sleep"
( printf '%s\n%s\n' "$AKID" "$SAK" | PATH="$T/bin:$PATH" bash "$TOOL" --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/pro-dev 104 > "$T/outA" 2>&1; echo $? > "$T/rcA" ) &
pidA=$!
for _ in $(seq 1 50); do [[ -f "$T/sts-started" ]] && break; sleep 0.1; done
echo feedface > "$T/fs/var/lock/aws-creds-bootstrap.root.pve-bootstrap-ssm.lease"
wait "$pidA"
assert_eq "promote after a lease takeover → exit 70" 70 "$(cat "$T/rcA")"
assert_eq "lease takeover: [pve-bootstrap-ssm] untouched" 1 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"
assert_eq "lease takeover: the other run's lease is left alone" feedface "$(cat "$T/fs/var/lock/aws-creds-bootstrap.root.pve-bootstrap-ssm.lease")"

echo "== an interrupted run releases its lease and removes its staging section"
reset_fs; echo 3 > "$T/sts-sleep"
printf '%s\n%s\n' "$AKID" "$SAK" | PATH="$T/bin:$PATH" bash "$TOOL" --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/pro-dev 104 > "$T/outA" 2>&1 &
pidA=$!
for _ in $(seq 1 50); do [[ -f "$T/sts-started" ]] && break; sleep 0.1; done
kill -TERM "$pidA"; wait "$pidA"; echo $? > "$T/rcA"
rm -f "$T/sts-sleep"
assert_eq "interrupted run exits 143" 143 "$(cat "$T/rcA")"
assert_eq "interrupted run: lease released" 0 "$(find "$T/fs/var/lock" -name '*.lease' | wc -l | tr -d ' ')"
assert_eq "interrupted run: no staging section left" 0 "$(grep -cE -- '-seed-[0-9a-f]{8}\]' "$T/fs/root/.aws/credentials")"
assert_eq "interrupted run: previous pair kept" 1 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"
run --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/pro-dev 104
assert_eq "the next seed is not blocked" 0 "$(rc)"

echo "== a seed sweeps staging sections left by runs whose lease expired"
reset_fs
printf '[pve-bootstrap-ssm-seed-deadbeef]\naws_access_key_id = AKIALEFTOVER00000001\naws_secret_access_key = leftover\n' >> "$T/fs/root/.aws/credentials"
printf '[profile pve-bootstrap-ssm-seed-deadbeef]\nregion = ap-northeast-1\n' >> "$T/fs/root/.aws/config"
run --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/pro-dev 104
assert_eq "seed with a leftover staging section" 0 "$(rc)"
assert_lacks "the leftover credentials section is gone" "AKIALEFTOVER00000001" "$T/fs/root/.aws/credentials"
assert_lacks "the leftover config section is gone" "seed-deadbeef" "$T/fs/root/.aws/config"
assert_has "[alertmanager] untouched by the sweep" "aws_secret_access_key = am-secret" "$T/fs/root/.aws/credentials"

echo "== a stale lease (older than 15 minutes) does not block"
reset_fs; mkdir -p "$T/fs/var/lock"; echo deadbeef > "$T/fs/var/lock/aws-creds-bootstrap.root.pve-bootstrap-ssm.lease"; touch -d '-20 minutes' "$T/fs/var/lock/aws-creds-bootstrap.root.pve-bootstrap-ssm.lease"
run --profile pve-bootstrap-ssm --stdin --expect-arn user/fleet/pro-dev 104
assert_eq "stale lease → seed proceeds" 0 "$(rc)"

echo "== a stopped CT"
reset_fs; touch "$T/stopped"
run --profile pve-bootstrap-ssm --stdin 104
assert_eq "stopped CT exits 1" 1 "$(rc)"
assert_eq "stopped CT: nothing written" 1 "$(grep -c "$OLD_SAK" "$T/fs/root/.aws/credentials")"

echo
echo "bootstrap-lxc-creds scenarios: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
