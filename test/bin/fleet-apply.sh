#!/bin/bash
# T5-7 of the role split plan (phase 5): bin/fleet-apply with real git on a local
# origin, the production bin/fleet-verify and bin/fleet-self, and stand-ins for
# pct, aws, apt-get, hostname and mitamae. Each machine is a directory; inside it
# PATH holds only what a machine of its kind has, so a CT fresh from the template
# has no git, jq, curl, sudo or aws, and awscli sits in /usr/local/bin, which
# `pct exec` leaves out of PATH. No host, no root, no network.
#
# Mutants at the end: each must fail the case it names.
#
#   bash test/bin/fleet-apply.sh            # needs git, jq, flock
#   bash test/bin/fleet-apply.sh <case>...  # only these cases, no mutants
# shellcheck disable=SC2329 # the cases are called by name
set -uo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
T=$(mktemp -d "${TMPDIR:-/tmp}/fleet-apply-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@x GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@x
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

digest() { sha256sum < "$1" | cut -d' ' -f1; }
# The system's binary: a version manager's shim does not work on a machine's PATH.
binary() { PATH="/usr/bin:/bin:$PATH" command -v "$1"; }

# ---- stand-ins ---------------------------------------------------------------
# FAKE is the directory of the running case. $FAKE/target points at the machine
# the script is in; $FAKE/log has one line per call.
mkdir -p "$T/stub" "$T/setup-stub"
cat > "$T/stub/pct" <<'STUB'
#!/bin/bash
# Enters CT $2 as `pct exec` does: the caller's environment, its own PATH.
echo "pct exec $2" >> "$FAKE/log"
[[ "$1" == exec && "$3" == -- && -d "$FAKE/ct/$2" ]] || { echo "pct: no CT $2" >&2; exit 255; }
ln -sfn "$FAKE/ct/$2" "$FAKE/target"
shift 3
PATH="$FAKE/target/usr/bin" exec "$@"
STUB
cat > "$T/stub/aws" <<'STUB'
#!/bin/bash
# On the PVE host: SSM and sts. In a CT: sts, from the profile the CT holds.
where=$(readlink "$FAKE/target"); where=${where##*/}
echo "aws $where $1 $2 ${AWS_ACCESS_KEY_ID:+ambient-key}" >> "$FAKE/log"
[[ " $* " == *" --profile pve-bootstrap-ssm "* ]] || exit 64
case "$1 $2" in
  "ssm get-parameter")
    [[ "$4" =~ ^/host-registry/inventory:([0-9]+)$ ]] || { echo "ParameterNotFound: $4" >&2; exit 254; }
    cat "$FAKE/ssm/${BASH_REMATCH[1]}" ;;
  "sts get-caller-identity")
    [[ -s "$FAKE/target/root/.aws/arn" ]] || { echo "Unable to locate credentials" >&2; exit 253; }
    cat "$FAKE/target/root/.aws/arn" ;;
  *) exit 64 ;;
esac
STUB
cat > "$T/stub/wc" <<'STUB'
#!/bin/bash
n=$(/usr/bin/wc "$@"); echo "wc $n" >> "$FAKE/log"; echo "$n"
STUB
cat > "$T/stub/hostname" <<'STUB'
#!/bin/bash
[ "$*" = -s ] && cat "$FAKE/target/etc/hostname"
STUB
cat > "$T/stub/apt-get" <<'STUB'
#!/bin/bash
# The template's lists are stale: install fails before update.
echo "apt-get $*" >> "$FAKE/log"
if [[ "$1" == update ]]; then : > "$FAKE/target/var/apt-updated"; exit 0; fi
[[ "$1" == install && -e "$FAKE/target/var/apt-updated" ]] || { echo "E: 404 Not Found" >&2; exit 100; }
for p in "$@"; do
  case "$p" in
    git) ln -sf "$FAKE_GIT" "$FAKE/target/usr/bin/git" ;;
    jq) ln -sf "$FAKE_JQ" "$FAKE/target/usr/bin/jq" ;;
    curl|openssl|sudo) ln -sf /bin/true "$FAKE/target/usr/bin/$p" ;;
  esac
