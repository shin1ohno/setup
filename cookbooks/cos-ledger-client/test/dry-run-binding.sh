#!/bin/bash
# Dry-run the cos-ledger-client recipe for darwin and Linux node identities on any host (mitamae --dry-run;
# node JSON sets platform and the host-profile label/hostname). Nothing is applied: every scenario runs with
# a temporary HOME, a fake `aws` that only logs (no AWS call can leave the host) and a fake `sysctl` for
# host-profile's darwin branch. Scenarios that bind need the listed-Mac copy of default.rb, made in a temp
# tree with mac_hosts set to "neo mini"; the real tree is used for the unlisted cases.
#
#   cookbooks/cos-ledger-client/test/dry-run-binding.sh <repo root> <mitamae binary>
# Prints one block per scenario and a final "scenarios: N, failed: M"; exits non-zero on any failure.
set -u
repo=$(cd "$1" && pwd) mitamae=$(cd "$(dirname "$2")" && pwd)/$(basename "$2")   # absolute: scenarios run from temp dirs
work=$(mktemp -d "${TMPDIR:-/tmp}/cos-ledger-dry.XXXXXX")
mkdir -p "$work/fakebin"
printf '#!/bin/sh\necho "fake aws $*" >> "%s/aws-calls.log"\nexit 1\n' "$work" > "$work/fakebin/aws"
printf '#!/bin/sh\necho 8\n' > "$work/fakebin/sysctl"
chmod +x "$work/fakebin/aws" "$work/fakebin/sysctl"

tree() {   # tree <dir> <mac_hosts words>: a minimal repo copy the recipe can run from
  mkdir -p "$1/cookbooks/ssh-keys"
  cp -R "$repo/cookbooks/functions" "$repo/cookbooks/host-profile" "$repo/cookbooks/cos-ledger-client" "$1/cookbooks/"
  cp -R "$repo/cookbooks/ssh-keys/files" "$1/cookbooks/ssh-keys/"
  if [ -n "$2" ]; then
    sed -i "s/^mac_hosts = %w\[\]$/mac_hosts = %w[$2]/" "$1/cookbooks/cos-ledger-client/default.rb"
    grep -q "^mac_hosts = %w\[$2\]$" "$1/cookbooks/cos-ledger-client/default.rb" || { echo "cannot list $2"; exit 2; }
  fi
  printf 'include_recipe "cookbooks/functions/default"\ninclude_cookbook "cos-ledger-client"\n' > "$1/harness.rb"
}
tree "$work/real" ""
tree "$work/listed" "neo mini"

scenarios=0 failed=0
run() {   # run <name> <tree> <node json> <prefill config: yes|no> <expect regex> <refuse regex>
  local name=$1 dir=$2 json=$3 prefill=$4 expect=$5 refuse=$6 home="$work/home-$1"
  scenarios=$((scenarios + 1))
  mkdir -p "$home"
  printf '%s' "$json" > "$work/$name.json"
  if [ "$prefill" = yes ]; then
    # The generator's skip_if markers, so the SSM gate is skipped and no aws call is attempted.
    mkdir -p "$home/.config/cos-ledger"
    session=$(printf '%s' "$json" | python3 -c 'import json,sys; j=json.load(sys.stdin); print(j.get("_session"))')
    owner=$(printf '%s' "$json" | python3 -c 'import json,sys; j=json.load(sys.stdin); print(j.get("_owner_host") or "")')
    printf '{"backend": "files", "boundary": "personal", "session_name": "%s", "source_profile": "x", "urls": {}%s}\n' \
      "$session" "${owner:+, \"owner_host\": \"$owner\"}" > "$home/.config/cos-ledger/config.json"
  fi
  out=$(cd "$dir" && env HOME="$home" PATH="$work/fakebin:$PATH" RUBYOPT=-EUTF-8 timeout 120 \
          "$mitamae" local -j "$work/$name.json" harness.rb --dry-run < /dev/null 2>&1)
  status=$?
  lines=$(printf '%s\n' "$out" | grep -E 'cos-ledger|Recipe:|ERROR|systemd|config\.json|cos-ledger-import|skipping|work boundary|no timer' \
          | grep -v 'Recipe: .*/functions/' | sed "s#$work#<tmp>#g")
  verdict=ok
  [ $status -eq 0 ] || verdict="FAIL (mitamae exit $status)"
  printf '%s\n' "$out" | grep -Eq "$expect" || verdict="FAIL (missing /$expect/)"
  if [ -n "$refuse" ] && printf '%s\n' "$out" | grep -Eq "$refuse"; then verdict="FAIL (found /$refuse/)"; fi
  [ "$verdict" = ok ] || failed=$((failed + 1))
  echo "=== $name: $verdict"
  echo "    node: $json"
  printf '%s\n' "$lines" | sed 's/^/    /'
}

