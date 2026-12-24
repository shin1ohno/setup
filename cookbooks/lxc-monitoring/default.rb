# frozen_string_literal: true
#
# lxc-monitoring (CT 111): Prometheus + Grafana stack for fleet observability.
#
# Stack:
#   - prom/prometheus:v2.55.1     :9090 (loopback-only inside the LXC)
#   - grafana/grafana:11.6.14     :3000 (LAN, LAN-only via firewall)
#
# State volumes (host paths bind-mounted into the containers):
#   /data/monitoring/prometheus/   TSDB
#   /data/monitoring/grafana/      grafana state (sqlite db, plugins)
#
# Provisioning:
#   - Prometheus datasource auto-loaded from /etc/grafana/provisioning/datasources
#   - Dashboards auto-loaded from /etc/grafana/dashboards
#       (a) Node Exporter Full (community ID 1860) — vendored
#       (b) Auto-mitamae Fleet — Phase 2a minimal, extended in Phase 2b
#
# Phase 2c (out of scope): Tailscale public access via mcp.ohno.be/grafana/
# through mcp-proxy. Phase 2 binds Grafana to the LAN only.
#
# CT 111 also runs node_exporter (cookbooks/node-exporter) as a sibling
# cookbook and self-applies via auto-mitamae-target — both included from
# pve/lxc-monitoring.rb.

include_cookbook "docker-engine"
include_cookbook "awscli::linux"

# Reuse the AWS profile / region convention from cookbooks/ssh-keys so the
# require_external_auth check_command and the .env generator both target the
# same IAM principal. Per CLAUDE.md "Auth-check gate must match the cookbook's
# actual invocation profile" — a bare check (no --profile) passes against
# whatever the host's `default` profile happens to be and is therefore a
# false gate when the cookbook actually invokes a named profile.
ssh_keys_config = JSON.parse(File.read(File.join(File.dirname(__FILE__), "..", "ssh-keys", "files", "aws-config.json")))
aws_profile = ssh_keys_config["aws_profile"]
aws_region  = ssh_keys_config["aws_region"]

user = node[:setup][:user]
group = node[:setup][:group]
deploy_dir = "#{node[:setup][:home]}/deploy/monitoring"
state_dir  = "/data/monitoring"

# Defensive: ensure setup_root + per-cookbook subdir exist before any
# remote_file write. Per CLAUDE.md "Defensive directory resource" rule.
directory node[:setup][:root] do
  mode "755"
end

directory "#{node[:setup][:root]}/lxc-monitoring" do
  owner user
  group group
  mode "755"
end

# Deploy directory + Grafana provisioning subdirs.
directory deploy_dir do
  owner user
  group group
  mode "755"
end

%w[grafana grafana/provisioning grafana/provisioning/datasources grafana/provisioning/dashboards grafana/dashboards].each do |sub|
  directory "#{deploy_dir}/#{sub}" do
    owner user
    group group
    mode "755"
  end
end

# State volumes — root-owned (containers mount these). Mode 755 so the
# Prometheus / Grafana containers (uid 65534 / 472 respectively) can write
# to them. The container images create the inner per-service subdirs at
# startup with the right uid.
directory "/data" do
  owner "root"
  group "root"
  mode "755"
end

directory state_dir do
  owner "root"
  group "root"
  mode "755"
end

# Vector state directory (ADR 0005 Phase 4). Holds disk-buffer storage
# for the loki + elasticsearch sinks (vector.toml `data_dir =
# "/var/lib/vector"`) and the SSM-distributed Elasticsearch CA cert
# (bind-mounted into /etc/vector/elastic-ca.crt).
#
# Vector container runs as root (network_mode: host, no user: directive).
# In the unprivileged LXC, container UID 0 maps to host UID 100000.
# The cookbook runs INSIDE the container, so address the in-container view:
# `owner "0"` chowns to container root, which surfaces on the host as
# UID 100000 via the namespace mapping. Writing `owner "100000"` would try
# to set UID 100000 inside the container — outside the 0-65535 mapping
# range — and fails with `chown: Invalid argument`. Mode 755 is sufficient
# because no other container reads this directory.
directory "#{state_dir}/vector" do
  owner "0"
  group "0"
  mode "755"
end

directory "#{state_dir}/vector/buffer" do
  owner "0"
  group "0"
  mode "755"
end

