#!/usr/bin/env bash
# Runs cookbooks/lxc-mask-unsupported-units/default.rb under the real mitamae
# binary with stand-ins for systemctl, systemd-detect-virt, sudo, dpkg and
# apt-get, and checks the mask loop against a mount that is busy (the
# 2026-12-08 CT 116 failure: `systemctl mask --now run-lock.mount` created the
# symlink, then the unmount failed with "target is busy" because the converge
# holds /var/lock/auto-mitamae.lock open on /run/lock).
#
# The systemctl stand-in keeps unit state in a scratch directory and fails
# `mask --now <unit>` with "Job failed" (after recording the mask, as the real
# one does) for each unit in FAKE_BUSY_UNITS. Nothing on the machine changes:
# every systemctl/sudo/journalctl/systemd-tmpfiles call goes to the
# stand-ins, the recipe runs from a copy whose /etc/ paths point into the
# scratch directory, and node[:lxc_journald][:enabled] = false makes the unit
# list the same on every machine (the uid_map check is not taken).
#
# Cases:
#   1. fresh CT, run-lock.mount and tmp.mount busy: converge exits 0, every
#      unit is masked, mounts get `mask` and services/sockets `mask --now`
#   2. second converge: exits 0 and issues no mask call (idempotent guard)
#   3. CT 116 as left on 2026-12-08 (run-lock.mount already masked,
#      tmp.mount busy): converge exits 0, only tmp.mount and the rest masked
#   4. positive control: a mutant that masks mounts with --now again must fail
#      case 1 at run-lock.mount
#
# Usage: test-mask-busy-mount.sh [MITAMAE]   (default: <repo>/bin/mitamae)
# check() evals its condition, so the conditions are single-quoted on purpose
# and $ok is read there.
# shellcheck disable=SC2016,SC2034
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
source_recipe=$repo/cookbooks/lxc-mask-unsupported-units/default.rb
mitamae=${1:-$repo/bin/mitamae}
[ -x "$mitamae" ] || { echo "FATAL: mitamae not found at $mitamae (run ./bin/setup)" >&2; exit 2; }

work=$(mktemp -d)
trap 'find "$work" -delete 2>/dev/null' EXIT
stubs=$work/stubs
mkdir -p "$stubs"

cat > "$stubs/systemctl" <<'STUB'
#!/usr/bin/env bash
# State: $FAKE_STATE/masked/<unit> exists when the unit is masked.
echo "systemctl $*" >> "$FAKE_STATE/calls"
mkdir -p "$FAKE_STATE/masked"
now=0
args=()
for a in "$@"; do
  case "$a" in
    --now) now=1 ;;
    --quiet|--no-legend) ;;
    *) args+=("$a") ;;
  esac
done
verb=${args[0]:-}
case "$verb" in
  is-enabled)
    rc=0
    for u in "${args[@]:1}"; do
      if [ -e "$FAKE_STATE/masked/$u" ]; then echo masked; rc=1; else echo static; fi
    done
    exit "$rc" ;;
  mask)
    for u in "${args[@]:1}"; do
      touch "$FAKE_STATE/masked/$u"
      echo "Created symlink '/etc/systemd/system/$u' -> '/dev/null'." >&2
      if [ "$now" = 1 ] && [[ " ${FAKE_BUSY_UNITS:-} " == *" $u "* ]]; then
        echo 'Job failed. See "journalctl -xe" for details.' >&2
        exit 1
      fi
    done ;;
  unmask)
    for u in "${args[@]:1}"; do [ -e "$FAKE_STATE/masked/$u" ] && : > "$FAKE_STATE/masked/$u.unmasked"; done ;;
  is-active) exit 3 ;;
  --failed|list-units|reset-failed|daemon-reload|start|stop|restart) ;;
  *) echo "systemctl stand-in: unhandled [$*]" >&2; exit 64 ;;
esac
exit 0
STUB

cat > "$stubs/systemd-detect-virt" <<'STUB'
#!/bin/sh
echo lxc
STUB

