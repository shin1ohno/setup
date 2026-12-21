#!/bin/bash
# T8a (role split phase 1, step 1.1a): bin/apply-pve-lxcs is the recovery
# tool for a host whose runner refuses valid commands. Runs the PRODUCTION
# script unmodified with stand-ins for `pct` and `git` on PATH and a fake
# `bin/mitamae` in a fixture checkout; no host, no root, no network.
#
# Asserts: `pct exec <ct_id>` for a CT row and a local run for the row whose
# ct_id is null (the PVE host); a detached checkout of the given SHA after
# `git fetch origin main` (never `git pull`); AWS_PROFILE=pve-bootstrap-ssm
# exported for mitamae; the row's role applied; refusals for unknown labels,
# bad SHAs and roles outside pve/<name>.rb; a failed host fails the run
# without stopping the others; the runner's lock is honoured (and is the
# runner's default lock path); mitamae never gets a terminal on stdin; the
# tool refuses to run off the PVE host; a failed git step stops the host;
# the runner's apply-state is deleted inside the lock.
#
# APPLY_PVE_LXCS points the harness at another copy of the script (used by
# the mutation runs recorded in the PR).
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO=$(cd "$HERE/../.." && pwd)
TOOL="${APPLY_PVE_LXCS:-$REPO/bin/apply-pve-lxcs}"

T=$(mktemp -d "${TMPDIR:-/tmp}/apply-pve-lxcs-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS  $*"; }
bad() { fail=$((fail+1)); echo "FAIL  $*"; }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1 (= $2)"; else bad "$1: expected [$2] got [$3]"; fi; }
assert_has() { if grep -qF -- "$2" "$3"; then ok "$1"; else bad "$1: [$2] not in $(basename "$3"): $(tr '\n' '|' < "$3")"; fi; }
assert_lacks() { if grep -qF -- "$2" "$3"; then bad "$1: [$2] found in $(basename "$3")"; else ok "$1"; fi; }

SHA=0123456789abcdef0123456789abcdef01234567
REMOTE_SHA=89abcdef0123456789abcdef0123456789abcdef
LOG="$T/calls.log"

mkdir -p "$T/bin" "$T/root-setup/bin"
cat > "$T/bin/pct" <<'STUB'
#!/bin/bash
# pct stand-in: record argv, then run `bash -c <script>` as the CT would.
# The script text itself is not logged: its lines would read as calls.
echo "pct $1 $2 $3 $4 $5 <script>" >> "$FAKE_LOG"
[[ "$1" == exec && "$3" == -- && "$4" == bash && "$5" == -c ]] || { echo "fake pct: unexpected argv $*" >&2; exit 64; }
FAKE_CT="$2" bash -c "$6"
STUB
cat > "$T/bin/git" <<'STUB'
#!/bin/bash
# git stand-in: record argv; answer ls-remote with a fixed SHA.
echo "git $*" >> "$FAKE_LOG"
for a in "$@"; do [[ "$a" == ls-remote ]] && { printf '%s\trefs/heads/main\n' "$FAKE_REMOTE_SHA"; exit 0; }; done
for a in "$@"; do [[ -n "${FAKE_GIT_FAIL:-}" && "$a" == "$FAKE_GIT_FAIL" ]] && { echo "fatal: fake $a failure" >&2; exit 128; }; done
exit 0
STUB
cat > "$T/bin/ssh" <<'STUB'
#!/bin/bash
echo "ssh $*" >> "$FAKE_LOG"
exit 255
STUB
cat > "$T/root-setup/bin/mitamae" <<'STUB'
#!/bin/bash
if [ -t 0 ]; then tty=yes; else tty=no; fi
echo "mitamae ct=${FAKE_CT:-local} AWS_PROFILE=${AWS_PROFILE:-unset} cwd=$PWD $*" >> "$FAKE_LOG"
echo "probe stdin-tty=$tty state-file-present=$([ -e "$FAKE_STATE_FILE" ] && echo yes || echo no)" >> "$FAKE_LOG"
[[ -f "$FAKE_FAIL_DIR/${FAKE_CT:-local}" ]] && exit 7
exit 0
STUB
chmod +x "$T/bin/pct" "$T/bin/git" "$T/bin/ssh" "$T/root-setup/bin/mitamae"
mkdir -p "$T/fail"