# Per-service state subdirs. Each container runs as its own non-root UID
# and writes sqlite WAL / lock / journal files INTO the parent dir (not
# just inside subdirs the container creates) — so the dir itself must be
# writable by the container's UID.
#
# Grafana 11.x → uid=472(grafana). Without uid 472 ownership, grafana.db
# opens read-only, sqlite raises "attempt to write a readonly database",
# and login fails with "Internal Server Error". Per CLAUDE.md
# `infrastructure.md` "Container state path audit when `user:` is non-root".
#
# Prometheus 2.x → uid=65534(nobody). TSDB writes (chunks_head/, wal/,
# lock, queries.active) all happen inside /prometheus.
#
# Set per-service explicitly with String UIDs (Integer raises
# InvalidTypeError per `ruby.md` "owner/group must be String").
state_dir_owners = {
  "prometheus" => "65534", # nobody (prom/prometheus standard)
  "grafana"    => "472",   # grafana (grafana/grafana standard)
}
state_dir_owners.each do |sub, uid|
  directory "#{state_dir}/#{sub}" do
    owner uid
    group uid
    mode "755"
  end
end

# Phase 6 (ADR 0005): Loki cutover — remove the on-disk state directory
# from previously-deployed hosts. Mitamae's `directory ... action :delete`
# only deletes empty dirs and doesn't accept `recursive`, so use a guarded
# `execute rm -rf`. The `only_if` keeps it idempotent: skipped when the
# directory is already gone.
execute "remove obsolete loki state dir" do
  command "sudo rm -rf #{state_dir}/loki"
  only_if "test -d #{state_dir}/loki"
end

# Allow the Vector container (network_mode: host, non-root user inside
# the container) to bind UDP 514 — RTX firmware emits syslog only to the
# fixed default destination port and does not honour `syslog host <ip>
# <port>` as a port specifier. Lowering ip_unprivileged_port_start is
# per-LXC kernel namespace and avoids granting CAP_NET_BIND_SERVICE.
sysctl_src  = File.expand_path("../files/99-syslog-unprivileged-port.conf", __FILE__)
sysctl_path = "/etc/sysctl.d/99-syslog-unprivileged-port.conf"

execute "install syslog unprivileged port sysctl" do
  command "sudo install -m 644 -o root -g root #{sysctl_src} #{sysctl_path}"
  not_if "test -f #{sysctl_path} && diff -q #{sysctl_src} #{sysctl_path}"
end

execute "apply syslog unprivileged port sysctl" do
  command "sudo sysctl -p #{sysctl_path}"
  not_if "sysctl -n net.ipv4.ip_unprivileged_port_start | grep -qx '514'"
  notifies :run, "execute[restart monitoring]"
end

# Compose + scrape config + provisioning files.
remote_file "#{deploy_dir}/docker-compose.yml" do
  source "files/docker-compose.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

remote_file "#{deploy_dir}/prometheus.yml" do
  source "files/prometheus.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# Registry-generated node_exporter targets (Linear SH1-487, phase 2): the
# file_sd jobs in prometheus.yml read sd/node.json, which fleet_sd.rb renders
# on every converge and never deletes or empties. The directory is
# bind-mounted read-only into Prometheus (uid 65534), hence 755.
directory "#{deploy_dir}/sd" do
  owner user
  group group
  mode "755"
end

include_recipe "fleet_sd"

remote_file "#{deploy_dir}/grafana/provisioning/datasources/prometheus.yml" do
  source "files/grafana/provisioning/datasources/prometheus.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

remote_file "#{deploy_dir}/grafana/provisioning/dashboards/dashboards.yml" do
  source "files/grafana/provisioning/dashboards/dashboards.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

%w[node-exporter-full.json auto-mitamae-fleet.json proxmox-via-prometheus.json mcp-fleet-health.json rtx-routers.json].each do |dash|
  remote_file "#{deploy_dir}/grafana/dashboards/#{dash}" do
    source "files/grafana/dashboards/#{dash}"
    owner user
    group group
    mode "0644"
    notifies :run, "execute[restart monitoring]"
  end
end

# Phase 6 (ADR 0005): rtx-logs.json was the Grafana/Loki RTX log dashboard;
# replaced by Kibana saved objects (Phase 5). Remove the deployed copy on
# previously-converged hosts so Grafana doesn't show a stale dashboard
# pointing at a deleted Loki datasource.
file "#{deploy_dir}/grafana/dashboards/rtx-logs.json" do
  action :delete
end

# Phase 6 (ADR 0005): same cleanup for the Loki datasource provisioning
# yaml that Grafana would otherwise reload on container start.
file "#{deploy_dir}/grafana/provisioning/datasources/loki.yml" do
  action :delete
end

# Phase 6 (ADR 0005): the loki-config.yaml previously bind-mounted into
# the Loki container.
file "#{deploy_dir}/loki-config.yaml" do
  action :delete
end