# mitamae runs `user`-scoped commands as `sudo -H -u <user> -- /bin/sh -c ...`.
cat > "$stubs/sudo" <<'STUB'
#!/usr/bin/env bash
while [ $# -gt 0 ] && [ "$1" != "--" ]; do shift; done
shift
exec "$@"
STUB

# postfix purge guard (`dpkg -l postfix | grep '^ii'`) sees no package.
printf '#!/bin/sh\nexit 1\n' > "$stubs/dpkg"
for t in apt-get journalctl systemd-tmpfiles; do
  printf '#!/bin/sh\necho "%s stand-in: $*" >&2\nexit 1\n' "$t" > "$stubs/$t"
done
chmod +x "$stubs"/*

# The recipe's own /etc/ paths (journald drop-in, postfix unit file) point
# into the scratch tree, so no guard or command reads or writes the machine's.
recipe=$work/default.rb
sed "s#\([\"' ]\)/etc/#\1$work/etc/#g" "$source_recipe" > "$recipe"
if grep -v '^[[:space:]]*#' "$recipe" | grep -qE "[\"' ]/etc/"; then
  echo "FATAL: an /etc/ path in $source_recipe was not retargeted" >&2; exit 2
fi
grep -q "$work/etc/systemd/journald.conf.d" "$recipe" || { echo "FATAL: retarget did not apply" >&2; exit 2; }

printf '{"setup":{"system_user":"root"},"lxc_journald":{"enabled":false}}\n' > "$work/node.json"

pass=0
fail=0
check() { # name, condition (shell)
  if eval "$2"; then echo "PASS: $1"; pass=$((pass + 1)); else echo "FAIL: $1"; fail=$((fail + 1)); fi
}

# Units the recipe masks with node[:lxc_journald][:enabled] = false.
mapfile -t units < <(ruby -e '
  src = File.read(ARGV[0], encoding: "UTF-8")
  list = ->(name) { src[/#{name} = %w\((.*?)\)\.freeze/m, 1].split }
  puts list.("UNITS_TO_MASK") + list.("JOURNALD_UNITS")' "$source_recipe")
mounts=()
others=()
for u in "${units[@]}"; do
  case "$u" in *.mount) mounts+=("$u") ;; *) others+=("$u") ;; esac
done

converge() { # recipe, state dir -> sets rc, log
  local r=$1 st=$2
  mkdir -p "$st"
  : > "$st/calls"
  log=$st/mitamae.log
  ( cd "$work" && env PATH="$stubs:$PATH" FAKE_STATE="$st" FAKE_BUSY_UNITS="run-lock.mount tmp.mount" \
      "$mitamae" local -j "$work/node.json" "$r" ) > "$log" 2>&1
  rc=$?
  [ "$rc" = 0 ] || { echo "--- mitamae rc=$rc, last ERROR lines of $log:"; grep -E 'ERROR' "$log" | tail -6; }
}

all_masked() { local u; for u in "${units[@]}"; do [ -e "$1/masked/$u" ] || return 1; done; }
mask_calls() { grep -c '^systemctl mask' "$1/calls" || true; }

echo "## units: ${#units[@]} (${#mounts[@]} mounts: ${mounts[*]})"
# Without the lists every per-unit check below would pass vacuously.
[ "${#units[@]}" -ge 10 ] && [ "${#mounts[@]}" -ge 2 ] || { echo "FATAL: could not read the unit lists from $source_recipe" >&2; exit 2; }

# 1. fresh CT, both busy mounts present
st=$work/case1
converge "$recipe" "$st"
check "case 1: converge exits 0 with run-lock.mount and tmp.mount busy (rc=$rc)" '[ "$rc" = 0 ]'
check "case 1: every unit is masked" 'all_masked "$st"'
check "case 1: one mask call per unit" '[ "$(mask_calls "$st")" = "${#units[@]}" ]'
ok=1; for u in "${mounts[@]}"; do grep -qx "systemctl mask $u" "$st/calls" || ok=0; done
check "case 1: mount units are masked without --now" '[ "$ok" = 1 ]'
ok=1; for u in "${others[@]}"; do grep -qx "systemctl mask --now $u" "$st/calls" || ok=0; done
check "case 1: service and socket units keep mask --now" '[ "$ok" = 1 ]'
check "case 1: no mount unit gets --now" '! grep -qE "^systemctl mask --now .*\.mount$" "$st/calls"'

# 2. second converge on the same state
converge "$recipe" "$st"
check "case 2: second converge exits 0 (rc=$rc)" '[ "$rc" = 0 ]'
check "case 2: second converge issues no mask call" '[ "$(mask_calls "$st")" = 0 ]'

# 3. CT 116 as left by the failed apply: run-lock.mount masked, tmp.mount not
st=$work/case3
mkdir -p "$st/masked"
for u in dev-hugepages.mount dev-mqueue.mount run-lock.mount; do touch "$st/masked/$u"; done
converge "$recipe" "$st"
check "case 3: CT 116 state converges (rc=$rc)" '[ "$rc" = 0 ]'
check "case 3: tmp.mount masked without --now" 'grep -qx "systemctl mask tmp.mount" "$st/calls"'
check "case 3: no mask call for the already-masked run-lock.mount" '! grep -q "^systemctl mask.* run-lock.mount$" "$st/calls"'
check "case 3: every unit is masked" 'all_masked "$st"'

# 4. positive control: mounts masked with --now again must fail like CT 116
mutant=$work/mutant.rb
sed 's/unit.end_with?(".mount") ? "systemctl mask #{unit}"/unit.end_with?(".mount") ? "systemctl mask --now #{unit}"/' "$recipe" > "$mutant"
check "control: the mutant differs from the recipe" '! cmp -s "$recipe" "$mutant"'
st=$work/case4
converge "$mutant" "$st"
check "control: the --now mutant fails (rc=$rc)" '[ "$rc" != 0 ]'
check "control: it fails at mask run-lock.mount" 'grep -q "execute\[mask run-lock.mount (non-functional or unused in LXC)\] Failed" "$log"'

echo "## $pass passed, $fail failed"
[ "$fail" = 0 ]
