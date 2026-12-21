#!/bin/bash
# T5-8 of the role split plan (phase 5): bin/fleet-self on synthetic data, with
# a `hostname` stand-in, and the parts of bin/fleet-verify that the runner does
# not use (the runner's own use is scenario 7 of
# cookbooks/auto-mitamae-target/test/run-state-scenarios.sh): --no-identity,
# --sha and the usage errors. Mutants at the end: each must fail a case.
#
#   bash test/fleet/fleet_self_test.sh   # needs jq, git
set -uo pipefail

repo=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
fixture="$repo/test/fleet/fixtures/inventory-synthetic.json"
T=$(mktemp -d "${TMPDIR:-/tmp}/fleet-self-test.XXXXXX")
trap 'rm -rf "$T"' EXIT
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@x GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@x
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null

mkdir -p "$T/stub"
cat > "$T/stub/hostname" <<'STUB'
#!/bin/bash
[ "$*" = -s ] || exit 64
[ -n "$FAKE_HOSTNAME" ] || exit 1
echo "$FAKE_HOSTNAME"
STUB
chmod +x "$T/stub/hostname"
mkdir -p "$T/container-path"
for tool in cat cut dirname git jq sha256sum tr wc; do
  ln -s "$(PATH="/usr/bin:/bin:$PATH" command -v "$tool")" "$T/container-path/$tool"
done

# Two machines with one hostname; a machine without hostnames; not a body.
jq '.machines["host-b"].hostnames += ["host-a"]' "$fixture" > "$T/duplicate.json"
jq 'del(.machines["host-b"].hostnames)' "$fixture" > "$T/no-hostnames.json"
echo '[]' > "$T/not-a-body.json"

digest() { sha256sum < "$1" | cut -d' ' -f1; }
pin() { # body, version, schema
  jq -n --arg sha256 "$(digest "$1")" --argjson bytes "$(wc -c < "$1")" --argjson version "$2" --argjson schema "$3" '
    {format: "fleet-pin", pin_schema: 1, home_monitor_commit: ("0" * 40),
     inventory: {parameter: "/host-registry/inventory", version: $version, sha256: $sha256, bytes: $bytes, schema: $schema}}'
}
jq -c '.schema = 4' "$fixture" > "$T/next.json"

# suite <directory with bin/fleet-self and bin/fleet-verify>: one line per case.
suite() {
  local w failed=0 old next empty="$T/empty"
  w=$(mktemp -d "$T/tree.XXXXXX")
  : > "$empty"
  check() { if [[ "$2" == "$3" ]]; then echo "PASS $1"; else echo "FAIL $1: expected [$2] got [$3]"; failed=1; fi; }
  self() { PATH="$T/stub:$T/container-path" FAKE_HOSTNAME="$1" "$w/bin/fleet-self" --inventory "$2" 2>/dev/null; echo "rc=$?"; }
  verify() { PATH="$T/stub:$T/container-path" FAKE_HOSTNAME="${NAME:-host-a}" "$w/bin/fleet-verify" "$@" 2>/dev/null; echo "rc=$?"; }

  # A checkout one commit behind: HEAD pins version 7 (schema 3); the next
  # commit, fetched and not checked out, pins version 8 (schema 4).
  mkdir -p "$w/fleet" "$w/roles"
  cp -R "$1/bin" "$w/bin"
  pin "$fixture" 7 3 > "$w/fleet/pin.json"; echo '{"inventory_schemas": [3]}' > "$w/roles/catalog.json"
  git init -q -b main "$w"; git -C "$w" add -A; git -C "$w" commit -qm old; old=$(git -C "$w" rev-parse HEAD)
  pin "$T/next.json" 8 4 > "$w/fleet/pin.json"; echo '{"inventory_schemas": [3, 4]}' > "$w/roles/catalog.json"
  git -C "$w" commit -qam next; next=$(git -C "$w" rev-parse HEAD); git -C "$w" checkout -q "$old"

  check "self: one match" $'host-a\nrc=0' "$(self host-a "$fixture")"
  check "self: an alias" $'host-i\nrc=0' "$(self host-i-old "$fixture")"
  check "self: a hostname that is not the key" $'host-d\nrc=0' "$(self hv-1 "$fixture")"
  check "self: the hostname is lower-cased" $'host-a\nrc=0' "$(self HOST-A "$fixture")"
  check "self: the key itself does not count" rc=1 "$(self host-d "$fixture")"
  check "self: no match" rc=1 "$(self stranger "$fixture")"
  check "self: a part of a hostname does not count" rc=1 "$(self hv "$fixture")"
  check "self: two matches" rc=1 "$(self host-a "$T/duplicate.json")"
  check "self: another machine without hostnames" $'host-a\nrc=0' "$(self host-a "$T/no-hostnames.json")"
  check "self: no hostname" rc=1 "$(self "" "$fixture")"
  check "self: not an inventory body" rc=2 "$(self host-a "$T/not-a-body.json")"
  check "self: no such file" rc=2 "$(self host-a "$T/absent.json")"

  check "verify: the checkout's pin" "status=ok inventory=$(digest "$fixture") version=7 source=stdin machine=host-a"$'\nrc=0' \
    "$(verify --inventory "$fixture" --machine host-a)"
  check "verify: --no-identity on another machine" "status=ok inventory=$(digest "$fixture") version=7 source=stdin"$'\nrc=0' \
    "$(NAME=stranger verify --inventory "$fixture" --no-identity)"
  check "verify: --no-identity still compares the digest" $'status=inventory_mismatch\nrc=1' "$(verify --inventory "$T/duplicate.json" --no-identity)"
  check "verify: the next commit's body is refused by the checkout" $'status=inventory_mismatch\nrc=1' "$(verify --inventory "$T/next.json" --no-identity)"
  check "verify: --sha takes pin and catalogue from that commit" "status=ok inventory=$(digest "$T/next.json") version=8 source=stdin"$'\nrc=0' \
    "$(verify --inventory "$T/next.json" --no-identity --sha "$next")"
  check "verify: --sha of an unknown commit" $'status=pin_missing\nrc=1' "$(verify --inventory "$fixture" --no-identity --sha "$(printf '0%.0s' {1..40})")"
  cp "$fixture" "$w/inventory-7.json"
  check "verify: an empty body without --cache-dir never uses a cache" $'status=inventory_missing\nrc=1' "$(cd "$w" && verify --inventory "$empty" --machine host-a)"
  check "verify: an empty body with --cache-dir" "status=ok inventory=$(digest "$fixture") version=7 source=cache machine=host-a"$'\nrc=0' \
    "$(verify --inventory "$empty" --machine host-a --cache-dir "$w")"
  check "verify: neither --machine nor --no-identity" rc=2 "$(verify --inventory "$fixture")"
  check "verify: both --machine and --no-identity" rc=2 "$(verify --inventory "$fixture" --machine host-a --no-identity)"
  check "verify: a short --sha" rc=2 "$(verify --inventory "$fixture" --no-identity --sha "${next:0:12}")"
  check "verify: an option without its value" rc=2 "$(verify --no-identity --inventory)"
  check "verify: an unknown option" rc=2 "$(verify --inventory "$fixture" --no-identity --force)"
  return "$failed"
}

