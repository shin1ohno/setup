#!/bin/bash
# Hermetic scenarios for cookbooks/antigravity-cli/files/merge_settings.sh.
# Runs the PRODUCTION script unmodified against fixture settings.json and
# ManagedProjects directories in a temp dir. Needs jq on PATH; no network.
#
# Exit 0 when every assertion passes. One PASS/FAIL line per assertion.
set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
SCRIPT="$HERE/../files/merge_settings.sh"

T=$(mktemp -d "${TMPDIR:-/tmp}/agy-settings-test.XXXXXX")
trap 'rm -rf "$T"' EXIT

mkdir -p "$T/bin" "$T/home"
real_jq=$(mise which jq 2>/dev/null || command -v jq) || { echo "FAIL  jq not found"; exit 1; }
ln -s "$real_jq" "$T/bin/jq"
export PATH="$T/bin:$PATH"
export HOME="$T/home"

pass=0; fail=0
ok()  { pass=$((pass+1)); echo "PASS  $*"; }
bad() { fail=$((fail+1)); echo "FAIL  $*"; }
assert_eq() { if [[ "$2" == "$3" ]]; then ok "$1"; else bad "$1 (expected '$2', got '$3')"; fi; }
q() { jq -c "$1" "$OUT" 2>/dev/null; }

PROJECTS="$T/home/ManagedProjects"
mkdir -p "$PROJECTS/alpha" "$PROJECTS/beta" "$PROJECTS/.hidden"
mkdir -p "$T/symlink-target"
ln -s "$T/symlink-target" "$PROJECTS/symrepo"
touch "$PROJECTS/not-a-dir.txt"

EXISTING="$T/existing.json"
OUT="$T/out.json"
NO_FILE="$T/absent.json"

run() {
  rm -f "$OUT"
  bash "${3:-$SCRIPT}" "$1" "$2" "$OUT" > "$T/stdout" 2> "$T/stderr"; echo $?
}

echo "== S1 fresh settings includes ManagedProjects/* dirs only (no HOME, no hidden, no files)"
rc=$(run "$NO_FILE" "$PROJECTS")
assert_eq "S1 exit 0" 0 "$rc"
assert_eq "S1 trustedWorkspaces has alpha and beta" "[\"$PROJECTS/alpha\",\"$PROJECTS/beta\"]" "$(q '.trustedWorkspaces')"
assert_eq "S1 HOME not included" 'false' "$(jq -c --arg h "$HOME" '.trustedWorkspaces | index($h) != null' "$OUT" 2>/dev/null)"

echo "== S2 second run over its own output is byte-identical"
cp "$OUT" "$T/first.json"
cp "$OUT" "$EXISTING"
rc=$(run "$EXISTING" "$PROJECTS")
assert_eq "S2 exit 0" 0 "$rc"
if cmp -s "$T/first.json" "$OUT"; then ok "S2 output unchanged"; else bad "S2 output changed on re-run"; fi

echo "== S3 non-destructive merge keeps existing keys and entries without duplicates"
cat > "$EXISTING" <<EOF
{
  "model": "gemini-4-hydrogen-medium",
  "toolPermission": "always-proceed",
  "allowNonWorkspaceAccess": true,
  "trustedWorkspaces": [
    "/manual/approved",
    "$PROJECTS/alpha"
  ]
}
EOF
rc=$(run "$EXISTING" "$PROJECTS")
assert_eq "S3 exit 0" 0 "$rc"
assert_eq "S3 model kept" '"gemini-4-hydrogen-medium"' "$(q '.model')"
assert_eq "S3 toolPermission kept" '"always-proceed"' "$(q '.toolPermission')"
assert_eq "S3 allowNonWorkspaceAccess kept" 'true' "$(q '.allowNonWorkspaceAccess')"
assert_eq "S3 trustedWorkspaces merged in order without duplicates" "[\"/manual/approved\",\"$PROJECTS/alpha\",\"$PROJECTS/beta\"]" "$(q '.trustedWorkspaces')"
assert_eq "S3 HOME not added" 'false' "$(jq -c --arg h "$HOME" '.trustedWorkspaces | index($h) != null' "$OUT" 2>/dev/null)"

echo "== S4 broken JSON or invalid root/trustedWorkspaces warns and skips (exit 0, no output)"
for label_and_payload in \
  "syntax:{not valid json" \
  "array:[]" \
  "nonarray:{\"trustedWorkspaces\":\"oops\"}"; do
  label="${label_and_payload%%:*}"
  payload="${label_and_payload#*:}"
  printf '%s\n' "$payload" > "$EXISTING"
  cp "$EXISTING" "$T/before.json"
  rc=$(run "$EXISTING" "$PROJECTS")
  assert_eq "S4-$label exit 0 (skip without failing apply)" 0 "$rc"
  if [[ ! -e "$OUT" ]]; then ok "S4-$label no output written"; else bad "S4-$label wrote output"; fi
  if cmp -s "$T/before.json" "$EXISTING"; then ok "S4-$label existing untouched"; else bad "S4-$label modified existing"; fi
  if [[ -s "$T/stderr" ]]; then ok "S4-$label warning on stderr"; else bad "S4-$label empty stderr"; fi
done

echo "== S4b empty settings.json is treated as {}"
: > "$EXISTING"
rc=$(run "$EXISTING" "$PROJECTS")
assert_eq "S4b exit 0" 0 "$rc"
assert_eq "S4b trustedWorkspaces has alpha and beta (no symrepo)" "[\"$PROJECTS/alpha\",\"$PROJECTS/beta\"]" "$(q '.trustedWorkspaces')"

echo "== S4c large settings.json (>256 KiB) does not hit ARG_MAX"
python3 -c 'import json; print(json.dumps({"big": "x" * 300000, "trustedWorkspaces": []}))' > "$EXISTING"
rc=$(run "$EXISTING" "$PROJECTS")
assert_eq "S4c exit 0" 0 "$rc"
assert_eq "S4c big key preserved" '300000' "$(q '.big | length')"
assert_eq "S4c trustedWorkspaces merged" "[\"$PROJECTS/alpha\",\"$PROJECTS/beta\"]" "$(q '.trustedWorkspaces')"

echo "== S5 absent ManagedProjects dir keeps existing settings and adds nothing"
cat > "$EXISTING" <<'EOF'
{"model":"gemini-4-neon-high","trustedWorkspaces":["/manual/only"]}
EOF
rc=$(run "$EXISTING" "$T/no-such-projects")
assert_eq "S5 exit 0" 0 "$rc"
assert_eq "S5 existing trustedWorkspaces kept" '["/manual/only"]' "$(q '.trustedWorkspaces')"
assert_eq "S5 model kept" '"gemini-4-neon-high"' "$(q '.model')"

echo "== C1 positive control: mutant that drops existing keys is detected"
MUT="$T/mutant-drop-keys.sh"
if [[ -f "$SCRIPT" ]]; then
  sed 's/\$existing + {trustedWorkspaces:/{trustedWorkspaces:/' "$SCRIPT" > "$MUT"
  if cmp -s "$MUT" "$SCRIPT"; then
    bad "C1 mutant identical to script"
  else
    cat > "$EXISTING" <<'EOF'
{"model":"keep-me","trustedWorkspaces":[]}
EOF
    run "$EXISTING" "$PROJECTS" "$MUT" > /dev/null
    if [[ "$(q '.model')" == "null" ]]; then
      ok "C1 mutant detected (dropped existing key)"
    else
      bad "C1 mutant not detected"
    fi
  fi
fi

echo
echo "passed=$pass failed=$fail"
[[ $fail -eq 0 ]]