# snmp-exporter config template — committed with @@RTX_SNMP_COMMUNITY@@
# placeholder; substituted at converge time after the .env is generated.
# See cookbooks/lxc-monitoring/files/snmp-generator/ for the regeneration
# workflow (Makefile + YAMAHA MIBs + prom/snmp-generator:v0.26.0).
snmp_tmpl_path = "#{deploy_dir}/snmp.yml.tmpl"
snmp_yml_path  = "#{deploy_dir}/snmp.yml"

remote_file snmp_tmpl_path do
  source "files/snmp.yml.tmpl"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[generate snmp.yml]"
end

# blackbox_exporter config + Prometheus alerts dir. Placed BEFORE the
# `ensure monitoring running` execute (declared further below) because
# the docker-compose.yml staged above references both as bind mounts —
# `up -d` aborts with a missing-source error if blackbox.yml or the
# alerts/ dir don't exist when compose first parses the spec. Ordering
# is converge-time meaningful here even though resources individually
# converge top-to-bottom.
remote_file "#{deploy_dir}/blackbox.yml" do
  source "files/blackbox.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

directory "#{deploy_dir}/alerts" do
  owner user
  group group
  mode "755"
end

remote_file "#{deploy_dir}/alerts/mcp.yml" do
  source "files/alerts/mcp.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

remote_file "#{deploy_dir}/alerts/pve-host.yml" do
  source "files/alerts/pve-host.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

remote_file "#{deploy_dir}/alerts/auto-mitamae.yml" do
  source "files/alerts/auto-mitamae.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# LAN DNS resolver (CT 118 / .61) health — fed by the PVE host's
# unbound-watchdog node_exporter textfile metrics (cookbooks/unbound-watchdog).
remote_file "#{deploy_dir}/alerts/unbound.yml" do
  source "files/alerts/unbound.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# Eternal Terminal listener health — fed by each et host's et-watchdog
# node_exporter textfile metrics (cookbooks/eternal-terminal). Reaches
# Prometheus only from scraped hosts (today pro-dev); mini/neo et health is
# covered centrally by the Kibana synthetics TCP probe. Origin: issue #567.
remote_file "#{deploy_dir}/alerts/et-watchdog.yml" do
  source "files/alerts/et-watchdog.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# RTX SNMP scrape health (hnd .253 / itm .254). `up{job="snmp-rtx"} == 0`
# means snmp_exporter cannot poll the router — most often the device lost its
# `snmp host any` / `snmpv2c host any` ACL on a reboot. The ACL is declared in
# home-monitor rtx_snmp_server.<router> (provider >= 0.15.0); recovery is a
# `terraform apply -target=rtx_snmp_server.<router>`. Added after the
# 2026-05-31 silent HND SNMP outage (no down alert existed).
remote_file "#{deploy_dir}/alerts/rtx-snmp.yml" do
  source "files/alerts/rtx-snmp.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# Elasticsearch cluster health (RED/YELLOW/unreachable/stale). Fed by
# elasticsearch_cluster_status{color=...} from each es node's node_exporter
# textfile (cookbooks/lxc-elasticsearch es-cluster-health.timer).
remote_file "#{deploy_dir}/alerts/elasticsearch.yml" do
  source "files/alerts/elasticsearch.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# self-heal-observer (CT 111) liveness + error alerts. Fed by the
# self_heal_observer_* textfile metrics that cookbooks/self-heal-observer
# emits into node_exporter's textfile dir on the same host.
# SelfHealObserverStale is the meta-alert: a dead observer silently
# reports all-clear, so its own liveness must be watched.
remote_file "#{deploy_dir}/alerts/self-heal.yml" do
  source "files/alerts/self-heal.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# memory-keeper (unified memory MCP v2) liveness + reconcile-backlog alerts.
# Fed by memory_keeper_raw_backlog + memory_keeper_stats_age_seconds textfile
# gauges written by cookbooks/lxc-es-memory memory-keeper-health.timer on CT 119.
remote_file "#{deploy_dir}/alerts/memory.yml" do
  source "files/alerts/memory.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# Daily restic backups (cookbooks/restic-backup).
remote_file "#{deploy_dir}/alerts/restic-backup.yml" do
  source "files/alerts/restic-backup.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# mitamae require_external_auth gate visibility. Fed by the
# mitamae_gate_* textfile gauges cookbooks/gate-report writes at the end of
# every apply on each fleet host. A skipped gate makes its cookbook a silent
# no-op while the apply still reports success, so the gauge is the only
# fleet-wide signal; MitamaeGateReportStale guards the reporter itself.
remote_file "#{deploy_dir}/alerts/mitamae-gates.yml" do
  source "files/alerts/mitamae-gates.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# file_sd render health (fleet_sd.rb): render failures and push-set hosts no
