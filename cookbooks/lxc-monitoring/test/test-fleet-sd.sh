#!/bin/bash
# T11 and T15 of the phase 2 plan (Linear SH1-487), with positive controls.
#
# T11: promtool check config on files/prometheus.yml with a rendered
#      sd/node.json in place (bin/fleet-plan on the synthetic fixtures), laid
#      out as docker-compose.yml mounts it, plus a jq shape check of the file.
#      promtool also parses the file_sd file.
# T15: promtool test rules test/alerts/fleet-sd.test.yml.
# Every mutant below must make its check fail; one that passes means the
# check cannot see what it claims to test. Images match docker-compose.yml.
#
#   bash cookbooks/lxc-monitoring/test/test-fleet-sd.sh   # needs docker, jq, ruby
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
repo=$(cd "$here/../../.." && pwd)
img=prom/prometheus:v2.55.1
pass=0 fail=0
ok() { pass=$((pass + 1)); echo "ok   $1"; }
ng() { fail=$((fail + 1)); echo "FAIL $1"; }
T=$(mktemp -d)
trap 'rm -rf "$T"' EXIT

# Copies the monitoring config into $1 the way docker-compose.yml mounts it.
stage() {
  mkdir -p "$1/sd" "$1/alertmanager-client" "$1/test"
  cp "$repo/cookbooks/lxc-monitoring/files/prometheus.yml" "$1/"
  cp -r "$repo/cookbooks/lxc-monitoring/files/alerts" "$1/alerts"
  cp -r "$repo/cookbooks/lxc-monitoring/test/alerts" "$1/test/alerts"
  echo placeholder > "$1/alertmanager-client/password"
  ruby "$repo/bin/fleet-plan" targets node-metrics --file-sd \
    --registry "$repo/test/fleet/fixtures/registry-synthetic.json" \
    --push-set "$repo/test/fleet/fixtures/hosts-synthetic.json" > "$1/sd/node.json" 2>/dev/null
  chmod -R a+rX "$1"
}
check_config() {
  docker run --rm --entrypoint promtool \
    -v "$1/prometheus.yml:/etc/prometheus/prometheus.yml:ro" -v "$1/alerts:/etc/prometheus/alerts:ro" \
    -v "$1/sd:/etc/prometheus/sd:ro" -v "$1/alertmanager-client:/etc/prometheus/alertmanager-client:ro" \
    "$img" check config /etc/prometheus/prometheus.yml >"$T/out" 2>&1
}
shape() {
  jq -e 'type == "array" and length > 0 and all(.[];
           (.targets | type == "array" and length == 1)
           and (.labels.job | type == "string" and startswith("node-"))
           and (.labels.host | type == "string"))' "$1/sd/node.json" >/dev/null
}
# The scrape jobs that keep the file_sd targets honest (parsed, not grepped):
# `node` reads sd/node.json and keeps its labels and series as they are (no
# relabel, no drop, so job/host/instance stay those of the old static jobs);
# fleet-sd-self keeps fleet_sd_* only; no shadow job is left.
jobs_shape() {
  ruby -ryaml -e '
    jobs = YAML.load_file(ARGV[0])["scrape_configs"].to_h { |j| [j["job_name"], j] }
    node, self_job = jobs["node"], jobs["fleet-sd-self"]
    ok = node && node["file_sd_configs"] == [{ "files" => ["/etc/prometheus/sd/node.json"], "refresh_interval" => "1m" }] &&
         node["honor_labels"] == true && !node.key?("relabel_configs") && !node.key?("metric_relabel_configs") &&
         !jobs.key?("node-sd") && self_job &&
         self_job["static_configs"] == [{ "targets" => ["host.docker.internal:9100"] }] &&
         self_job["metric_relabel_configs"] == [{ "source_labels" => ["__name__"], "regex" => "fleet_sd_.*", "action" => "keep" }]
    exit(ok ? 0 : 1)' "$1/prometheus.yml"
}
test_rules() {
  # rule_files in the test are relative: ../../files/alerts/fleet-sd.yml
  mkdir -p "$1/files" && rm -rf "$1/files/alerts" && cp -r "$1/alerts" "$1/files/alerts" && chmod -R a+rX "$1"
  docker run --rm --entrypoint promtool -v "$1:/c:ro" -w /c/test/alerts "$img" \
    test rules fleet-sd.test.yml >"$T/out" 2>&1
}
# Replaces the Nth (1-based) occurrence of $3 by $4 in file $1.
nth() {
  python3 -I - "$@" <<'PY'
import sys
path, n, old, new = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4]
text = open(path).read()
parts = text.split(old)
if len(parts) <= n:
    sys.exit(f"occurrence {n} of {old!r} not found in {path}")
