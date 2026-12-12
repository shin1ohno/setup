#!/bin/bash
# Converge the cos-ledger-client recipe for real (not --dry-run) as a Linux work host (sh1-cloud) into a
# temporary HOME, and read the config.json it leaves: the "blobs" option (M10) across converges (SH1-687).
# Only the temp HOME is written: the work binding makes no AWS call, renders no unit and starts nothing, and
# a fake `aws` that only logs stands in front of PATH all the same.
#
#   cookbooks/cos-ledger-client/test/converge-work-blobs.sh <repo root> <mitamae binary>
# Prints one block per scenario and a final "scenarios: N, failed: M"; exits non-zero on any failure.
set -u
repo=$(cd "$1" && pwd) mitamae=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")
work=$(mktemp -d "${TMPDIR:-/tmp}/cos-ledger-converge.XXXXXX")
mkdir -p "$work/fakebin" "$work/tree/cookbooks/ssh-keys"
printf '#!/bin/sh\necho "fake aws $*" >> "%s/aws-calls.log"\nexit 1\n' "$work" > "$work/fakebin/aws"
chmod +x "$work/fakebin/aws"
cp -R "$repo/cookbooks/functions" "$repo/cookbooks/host-profile" "$repo/cookbooks/cos-ledger-client" "$work/tree/cookbooks/"
cp -R "$repo/cookbooks/ssh-keys/files" "$work/tree/cookbooks/ssh-keys/"
printf 'include_recipe "cookbooks/functions/default"\ninclude_cookbook "cos-ledger-client"\n' > "$work/tree/harness.rb"

hand='{"store": "local", "dir": "/srv/hand-set/blobs", "limit": 1048576}'
scenarios=0 failed=0
# run <name> <node cos_ledger_client JSON> <prefilled config JSON or ""> <expect: exit code> <python check>
# The check reads the config the converge left (c, or None when there is none) and the prefill (p).
run() {
  local name=$1 attrs=$2 prefill=$3 want=$4 check=$5 home="$work/home-$1"
  scenarios=$((scenarios + 1))
  mkdir -p "$home"
  if [ -n "$prefill" ]; then
    mkdir -p "$home/.config/cos-ledger"
    printf '%s\n' "$prefill" > "$home/.config/cos-ledger/config.json"
    chmod 600 "$home/.config/cos-ledger/config.json"
  fi
  printf '{"profile": {"label": "sh1-cloud", "hostname": "sh1-dev-instance-1"}%s}' \
    "${attrs:+, \"cos_ledger_client\": $attrs}" > "$work/$name.json"
  out=$(cd "$work/tree" && env HOME="$home" PATH="$work/fakebin:$PATH" RUBYOPT=-EUTF-8 timeout 120 \
          "$mitamae" local -j "$work/$name.json" harness.rb < /dev/null 2>&1)
  status=$?
  verdict=ok
  [ "$status" -eq "$want" ] || verdict="FAIL (mitamae exit $status, want $want)"
  result=$(python3 -I - "$home/.config/cos-ledger/config.json" "$prefill" "$check" <<'PY'
import json, sys
path, prefill, check = sys.argv[1:4]
try:
    c = json.load(open(path))
except FileNotFoundError:
    c = None
p = json.loads(prefill) if prefill else None
print("config:", json.dumps(c, sort_keys=True))
# check is one of this script's own literal expressions below, never input from elsewhere.
print("check:", "ok" if eval(check) else "FAIL " + check)
PY
)
  printf '%s\n' "$result" | grep -q '^check: ok$' || verdict="FAIL (config check)"
  [ "$verdict" = ok ] || failed=$((failed + 1))
  echo "=== $name: $verdict"
  echo "    node cos_ledger_client: ${attrs:-unset}"
  echo "    prefilled: ${prefill:-none}"
  printf '%s\n' "$result" | sed 's/^/    /'
  [ "$verdict" = ok ] || printf '%s\n' "$out" | sed 's/\x1b\[[0-9;]*m//g' | grep -E 'ERROR|raise|cos-ledger-client' | head -5 | sed 's/^/    | /'
}

base='"backend": "files", "boundary": "work", "path": "~/.local/state/cos-ledger/ledger.sqlite3", "schema": 1'
work_keys='{"backend", "boundary", "path", "schema"}'
# A hand-set option survives a converge (it was dropped before SH1-687); a personal field set by hand does not.
run hand-set-survives "" "{$base, \"blobs\": $hand, \"urls\": {\"control\": \"https://c\"}}" 0 \
  "c['blobs'] == p['blobs'] and set(c) == $work_keys | {'blobs'}"
# A second converge leaves it as it is.
run hand-set-idempotent "" "{$base, \"blobs\": $hand}" 0 "c == p"
# The attribute sets the option and wins over a hand-set one.
run attribute-sets '{"blobs": {"store": "local", "limit": 4096}}' "{$base, \"blobs\": $hand}" 0 \
  "c['blobs'] == {'store': 'local', 'limit': 4096} and set(c) == $work_keys | {'blobs'}"
run attribute-on-a-new-host '{"blobs": {"store": "local"}}' "" 0 "c['blobs'] == {'store': 'local'}"
# false removes it (the M10 rollback).
run attribute-false-removes '{"blobs": false}' "{$base, \"blobs\": $hand}" 0 "c is not None and 'blobs' not in c"
# Without the attribute or a hand-set option the config is the one before SH1-687.
run unset-renders-none "" "" 0 "c is not None and set(c) == $work_keys and c['backend'] == 'files'"
# A work host never renders the s3 store: the converge raises and the config is left as it was.
run work-refuses-s3 '{"blobs": {"store": "s3"}}' "{$base, \"blobs\": $hand}" 1 "c == p"
run unknown-field-refused '{"blobs": {"store": "local", "bucket": "x"}}' "{$base}" 1 "c == p"

echo "aws calls: $(cat "$work/aws-calls.log" 2>/dev/null | wc -l)"
echo "scenarios: $scenarios, failed: $failed"
[ "$failed" -eq 0 ]