# scrape job covers, both mailed through the Alertmanager email route.
remote_file "#{deploy_dir}/alerts/fleet-sd.yml" do
  source "files/alerts/fleet-sd.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# The pin, the inventory and machine identity as the orchestrator and converge.rb
# report them (role split phase 5). The critical ones are mailed.
remote_file "#{deploy_dir}/alerts/fleet-inventory.yml" do
  source "files/alerts/fleet-inventory.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# Package updates on the fleet (cookbooks/apt-upgrades): failed, stuck or
# missing unattended-upgrade runs, broken dpkg, old pending security and
# manual-origin updates, stale lists, stale metrics, a kill-switch left on.
# Fed by each lxc-core machine's apt-upgrades.prom textfile; mailed through
# the Alertmanager email allowlist.
remote_file "#{deploy_dir}/alerts/apt-upgrades.yml" do
  source "files/alerts/apt-upgrades.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# mac-block-tracker has stopped (cookbooks/mac-block-tracker): its last success
# is old or was never recorded. Mailed through the Alertmanager email allowlist.
remote_file "#{deploy_dir}/alerts/mac-block-tracker.yml" do
  source "files/alerts/mac-block-tracker.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# Heartbeat for the Alertmanager -> SNS path; see files/alerts/alert-path.yml.
remote_file "#{deploy_dir}/alerts/alert-path.yml" do
  source "files/alerts/alert-path.yml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# === Alertmanager (compose profile `alerting`) ===
#
# The alert path that does not go through Elasticsearch: an allowlist of
# critical alerts and a 15-minute heartbeat go to SNS (home-monitor
# alertmanager.tf). Its AWS key is NOT in SSM for pve-bootstrap-ssm (every LXC
# holds that profile); an operator places it once as the [alertmanager]
# profile in /root/.aws/credentials:
#   aws ssm get-parameter ... /home-monitor/iam/alertmanager/... \
#     | bin/bootstrap-lxc-creds (single-profile mode, profile alertmanager, --stdin) 111
# Until then Alertmanager stays off and Prometheus only logs failed sends.
# render-alertmanager.sh (as root) writes the runtime files owned by uid
# 65534, the user both images run as, mode 0400; see that script's header.
alerting_ready = begin
  File.read("/root/.aws/credentials").match?(/^\[alertmanager\]\s*$/)
rescue StandardError
  false
end
# COMPOSE_PROFILES rather than the flag, so docker compose and `config
# --services` both see the profile.
compose_profile = alerting_ready ? "COMPOSE_PROFILES=alerting " : ""
unless alerting_ready
  MItamae.logger.warn("lxc-monitoring: no [alertmanager] profile in /root/.aws/credentials; " \
                      "Alertmanager stays off (an operator places it with bin/bootstrap-lxc-creds, profile alertmanager, --stdin, CT 111)")
end

# htpasswd -B for the bcrypt basic-auth hash. Not a `package` resource: on
# 2026-12-03 a stale apt index (404 for a superseded .deb) failed that
# resource and stopped every CT 111 converge. Refresh the index first, and
# warn rather than fail; render-alertmanager.sh then cannot hash and the
# heartbeat stops, which the CloudWatch dead man's alarm reports.
execute "install apache2-utils for Alertmanager basic auth" do
  command "(apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq apache2-utils) || " \
          "echo 'lxc-monitoring: WARN could not install apache2-utils (htpasswd)' >&2"
  not_if "command -v htpasswd"
end

alertmanager_src = "#{deploy_dir}/alertmanager-src"
render_alertmanager = "#{node[:setup][:root]}/lxc-monitoring/render-alertmanager.sh"

directory alertmanager_src do
  owner user
  group group
  mode "755"
end

%w[alertmanager.yml.tmpl email.tmpl].each do |f|
  remote_file "#{alertmanager_src}/#{f}" do
    source "files/alertmanager/#{f}"
    owner user
    group group
    mode "0644"
    notifies :run, "execute[render alertmanager]"
  end
end

remote_file render_alertmanager do
  source "files/render-alertmanager.sh"
  owner "root"
  group "root"
  mode "0755"
  notifies :run, "execute[render alertmanager]"
end