open(path, "w").write(old.join(parts[:n]) + new + old.join(parts[n:]))
PY
}
mutant() { # <name> <check> <file under the stage> <n> <old> <new>
  local name=$1 check=$2 file=$3 n=$4 old=$5 new=$6 d
  d=$(mktemp -d -p "$T") && stage "$d"
  if ! nth "$d/$file" "$n" "$old" "$new"; then ng "mutant '$name' could not be applied"; return; fi
  : >"$T/out"
  if "$check" "$d"; then
    ng "mutant '$name' passes $check"
  elif [ "$check" != shape ] && [ "$check" != jobs_shape ] && ! grep -q 'FAILED' "$T/out"; then
    # promtool must reject the content, not fail to start
    ng "mutant '$name' failed $check for another reason"; cat "$T/out"
  else
    ok "mutant '$name' fails $check"
  fi
}

real=$T/real && stage "$real"
check_config "$real" && ok "T11 promtool check config with sd/node.json in place" || { ng "T11 promtool check config"; cat "$T/out"; }
shape "$real" && ok "T11 sd/node.json shape (targets, labels.job node-*, labels.host)" || ng "T11 sd/node.json shape"
grep -qx '  - job_name: node' "$real/prometheus.yml" && grep -q '/etc/prometheus/sd/node.json' "$real/prometheus.yml" \
  && ok "T11 the node job reads /etc/prometheus/sd/node.json" || ng "T11 the node job reads /etc/prometheus/sd/node.json"
# AC2-3: node-nrt-router is the only static node-* job left.
[ "$(grep -c '^  - job_name: node-' "$real/prometheus.yml")" = 1 ] && grep -qx '  - job_name: node-nrt-router' "$real/prometheus.yml" \
  && ok "T11 node-nrt-router is the only static node-* job" || ng "T11 node-nrt-router is the only static node-* job"
grep -q '\./sd:/etc/prometheus/sd:ro' "$repo/cookbooks/lxc-monitoring/files/docker-compose.yml" \
  && ok "T11 docker-compose mounts ./sd read-only" || ng "T11 docker-compose mounts ./sd read-only"
jobs_shape "$real" && ok "T11 node keeps the file's labels and series; fleet-sd-self keeps fleet_sd_* only" \
  || ng "T11 node keeps the file's labels and series; fleet-sd-self keeps fleet_sd_* only"
test_rules "$real" && ok "T15 promtool test rules fleet-sd.test.yml" || { ng "T15 promtool test rules"; cat "$T/out"; }

mutant "file_sd_configs renamed to file_sd_config" check_config prometheus.yml 1 "file_sd_configs:" "file_sd_config:"
mutant "drop labels.job from the rendered file" shape sd/node.json 1 '"labels":{"job":"node-host-a",' '"labels":{'
mutant "FleetSdRenderFailed (status) severity warning" test_rules alerts/fleet-sd.yml 1 "          severity: critical" "          severity: warning"
mutant "FleetSdRenderFailed (absent) severity warning" test_rules alerts/fleet-sd.yml 2 "          severity: critical" "          severity: warning"
mutant "FleetSdRenderFailed (stale) severity warning" test_rules alerts/fleet-sd.yml 3 "          severity: critical" "          severity: warning"
mutant "FleetSdPushSetUnscraped severity warning" test_rules alerts/fleet-sd.yml 4 "          severity: critical" "          severity: warning"
mutant "FleetSdRenderFailed (status) without notify email" test_rules alerts/fleet-sd.yml 1 "          notify: email" "          notify: none"
mutant "FleetSdPushSetUnscraped without notify email" test_rules alerts/fleet-sd.yml 4 "          notify: email" "          notify: none"
mutant "status expr on a job that never exists" test_rules alerts/fleet-sd.yml 1 'job="fleet-sd-self"' 'job="no-such-job"'
mutant "absent expr on a job that never exists" test_rules alerts/fleet-sd.yml 2 'job="fleet-sd-self"' 'job="no-such-job"'
mutant "stale expr on a job that never exists" test_rules alerts/fleet-sd.yml 3 'job="fleet-sd-self"' 'job="no-such-job"'
mutant "unscraped expr on a job that never exists" test_rules alerts/fleet-sd.yml 4 'job="fleet-sd-self"' 'job="no-such-job"'
mutant "node drops every scraped series" jobs_shape prometheus.yml 1 $'        refresh_interval: 1m\n' \
  $'        refresh_interval: 1m\n    metric_relabel_configs:\n      - source_labels: [__name__]\n        regex: .+\n        action: drop\n'
mutant "node prefixes its job label" jobs_shape prometheus.yml 1 $'        refresh_interval: 1m\n' \
  $'        refresh_interval: 1m\n    relabel_configs:\n      - source_labels: [job]\n        target_label: job\n        replacement: sd-$1\n'
mutant "fleet-sd-self keeps every series" jobs_shape prometheus.yml 1 "regex: fleet_sd_.*" "regex: .+"

echo "passed=$pass failed=$fail"
[ "$fail" = 0 ]
