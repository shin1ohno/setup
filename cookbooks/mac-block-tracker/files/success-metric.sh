#!/bin/sh
# Records when mac-block-tracker.sh last succeeded, for the alert on a tracker
# that has stopped (cookbooks/lxc-monitoring, alerts/mac-block-tracker.yml). The
# tracker's own failure mails need a working key and a script that starts.
#
# ExecStartPost=+ of mac-block-tracker.service: it runs as root, because the
# textfile directory is root's, and only after ExecStart exited 0.
set -eu
dir=${TEXTFILE_DIR:-/var/lib/node_exporter/textfile}
tmp=$(mktemp "$dir/.mac-block-tracker.prom.XXXXXX")
trap 'rm -f "$tmp"' EXIT
cat >"$tmp" <<EOF
# HELP mac_block_tracker_last_success_timestamp_seconds When a run of mac-block-tracker last ended without a failure
# TYPE mac_block_tracker_last_success_timestamp_seconds gauge
mac_block_tracker_last_success_timestamp_seconds $(date +%s)
EOF
chmod 0644 "$tmp"
mv -f "$tmp" "$dir/mac-block-tracker.prom"