# Runs every converge unless check says the outputs are current (0) or only
# the operator's key is missing (3). Any failure (4: STS unreachable or the
# key rejected; anything else: a missing tool or a broken template) is
# logged and does not fail the converge: one failing resource here would
# stop every other CT 111 change. It still surfaces, because the heartbeat
# stops and the CloudWatch dead man's alarm mails the owner.
execute "render alertmanager" do
  command "#{render_alertmanager} apply #{deploy_dir} #{aws_region}; rc=$?; " \
          "[ $rc -eq 0 ] || echo \"lxc-monitoring: WARN render-alertmanager exited $rc\" >&2; true"
  not_if "#{render_alertmanager} check #{deploy_dir} #{aws_region}; rc=$?; [ $rc -eq 0 ] || [ $rc -eq 3 ]"
  notifies :run, "execute[restart monitoring]"
end

# Vector (RTX syslog → Elasticsearch). Replaces the prior Promtail syslog
# target: RTX1210/RTX830 firmware emits non-standard syslog (`<PRI>tag msg`
# with no TIMESTAMP/HOSTNAME) that neither RFC5424 nor RFC3164 strict
# parsers accept. Phase 6 (ADR 0005) removed the Loki sink + container;
# Elasticsearch is now the sole sink and Kibana provides the analyst UI.
remote_file "#{deploy_dir}/vector.toml" do
  source "files/vector.toml"
  owner user
  group group
  mode "0644"
  notifies :run, "execute[restart monitoring]"
end

# Clean up the old Promtail config — the deploy_dir copy is no longer
# referenced by docker-compose.yml. `not_if` makes this idempotent on
# already-cleaned hosts. Promtail's positions cache directory was at
# /tmp/promtail-positions and is intentionally NOT cleaned by the
# cookbook (tmpfs on reboot or admin can rm -rf manually).
execute "remove obsolete promtail-config.yaml from deploy_dir" do
  command "rm -f #{deploy_dir}/promtail-config.yaml"
  only_if "test -f #{deploy_dir}/promtail-config.yaml"
end

# GeoIP staging directory on the host (bind-mounted into vector at
# /etc/vector/geoip:ro). The .mmdb file lands here via the download
# execute below; the upstream files/geoip/ in the cookbook only carries
# a .gitkeep — the binary database is intentionally not committed.
directory "#{deploy_dir}/geoip" do
  owner user
  group group
  mode "755"
end

# Download dbip-city-lite (CC-BY 4.0, ~50 MB gz / ~125 MB unpacked) for
# GeoIP enrichment in the Vector pipeline. The not_if guard re-downloads if
# the file is older than 25 days — db-ip publishes monthly, so this keeps the
# database fresh-ish without a separate cron.
#
# The month is resolved at run time, and the release month is NOT a constant.
# db-ip serves dbip-city-lite-YYYY-MM.mmdb.gz and DELETES older months, so a
# pinned month becomes a 404 the moment the next one lands. `curl -f` then
# feeds nothing into gunzip, `pipefail` turns that into a non-zero exit, and
# the failed resource aborts the WHOLE monitoring apply — which is how CT 111
# stopped converging entirely on 2026-07-26 (its elastic-agent.yml had been
# frozen at 2026-07-06 since the 2026-05 file was withdrawn). An enrichment
# database must never be able to do that.
#
# Two candidate months are tried (current, then previous) because db-ip
# publishes a few days into each month. Failing both is only fatal when there
# is no database at all — a stale-but-present DB degrades enrichment quality,
# which is not worth blocking Prometheus/Grafana/elastic-agent convergence
# over, so that path WARNs and exits 0.
#
# The guard also HEAD-probes the two candidate URLs, which is what keeps the
# graceful path from becoming a restart storm: mitamae fires a delayed notify
# whenever an `execute` runs at all, so a resource that ran, found nothing to
# download and exited 0 would still recreate the whole compose stack — every
# 5 minutes, on every orchestrator cycle. Not running is the only way to not
# notify (mitamae has no `ignore_failure`; verified against the pinned
# binary). When no release is fetchable AND a database already exists, the
# guard therefore skips the resource entirely.
geoip_db_path = "#{deploy_dir}/geoip/dbip-city-lite.mmdb"
geoip_url_tmpl = "https://download.db-ip.com/free/dbip-city-lite-%s.mmdb.gz"