status=0
suite "$repo" || status=1

mutant() { # name, file, old text, new text
  local d text out
  d=$(mktemp -d "$T/mutant.XXXXXX")
  mkdir -p "$d/bin"; cp "$repo/bin/fleet-self" "$repo/bin/fleet-verify" "$d/bin/"
  text=$(<"$d/$2")
  if [[ "$text" != *"$3"* ]]; then echo "FAIL mutant '$1' does not apply"; status=1; return; fi
  printf '%s\n' "${text/"$3"/"$4"}" > "$d/$2"
  if out=$(suite "$d"); then echo "FAIL mutant '$1' passes"; status=1
  else echo "PASS mutant '$1' is caught by: $(sed -n 's/^FAIL \([^[]*\): expected.*/\1/p' <<<"$out" | paste -sd';')"; fi
}
# shellcheck disable=SC2016 # the mutants edit source text
{
  mutant "first match wins on duplicates" bin/fleet-self '[[ "$keys" != *$'"'\\n'"'* ]] || fail 1' 'keys=${keys%%$'"'\\n'"'*} || fail 1'
  mutant "match the key instead of the hostnames" bin/fleet-self '(.value.hostnames? // []) | any(.[]; . == $name)' '.key == $name'
  mutant "match a part of a hostname" bin/fleet-self 'any(.[]; . == $name)' 'any(.[]; startswith($name))'
  mutant "keep the hostname's case" bin/fleet-self "tr '[:upper:]' '[:lower:]'" cat
  mutant "--sha reads the checkout" bin/fleet-verify 'git -C "$repo" show "$sha:$path" 2>/dev/null' 'cat "$repo/$path"'
  mutant "--no-identity skips the digest" bin/fleet-verify 'pinned_bytes "$inventory" || refuse inventory_mismatch' '[[ "$identity" -eq 0 ]] || pinned_bytes "$inventory" || refuse inventory_mismatch'
  mutant "hash the body with CRuby" bin/fleet-verify 'sha256sum <"$1" | cut -d'"' '"' -f1' \
    'ruby -rdigest -e '"'"'print Digest::SHA256.hexdigest($stdin.read)'"'"' <"$1"'
  mutant "--no-identity still asks fleet-self" bin/fleet-verify '--no-identity) identity=0;' '--no-identity) identity=1 machine=host-a;'
}
[[ "$status" -eq 0 ]] && echo "OK: all cases passed"
exit "$status"