cat > "$T/hosts.json" <<'JSON'
[
  {"host": "198.51.100.11", "user": "root", "role": "pve/lxc-alpha.rb", "label": "alpha",    "ct_id": 201, "canary": true},
  {"host": "198.51.100.12", "user": "root", "role": "pve/lxc-beta.rb",  "label": "beta",     "ct_id": 202},
  {"host": "198.51.100.10", "user": "root", "role": "pve/pve-host.rb",  "label": "pve-host", "ct_id": null}
]
JSON

export FAKE_LOG="$LOG" FAKE_REMOTE_SHA="$REMOTE_SHA" FAKE_FAIL_DIR="$T/fail"
export APPLY_PVE_LXCS_HOSTS_JSON="$T/hosts.json"
export APPLY_PVE_LXCS_REPO_PATH="$T/root-setup"
export APPLY_PVE_LXCS_LOCK_FILE="$T/auto-mitamae.lock"
export APPLY_PVE_LXCS_SOURCE_REPO="$T/root-setup"
export APPLY_PVE_LXCS_STATE_FILE="$T/apply-state" FAKE_STATE_FILE="$T/apply-state"
mkdir -p "$T/etc-pve"; export APPLY_PVE_LXCS_PVE_DIR="$T/etc-pve"
run_tool() { : > "$LOG"; echo recorded > "$T/apply-state"; PATH="$T/bin:$PATH" bash "$TOOL" "$@" >"$T/out" 2>"$T/err"; echo $? > "$T/rc"; }
rc() { cat "$T/rc"; }

echo "== CT row goes through pct exec with a detached checkout and the fleet profile"
run_tool --sha "$SHA" alpha
assert_eq "alpha exit" 0 "$(rc)"
assert_has "alpha entered CT 201 with pct exec" "pct exec 201 -- bash -c" "$LOG"
assert_has "alpha fetched origin main" "git fetch --quiet origin main" "$LOG"
assert_has "alpha checked out the given SHA detached" "git checkout --quiet --detach $SHA" "$LOG"
assert_lacks "alpha never runs git pull" "git pull" "$LOG"
assert_lacks "alpha never uses ssh" "ssh " "$LOG"
assert_has "alpha mitamae ran in CT 201 with AWS_PROFILE=pve-bootstrap-ssm and the row's role" \
  "mitamae ct=201 AWS_PROFILE=pve-bootstrap-ssm cwd=$T/root-setup local pve/lxc-alpha.rb" "$LOG"
assert_eq "alpha: exactly one mitamae run" 1 "$(grep -c '^mitamae ' "$LOG")"
assert_eq "fetch precedes checkout precedes mitamae" "fetch checkout mitamae" \
  "$(grep -oE '^(git fetch|git checkout|mitamae)' "$LOG" | awk '{print $NF}' | tr '\n' ' ' | sed 's/ $//')"

assert_has "alpha mitamae ran with stdin off the terminal" "probe stdin-tty=no" "$LOG"
assert_has "alpha deleted the runner's apply-state before mitamae" "state-file-present=no" "$LOG"

echo "== the PVE host row (ct_id null) runs locally"
run_tool --sha "$SHA" pve-host
assert_eq "pve-host exit" 0 "$(rc)"
assert_lacks "pve-host does not call pct" "pct " "$LOG"
assert_has "pve-host mitamae ran locally with the fleet profile" \
  "mitamae ct=local AWS_PROFILE=pve-bootstrap-ssm cwd=$T/root-setup local pve/pve-host.rb" "$LOG"
assert_has "pve-host checked out the given SHA detached" "git checkout --quiet --detach $SHA" "$LOG"

echo "== without --sha the origin/main head is read with ls-remote"
run_tool beta
assert_eq "beta exit" 0 "$(rc)"
assert_has "beta resolved the head with ls-remote" "ls-remote origin refs/heads/main" "$LOG"
assert_has "beta checked out the ls-remote SHA" "git checkout --quiet --detach $REMOTE_SHA" "$LOG"
assert_has "beta entered CT 202" "pct exec 202 -- bash -c" "$LOG"