execute "download dbip-city-lite GeoIP DB" do
  command <<~SH.strip
    set -uo pipefail
    db="#{geoip_db_path}"
    updated=0
    for month in "$(date -u +%Y-%m)" "$(date -u -d '1 month ago' +%Y-%m)"; do
      url="$(printf '#{geoip_url_tmpl}' "$month")"
      if ! curl -fsSL --max-time 900 "$url" -o "$db.gz.new"; then
        echo "[lxc-monitoring] $url unavailable, trying older release" >&2
        rm -f "$db.gz.new"
        continue
      fi
      if ! gzip -t "$db.gz.new" 2>/dev/null; then
        echo "[lxc-monitoring] WARNING: $url is not valid gzip (truncated download?), trying older release" >&2
        rm -f "$db.gz.new"
        continue
      fi
      gunzip -c "$db.gz.new" > "$db.new" && mv "$db.new" "$db" && chmod 644 "$db"
      rm -f "$db.gz.new" "$db.new"
      echo "[lxc-monitoring] GeoIP DB updated from $url"
      updated=1
      break
    done
    if [ "$updated" -eq 0 ]; then
      if [ -f "$db" ]; then
        echo "[lxc-monitoring] WARNING: no dbip-city-lite release could be fetched; keeping the existing (stale) database so the rest of the apply proceeds" >&2
        exit 0
      fi
      echo "[lxc-monitoring] ERROR: no dbip-city-lite release could be fetched and no database is present; Vector GeoIP enrichment cannot start" >&2
      exit 1
    fi
  SH
  user user
  # Skip when the database is fresh (<25 days), and also when nothing is
  # fetchable but a database is already in place — see the restart-storm note
  # above. `date -u -d '1 month ago'` is GNU date; this cookbook is LXC-only.
  not_if <<~SH.strip
    { test -f #{geoip_db_path} && find #{geoip_db_path} -mtime -25 | grep -q .; } || {
      test -f #{geoip_db_path} &&
      ! curl -fsI --max-time 20 "$(printf '#{geoip_url_tmpl}' "$(date -u +%Y-%m)")" >/dev/null 2>&1 &&
      ! curl -fsI --max-time 20 "$(printf '#{geoip_url_tmpl}' "$(date -u -d '1 month ago' +%Y-%m)")" >/dev/null 2>&1
    }
  SH
  notifies :run, "execute[restart monitoring]"
end

# Generate .env from SSM (Grafana admin password). Mirror lxc-hydra pattern:
# stage in setup_root/generated, then move to deploy_dir/.env. require_external_auth
# pauses on a fresh host until AWS auth is configured (or skip in non-TTY).
generated_dir = "#{node[:setup][:root]}/generated"
directory generated_dir do
  owner user
  group group
  mode "755"
end

generate_env_script = File.join(File.dirname(__FILE__), "files", "generate_env.sh")
env_temp_path = "#{generated_dir}/monitoring.env"
env_output_path = "#{deploy_dir}/.env"

require_external_auth(
  tool_name: "AWS CLI (profile=#{aws_profile}, region=#{aws_region}) for monitoring SSM secrets",
  check_command: "aws ssm get-parameter --name /monitoring/grafana-admin-password " \
                 "--with-decryption --profile #{aws_profile} --region #{aws_region} " \
                 "> /dev/null 2>&1",
  instructions: "Configure '#{aws_profile}' with ssm:GetParameter on /monitoring/* in " \
                "#{aws_region}. generate_env.sh fetches: grafana-admin-password, " \
                "pve-exporter-token, rtx-snmp-community, elastic/vector-password " \
                "(ADR 0005 Phase 4 — write-only role for [sinks.elasticsearch]). " \
                "On a fresh machine: aws configure --profile #{aws_profile}. Then press Enter.",
  # Content-aware: needles are every KEY= files/generate_env.sh writes, so a
  # new secret there re-fetches on hosts whose .env already exists instead of
  # being silently dropped (~/ManagedProjects/setup/.claude/rules/ruby.md "SSM-sourced .env
  # generator: file-existence skip_if drops new KEY=VALUE lines silently").
  # deploy_with_ssm_env does not fit: the placement notifies TWO resources
  # (restart monitoring + generate snmp.yml) and the helper takes only one.
  skip_if: lambda {
    file_has_all?(env_output_path, %w[
      GF_SECURITY_ADMIN_PASSWORD= PVE_TOKEN_VALUE=
      RTX_SNMP_COMMUNITY= ELASTIC_VECTOR_PASSWORD=
    ])
  },
) do
  execute "generate monitoring .env" do
    command "AWS_PROFILE=#{aws_profile} AWS_REGION=#{aws_region} " \
            "bash #{generate_env_script} #{env_temp_path}"
    user user
  end
end

# Place .env at converge time (only_if test -f), then clean up the staged
# copy. Same compile-vs-converge guard pattern as cookbooks/lxc-hydra.
# sensitive: the .env holds the Grafana admin password, PVE API token, RTX SNMP
# community and Vector's ES password; without it mitamae prints them in the
# INFO-level file diff that the auto-mitamae runner logs (check 15).
remote_file env_output_path do
  source env_temp_path
  owner user
  group group
  mode "0600"
  sensitive true
  notifies :run, "execute[restart monitoring]"
  notifies :run, "execute[generate snmp.yml]"
  only_if "test -f #{env_temp_path}"
