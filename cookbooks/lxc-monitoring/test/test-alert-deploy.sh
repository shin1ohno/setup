#!/bin/bash
# Every alert rule file reaches Prometheus (cookbooks/apt-upgrades plan, T10).
# Prometheus loads only /etc/prometheus/alerts/*.yml (files/prometheus.yml
# rule_files), which default.rb fills with one remote_file per rule file. A
# rule file without its remote_file passes promtool and every unit test in CI
# and is never loaded on CT 111.
#
#   bash cookbooks/lxc-monitoring/test/test-alert-deploy.sh [<cookbook dir>]
set -uo pipefail
dir=${1:-$(cd "$(dirname "$0")/.." && pwd)}
recipe="$dir/default.rb"
fail=0 n=0
for f in "$dir"/files/alerts/*.yml; do
  b=$(basename "$f")
  n=$((n + 1))
  # remote_file "#{deploy_dir}/alerts/<b>" do ... source "files/alerts/<b>"
  if ruby -e '
      src = File.read(ARGV[0], encoding: "UTF-8"); b = ARGV[1]
      blocks = src.scan(/^remote_file "[^"]*\/alerts\/#{Regexp.escape(b)}" do\n(.*?)^end$/m)
      exit(blocks.any? { |(body)| body.include?(%(source "files/alerts/#{b}")) } ? 0 : 1)' "$recipe" "$b"; then
    echo "ok   $b deployed by a remote_file"
  else
    echo "FAIL $b has no remote_file in default.rb with source \"files/alerts/$b\""
    fail=1
  fi
done
[ "$n" -gt 0 ] || { echo "FAIL no alert files found under $dir/files/alerts"; fail=1; }
echo "alert files: $n, result: $([ $fail = 0 ] && echo PASS || echo FAIL)"
exit "$fail"
