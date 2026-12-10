#!/usr/bin/env bash
# Role split phase 4, job role-equivalence (plan section 5.1 C6, tests T4-7
# and T4-13): dry-runs an entry recipe of two setup trees in a debian:13
# container whose hostname is the machine key (host-profile reads
# `hostname -s`) and compares what each would converge.
#
#   test/fleet/equivalence.sh run <tree> <entry> <outdir> <label> [--no-aws]
#       mitamae local --dry-run --log-level debug test/fleet/dump-node.rb with
#       FLEET_EQUIV_ENTRY=<entry>, stdin from /dev/null, AWS_PROFILE=
#       pve-bootstrap-ssm and test/fleet/fake-aws first on PATH as `aws`
#       (--no-aws: no aws anywhere on PATH, the first converge of a rebuilt
#       CT). Writes <label>.json (dump-node.rb), <label>.log, <label>.exit.
#   test/fleet/equivalence.sh fetch-registry <dir>
#       real values, for the stub, of the String parameters under
#       /host-registry/ that cookbooks, roles or entries name (read with the
#       caller's AWS credentials; CI uses the OIDC reader role, which may read
#       /host-registry/* only). Without them the stub answers a placeholder,
#       which the JSON-parsing readers (ssh-keys) refuse.
#   test/fleet/equivalence.sh compare <a.json> <b.json> [<entry>]
#       (a) the resource multiset `type[name] action`, (b) their order; a
#       resource test/fleet/order-exceptions.json lists may move only across
#       the resources its may_cross names, (c) the node attributes, (d) a
#       SHA-256 per file, template, remote_file and execute content, (e) per
#       resource its guards (only_if, not_if), notifications, subscriptions
#       and mode, owner, group, user and cwd. A Unix time in seconds inside
#       a name or a content is masked. Prints every difference; exit 1 when
#       there is one. With <entry> (base against head), the differences
#       test/fleet/expected-content-changes.json declares for that entry
#       (owner decisions 2026-12-10, S5 role-equivalence) are accepted, each
#       as exactly its declared values: (a) copy counts, (d) digests, (e)
#       guard values. A declaration that matches no difference, or a
#       malformed file, is itself a difference (test/fleet/expected_changes.rb).
#   test/fleet/equivalence.sh declarations <entry>...
#       the declarations file is well formed and every declaration naming one
#       entry names one of the entries this run compared.
#   test/fleet/equivalence.sh gates <a.json> (with-aws | no-aws)
#       with-aws: every gate answered ok (a stub that stopped answering, or a
#       gate skipped as already satisfied, would hide the gated resources in
#       both trees and compare equal).
#       no-aws: every gate event is tool_missing or satisfied.
#   test/fleet/equivalence.sh branch <a.json> <a.log>
#       the run took the unprivileged-CT path: uid_map is not the identity
#       map and lxc-mask-unsupported-units did not log its privileged branch.
#   test/fleet/equivalence.sh privileged <base-tree> <head-tree> <entry> <outdir>
#       base against head as a privileged CT (CT 100, roon), beside `entry`:
#       the runs stay out of the user namespace described below, so the recipes
#       read the container's identity map and lxc-mask-unsupported-units keeps
#       journald masked. Both runs must have taken that branch. <outdir> must
#       not be the one of `entry`.
#   test/fleet/equivalence.sh privileged-control <head-tree> <entry> <outdir>
#       negative control after `privileged`: a copy of the head tree whose
#       lxc-mask-unsupported-units never sees a privileged CT must differ in
#       the journald resources. Exit 1 if it compares equal.
#   test/fleet/equivalence.sh list <label>.log
#       the distinct `type[name]` the run executed, sorted (the input of
#       count), for the comparison with a live dry run.
#   test/fleet/equivalence.sh count <label>.log
#       distinct `type[name]` the run executed (the debug header mitamae logs
#       per resource), for the comparison with a live dry run.
#   test/fleet/equivalence.sh entry <base-tree> <head-tree> <entry> <outdir>
#       the job's per-entry sequence: base and head with the stub, head a
#       second time, head without aws; compare base/head and head/head,
#       check the gates. Exit 1 on any failure.
#   test/fleet/equivalence.sh control <head-tree> <entry> <outdir>
#       negative controls on copies of the head tree: one parameter changed
#       (the entry's first lxc_entry tag), and one content byte changed (the
#       first line of the entry's first heredoc, or else one byte appended
#       to the source of its first remote_file). Each must make compare
#       report a difference. Exit 1 if a control compares equal.
#
# The key (container hostname) is the hosts.json label whose role is the
# entry, else the entry's file name without lxc-. The container stands in
# for a fleet CT the way a login over the runner's ssh would see it: USER,
# LOGNAME and HOME are root's, /run/systemd/system exists (a systemd CT;
# codex-cli's remote-control recipe refuses without it),
# systemd-detect-virt answers lxc (lxc-mask-unsupported-units acts only in a
# container it detects), the workstation user shin1ohno (uid 1000, as on
# pro-dev) exists, so the recipes that resolve it from a root apply
# (memory-mirror, session-search, codex-cli::remote_control) compile, and
# mitamae runs in a user namespace mapping 0-65535 like an unprivileged CT
# (on a plain docker host the container sees the identity map, which
# lxc-mask-unsupported-units reads as the privileged CT 100). test/fleet/
# fake-ssh answers managed-projects' GitHub probe as an authenticated key.
# Except with --no-aws, the script a converged Elasticsearch node has in
# /usr/local/bin exists (empty): lxc-elasticsearch skips its s3-snapshot gate
# without it, and the gated resource would be missing from both trees. Only
# pve/pve-host.rb gets an empty /etc/pve: cookbooks/pve-host takes that directory
# as the sign of a Proxmox VE node and declares nothing without it. The
# container has no network. Docker is required (seccomp and AppArmor
# unconfined for the user namespace).
set -uo pipefail
IMAGE="${FLEET_EQUIV_IMAGE:-debian:13@sha256:3cda3ca472ce45507a5109c6a3907093e24d9ae67d55954c9a07a45665dafba2}"
here="$(cd "$(dirname "$0")" && pwd)"