end

file env_temp_path do
  action :delete
  only_if "test -f #{env_temp_path}"
end

# Elasticsearch CA cert (ADR 0005 Phase 4). Stored as a plain PEM string
# in SSM /monitoring/elastic/ca/cert (Terraform-generated CA, validity
# 2 years per ADR 0005 §認証). Distributed to /data/monitoring/vector/
# elastic-ca.crt because docker-compose.yml bind-mounts that path
# read-only into vector at /etc/vector/elastic-ca.crt — the path Vector's
# [sinks.elasticsearch].tls.ca_file references.
#
# Mode 0644 root:root: the cert is public material (no key), readable by
# any process. Owner is host root (NOT 100000) because container Vector
# only needs RO access via the bind-mount; the file does not need to be
# owned by container-root.
#
# Fetched into a staging file then `install`-ed atomically so a partial
# fetch doesn't leave a half-written cert that breaks Vector startup.
elastic_ca_temp   = "#{generated_dir}/elastic-ca.crt"
elastic_ca_target = "#{state_dir}/vector/elastic-ca.crt"

require_external_auth(
  tool_name: "AWS CLI for /monitoring/elastic/ca/cert SSM param",
  check_command: "aws ssm get-parameter --name /monitoring/elastic/ca/cert " \
                 "--profile #{aws_profile} --region #{aws_region} > /dev/null 2>&1",
  instructions: "ES cluster (Phase 1b/3) must be provisioned first — Terraform " \
                "writes the CA cert to /monitoring/elastic/ca/cert. Then this " \
                "cookbook can fetch it.",
  # Existence + PEM shape: a truncated or error-text file (an SSM fetch that
  # wrote a stray message) no longer counts as "already done", so the next
  # apply re-fetches instead of leaving Vector with an unusable ca_file.
  # NOT rotation detection — an OLD but well-formed PEM still skips; see the
  # CA-rotation value-drift entry in TODO.md. Mode 0644, so readable by the
  # non-root user a dev-workstation apply may run as.
  skip_if: -> { file_has_all?(elastic_ca_target, ["BEGIN CERTIFICATE"]) },
) do
  execute "fetch elastic CA cert from SSM" do
    command <<~SH.strip
      set -euo pipefail
      aws ssm get-parameter \\
        --name /monitoring/elastic/ca/cert \\
        --query "Parameter.Value" \\
        --output text \\
        --profile #{aws_profile} \\
        --region #{aws_region} > #{elastic_ca_temp}.new
      mv #{elastic_ca_temp}.new #{elastic_ca_temp}
      chmod 644 #{elastic_ca_temp}
    SH
    user user
  end
end

execute "install elastic CA cert" do
  command "sudo install -m 644 -o root -g root #{elastic_ca_temp} #{elastic_ca_target}"
  only_if "test -f #{elastic_ca_temp}"
  notifies :run, "execute[restart monitoring]"
end

execute "delete elastic CA cert staging file" do
  command "rm -f #{elastic_ca_temp}"
  only_if "test -f #{elastic_ca_temp}"
end

# Generate snmp.yml from snmp.yml.tmpl by substituting the community
# placeholder with the value from the deployed .env. snmp_exporter does
# NOT expand env vars in its YAML config, so the substitution happens
# at deploy time. Triggered (a) directly by remote_file above (notifies
# on tmpl change), and (b) on .env regeneration. Idempotent on stable
# input via the only_if guard — re-runs only when the rendered file is
# missing or stale relative to the template / .env.
execute "generate snmp.yml" do
  command <<~SH.strip
    set -euo pipefail
    . #{env_output_path}
    sed "s|@@RTX_SNMP_COMMUNITY@@|${RTX_SNMP_COMMUNITY}|g" \\
      #{snmp_tmpl_path} > #{snmp_yml_path}.new
    mv #{snmp_yml_path}.new #{snmp_yml_path}
    chmod 600 #{snmp_yml_path}
  SH
  user user
  action :nothing
  notifies :run, "execute[restart monitoring]"
  only_if "test -f #{env_output_path} && test -f #{snmp_tmpl_path}"
end

