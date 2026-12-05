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
#   test/fleet/equivalence.sh compare <a.json> <b.json>
#       (a) the resource multiset `type[name] action`, (b) their order, minus
#       the resources test/fleet/order-exceptions.json lists, (c) the node
#       attributes, (d) a SHA-256 per file, template, remote_file and execute
#       content. A Unix time in seconds inside a name or a content is
#       masked. Prints every difference; exit 1 when there is one.
#   test/fleet/equivalence.sh gates <a.json> (with-aws | no-aws)
#       with-aws: some gate answered ok and none recorded tool_missing,
#       auth_unavailable or user_skip (a stub that stopped answering would
#       hide the gated resources in both trees and compare equal).
#       no-aws: every gate event is tool_missing or satisfied.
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
# codex-cli's remote-control recipe refuses without it), and
# systemd-detect-virt answers lxc (lxc-mask-unsupported-units acts only in a
# container it detects). It has no network. Docker is required.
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
  local tree="$1" entry="$2" out="$3" label="$4" noaws="${5:-}" key path
  key="$(key_for "$tree" "$entry")"
  mkdir -p "$out/stub" "$out/ct"
  cp "$here/fake-aws" "$out/stub/aws"; chmod 755 "$out/stub/aws"
  printf '#!/bin/sh\necho lxc\n' > "$out/ct/systemd-detect-virt"; chmod 755 "$out/ct/systemd-detect-virt"
  path='/stub:/ct:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
  [[ "$noaws" == "--no-aws" ]] && path='/ct:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin'
  mkdir -p "$out/values"
  [[ -n "${FLEET_EQUIV_VALUES:-}" ]] && cp "$FLEET_EQUIV_VALUES"/* "$out/values/" 2>/dev/null
  docker run --rm --hostname "$key" --network none \
    -e USER=root -e LOGNAME=root -e HOME=/root -e AWS_PROFILE=pve-bootstrap-ssm -e FLEET_EQUIV_ENTRY="$entry" -e "FLEET_EQUIV_OUT=/out/$label.json" \
    -e "FLEET_FAKE_AWS_LOG=/out/$label.aws.log" -e FLEET_FAKE_AWS_VALUES=/values -e "PATH=$path" \
    -v "$tree:/src:ro" -v "$out:/out" -v "$out/stub:/stub:ro" -v "$out/ct:/ct:ro" -v "$out/values:/values:ro" -w /src "$IMAGE" \
    sh -c 'mkdir -p /run/systemd/system && ./bin/mitamae local --dry-run --log-level debug test/fleet/dump-node.rb </dev/null' >"$out/$label.log" 2>&1
  echo $? > "$out/$label.exit"
  # The container writes as root; hand the files back to the caller.
  docker run --rm -v "$out:/out" "$IMAGE" chown -R "$(id -u):$(id -g)" /out >/dev/null 2>&1 || true
  echo "run $label: $entry as $key, exit $(cat "$out/$label.exit"), $(jq '.resources | length' "$out/$label.json" 2>/dev/null || echo '?') resources"
  [[ "$(cat "$out/$label.exit")" == "0" && -s "$out/$label.json" ]]
}

compare() { # a.json b.json
  ruby -EUTF-8:UTF-8 -rjson -rdigest - "$1" "$2" "$here/order-exceptions.json" <<'RUBY'
a, b = ARGV[0, 2].map { |f| JSON.parse(File.read(f)) }
skip = JSON.parse(File.read(ARGV[2]))["order_exceptions"].map { |e| "#{e["resource"]} #{e["action"]}" }
# Volatile: a Unix time in seconds that a recipe builds into a name or a
# command (rbenv's backup path) differs on every run.
vol = ->(t) { t.to_s.gsub(/\b1[0-9]{9}\b/, "<epoch>") }
ids = ->(d) { d["resources"].map { |r| vol.("#{r["type"]}[#{r["name"]}] #{r["action"].join(",")}") } }
diffs = []
ia, ib = ids.(a), ids.(b)
ca, cb = ia.tally, ib.tally
(ca.keys | cb.keys).sort.each do |k|
  diffs << "(a) resource #{k}: #{ca[k] || 0} vs #{cb[k] || 0}" unless ca[k] == cb[k]
end
oa, ob = ia - skip, ib - skip
if diffs.empty? && oa != ob
  i = (0...[oa.size, ob.size].min).find { |n| oa[n] != ob[n] } || [oa.size, ob.size].min
  diffs << "(b) order differs at position #{i}: #{oa[i].inspect} vs #{ob[i].inspect}"
end
flat = ->(h, pre = "") { h.is_a?(Hash) ? h.flat_map { |k, v| flat.(v, "#{pre}#{k}.") } : [[pre.chomp("."), JSON.generate(h)]] }
na, nb = flat.(a["node"]).to_h, flat.(b["node"]).to_h
(na.keys | nb.keys).sort.each { |k| diffs << "(c) node #{k}: #{na[k] || "-"} vs #{nb[k] || "-"}" unless na[k] == nb[k] }
dig = ->(d) { d["resources"].select { |r| r.key?("content") }.map { |r| [vol.("#{r["type"]}[#{r["name"]}]"), Digest::SHA256.hexdigest(vol.(r["content"]))] }.tally }
da, db = dig.(a), dig.(b)
(da.keys | db.keys).each { |k| diffs << "(d) content #{k[0]}: #{k[1][0, 12]} #{da[k] || 0} vs #{db[k] || 0}" unless da[k] == db[k] }
puts "compare: #{ia.size} vs #{ib.size} resources, #{na.size} node paths, #{da.size} contents"
diffs.each { |d| puts "DIFF #{d}" }
puts(diffs.empty? ? "EQUAL" : "DIFFERENT: #{diffs.size}")
exit(diffs.empty? ? 0 : 1)
RUBY
}

gates() { # a.json with-aws|no-aws
  jq -e --arg m "$2" '
    (.gates | map(.reason)) as $r
    | if $m == "with-aws" then ($r | index("ok")) != null and ($r - ["ok", "satisfied"] | length) == 0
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

count() { grep -E '^DEBUG : +[a-z_]+\[.*\]$' "$1" | sed -E 's/^DEBUG : +//' | sort -u | wc -l; }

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
  echo "== base vs head ($e)"; compare "$out/base.json" "$out/head.json" || fail=1
  echo "== head vs head ($e)"; compare "$out/head.json" "$out/head-again.json" || fail=1
  echo "distinct resources executed: base $(count "$out/base.log"), head $(count "$out/head.log")"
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

cmd="${1:-}"; shift || true
case "$cmd" in
  run|compare|gates|entry|control) "$cmd" "$@" ;;
  fetch-registry) fetch_registry "$@" ;;
  count) count "$@" ;;
  *) sed -n '2,40p' "$0"; exit 2 ;;
esac