echo "== --all walks every row; a failed host fails the run without stopping the rest"
touch "$T/fail/201"
run_tool --sha "$SHA" --all
assert_eq "--all with one failure exits 1" 1 "$(rc)"
assert_eq "--all still ran mitamae on all three rows" 3 "$(grep -c '^mitamae ' "$LOG")"
assert_has "--all names the failed label" "failed: alpha" "$T/err"
rm -f "$T/fail/201"

echo "== refusals: nothing runs"
for args in "--sha $SHA nosuch" "--sha deadbeef alpha" "--sha ${SHA^^} alpha" "--sha $SHA ALPHA" "--sha $SHA --all alpha" ""; do
  # shellcheck disable=SC2086
  run_tool $args
  assert_eq "refused [$args] exit 2" 2 "$(rc)"
  assert_eq "refused [$args] ran nothing" 0 "$(grep -cE '^(pct|mitamae|git checkout)' "$LOG")"
done
cp "$T/hosts.json" "$T/hosts.json.bak"
sed -i 's|pve/lxc-beta.rb|../lxc-beta.rb|' "$T/hosts.json"
run_tool --sha "$SHA" beta
assert_eq "role outside pve/<name>.rb refused" 2 "$(rc)"
assert_eq "role outside pve/<name>.rb ran nothing" 0 "$(grep -cE '^(pct|mitamae)' "$LOG")"
cp "$T/hosts.json.bak" "$T/hosts.json"
printf '[{"label":"alpha","ct_id":201,"role":"pve/lxc-alpha.rb"},{"label":"alpha","ct_id":203,"role":"pve/lxc-alpha.rb"}]\n' > "$T/hosts.json"
run_tool --sha "$SHA" alpha
assert_eq "duplicate label refused" 2 "$(rc)"
cp "$T/hosts.json.bak" "$T/hosts.json"

echo "== a value with shell metacharacters is refused before anything runs"
run_tool --sha "$SHA;touch $T/pwned" alpha
assert_eq "a SHA with a command in it: exit 2" 2 "$(rc)"
assert_eq "a SHA with a command in it: nothing ran" 0 "$(grep -cE '^(pct|mitamae|git checkout)' "$LOG")"
APPLY_PVE_LXCS_LOCK_FILE="$T/lock;touch $T/pwned" run_tool --sha "$SHA" alpha
assert_eq "a lock path with a command in it: exit 2" 2 "$(rc)"
assert_eq "a lock path with a command in it: nothing ran" 0 "$(grep -cE '^(pct|mitamae|git checkout)' "$LOG")"
assert_eq "no injected command ran" no "$([[ -e "$T/pwned" ]] && echo yes || echo no)"

echo "== the runner's lock is honoured"
(
  exec 9>"$T/auto-mitamae.lock"; flock -n 9
  : > "$LOG"; echo recorded > "$T/apply-state"
  APPLY_PVE_LXCS_LOCK_WAIT_SEC=1 PATH="$T/bin:$PATH" bash "$TOOL" --sha "$SHA" alpha >"$T/out" 2>"$T/err"; echo $? > "$T/rc"
)
assert_eq "lock held → the host fails" 1 "$(rc)"
assert_eq "lock held → mitamae not run" 0 "$(grep -c '^mitamae ' "$LOG")"
assert_eq "lock held → the runner's apply-state is untouched (deleted only inside the lock)" recorded "$(cat "$T/apply-state" 2>/dev/null)"

echo "== a terminal on stdin never reaches mitamae (require_external_auth's TTY path)"
if command -v script >/dev/null 2>&1; then
  : > "$LOG"; echo recorded > "$T/apply-state"
  script -qec "PATH='$T/bin:$PATH' bash '$TOOL' --sha $SHA alpha pve-host" /dev/null > "$T/out" 2>&1
  assert_eq "under a pty: mitamae ran twice" 2 "$(grep -c '^mitamae ' "$LOG")"
  assert_eq "under a pty: mitamae never saw a terminal" 0 "$(grep -c 'probe stdin-tty=yes' "$LOG")"
  assert_eq "under a pty: the fixture itself has a terminal" yes "$(script -qec 'if [ -t 0 ]; then echo yes; else echo no; fi' /dev/null | tr -d '\r')"
else
  bad "script(1) missing: the TTY case cannot run"
fi