# Initial render at converge time when both inputs exist but the rendered
# file is absent (fresh host after first .env generation). Same idempotency
# pattern as cookbooks/lxc-hydra's docker-compose restart guard.
execute "ensure snmp.yml exists" do
  command <<~SH.strip
    set -euo pipefail
    . #{env_output_path}
    sed "s|@@RTX_SNMP_COMMUNITY@@|${RTX_SNMP_COMMUNITY}|g" \\
      #{snmp_tmpl_path} > #{snmp_yml_path}.new
    mv #{snmp_yml_path}.new #{snmp_yml_path}
    chmod 600 #{snmp_yml_path}
  SH
  user user
  only_if "test -f #{env_output_path} && test -f #{snmp_tmpl_path} && ! test -f #{snmp_yml_path}"
end

compose_path = "#{deploy_dir}/docker-compose.yml"
project_name = File.basename(deploy_dir)

# Bring containers up. DOCKER_BUILDKIT=0 because the unprivileged LXC's
# nesting=true setting + classic builder is the proven combination per
# CLAUDE.md "Docker Build in Unprivileged PVE LXC" rule. No subdir-context
# Dockerfiles here (only image pulls), so classic builder is sufficient.
execute "ensure monitoring running" do
  command "#{compose_profile}DOCKER_BUILDKIT=0 docker compose -f #{compose_path} up -d"
  user user
  # Gate on .env (grafana/pve-exporter/elastic env vars), snmp.yml
  # (bind-mounted into snmp-exporter — Docker creates a directory if the
  # source path is missing, leaving the container in a crash-loop with
  # `open /etc/snmp_exporter/snmp.yml: is a directory`), AND elastic-ca.crt
  # (bind-mounted into vector — same Docker auto-mkdir trap; absence
  # would crash Vector at startup because [sinks.elasticsearch].tls.ca_file
  # would point at a directory). All three come from SSM-gated bootstrap
  # paths so all must exist before compose is allowed to start the stack.
  only_if <<~SH.tr("\n", " ").strip
    test -f #{env_output_path} || exit 1;
    test -f #{snmp_yml_path} || exit 1;
    test -f #{elastic_ca_target} || exit 1;
    test -f #{deploy_dir}/alertmanager-client/password || exit 1;
    expected=$(#{compose_profile}docker compose -f #{compose_path} config --services 2>/dev/null | sort | tr '\\n' ' ');
    [ -n "$expected" ] || exit 1;
    running=$(docker ps --filter "label=com.docker.compose.project=#{project_name}"
                        --filter status=running --format '{{.Label "com.docker.compose.service"}}'
              | sort | tr '\\n' ' ');
    test "$running" = "$expected" && exit 1 || exit 0
  SH
end

execute "restart monitoring" do
  # --force-recreate forces re-creation even when image + compose spec are
  # unchanged, picking up bind-mounted config edits (prometheus.yml,
  # grafana provisioning yaml, dashboards/*.json) that bare `up -d`
  # silently skips on already-running containers. Discovered when adding
  # honor_labels to prometheus.yml in PR #154 — the notify fired but the
  # bare `up -d` was a no-op, so the new label semantics never reached
  # the running prometheus container until manual SIGHUP. Same fix shape
  # as PR #158 for the other 6 cookbooks; lxc-monitoring was excluded
  # there to avoid an apparent (but ultimately illusory) merge conflict.
  #
  # --remove-orphans drops containers that are no longer declared in
  # docker-compose.yml. Required when retiring services (e.g. promtail
  # was removed from the compose in the Vector migration; without
  # --remove-orphans, the old promtail container kept running and
  # holding UDP 514 so the new vector container couldn't bind).
  command "#{compose_profile}DOCKER_BUILDKIT=0 docker compose -f #{compose_path} up -d --force-recreate --remove-orphans"
  user user
  action :nothing
  # Skip when .env was not generated, snmp.yml hasn't been rendered, or
  # elastic-ca.crt hasn't been fetched (SSM auth absent / non-interactive
  # bootstrap, OR ES cluster not yet provisioned in Phase 1b/3). Restart
  # with empty admin password would leave Grafana unmanageable; missing
  # snmp.yml would leave snmp-exporter crash-looping; missing
  # elastic-ca.crt would leave Vector crash-looping with tls.ca_file
  # pointing at a directory. Same guard pattern as cookbooks/lxc-hydra.
  # The Alertmanager password file is bind-mounted into prometheus; Docker
  # would create a directory in its place if it were missing.
  only_if "test -f #{env_output_path} && test -f #{snmp_yml_path} && test -f #{elastic_ca_target} && " \
          "test -f #{deploy_dir}/alertmanager-client/password"
end

# MCP fleet health monitoring — extracted to its own cookbook in Phase 7
# (mcp-probe systemd timer + python prober is logically distinct from the
# docker observability stack above). The cookbook handles its own SSM
# auth, env generation, and systemd unit lifecycle.
include_cookbook "mcp-probe"