mac='"platform": "darwin"'
run unlisted-neo-real "$work/real" "{$mac, \"profile\": {\"label\": \"neo\", \"hostname\": \"ohnos-macbook\"}}" no \
  'personal Mac "neo" is not listed in mac_hosts .* skipping' 'config\.json|cos-ledger-import'
run unlisted-mini-real "$work/real" "{$mac, \"profile\": {\"label\": null, \"hostname\": \"mini\"}}" no \
  'personal Mac "mini" is not listed in mac_hosts .* skipping' 'config\.json|cos-ledger-import'
run listed-neo "$work/listed" "{$mac, \"profile\": {\"label\": \"neo\", \"hostname\": \"ohnos-macbook\"}, \"_session\": \"mac.neo\", \"_owner_host\": \"mac.neo\"}" yes \
  "personal Mac 'neo' .* config only \(backend files\), no timer" 'cos-ledger-import|systemd/user'
run listed-mini "$work/listed" "{$mac, \"profile\": {\"label\": null, \"hostname\": \"mini\"}, \"_session\": \"mac.mini\", \"_owner_host\": \"mac.mini\"}" yes \
  "personal Mac 'mini' .* config only \(backend files\), no timer" 'cos-ledger-import|systemd/user'
run unlisted-mac-listed-tree "$work/listed" "{$mac, \"profile\": {\"label\": \"pro\", \"hostname\": \"pro\"}}" no \
  'personal Mac "pro" is not listed in mac_hosts .* skipping' 'config\.json|cos-ledger-import'
# darwin.rb includes the cookbook (M11), so work-pro reaches it on every apply: without an explicit
# work_backend it is skipped and keeps its files ledger (no config.json, no SQLite flip).
run work-pro-listed-tree "$work/listed" "{$mac, \"profile\": {\"label\": \"work-pro\", \"hostname\": \"dgyk09tw31\"}}" no \
  'work Mac: no node\[:cos_ledger_client\]\[:work_backend\] is set.* skipping' 'config\.json|work boundary|mac\.|cos-ledger-import|session_name|aws ssm'
run work-pro-explicit-sqlite "$work/listed" "{$mac, \"profile\": {\"label\": \"work-pro\", \"hostname\": \"dgyk09tw31\"}, \"cos_ledger_client\": {\"work_backend\": \"sqlite\"}}" no \
  'is on the work boundary .* local sqlite ledger' 'mac\.|cos-ledger-import|session_name|aws ssm'
# SH1-678 N1: a Linux work host without the attribute gets the work config on backend files (never sqlite).
run sh1-cloud-linux-default-files "$work/real" '{"profile": {"label": "sh1-cloud", "hostname": "sh1-dev-instance-1"}}' no \
  'is on the work boundary .* local files ledger' 'local sqlite|mac\.|cos-ledger-import|session_name|aws ssm'
run work-pro-explicit-files "$work/listed" "{$mac, \"profile\": {\"label\": \"work-pro\", \"hostname\": \"dgyk09tw31\"}, \"cos_ledger_client\": {\"work_backend\": \"files\"}}" no \
  'is on the work boundary .* local files ledger' 'local sqlite|mac\.|cos-ledger-import|session_name|aws ssm'
run linux-pro-dev-real "$work/real" '{"profile": {"label": null, "hostname": "pro-dev"}, "_session": "pro-dev"}' yes \
  'cos-ledger-import\.timer' 'mac\.|no timer'
run linux-neo-name-listed-tree "$work/listed" '{"profile": {"label": "neo", "hostname": "neo"}, "_session": "neo"}' yes \
  'cos-ledger-import\.timer' 'mac\.|no timer'

# Negative control: the same unlisted Mac on a copy whose skip guard does not return must be caught (the
# scenario fails because the recipe goes on to the personal resources).
tree "$work/noguard" ""
python3 - "$work/noguard/cookbooks/cos-ledger-client/default.rb" <<'PY'
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
anchor = 'if ledger_binding[:kind] == "skip"\n'
start = text.index(anchor)
end = text.index("  return\n", start)
open(path, "w", encoding="utf-8").write(text[:end] + "  nil # guard removed (negative control)\n" + text[end + len("  return\n"):])
PY
before=$failed
run control-unlisted-neo-without-guard "$work/noguard" "{$mac, \"profile\": {\"label\": \"neo\", \"hostname\": \"ohnos-macbook\"}}" no \
  'personal Mac "neo" is not listed in mac_hosts .* skipping' 'config\.json|cos-ledger-import|state/cos-ledger'
if [ "$failed" -gt "$before" ]; then
  failed=$before
  echo "    negative control caught: without the guard an unlisted Mac reaches the personal resources"
else
  failed=$((failed + 1))
  echo "    NEGATIVE CONTROL MISSED: the scenario passed without the guard"
fi

echo "aws calls: $(cat "$work/aws-calls.log" 2>/dev/null | wc -l)"
echo "scenarios: $scenarios, failed: $failed"
[ "$failed" -eq 0 ]