key_for() { # tree entry
  local k
  k="$(jq -r --arg e "$2" '.[] | select(.role == $e) | .label' "$1/cookbooks/auto-mitamae-orchestrator/files/hosts.json" 2>/dev/null | head -1)"
  [[ -n "$k" ]] || k="$(basename "$2" .rb)" && k="${k#lxc-}"
  echo "$k"
}

run() { # tree entry outdir label [--no-aws]
  local tree="$1" entry="$2" out="$3" label="$4" noaws="${5:-}" key path deployed=/usr/local/bin/elasticsearch-snapshot-bootstrap
  local -a pve=()
  [[ "$entry" == pve/pve-host.rb ]] && pve=(--tmpfs /etc/pve)
  key="$(key_for "$tree" "$entry")"
  mkdir -p "$out/stub" "$out/ct"
  cp "$here/fake-aws" "$out/stub/aws"; chmod 755 "$out/stub/aws"
  cp "$here/fake-ssh" "$out/stub/ssh"; chmod 755 "$out/stub/ssh"
  printf '#!/bin/sh\necho lxc\n' > "$out/ct/systemd-detect-virt"; chmod 755 "$out/ct/systemd-detect-virt"
  path='/stub:/ct:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
  [[ "$noaws" == "--no-aws" ]] && path='/ct:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin' deployed=''
  mkdir -p "$out/values"
  [[ -n "${FLEET_EQUIV_VALUES:-}" ]] && cp "$FLEET_EQUIV_VALUES"/* "$out/values/" 2>/dev/null
  # CAP_SYS_ADMIN, seccomp and AppArmor unconfined: an Ubuntu 24.04 runner
  # restricts user namespaces for processes without CAP_SYS_ADMIN
  # (kernel.apparmor_restrict_unprivileged_userns), which leaves the inner
  # process unable to write its uid_map.
  docker run --rm --hostname "$key" --network none --cap-add SYS_ADMIN --security-opt seccomp=unconfined --security-opt apparmor=unconfined \
    -e USER=root -e LOGNAME=root -e HOME=/root -e AWS_PROFILE=pve-bootstrap-ssm -e FLEET_EQUIV_ENTRY="$entry" -e "FLEET_EQUIV_OUT=/out/$label.json" \
    -e "FLEET_FAKE_AWS_LOG=/out/$label.aws.log" -e FLEET_FAKE_AWS_VALUES=/values -e "PATH=$path" -e "DEPLOYED=$deployed" \
    -v "$tree:/src:ro" -v "$out:/out" -v "$out/stub:/stub:ro" -v "$out/ct:/ct:ro" -v "$out/values:/values:ro" "${pve[@]}" -w /src "$IMAGE" \
    sh -c 'useradd -m -u 1000 -s /bin/bash shin1ohno && mkdir -p /run/systemd/system && { [ -z "$DEPLOYED" ] || touch "$DEPLOYED"; } &&
      exec unshare --user --map-users=0:0:65536 --map-groups=0:0:65536 ./bin/mitamae local --dry-run --log-level debug test/fleet/dump-node.rb </dev/null' >"$out/$label.log" 2>&1
  echo $? > "$out/$label.exit"
  # The container writes as root; hand the files back to the caller.
  docker run --rm -v "$out:/out" "$IMAGE" chown -R "$(id -u):$(id -g)" /out >/dev/null 2>&1 || true
  echo "run $label: $entry as $key, exit $(cat "$out/$label.exit"), $(jq '.resources | length' "$out/$label.json" 2>/dev/null || echo '?') resources"
  [[ "$(cat "$out/$label.exit")" == "0" ]] || grep -vE '^ *DEBUG' "$out/$label.log" | tail -8 | sed 's/^/  | /'
  [[ "$(cat "$out/$label.exit")" == "0" && -s "$out/$label.json" ]]
}

compare() { # a.json b.json [entry]
  # With an entry (the base against the head of that entry), the differences
  # test/fleet/expected-content-changes.json declares for it are accepted;
  # without one (head against head, a negative control) none is.
  ruby -EUTF-8:UTF-8 -rjson -rdigest - "$1" "$2" "$here/order-exceptions.json" "${3:-}" "${FLEET_EQUIV_EXPECTED:-$here/expected-content-changes.json}" "$here/expected_changes.rb" <<'RUBY'
a, b = ARGV[0, 2].map { |f| JSON.parse(File.read(f)) }
exc = JSON.parse(File.read(ARGV[2]))["order_exceptions"]
skip = exc.map { |e| "#{e["resource"]} #{e["action"]}" }
# Volatile: a Unix time in seconds that a recipe builds into a name or a
# command (rbenv's backup path) differs on every run.
vol = ->(t) { t.to_s.gsub(/\b1[0-9]{9}\b/, "<epoch>") }
ids = ->(d) { d["resources"].map { |r| vol.("#{r["type"]}[#{r["name"]}] #{r["action"].join(",")}") } }
ia, ib = ids.(a), ids.(b)
ca, cb = ia.tally, ib.tally
dig = ->(d) { d["resources"].select { |r| r.key?("content") }.map { |r| [vol.("#{r["type"]}[#{r["name"]}]"), Digest::SHA256.hexdigest(vol.(r["content"]))] }.tally }
da, db = dig.(a), dig.(b)
meta = ->(d) { d["resources"].map { |r| [vol.("#{r["type"]}[#{r["name"]}]"), vol.(JSON.generate(r["meta"] || {}))] }.tally }
ma, mb = meta.(a), meta.(b)
# Differences a pull request declares (expected_changes.rb): exactly the
# declared (a) copy counts, (d) digests and (e) guard values are accepted; a
# declaration that matches nothing, or a malformed file, is a difference.
accepted, notes, stale = { "resource" => {}, "content" => {}, "meta" => {} }, [], []
malformed = nil
entry = ARGV[3].to_s
unless entry.empty?
  require ARGV[5]
  begin
    accepted, notes, stale = ExpectedChanges.apply(ExpectedChanges.load(ARGV[4]), entry, { "resource" => [ca, cb], "content" => [da, db], "meta" => [ma, mb] })
  rescue ExpectedChanges::Malformed => e
    malformed = e.message
  end
end
diffs = []
(ca.keys | cb.keys).sort.each do |k|
  diffs << "(a) resource #{k}: #{ca[k] || 0} vs #{cb[k] || 0}" unless ca[k] == cb[k] || accepted["resource"][k]
end
# The order of every resource but the declared ones (their position is not compared).
declared = accepted["resource"].keys
oa, ob = ia - skip - declared, ib - skip - declared
if diffs.empty? && oa != ob
  i = (0...[oa.size, ob.size].min).find { |n| oa[n] != ob[n] } || [oa.size, ob.size].min
  diffs << "(b) order differs at position #{i}: #{oa[i].inspect} vs #{ob[i].inspect}"
end
# A listed resource may move only across the resources its may_cross names:
# the resources before it differ, in either direction, by those alone.
if diffs.empty?
  exc.each do |e|
    id = "#{e["resource"]} #{e["action"]}"
    pa, pb = [[a, ia], [b, ib]].map { |d, ids_| n = ids_.index(id); n ? d["resources"][0, n].each_with_index.map { |r, j| [ids_[j], r["type"], r["recipe"]] }.reject { |x| declared.include?(x[0]) } : nil }
    next if pa.nil? || pb.nil?
    moved = (pa - pb) + (pb - pa)
    cross = e["may_cross"] || {}
    bad = moved.reject { |_, t, rec| t == cross["type"] && rec == cross["recipe"] }
    diffs << "(b) #{id} moved across #{bad.map(&:first).first(3).join(", ")} (only #{cross["type"]} resources of #{cross["recipe"]} are allowed)" unless bad.empty?
  end
end
flat = ->(h, pre = "") { h.is_a?(Hash) ? h.flat_map { |k, v| flat.(v, "#{pre}#{k}.") } : [[pre.chomp("."), JSON.generate(h)]] }
na, nb = flat.(a["node"]).to_h, flat.(b["node"]).to_h
(na.keys | nb.keys).sort.each { |k| diffs << "(c) node #{k}: #{na[k] || "-"} vs #{nb[k] || "-"}" unless na[k] == nb[k] }
diffs << "(declared) expected-content-changes.json is malformed: #{malformed}" if malformed
stale.each { |m| diffs << "(declared) #{m}" }
(da.keys | db.keys).each { |k| diffs << "(d) content #{k[0]}: #{k[1][0, 12]} #{da[k] || 0} vs #{db[k] || 0}" unless da[k] == db[k] || accepted["content"][k] }
(ma.keys | mb.keys).each { |k| diffs << "(e) guards/notifications/permissions #{k[0]}: #{k[1][0, 160]} #{ma[k] || 0} vs #{mb[k] || 0}" unless ma[k] == mb[k] || accepted["meta"][k] }
puts "compare: #{ia.size} vs #{ib.size} resources, #{na.size} node paths, #{da.size} contents, #{ma.size} guard/permission sets"
notes.each { |n| puts "NOTE #{n}" }
diffs.each { |d| puts "DIFF #{d}" }
puts(diffs.empty? ? "EQUAL" : "DIFFERENT: #{diffs.size}")
exit(diffs.empty? ? 0 : 1)
RUBY
}

gates() { # a.json with-aws|no-aws
  jq -e --arg m "$2" '
    (.gates | map(.reason)) as $r
    | if $m == "with-aws" then ($r | index("ok")) != null and ($r - ["ok"] | length) == 0
      else ($r - ["tool_missing", "satisfied"] | length) == 0 end' "$1" >/dev/null
  local rc=$?
  echo "gates $2: $(jq -c '[.gates[].reason] | group_by(.) | map({(.[0]): length}) | add // {}' "$1") -> $([[ $rc -eq 0 ]] && echo OK || echo FAIL)"
  return $rc
}

fetch_registry() { # dir
  local dir="$1" n f
  mkdir -p "$dir"
  for n in $(git -C "$here/../.." grep -hoE '/host-registry/[a-z0-9_-]+(/[a-z0-9_-]+)*' -- cookbooks pve roles | sort -u); do
    f="$dir/$(printf '%s' "$n" | sed 's|/|__|g')"
    if timeout 30 aws ssm get-parameter --name "$n" --query Parameter.Value --output text >"$f.tmp" 2>/dev/null; then
      mv "$f.tmp" "$f"; echo "fetched $n ($(wc -c < "$f") bytes)"
    else
      rm -f "$f.tmp"; echo "skipped $n (not a readable parameter)"
    fi
  done
}

list() { grep -E '^DEBUG : +[a-z_]+\[.*\]$' "$1" | sed -E 's/^DEBUG : +//' | sort -u; }
count() { list "$1" | wc -l; }

branch() { # a.json a.log
  local m; m="$(jq -r '.uid_map // ""' "$1")"
  if [[ -n "$m" && "$m" != "0 0 4294967295" ]] && ! grep -q 'lxc-mask-unsupported-units: privileged CT' "$2"; then
    echo "branch: unprivileged CT (uid_map $m) -> OK"
  else
    echo "branch: uid_map '$m' or the privileged-CT log line -> FAIL (the run took CT 100's privileged branch)"; return 1
  fi
}

entry() { # base head entry outdir
  local base="$1" head="$2" e="$3" out="$4" fail=0
  run "$base" "$e" "$out" base || fail=1
  run "$head" "$e" "$out" head || fail=1
  run "$head" "$e" "$out" head-again || fail=1
  run "$head" "$e" "$out" head-no-aws --no-aws || fail=1
  [[ $fail -eq 0 ]] || { echo "FAIL: a dry run did not complete ($e)"; return 1; }
  gates "$out/base.json" with-aws || fail=1
  gates "$out/head.json" with-aws || fail=1
  gates "$out/head-no-aws.json" no-aws || fail=1
  branch "$out/base.json" "$out/base.log" || fail=1
  branch "$out/head.json" "$out/head.log" || fail=1
  echo "== base vs head ($e)"; compare "$out/base.json" "$out/head.json" "$e" || fail=1
  echo "== head vs head ($e)"; compare "$out/head.json" "$out/head-again.json" || fail=1
  echo "distinct resources executed: base $(count "$out/base.log"), head $(count "$out/head.log")"
  echo "::group::distinct resources executed by head ($e)"; list "$out/head.log"; echo "::endgroup::"
  return $fail
}

control() { # head entry outdir
  local head="$1" e="$2" out="$3" fail=0 copy
  [[ -s "$out/head.json" ]] || run "$head" "$e" "$out" head || return 1
  copy="$out/control-tree"
  rm -rf "$copy"; mkdir -p "$copy"
  tar -C "$head" --exclude=./.git -cf - . | tar -x -C "$copy"
  ruby -EUTF-8:UTF-8 - "$copy/$e" <<'RUBY' || { echo "FAIL: control 1 cannot edit $e"; return 1; }
p = ARGV[0]; s = File.read(p)
abort "no lxc_entry tags literal" unless s.sub!(/tags: \[\s*"/) { |m| m + "control-" }
File.write(p, s)
RUBY
  run "$copy" "$e" "$out" control-param || fail=1
  echo "== control 1: one parameter changed ($e)"
  if compare "$out/head.json" "$out/control-param.json"; then echo "FAIL: control 1 compared equal"; fail=1; fi
  cp "$head/$e" "$copy/$e"
  ruby -EUTF-8:UTF-8 -rjson - "$copy" "$e" "$out/head.json" <<'RUBY' || { echo "FAIL: control 2 cannot edit"; return 1; }
root, entry, dump = ARGV
p = File.join(root, entry); s = File.read(p).lines
i = s.index { |l| l =~ /<<[~-]?['"]?[A-Z_]+['"]?\s*$/ && l !~ /\A\s*#/ }
if i
  s[i + 1] = s[i + 1].sub(/(\S)/) { "#{$1}#" }
  File.write(p, s.join)
  puts "control 2: edited #{entry}:#{i + 2} (first heredoc line)"
else
  src = JSON.parse(File.read(dump))["resources"].find { |r| r["type"] == "remote_file" && r["source_path"].to_s.start_with?("/src/") }
  abort "no heredoc and no remote_file source" unless src
  path = File.join(root, src["source_path"].sub(%r{\A/src/}, ""))
  abort "source #{path} missing" unless File.file?(path)
  File.write(path, File.read(path) + "\n")
  puts "control 2: appended one byte to #{path.sub(root + "/", "")}"
end
RUBY
  run "$copy" "$e" "$out" control-content || fail=1
  echo "== control 2: one content byte changed ($e)"
  if compare "$out/head.json" "$out/control-content.json"; then echo "FAIL: control 2 compared equal"; fail=1; fi
  return $fail
}

# `run` with a stub unshare, first on the container's PATH, that drops the
# namespace options and executes the command.
run_privileged() { # tree entry outdir label
  mkdir -p "$3/ct"
  printf '#!/bin/sh\nwhile [ "${1#--}" != "$1" ]; do shift; done\nexec "$@"\n' > "$3/ct/unshare"; chmod 755 "$3/ct/unshare"
  run "$1" "$2" "$3" "$4" || return 1
  local m; m="$(jq -r '.uid_map // ""' "$3/$4.json")"
  [[ "$m" == "0 0 4294967295" ]] || { echo "privileged: uid_map '$m' is not the identity map -> FAIL"; return 1; }
}

privileged() { # base head entry outdir
  local e="$3" out="$4" fail=0 l
  run_privileged "$1" "$e" "$out" base || fail=1
  run_privileged "$2" "$e" "$out" head || fail=1
  [[ $fail -eq 0 ]] || { echo "FAIL: a privileged dry run did not complete ($e)"; return 1; }
  for l in base head; do
    gates "$out/$l.json" with-aws || fail=1
    if grep -q 'lxc-mask-unsupported-units: privileged CT' "$out/$l.log"; then echo "branch $l: privileged CT -> OK"
    else echo "branch $l: no privileged-CT log line -> FAIL"; fail=1; fi
  done
  echo "== base vs head, privileged CT ($e)"; compare "$out/base.json" "$out/head.json" "$e" || fail=1
  return $fail
}

privileged_control() { # head entry outdir
  local e="$2" out="$3" copy diff
  copy="$(mktemp -d "$out/control-tree.XXXXXX")"
  tar -C "$1" --exclude=./.git -cf - . | tar -x -C "$copy"
  ruby -EUTF-8:UTF-8 - "$copy/cookbooks/lxc-mask-unsupported-units/default.rb" <<'RUBY' || { echo "FAIL: the privileged control cannot edit"; return 1; }
p = ARGV[0]; s = File.read(p)
abort "no privileged_ct assignment" unless s.sub!(/^privileged_ct = .*$/, "privileged_ct = false")
File.write(p, s)
RUBY
  run_privileged "$copy" "$e" "$out" control-branch || return 1
  echo "== control: privileged_ct = false ($e)"
  if diff="$(compare "$out/head.json" "$out/control-branch.json")"; then
    echo "$diff"; echo "FAIL: the privileged control compared equal"; return 1
  fi
  echo "$diff"
  grep -qF 'DIFF (a) resource execute[mask systemd-journald.service ' <<<"$diff" || { echo "FAIL: the privileged control did not differ in the journald mask"; return 1; }
  echo "control: the privileged branch removed is a resource difference -> OK"
}

cmd="${1:-}"; shift || true
case "$cmd" in
  run|compare|gates|branch|list|entry|control|privileged) "$cmd" "$@" ;;
  declarations) ruby -EUTF-8:UTF-8 "$here/expected_changes.rb" check "${FLEET_EQUIV_EXPECTED:-$here/expected-content-changes.json}" "$@" ;;
  privileged-control) privileged_control "$@" ;;
  fetch-registry) fetch_registry "$@" ;;
  count) count "$@" ;;
  *) sed -n '2,40p' "$0"; exit 2 ;;
esac