done
STUB
# bin/setup and bin/mitamae of the fixture repository.
cat > "$T/setup-stub/setup" <<'STUB'
#!/bin/bash
command -v curl >/dev/null && command -v openssl >/dev/null || exit 1
echo "bin/setup" >> "$FAKE/log"
cp "$FAKE_MITAMAE" "$(dirname "$0")/mitamae"
STUB
cat > "$T/setup-stub/mitamae" <<'STUB'
#!/bin/bash
where=$(readlink "$FAKE/target"); where=${where##*/}
root="$FAKE/target"
state=kept; [[ -e "$root/var/lib/auto-mitamae/apply-state" ]] || state=gone
lock=free; flock -n "$root/var/lock/auto-mitamae.lock" true || lock=held
tty=no; [[ ! -t 0 ]] || tty=yes
body=none; [[ -z "${FLEET_INVENTORY:-}" ]] || body=$(sha256sum < "$FLEET_INVENTORY" | cut -c1-64)
echo "mitamae $where $* head=$(git rev-parse HEAD) machine=${FLEET_MACHINE:-none}" >> "$FAKE/log"
echo "env profile=${AWS_PROFILE:-none} key=${AWS_ACCESS_KEY_ID:-none} home=${HOME#"$FAKE/"} state=$state lock=$lock tty=$tty" >> "$FAKE/log"
echo "body $body ${FLEET_INVENTORY#"$FAKE/target"}" >> "$FAKE/log"
if [[ -e "$FAKE/mitamae-says" ]]; then cat "$FAKE/mitamae-says"; fi
if [[ -e "$FAKE/mitamae-fails" ]]; then exit 1; fi
if [[ "$*" == "local converge.rb" ]]; then # awscli and the record
  ln -sf "$FAKE_STUB/aws" "$root/usr/local/bin/aws"
  echo '{}' > "$root/var/lib/fleet/applied.json"
fi
STUB
chmod +x "$T/stub/"* "$T/setup-stub/"*
FAKE_GIT=$(binary git) FAKE_JQ=$(binary jq)
export FAKE_GIT FAKE_JQ FAKE_STUB="$T/stub" FAKE_MITAMAE="$T/setup-stub/mitamae"

# ---- inventories and the origin ----------------------------------------------
# Version 7: alpha (CT 201), beta (draining), the PVE host and five machines that
# are refused. Version 8 adds gamma. Version 9 is schema 4. SSM also holds version 99,
# the latest, which no commit pins.
machine() { # kind, ct_id or null, state, hostname
  jq -nc --arg kind "$1" --argjson ct_id "$2" --arg state "$3" --arg name "$4" \
    '{kind: $kind, managed: true, state: $state, hostnames: [$name], ring: "fleet", roles: [], converge: {mode: "push", user: "root"}}
     + if $ct_id then {ct_id: $ct_id} else {} end'
}
jq -n --argjson alpha "$(machine lxc 201 active alpha)" --argjson beta "$(machine lxc 202 draining beta)" \
  --argjson pve "$(machine pve-host null active hv-1)" --argjson later "$(machine lxc 204 planned later)" \
  --argjson mac "$(machine macos null active mac)" --argjson retired "$(machine lxc 205 retired retired)" --argjson blank "$(machine lxc 206 "" blank)" \
  '{schema: 3, machines: {alpha: $alpha, beta: $beta, "pve-host": $pve, later: $later, mac: $mac, retired: $retired, blank: $blank, router: {kind: "appliance", managed: false}}}' > "$T/v7.json"
jq --argjson gamma "$(machine lxc 203 active gamma)" '.machines.gamma = $gamma' "$T/v7.json" > "$T/v8.json"
jq '.schema = 4' "$T/v8.json" > "$T/v9.json"
jq '.machines.alpha.ct_id = 202' "$T/v8.json" > "$T/v99.json"

mkdir -p "$T/ssm"
for v in 7 8 9 99; do
  jq -nc --arg body "$(gzip -9nc < "$T/v$v.json" | base64 -w0)" --arg sha256 "$(digest "$T/v$v.json")" \
    '{format: "fleet-inventory", encoding: "gzip+base64", schema: 3, sha256: $sha256, body: $body}' > "$T/ssm/$v"
done
pin() { # version, schema
  jq -n --arg sha256 "$(digest "$T/v$1.json")" --argjson bytes "$(wc -c < "$T/v$1.json")" --argjson version "$1" --argjson schema "$2" '
    {format: "fleet-pin", pin_schema: 1, home_monitor_commit: ("0" * 40),
     inventory: {parameter: "/host-registry/inventory", version: $version, sha256: $sha256, bytes: $bytes, schema: $schema}}'
}

# main: c7 pins version 7, c8 version 8, c9 version 9 and the schema 4 it needs.
# side is not on main. hosts.json has wrong CT ids and roles, and no row for
# beta: nothing may read it.
src="$T/src"
mkdir -p "$src/bin" "$src/fleet" "$src/roles" "$src/pve" "$src/cookbooks/auto-mitamae-orchestrator/files"
cp "$repo/bin/fleet-verify" "$repo/bin/fleet-self" "$T/setup-stub/setup" "$src/bin/"
printf '/bin/mitamae\n/bin/fleet-apply\n' > "$src/.gitignore"
touch "$src/converge.rb" "$src/pve/lxc-alpha.rb" "$src/pve/lxc-beta.rb" "$src/pve/pve-host.rb"
echo '[{"label": "alpha", "ct_id": 202, "role": "pve/lxc-beta.rb"}, {"label": "pve-host", "ct_id": 202, "role": "pve/lxc-beta.rb"}]' \
  > "$src/cookbooks/auto-mitamae-orchestrator/files/hosts.json"
git init -q -b main "$src"
commit() { # version, schema, accepted schemas
  pin "$1" "$2" > "$src/fleet/pin.json"; echo "{\"inventory_schemas\": $3}" > "$src/roles/catalog.json"
  git -C "$src" add -A; git -C "$src" commit -qm "pin $1"; git -C "$src" rev-parse HEAD
}
c7=$(commit 7 3 '[3]'); c8=$(commit 8 3 '[3]')
git -C "$src" checkout -q -b side; side=$(commit 7 3 '[3]'); git -C "$src" checkout -q main
git clone -q --bare "$src" "$T/origin.git"
c9=$(commit 9 4 '[3, 4]')
git clone -q --bare "$src" "$T/origin-schema4.git"
git clone -q "$T/origin.git" "$T/checkout"; git -C "$T/checkout" checkout -q "$c7"

# ---- one case ----------------------------------------------------------------
tools=(bash env cat chmod cp cut dirname flock grep gzip base64 head ln mkdir mktemp mv readlink rm sed sha256sum tee timeout touch tr wc)
new_machine() { # name, hostname, full|bare
  local m="$W/ct/$1" t
  mkdir -p "$m"/{etc,tmp,usr/bin,usr/local/bin,usr/local/sbin,var/lock,var/lib/auto-mitamae,root}
  echo "$2" > "$m/etc/hostname"
  for t in "${tools[@]}"; do ln -s "$(binary "$t")" "$m/usr/bin/$t"; done
  ln -s "$T/stub/hostname" "$T/stub/apt-get" "$m/usr/bin/"
  [[ "$3" == full ]] || return 0
  ln -s "$FAKE_GIT" "$FAKE_JQ" "$m/usr/bin/"
  ln -s "$T/stub/aws" "$m/usr/local/bin/aws"
  echo recorded > "$m/var/lib/auto-mitamae/apply-state"
  cp -R "$T/checkout" "$m/root/setup"; cp "$T/setup-stub/mitamae" "$m/root/setup/bin/mitamae"
  seed "$1" "$2"
}
seed() { # name, key
  mkdir -p "$W/ct/$1/root/.aws"
  echo "arn:aws:iam::000000000000:user/fleet/$2" > "$W/ct/$1/root/.aws/arn"
  printf '[pve-bootstrap-ssm]\naws_access_key_id = x\n' > "$W/ct/$1/root/.aws/credentials"
}
begin() { # a PVE host one commit behind main, alpha, beta, and gamma bare
  W=$(mktemp -d "$T/case.XXXXXX")
  mkdir -p "$W/etc-pve"; : > "$W/log"
  ln -s "$T/ssm" "$W/ssm"
  new_machine pve-host hv-1 full; seed pve-host pve-host
  new_machine 201 alpha full; new_machine 202 beta full; new_machine 203 gamma bare
  cp "$TOOL" "$W/ct/pve-host/root/setup/bin/fleet-apply"
}
origin() { # every checkout follows another origin
  local s; for s in "$W"/ct/*/root/setup; do git -C "$s" remote set-url origin "$1"; done; URL="$1"
}
run() { # arguments of bin/fleet-apply; sets rc
  ln -sfn "$W/ct/pve-host" "$W/target"
  : > "$W/log"; rc=0
  FAKE="$W" PATH="$T/stub:/usr/bin:/bin" TMPDIR="$W/ct/pve-host/tmp" FLEET_APPLY_TARGET_ROOT="$W/target" FLEET_APPLY_PVE_DIR="$W/etc-pve" \
    FLEET_APPLY_LOCK_WAIT_SEC=1 FLEET_APPLY_SETUP_URL="${URL:-$T/origin.git}" \
    AWS_ACCESS_KEY_ID=operator AWS_PROFILE=operator \
    bash "$W/ct/pve-host/root/setup/bin/fleet-apply" "$@" >"$W/out" 2>"$W/err" </dev/null || rc=$?
}
check() { if [[ "$2" == "$3" ]]; then echo "PASS $CASE: $1"; else echo "FAIL $CASE: $1: expected [$2] got [$3]"; failed=1; fi; }
converged() { sed -n 's/^mitamae //p' "$W/log"; }
refused() { # description, part of the message, exit status if not 2
  check "$1: exit ${3:-2}" "${3:-2}" "$rc"
  check "$1: mitamae did not run" "" "$(converged)"
  check "$1: the reason" yes "$(if grep -qF -- "$2" "$W/err"; then echo yes; else cat "$W/err"; fi)"
}
order() { grep -nE "$1" "$W/log" | head -1 | cut -d: -f1; }
leftovers() { ls -A "$W/ct/$1/tmp"; }

case_converge() {
  begin; run --sha "$c8" alpha
  check "exit" 0 "$rc"
  check "CT id and recipe, not those of hosts.json" "201 local converge.rb head=$c8 machine=alpha" "$(converged)"
  check "environment" "env profile=pve-bootstrap-ssm key=none home=target/root state=gone lock=held tty=no" "$(grep ^env "$W/log")"
  check "the body of the pin, in the cache" "body $(digest "$T/v8.json") /var/lib/fleet/inventory-8.json" "$(grep ^body "$W/log")"
  check "no temporary file stays" "" "$(leftovers 201)$(leftovers pve-host)"
  check "the PVE host's checkout did not move" "$c7" "$(git -C "$W/ct/pve-host/root/setup" rev-parse HEAD)"
}
case_default_sha() {
  begin
  git -C "$W/ct/pve-host/root/setup" update-ref refs/remotes/origin/main "$c7"
  run alpha
  check "without --sha: the head of main" "201 local converge.rb head=$c8 machine=alpha" "$(converged)"
  check "the PVE host's origin/main is the runner's" "$c7" "$(git -C "$W/ct/pve-host/root/setup" rev-parse origin/main)"
}
case_version() { # the version of the pin at the commit, not the checkout's and not the latest
  begin; git -C "$W/ct/pve-host/root/setup" checkout -q "$c8"; run --sha "$c7" alpha
  check "an older commit: its own version" "body $(digest "$T/v7.json") /var/lib/fleet/inventory-7.json" "$(grep ^body "$W/log")"
}
case_behind() { # gamma exists only in the pin of c8; the PVE host is at c7
  begin; new=203; cp -R "$T/checkout" "$W/ct/$new/root/setup"; cp "$T/setup-stub/mitamae" "$W/ct/$new/root/setup/bin/"
  ln -s "$FAKE_GIT" "$FAKE_JQ" "$W/ct/$new/usr/bin/"; ln -s "$T/stub/aws" "$W/ct/$new/usr/local/bin/aws"; seed "$new" gamma
  run --sha "$c8" gamma
  check "a machine the newest pin adds" "203 local converge.rb head=$c8 machine=gamma" "$(converged)"
}
case_schema() { # B15: the PVE host's catalogue lacks schema 4
  begin; origin "$T/origin-schema4.git"; run --sha "$c9" alpha
  check "a schema only the applied commit knows" "201 local converge.rb head=$c9 machine=alpha" "$(converged)"
}
case_inventory() {
  begin; run --sha "$c8" --inventory "$T/v8.json" alpha
  check "--inventory: converged" "201 local converge.rb head=$c8 machine=alpha" "$(converged)"
  check "--inventory: SSM is not read" "" "$(grep 'aws .* ssm' "$W/log")"
  run --sha "$c8" --inventory "$T/ssm/8" alpha; refused "--inventory with the envelope" "takes the decoded body"
}
case_fetch() { # a step that failed is 1, a body that is refused 2
  begin; mkdir "$W/ssm2"; ln -sfn "$W/ssm2" "$W/ssm"
  run --sha "$c8" alpha; refused "SSM does not answer" "cannot read inventory version 8" 1
  jq -c '.body = "AAAA"' "$T/ssm/8" > "$W/ssm2/8"; run --sha "$c8" alpha
  refused "a body that does not decode" "does not decode" 1
  jq -c --arg body "$(head -c 3000000 /dev/zero | gzip -9nc | base64 -w0)" '.body = $body' "$T/ssm/8" > "$W/ssm2/8"
  run --sha "$c8" alpha; refused "a body of 3 MB" "larger than"
  check "no more than the limit and one byte was written" "wc 65537" "$(grep '^wc' "$W/log")"
  origin "$W/none.git"; run --sha "$c8" alpha; refused "origin does not answer" "cannot fetch main" 1
}
case_digest() { # v99 puts alpha in CT 202
  begin; run --sha "$c8" --inventory "$T/v99.json" alpha
  refused "--inventory with another digest" "is not the one"
  run --sha "$c8" --inventory "$T/v99.json" stranger
  refused "a key outside a body that is not the pinned one" "is not the one"
  check "no CT was entered with an id of that body" "" "$(grep '^pct' "$W/log")"
  mkdir "$W/ssm2"; cp "$T/ssm/99" "$W/ssm2/8"; ln -sfn "$W/ssm2" "$W/ssm"; run --sha "$c8" alpha
  refused "SSM answers with another digest" "is not the one"
  check "no CT was entered" "" "$(grep '^pct' "$W/log")"
}
case_identity() {
  begin; echo beta > "$W/ct/201/etc/hostname"; run --sha "$c8" alpha
  refused "the CT is another machine" identity_mismatch
  check "its cache stays empty" "" "$(ls "$W/ct/201/var/lib/fleet" 2>/dev/null)"
}
case_ancestor() {
  begin; git -C "$W/ct/pve-host/root/setup" fetch -q "$T/src" side
  run --sha "$side" alpha
  refused "a commit that is not on main" "is not on origin/main"
  check "no CT was entered" "" "$(grep '^pct' "$W/log")"
  run --sha "$(printf '0%.0s' {1..40})" alpha; refused "an unknown commit" "is not on origin/main"
}
case_ancestor_ct() { # the machine checks for itself: its origin may differ
  begin; git -C "$T/src" push -q "$W/ct/201/root/setup" "$side:refs/heads/side"
  git clone -q --bare "$T/origin.git" "$W/moved.git"; git -C "$W/moved.git" update-ref refs/heads/main "$side"
  git -C "$W/ct/pve-host/root/setup" remote set-url origin "$W/moved.git"
  run --sha "$side" alpha
  refused "not on the machine's main" "is not on this machine's origin/main"
}
case_local_changes() {
  begin; echo changed >> "$W/ct/201/root/setup/converge.rb"; run --sha "$c8" alpha
  refused "tracked files with local changes" "local changes"
  check "the change is still there" changed "$(cat "$W/ct/201/root/setup/converge.rb")"
}
case_credentials() {
  begin; echo "arn:aws:iam::000000000000:user/fleet/beta" > "$W/ct/201/root/.aws/arn"; run --sha "$c8" alpha
  refused "another machine's credentials" "not user/fleet/alpha"
  : > "$W/ct/201/root/.aws/arn"; run --sha "$c8" alpha
  refused "no working credentials" "bin/bootstrap-lxc-creds"
  check "the apply state stays" recorded "$(cat "$W/ct/201/var/lib/auto-mitamae/apply-state")"
}
case_dry_run() {
  begin; run --sha "$c8" --dry-run alpha
  check "exit" 0 "$rc"
  check "mitamae --dry-run" "201 local converge.rb --dry-run head=$c8 machine=alpha" "$(converged)"
  check "the body is a temporary file" "body $(digest "$T/v8.json") /tmp/" "$(sed -n 's/^\(body .* \/tmp\/\).*/\1/p' "$W/log")"
  check "the cache stays empty" "" "$(ls "$W/ct/201/var/lib/fleet" 2>/dev/null)"
  check "the apply state stays" yes "$(grep -q state=kept "$W/log" && echo yes)"
  check "no temporary file stays" "" "$(leftovers 201)"
}
case_dry_run_gate() {
  local says
  begin # the two warnings of require_external_auth in cookbooks/functions
  for says in "not configured AND STDIN is not a TTY — skipping auth-gated block." "prerequisite tool not installed yet — skipping auth-gated work this run."; do
    check "cookbooks/functions warns so" 1 "$(grep -c "logger.warn(.*${says#* — }" "$repo/cookbooks/functions/default.rb")"
    echo " WARN : [bootstrap] aws $says" > "$W/mitamae-says"; run --sha "$c8" --dry-run alpha
    check "${says#* — } exit 3" 3 "$rc"
  done
  run --sha "$c8" alpha; check "a real converge reports its gates itself" 0 "$rc"
  echo " INFO :     +logs contain skipping auth-gated block" > "$W/mitamae-says"; run --sha "$c8" --dry-run alpha
  check "the phrase in the diff of a document" 0 "$rc"
}
case_failure() {
  begin; : > "$W/mitamae-fails"; run --sha "$c8" alpha
  check "a failed converge: exit 1" 1 "$rc"
  run --sha "$c8" --dry-run alpha; check "a failed dry run: exit 1" 1 "$rc"
}
case_lock() {
  begin; exec 8>"$W/ct/201/var/lock/auto-mitamae.lock"; flock 8; run --sha "$c8" alpha; exec 8>&-
  check "the runner's lock is held: exit 75" "75 " "$rc $(converged)"
  # shellcheck disable=SC2016 # source text
  check "the default lock file is the runner's" 1 "$(grep -c '"\$root/var/lock/auto-mitamae.lock"' "$TOOL")"
  check "and the runner's default" 1 "$(grep -c ':-/var/lock/auto-mitamae.lock}' "$repo/cookbooks/auto-mitamae-target/files/mitamae-runner.sh")"
}
case_legacy() {
  begin; run --sha "$c8" --legacy beta # no hosts.json row
  check "exit" 0 "$rc"
  check "the entry recipe" "202 local pve/lxc-beta.rb head=$c8 machine=none" "$(converged)"
  check "environment" "env profile=pve-bootstrap-ssm key=none home=target/root state=gone lock=held tty=no" "$(grep ^env "$W/log")"
  run --sha "$c8" --legacy alpha
  check "not the role of hosts.json" "201 local pve/lxc-alpha.rb head=$c8 machine=none" "$(converged)"
  : > "$W/ct/202/root/.aws/arn"; run --sha "$c8" --legacy beta
  check "it does not need AWS on the machine" "202 local pve/lxc-beta.rb head=$c8 machine=none" "$(converged)"
}
case_legacy_identity() {
  begin; echo alpha > "$W/ct/202/etc/hostname"; run --sha "$c8" --legacy beta
  refused "the CT is another machine" identity_mismatch
}
case_pve_host() {
  begin; run --sha "$c8" pve-host
  check "converge runs here" "pve-host local converge.rb head=$c8 machine=pve-host" "$(converged)"
  check "with the same environment" "env profile=pve-bootstrap-ssm key=none home=target/root state=gone lock=held tty=no" "$(grep ^env "$W/log")"
  run --sha "$c8" --legacy pve-host
  check "its entry recipe" "pve-host local pve/pve-host.rb head=$c8 machine=none" "$(converged)"
  check "no CT was entered" "" "$(grep '^pct' "$W/log")"
  run --sha "$c8" --bootstrap pve-host; refused "--bootstrap" "is the PVE host"
}
case_refusals() {
  begin
  run --sha "$c8" stranger; refused "a key outside the inventory" "not in the inventory"
  run --sha "$c7" gamma; refused "a key the pin of that commit lacks" "not in the inventory"
  run --sha "$c8" later; refused "a planned machine" "state [planned]"
  run --sha "$c8" retired; refused "a state this tool does not know" "state [retired]"
  run --sha "$c8" blank; refused "an empty state" "state []"
  run --sha "$c8" router; refused "an unmanaged machine" "not a managed machine"
  run --sha "$c8" mac; refused "a kind the PVE host cannot enter" "kind macos"
  run --sha "${c8:0:12}" alpha; refused "a short SHA" "full commit SHA"
  run --sha "$c8" 'alpha;id'; refused "not a key" "not a machine key"
  run --sha "$c8" alpha beta; refused "two machines" "one machine"
  run --sha "$c8" --legacy --bootstrap alpha; refused "two modes" "exclude each other"
  run --sha "$c8" --bootstrap --dry-run gamma; refused "a bootstrap dry run" "no dry run"
  run --force alpha; refused "an unknown option" "unknown option"
  mv "$W/etc-pve" "$W/elsewhere"; run --sha "$c8" pve-host; refused "not the PVE host" "on the PVE host"
}
case_bootstrap() {
  begin; run --sha "$c8" --bootstrap gamma
  check "exit" 10 "$rc"
  check "converged" "203 local converge.rb head=$c8 machine=gamma" "$(converged)"
  check "update, install, bin/setup, converge" ordered \
    "$([[ $(order '^apt-get update') -lt $(order '^apt-get install') && $(order '^apt-get install') -lt $(order '^bin/setup') && $(order '^bin/setup') -lt $(order '^mitamae') ]] && echo ordered)"
  check "the packages" "apt-get install -y git curl ca-certificates sudo jq openssl" "$(grep 'apt-get install' "$W/log")"
  check "no aws call in the CT" "" "$(grep '^aws 203' "$W/log")"
  check "it prints the seeding command" yes "$(grep -qF -- '--expect-arn user/fleet/gamma 203' "$W/out" && echo yes)"
  run --sha "$c8" gamma; refused "before the credentials are seeded" "bin/bootstrap-lxc-creds"
  seed 203 gamma; run --sha "$c8" gamma
  check "after it: the second converge" "0 203 local converge.rb head=$c8 machine=gamma" "$rc $(converged)"
}
case_bootstrap_resume() { # B3: an earlier run stopped after bin/setup
  begin; : > "$W/mitamae-fails"; run --sha "$c8" --bootstrap gamma
  check "the first converge failed: exit 1" 1 "$rc"
  check "the checkout and mitamae are there, no record" "yes" \
    "$([[ -d "$W/ct/203/root/setup/.git" && -x "$W/ct/203/root/setup/bin/mitamae" && ! -e "$W/ct/203/var/lib/fleet/applied.json" ]] && echo yes)"
  mv "$W/mitamae-fails" "$W/fixed"; run --sha "$c8" --bootstrap gamma
  check "the repeated run converges and stops with 10" "10 203 local converge.rb head=$c8 machine=gamma" "$rc $(converged)"
}
case_bootstrap_applied() {
  begin; mkdir -p "$W/ct/203/var/lib/fleet"; echo '{}' > "$W/ct/203/var/lib/fleet/applied.json"; run --sha "$c8" --bootstrap gamma
  refused "a CT that has converged" "has converged before"
  check "no package was installed" "" "$(grep '^apt-get' "$W/log")"
}
case_bootstrap_sts() { # credentials from somewhere else than the two files; aws in /usr/local/bin only
  begin; seed 203 gamma; mv "$W/ct/203/root/.aws/credentials" "$W/ct/203/root/.aws/elsewhere"
  ln -s "$T/stub/aws" "$W/ct/203/usr/local/bin/aws"; run --sha "$c8" --bootstrap gamma
  refused "sts answers user/fleet/<key>" "already holds its credentials"
}
case_bootstrap_files() { # B16: sts fails
  begin; seed 203 gamma; : > "$W/ct/203/root/.aws/arn"; run --sha "$c8" --bootstrap gamma
  refused "a credentials file with the profile" "already has a pve-bootstrap-ssm profile"
  check "no aws call in the CT" "" "$(grep '^aws 203' "$W/log")"
  printf '[default]\nx = y\n' > "$W/ct/203/root/.aws/credentials"; printf '[profile pve-bootstrap-ssm]\nregion = x\n' > "$W/ct/203/root/.aws/config"
  run --sha "$c8" --bootstrap gamma; refused "a config file with the profile" "already has a pve-bootstrap-ssm profile"
}

cases=(converge default_sha version behind schema inventory fetch digest identity ancestor ancestor_ct local_changes credentials dry_run
       dry_run_gate failure lock legacy legacy_identity pve_host refusals bootstrap bootstrap_resume bootstrap_applied bootstrap_sts bootstrap_files)
suite() { # tool, cases
  local failed=0; TOOL="$1"; shift
  for CASE in "$@"; do unset URL; "case_$CASE"; done
  return "$failed"
}
if [[ $# -gt 0 ]]; then suite "$repo/bin/fleet-apply" "$@"; exit; fi

status=0
suite "$repo/bin/fleet-apply" "${cases[@]}" || status=1

mutant() { # case that must fail, name, old text, new text
  local f text out
  f=$(mktemp "$T/mutant.XXXXXX"); text=$(<"$repo/bin/fleet-apply")
  if [[ "$text" != *"$3"* ]]; then echo "FAIL mutant '$2' does not apply"; status=1; return; fi
  printf '%s\n' "${text/"$3"/"$4"}" > "$f"
  if ! bash -n "$f"; then echo "FAIL mutant '$2' is no shell script"; status=1; return; fi
  if out=$(suite "$f" "$1"); then echo "FAIL mutant '$2' passes case $1"; status=1
  else echo "PASS mutant '$2' is caught by $(sed -n 's/^FAIL \(.*\): expected.*/\1/p' <<<"$out" | paste -sd';')"; fi
}
# shellcheck disable=SC2016 # source text
hosts_row='jq -r --arg k "$key" '"'"'.[] | select(.label == $k)'
# shellcheck disable=SC2016 # source text
hosts_json='"$REPO/cookbooks/auto-mitamae-orchestrator/files/hosts.json"'
# shellcheck disable=SC2016 # the mutants edit source text
{
  mutant digest "skip the digest compare" '"$REPO/bin/fleet-verify" --no-identity --sha "$sha" --inventory "$body" >/dev/null || die' 'true || die'
  mutant identity "skip fleet-self" '--inventory "$body" --machine "$key") || refuse' '--inventory "$body" --no-identity) || refuse'
  mutant legacy_identity "skip the --legacy identity check" 'verdict=$(./bin/fleet-verify --inventory "$body" --machine "$key")' \
    'id=(--machine "$key"); [[ "$mode" != legacy ]] || id=(--no-identity); verdict=$(./bin/fleet-verify --inventory "$body" "${id[@]}")'
  mutant converge "fetch the latest version" '--name "/host-registry/inventory:$version"' '--name "/host-registry/inventory:99"'
  mutant version "read the version from the PVE host's checkout" 'git -C "$REPO" show "$sha:fleet/pin.json"' 'cat "$REPO/fleet/pin.json"'
  mutant converge "take the CT id from hosts.json" 'recipe=converge.rb' "ct_id=\$($hosts_row | .ct_id' $hosts_json); recipe=converge.rb"
  mutant legacy "take the legacy role from hosts.json" 'recipe="$entry"' "recipe=\$($hosts_row | .role' $hosts_json)"
  mutant behind "read the CT id from the PVE host's own checkout" '"$REPO/bin/fleet-verify" --no-identity --sha "$sha"' '"$REPO/bin/fleet-verify" --no-identity'
  mutant schema "read the catalogue of the PVE host's own checkout" '--no-identity --sha "$sha" --inventory "$body" >/dev/null' \
    '--no-identity --sha "$sha" --inventory "$body" >/dev/null && jq -e --argjson s "$(jq .schema "$body")" ".inventory_schemas | index(\$s)" "$REPO/roles/catalog.json" >/dev/null'
  mutant dry_run "write the dry-run body to the cache path" 'if [[ "$dry_run" -eq 0 ]]; then' 'if true; then'
  mutant dry_run "delete the apply state in a dry run" 'if [[ "$dry_run" -eq 1 ]]; then' 'rm -f "$root/var/lib/auto-mitamae/apply-state"; if [[ "$dry_run" -eq 1 ]]; then'
  mutant dry_run_gate "accept a dry run that skipped a gate" 'skipping auth-gated (block|work)' 'skipping auth-gated (block)'
  mutant dry_run_gate "take a quoted warning for a skipped gate" "'^[^ ]* WARN : .*skipping" "'skipping"
  mutant credentials "skip the credential check before the second converge" 'if [[ "$mode" == converge ]]; then' 'if false; then'
  mutant bootstrap "run the sts check before the first converge" 'if [[ "$mode" == converge ]]; then' 'if [[ "$mode" != legacy ]]; then'
  mutant bootstrap "drop jq from the package list" 'ca-certificates sudo jq openssl' 'ca-certificates sudo openssl'
  mutant bootstrap "drop the apt-get update" $'  apt-get update\n' ''
  mutant bootstrap_applied "drop step (0): a converged CT" '[[ ! -e "$fleet_dir/applied.json" ]] ||' 'true ||'
  mutant bootstrap_sts "drop step (0): sts" 'if command -v aws >/dev/null &&' 'if false &&'
  mutant bootstrap_files "drop step (0): the credentials files" "if grep -qsE '^[[:space:]]*" "if false && grep -qsE '^[[:space:]]*"
  mutant bootstrap_sts "call aws with the PATH of pct exec" 'export PATH="$root/usr/local/sbin:$root/usr/local/bin:$PATH"' ':'
  mutant converge "call aws with the PATH of pct exec (converge)" 'export PATH="$root/usr/local/sbin:$root/usr/local/bin:$PATH"' ':'
  mutant bootstrap_resume "always clone" '[[ -e "$setup" ]] || git clone' 'git clone'
  mutant bootstrap "do not stop after the first converge" $'NEXT\n  exit 10' $'NEXT\n  exit 0'
  mutant ancestor "skip the ancestor check" 'git -C "$REPO" merge-base --is-ancestor "$sha" "$MAIN_REF_OUTSIDE_RUNNER_LOCK" 2>/dev/null ||' 'true ||'
  mutant ancestor_ct "skip the ancestor check on the machine" 'git merge-base --is-ancestor "$sha" origin/main ||' 'true ||'
  mutant default_sha "fetch into the PVE host's origin/main" 'MAIN_REF_OUTSIDE_RUNNER_LOCK=refs/fleet-apply/main' 'MAIN_REF_OUTSIDE_RUNNER_LOCK=refs/remotes/origin/main'
  mutant default_sha "take origin/main of the last fetch" 'sha=$(git -C "$REPO" rev-parse "$MAIN_REF_OUTSIDE_RUNNER_LOCK")' 'sha=$(git -C "$REPO" rev-parse origin/main)'
  mutant local_changes "carry local changes into the converge" '[[ -z "$(git status --porcelain --untracked-files=no)" ]] ||' 'true ||'
  mutant converge "keep the operator's AWS variables" 'unset "${!AWS_@}"' ':'
  mutant converge "keep the apply state" 'rm -f "$root/var/lib/auto-mitamae/apply-state"' ':'
  mutant lock "ignore the runner's lock" 'flock -w "$lock_wait" 9 ||' 'true ||'
  mutant refusals "accept any state but planned" '[[ "$state" == active || "$state" == draining ]] ||' '[[ "$state" != planned ]] ||'
  mutant refusals "accept a planned machine" '[[ "$state" == active ||' '[[ "$state" == active || "$state" == planned ||'
  mutant legacy "refuse a draining machine" ' || "$state" == draining ]]' ' ]]'
  mutant refusals "let an empty field vanish" "IFS='|' read -r managed state kind ct_id < <(jq -r '[.managed, .state, .kind, .ct_id] | map(. // \"-\" | tostring) | join(\"|\")'" \
    "IFS=\$'\\t' read -r managed state kind ct_id < <(jq -r '[.managed, .state, .kind, .ct_id] | map(. // \"-\" | tostring) | @tsv'"
  mutant fetch "exit 2 when SSM does not answer" 'fail "cannot read inventory' 'die "cannot read inventory'
  mutant fetch "exit 2 when the body does not decode" 'fail "inventory version $version does not decode"' 'die "inventory version $version does not decode"'
  mutant fetch "exit 2 when origin does not answer" 'fail "cannot fetch main' 'die "cannot fetch main'
  mutant fetch "decompress without a limit" ' | head -c "$oversize_probe_bytes" > "$body"' ' > "$body"'
  mutant fetch "check the decode before the size" \
    $'[[ "$(wc -c < "$body")" -le "$MAX_INVENTORY_BYTES" ]] || die "the inventory is larger than $MAX_INVENTORY_BYTES bytes"\n[[ "$decoded" -eq 0 ]] || fail "inventory version $version does not decode"' \
    $'[[ "$decoded" -eq 0 ]] || fail "inventory version $version does not decode"\n[[ "$(wc -c < "$body")" -le "$MAX_INVENTORY_BYTES" ]] || die "the inventory is larger than $MAX_INVENTORY_BYTES bytes"'
  mutant digest "read the machine before fleet-verify accepts the body" \
    $'  "$REPO/bin/fleet-verify" --no-identity --sha "$sha" --inventory "$body" >/dev/null || die "the inventory is not the one $sha pins"\n  machine=$(jq -c --arg key "$key" \'.machines[$key] // empty\' "$body")\n  [[ -n "$machine" ]] || die "$key is not in the inventory"' \
    $'  machine=$(jq -c --arg key "$key" \'.machines[$key] // empty\' "$body")\n  [[ -n "$machine" ]] || die "$key is not in the inventory"\n  "$REPO/bin/fleet-verify" --no-identity --sha "$sha" --inventory "$body" >/dev/null || die "the inventory is not the one $sha pins"'
  mutant inventory "do not name the envelope" '!= fleet-inventory ]]' '!= none ]]'
  mutant refusals "run anywhere" '&& [[ -d "$PVE_DIR" ]] ||' '||'
}
[[ "$status" -eq 0 ]] && echo "OK: all cases passed"
exit "$status"