echo "== a failed git step stops that host before mitamae"
for step in fetch checkout; do
  FAKE_GIT_FAIL=$step run_tool --sha "$SHA" alpha
  assert_eq "git $step failure → exit 1" 1 "$(rc)"
  assert_eq "git $step failure → mitamae not run" 0 "$(grep -c '^mitamae ' "$LOG")"
done

echo "== only on the PVE host"
APPLY_PVE_LXCS_PVE_DIR="$T/no-such-dir" run_tool --sha "$SHA" pve-host
assert_eq "no /etc/pve → refused" 2 "$(rc)"
assert_eq "no /etc/pve → nothing ran" 0 "$(grep -cE '^(pct|mitamae|git checkout)' "$LOG")"

echo "== the default lock is the runner's lock"
# shellcheck disable=SC2016  # the $ in the sed patterns is literal
tool_lock=$(sed -n 's/^LOCK_FILE="\${APPLY_PVE_LXCS_LOCK_FILE:-\(.*\)}"$/\1/p' "$TOOL")
# shellcheck disable=SC2016
runner_lock=$(sed -n 's/^lock_file="\${AUTO_MITAMAE_LOCK_FILE:-\(.*\)}"$/\1/p' "$REPO/cookbooks/auto-mitamae-target/files/mitamae-runner.sh")
assert_eq "apply-pve-lxcs default lock = mitamae-runner default lock" "$runner_lock" "$tool_lock"
if [[ -n "$tool_lock" ]]; then ok "default lock path found ($tool_lock)"; else bad "default lock path not found in $TOOL"; fi

echo "== the default apply-state is the runner's"
# shellcheck disable=SC2016  # the $ in the sed patterns is literal
tool_state=$(sed -n 's/^STATE_FILE="\${APPLY_PVE_LXCS_STATE_FILE:-\(.*\)}"$/\1/p' "$TOOL")
# shellcheck disable=SC2016
runner_state_dir=$(sed -n 's/^STATE_DIR="\${AUTO_MITAMAE_STATE_DIR:-\(.*\)}"$/\1/p' "$REPO/cookbooks/auto-mitamae-target/files/mitamae-runner.sh")
# shellcheck disable=SC2016
runner_state_file=$(grep -c '^STATE_FILE="\${STATE_DIR}/apply-state"$' "$REPO/cookbooks/auto-mitamae-target/files/mitamae-runner.sh")
assert_eq "mitamae-runner keeps its state at STATE_DIR/apply-state" 1 "$runner_state_file"
assert_eq "apply-pve-lxcs default apply-state = mitamae-runner's" "$runner_state_dir/apply-state" "$tool_state"

echo "== the real push-set row shape parses (positive control, a fixed row)"
# The row is fixed here, not read from the committed hosts.json: each phase 5 cutover
# deletes one row from it, and the last switch leaves it an empty array.
unset APPLY_PVE_LXCS_SOURCE_REPO
printf '[\n  {"host": "192.168.1.10", "user": "root", "role": "pve/pve-host.rb", "label": "pve-host", "ct_id": null}\n]\n' > "$T/real-shape.json"
APPLY_PVE_LXCS_HOSTS_JSON="$T/real-shape.json" PATH="$T/bin:$PATH" bash "$TOOL" --list > "$T/list" 2>"$T/err"; echo $? > "$T/rc"
assert_eq "--list on the real row shape exits 0" 0 "$(rc)"
assert_eq "--list prints one row per hosts.json entry" 1 "$(wc -l < "$T/list" | tr -d ' ')"
assert_has "--list shows the PVE host as local" "$(printf 'pve-host\tlocal\tpve/pve-host.rb')" "$T/list"

echo "== an empty hosts.json is refused (the state after the last phase 5 switch)"
printf '[]\n' > "$T/empty.json"
APPLY_PVE_LXCS_HOSTS_JSON="$T/empty.json" PATH="$T/bin:$PATH" bash "$TOOL" --list > "$T/list" 2>"$T/err"; echo $? > "$T/rc"
assert_eq "--list on an empty array exits 2" 2 "$(rc)"
assert_has "--list on an empty array names the refusal" "not a non-empty JSON array" "$T/err"

echo
echo "apply-pve-lxcs scenarios: $pass passed, $fail failed"
[[ "$fail" -eq 0 ]]
