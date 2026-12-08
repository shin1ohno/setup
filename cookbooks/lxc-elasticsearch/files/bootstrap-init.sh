#!/bin/bash
# Idempotent ES cluster bootstrap + drift detection.
#
# Runs on every cookbook converge after the elasticsearch container is
# healthy. Designed to be safe to re-run any number of times — every step
# is gated on the current cluster state.
#
# Bootstrap steps (executed in this strict order):
#   1. Wait for cluster to be at least YELLOW (single-node OK during
#      cluster formation; goes GREEN once 2+ peer nodes joined).
#   2. PUT ILM policies (logs-rtx-7d, logs-wlx-7d, metrics, home-monitoring-14d,
#      metrics-prometheus-collector-7d).
#   3. PUT component templates (logs-rtx-*, logs-wlx-*, and the logs@custom,
#      elasticsearch@custom, kibana@custom retention overrides).
#   4. PUT index templates logs-rtx, logs-wlx, metrics-prometheus.collector.
#   5. Create data streams logs-rtx-default and logs-wlx-default (PUT
#      _data_stream/, idempotent 404→create, 200→exists); roll over
#      metrics-prometheus.collector-default once if its write index predates
#      its template.
#   6. PUT roles (vector_writer / grafana_reader / rtx_analyst).
#   7. Drift-detection loop: for each application user, probe
#      _security/_authenticate; on 401, run elasticsearch-reset-password
#      with the SSM-fetched password to re-sync. Same protocol applies
#      to the kibana_system built-in (Adversarial #12 atomic 2-step:
#      ES-side reset must complete before Kibana cookbook reads the
#      same SSM password into kibana.yml).
#
# Idempotency strategy: each step runs through "PUT then check expected
# response" rather than "GET then maybe PUT". Elasticsearch PUT semantics
# on these endpoints are upsert (200 OK on first write, 200 OK on
# repeated writes) so PUT is the cheapest idempotent shape.
#
# Usage:
#   bootstrap-init.sh <cookbook_files_dir>
# where the files dir contains ilm-policy-rtx-7d.json,
# component-templates/*.json, index-template-rtx.json, bootstrap-roles.json
# and the .env-derived ELASTIC_PASSWORD / KIBANA_PASSWORD / ... in env.

set -euo pipefail

FILES_DIR="${1:?usage: $0 <files_dir>}"
ES_URL="${ES_URL:-http://localhost:9200}"

# .env load — required vars: ELASTIC_PASSWORD, KIBANA_PASSWORD,
# VECTOR_PASSWORD, GRAFANA_PASSWORD, ANALYST_PASSWORD, MONITOR_PASSWORD.
# Parsed with explicit while-read + eval rather than `source` so that
# raw passwords with shell metacharacters (parens, brackets, ampersand,
# etc) survive intact. `.env` format matches docker-compose's env_file:
# KEY=VALUE with no quoting, allowing the same file to be consumed by
# both bootstrap-init.sh (here) and `docker compose`.
if [[ -n "${ENV_FILE:-}" && -f "${ENV_FILE}" ]]; then
  while IFS='=' read -r __k __v; do
    [[ "${__k}" =~ ^[[:space:]]*# ]] && continue
    [[ -z "${__k// }" ]] && continue
    # eval "key=\$__v" literal-assigns __v's content to <key> without
    # re-parsing metacharacters in __v.
    eval "${__k}=\$__v"
    export "${__k}"
  done < "${ENV_FILE}"
fi

: "${ELASTIC_PASSWORD:?ELASTIC_PASSWORD must be set}"
: "${KIBANA_PASSWORD:?KIBANA_PASSWORD must be set}"
: "${VECTOR_PASSWORD:?VECTOR_PASSWORD must be set}"
: "${GRAFANA_PASSWORD:?GRAFANA_PASSWORD must be set}"
: "${ANALYST_PASSWORD:?ANALYST_PASSWORD must be set}"
: "${MONITOR_PASSWORD:?MONITOR_PASSWORD must be set}"
: "${ELASTIC_AGENT_PASSWORD:?ELASTIC_AGENT_PASSWORD must be set}"
: "${APM_SERVER_PASSWORD:?APM_SERVER_PASSWORD must be set}"
: "${ELASTALERT_PASSWORD:?ELASTALERT_PASSWORD must be set}"

CURL_AUTH=(-u "elastic:${ELASTIC_PASSWORD}")
CURL_OPTS=(-sS --max-time 30)

# Phase 7-tls: ES is HTTPS. Trust the cluster's CA when ES_URL starts
# with https:// — orchestrator passes "ES_URL=https://<ip>:9200" to
# this script. CA is at /etc/elasticsearch/certs/ca.crt (Phase 3b
# transport CA reused for HTTP layer).
if [[ "${ES_URL}" == https://* ]]; then
  CURL_OPTS+=(--cacert /etc/elasticsearch/certs/ca.crt)
fi

es_curl() {
  curl "${CURL_OPTS[@]}" "${CURL_AUTH[@]}" "$@"
}

# --- Step 0: ensure local elastic password matches SSM -------------------
#
# Native install case (Phase 3b retro): when a fresh ES node joins an
# existing cluster (e.g. CT 112 native joining a docker-era cluster on
# CT 113/114), the local node's reserved-realm cache may not match the
# cluster security index immediately. The drift-detection loop below
# handles non-built-in users via the ES API, but the `elastic` superuser
# is required to authenticate that API in the first place.
#
# elasticsearch-reset-password uses local TLS bypass (operates directly
# on the node's security index without needing API auth) — safe to run
# unconditionally on cookbook-managed mitamae apply. If the password is
# already in sync, the reset is a no-op; if not, this fixes the auth
# loop before the API-based steps below try to use it.
ensure_local_elastic_password() {
  # Skip if API auth already works (steady-state re-apply).
  local code
  code=$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' \
    -u "elastic:${ELASTIC_PASSWORD}" \
    "${ES_URL}/_security/_authenticate" 2>/dev/null || echo "000")
  if [[ "${code}" == "200" ]]; then
    echo "[bootstrap] local elastic password already in sync"
    return 0
  fi

  # Reset via local TLS bypass — works even when API auth is broken.
  local reset_bin="/usr/share/elasticsearch/bin/elasticsearch-reset-password"
  if [[ ! -x "${reset_bin}" ]]; then
    echo "[bootstrap] WARN: ${reset_bin} not present (not a native install?); skipping" >&2
    return 0
  fi

  echo "[bootstrap] resetting local elastic password (API auth returned ${code})"
  "${reset_bin}" -u elastic -i --batch <<EOF
${ELASTIC_PASSWORD}
${ELASTIC_PASSWORD}
EOF
}

# --- Step 0b: ensure a valid (basic) license ----------------------------
#
# The cluster runs on the free BASIC tier by design (kNN / security / ILM /
# alerting are all basic features — see cookbooks/lxc-es-memory). It was
# bootstrapped on a 30-day TRIAL, and an expired trial does NOT auto-degrade
# to basic — it goes non-compliant, which silently degrades security-gated
# features. In 2026-07 the trial expired, Kibana alerting degraded, and the
# process-down rules froze "active" → an 8-issue false-positive self-heal
# storm (#706-#713). Nothing in the cookbooks pinned basic, so nothing
# re-asserted it. This step makes basic idempotent: no-op when already
# basic/active, otherwise (trial/expired) activate basic. start_basic is
# cluster-wide and server-side idempotent, so running it from every node's
# drift sweep is safe (first node flips it, the rest no-op).
ensure_basic_license() {
  local body type status
  body=$(es_curl "${ES_URL}/_license") || {
    echo "[bootstrap] WARN: license GET failed — skipping license check this run" >&2
    return 0
  }
  type=$(printf '%s' "${body}"   | sed -n 's/.*"type" *: *"\([^"]*\)".*/\1/p'   | head -1)
  status=$(printf '%s' "${body}" | sed -n 's/.*"status" *: *"\([^"]*\)".*/\1/p' | head -1)
  if [[ "${type}" == "basic" && "${status}" == "active" ]]; then
    echo "[bootstrap] license already basic/active — no-op"
    return 0
  fi
  echo "[bootstrap] license is ${type:-unknown}/${status:-unknown} — applying start_basic" >&2
  es_curl -X POST "${ES_URL}/_license/start_basic?acknowledge=true" \
    || echo "[bootstrap] WARN: start_basic POST failed — will retry next apply" >&2
  echo
}

# --- Step 1: wait for cluster YELLOW (or better) -------------------------

wait_cluster_ready() {
  local i
  # 24 probes x 5s = 2 min. Was 60 (5 min): a RED cluster (irrecoverable
  # shard corruption, etc.) never reaches yellow/green, so the longer wait
  # only delayed the inevitable abort AND consumed the auto-mitamae
  # orchestrator's per-cycle budget — one stuck ES node's 5-min wait
  # contributed to the 2026-05 cycle-never-completes / metrics-frozen
  # cascade. Healthy cluster formation reaches yellow in seconds, so 2 min
  # is ample headroom while failing fast enough for the orchestrator's
  # per-host timeout (300s) and surfacing via the AutoMitamaeApplyFailing
  # alert promptly.
  for i in $(seq 1 24); do
    local status
    status=$(es_curl "${ES_URL}/_cluster/health" \
      | sed -n 's/.*"status":"\([^"]*\)".*/\1/p' || true)
    case "${status}" in
      yellow|green)
        echo "[bootstrap] cluster status=${status} (after ${i} probes)"
        return 0
        ;;
    esac
    sleep 5
  done
  echo "[bootstrap] cluster not ready after 2 minutes — aborting" >&2
  return 1
}

# --- Step 2: ILM policy --------------------------------------------------

put_ilm_policy() {
  local name="$1"
  local file="$2"
  local body
  body=$(cat "${FILES_DIR}/${file}")
  es_curl -H 'Content-Type: application/json' \
    -X PUT "${ES_URL}/_ilm/policy/${name}" \
    -d "${body}" \
    | grep -q '"acknowledged":true' || {
      echo "[bootstrap] ILM policy ${name} PUT failed" >&2
      return 1
    }
  echo "[bootstrap] ILM policy ${name} ensured"
}

# --- Step 3: component templates ----------------------------------------

put_component_template() {
  local name="$1"
  local file="$2"
  local body
  body=$(cat "${file}")
  es_curl -H 'Content-Type: application/json' \
    -X PUT "${ES_URL}/_component_template/${name}" \
    -d "${body}" \
    | grep -q '"acknowledged":true' || {
      echo "[bootstrap] component_template ${name} PUT failed" >&2
      return 1
    }
  echo "[bootstrap] component_template ${name} ensured"
}

# --- Step 4: index template ----------------------------------------------

put_index_template() {
  local name="$1"
  local file="$2"
  local body
  body=$(cat "${FILES_DIR}/${file}")
  es_curl -H 'Content-Type: application/json' \
    -X PUT "${ES_URL}/_index_template/${name}" \
    -d "${body}" \
    | grep -q '"acknowledged":true' || {
      echo "[bootstrap] index_template ${name} PUT failed" >&2
      return 1
    }
  echo "[bootstrap] index_template ${name} ensured"
}

# --- Step 5: data stream -------------------------------------------------
#
# Adversarial #8: data stream creation must happen AFTER the index template
# is registered, otherwise the initial backing index is created from
# defaults and ignores the ILM policy. Conversely, repeated PUT on a
# data stream that already exists returns 400 — so check existence first.

ensure_data_stream() {
  local ds="$1"
  local code
  code=$(es_curl -o /dev/null -w '%{http_code}' "${ES_URL}/_data_stream/${ds}")
  case "${code}" in
    200)
      echo "[bootstrap] data stream ${ds} already exists"
      ;;
    404)
      es_curl -X PUT "${ES_URL}/_data_stream/${ds}" \
        | grep -q '"acknowledged":true' || {
          echo "[bootstrap] data stream ${ds} PUT failed" >&2
          return 1
        }
      echo "[bootstrap] data stream ${ds} created"
      ;;
    *)
      echo "[bootstrap] unexpected HTTP ${code} probing data stream ${ds}" >&2
      return 1
      ;;
  esac
}

# A changed index template reaches a data stream only at its next rollover.
# Roll over once when the current write index still carries another ILM
# policy, so a retention change takes effect now; later runs find the write
# index on the expected policy and do nothing. A missing data stream is left
# for the writer to create from the template.
ensure_write_index_lifecycle() {
  local ds="$1"
  local policy="$2"
  local code write_index current
  code=$(es_curl -o /dev/null -w '%{http_code}' "${ES_URL}/_data_stream/${ds}")
  if [ "${code}" = "404" ]; then
    echo "[bootstrap] data stream ${ds} absent; its writer creates it from the template"
    return 0
  fi
  [ "${code}" = "200" ] || {
    echo "[bootstrap] unexpected HTTP ${code} probing data stream ${ds}" >&2
    return 1
  }
  write_index=$(es_curl "${ES_URL}/_data_stream/${ds}" | python3 -c '
import json, sys
print(json.load(sys.stdin)["data_streams"][0]["indices"][-1]["index_name"])
')
  current=$(es_curl "${ES_URL}/${write_index}/_settings/index.lifecycle.name" | python3 -c '
import json, sys
d = json.load(sys.stdin)
print(next(iter(d.values()))["settings"]["index"].get("lifecycle", {}).get("name", ""))
')
  if [ "${current}" = "${policy}" ]; then
    echo "[bootstrap] ${ds} write index already on ILM policy ${policy}"
    return 0
  fi
  es_curl -X POST "${ES_URL}/${ds}/_rollover" \
    | grep -q '"acknowledged":true' || {
      echo "[bootstrap] rollover of ${ds} failed" >&2
      return 1
    }
  echo "[bootstrap] rolled over ${ds} (write index was on '${current}', template sets ${policy})"
}

# --- Step 6: roles -------------------------------------------------------

put_role() {
  local role="$1"
  local body
  # Extract a single role definition from bootstrap-roles.json. Avoids
  # depending on jq (not always pre-installed). The python alternative
  # would parse cleanly but adds another runtime dep.
  body=$(python3 -c "
import json, sys
with open('${FILES_DIR}/bootstrap-roles.json') as f:
    data = json.load(f)
print(json.dumps(data['${role}']))
")
  es_curl -H 'Content-Type: application/json' \
    -X PUT "${ES_URL}/_security/role/${role}" \
    -d "${body}" \
    | grep -q '"created":\(true\|false\)' || {
      echo "[bootstrap] role ${role} PUT failed" >&2
      return 1
    }
  echo "[bootstrap] role ${role} ensured"
}

# --- Step 7: user drift detection + reset --------------------------------
#
# Adversarial #14: Terraform regenerates passwords on demand; cookbook
# must re-sync ES users to match. Probe with each SSM password — if it
# fails, reset.
#
# Adversarial #12: kibana_system is a built-in user; password is reset
# via the same /_security/user/kibana_system/_password endpoint (no role
# create needed).

probe_user_password() {
  local user="$1"
  local password="$2"
  local code
  code=$(curl -sS --max-time 10 -o /dev/null -w '%{http_code}' \
    -u "${user}:${password}" \
    "${ES_URL}/_security/_authenticate")
  test "${code}" = "200"
}

# Build payload for users that might already exist (PUT user is upsert).
put_or_reset_user() {
  local user="$1"
  local password="$2"
  local roles_json="$3"

  # First try the auth probe — if it succeeds the password is already in
  # sync, no further action needed.
  if probe_user_password "${user}" "${password}"; then
    echo "[bootstrap] user ${user} password already in sync"
    return 0
  fi

  # Use _security/user upsert; works for both create and password rotate
  # for non-builtin users. The body carries the new password and the
  # current role assignment.
  local body
  body=$(python3 -c "
import json, sys
print(json.dumps({
    'password': '${password}',
    'roles': ${roles_json}
}))
")
  es_curl -H 'Content-Type: application/json' \
    -X POST "${ES_URL}/_security/user/${user}" \
    -d "${body}" \
    > /dev/null
  echo "[bootstrap] user ${user} password (re)set"
}

reset_kibana_system_password() {
  # Skip if already in sync.
  if probe_user_password "kibana_system" "${KIBANA_PASSWORD}"; then
    echo "[bootstrap] kibana_system password already in sync"
    return 0
  fi
  # Built-in user — only password is settable, never roles.
  es_curl -H 'Content-Type: application/json' \
    -X POST "${ES_URL}/_security/user/kibana_system/_password" \
    -d "{\"password\":\"${KIBANA_PASSWORD}\"}" \
    > /dev/null
  echo "[bootstrap] kibana_system password reset"
}

# --- Stack Monitoring cluster settings -----------------------------------

put_monitoring_collection_settings() {
  # Required for Kibana's Stack Monitoring UI to display data:
  #   xpack.monitoring.collection.enabled=true  is the master switch the UI
  #     checks; without it the UI shows no data even when agent-collected
  #     metrics-*.stack_monitoring.* data streams exist.
  #   xpack.monitoring.elasticsearch.collection.enabled=false  stops ES's own
  #     legacy self-collection (.monitoring-es-*) — the standalone
  #     elastic-agent (per ES node, scope: node) is the sole collector.
  # Idempotent: PUT _cluster/settings is declarative.
  es_curl -H 'Content-Type: application/json' \
    -X PUT "${ES_URL}/_cluster/settings" \
    -d '{"persistent":{"xpack.monitoring.collection.enabled":true,"xpack.monitoring.elasticsearch.collection.enabled":false}}' \
    | grep -q '"acknowledged":true' || {
      echo "[bootstrap] monitoring collection settings PUT failed" >&2
      return 1
    }
  echo "[bootstrap] Stack Monitoring collection settings ensured"
}

# --- self-heal-state index -----------------------------------------------

put_self_heal_state_index() {
  # Durable memory for the self-healing observability loop: one doc per issue
  # identity (dedup, lifecycle counters, fix linkage). A regular index (NOT a
  # data stream) so docs are upserted by deterministic _id. Created only when
  # absent — PUT on an existing index errors. Included in the SLM snapshot via
  # snapshot-bootstrap.sh (losing it would re-fire every open issue as NEW).
  local code
  code=$(es_curl -o /dev/null -w '%{http_code}' "${ES_URL}/self-heal-state")
  if [[ "${code}" == "200" ]]; then
    echo "[bootstrap] self-heal-state index already exists"
    return 0
  fi
  es_curl -H 'Content-Type: application/json' \
    -X PUT "${ES_URL}/self-heal-state" \
    -d "$(cat "${FILES_DIR}/self-heal-state-index.json")" \
    | grep -q '"acknowledged":true' || {
      echo "[bootstrap] self-heal-state index PUT failed" >&2
      return 1
    }
  echo "[bootstrap] self-heal-state index created"
}

# --- main ----------------------------------------------------------------

main() {
  # RED-tolerance: if the cluster is not yellow/green after the (2-min) wait,
  # skip the cluster-state bootstrap with a WARN instead of failing the whole
  # es apply. A RED cluster (e.g. an unrecoverable corrupt shard) would
  # otherwise make every es-* apply mitamae_fail — and pre-PR#394 the 5-min
  # wait froze the auto-mitamae orchestrator fleet-wide. Per-node config
  # (yml / certs / heap) was already applied by the cookbook's earlier
  # resources; the cluster-state steps below retry on the next apply once the
  # cluster recovers.
  if ! wait_cluster_ready; then
    echo "[bootstrap] WARN: cluster not yellow/green after wait — skipping cluster-state bootstrap (templates/roles/users/SLM) this run; will retry next apply" >&2
    exit 0
  fi

  # Reset local elastic password if API auth is broken (native install
  # first-boot case where the local node's reserved-realm cache lags
  # the cluster security index). Must run before any es_curl call.
  ensure_local_elastic_password

  # Pin the free basic license (idempotent). An expired trial does not
  # auto-degrade to basic and silently degrades alerting — see the function.
  ensure_basic_license

  # Idempotent infrastructure setup. Order matters: ILM → component →
  # index template → data stream (Adversarial #8).
  put_ilm_policy "logs-rtx-7d" "ilm-policy-rtx-7d.json"

  # Bound the x-pack built-in `metrics` ILM policy (hot-only, no delete phase
  # by default) with a 14d delete phase. Without this, every metrics-* data
  # stream (system.*, elastic_agent.*) accumulates backing indices
  # indefinitely. 30 days was too long: on 2026-12-03 the ES datasets filled
  # the PVE pool rpool and ES set read_only_allow_delete on every index.
  # PUT is idempotent and re-asserts on every converge, countering any x-pack
  # reset on upgrade. A shorter min_age also applies to indices already
  # waiting in the hot phase, so the first converge deletes the ones past it.
  put_ilm_policy "metrics" "ilm-policy-metrics-14d.json"

  # 14-day retention for ES/Kibana self-monitoring and the logs-* streams that
  # use the built-in templates. The integration packages compose
  # <name>@custom component templates, which ES upgrades never replace.
  put_ilm_policy "home-monitoring-14d" "ilm-policy-home-monitoring-14d.json"
  put_component_template "logs@custom" \
    "${FILES_DIR}/component-templates/logs-custom.json"
  put_component_template "elasticsearch@custom" \
    "${FILES_DIR}/component-templates/elasticsearch-custom.json"
  put_component_template "kibana@custom" \
    "${FILES_DIR}/component-templates/kibana-custom.json"

  # The Prometheus federation copy (elastic-agent on CT 111) is the largest
  # stream, about 12 GB a day with its replica, and Prometheus keeps its own
  # 30 days. Give it a 7-day policy through an index template that matches
  # the built-in `metrics` template except for the lifecycle name.
  put_ilm_policy "metrics-prometheus-collector-7d" "ilm-policy-prometheus-collector-7d.json"
  put_index_template "metrics-prometheus.collector" "index-template-prometheus-collector.json"
  ensure_write_index_lifecycle "metrics-prometheus.collector-default" "metrics-prometheus-collector-7d"

  put_component_template "logs-rtx-mappings" \
    "${FILES_DIR}/component-templates/logs-rtx-mappings.json"
  put_component_template "logs-rtx-settings" \
    "${FILES_DIR}/component-templates/logs-rtx-settings.json"
  put_index_template "logs-rtx" "index-template-rtx.json"
  ensure_data_stream "logs-rtx-default"

  # WLX WiFi AP syslog (WLX402/WLX323) — same shape, separate data stream so
  # the AP schema (assoc/auth/roaming) stays isolated from the RTX router schema.
  put_ilm_policy "logs-wlx-7d" "ilm-policy-wlx-7d.json"
  put_component_template "logs-wlx-mappings" \
    "${FILES_DIR}/component-templates/logs-wlx-mappings.json"
  put_component_template "logs-wlx-settings" \
    "${FILES_DIR}/component-templates/logs-wlx-settings.json"
  put_index_template "logs-wlx" "index-template-wlx.json"
  ensure_data_stream "logs-wlx-default"

  # Roles for application users.
  put_role "vector_writer"
  put_role "grafana_reader"
  put_role "rtx_analyst"
  put_role "elastic_agent_writer"
  # APM Server 9.x writes logs-apm.app.<service>-*, logs-apm.error-* and
  # metrics-apm.<metricset>-* (dot after "apm", not a dash). Without the
  # logs-apm.* / metrics-apm.* names ES denied every auto_create for those
  # streams (seen in the apm-server journal from 2026-06-28 to 2026-12-08);
  # only traces-apm-* matched.
  put_role "apm_server_writer"
  put_role "elastalert_writer"
  # cluster:monitor-only role for the es-cluster-health.sh node_exporter
  # probe (es_monitor's built-in monitoring_user role does NOT grant
  # cluster:monitor/health). No index privileges — least-privilege health read.
  put_role "cluster_health_monitor"

  # Drift detection — application users.
  put_or_reset_user "vector_writer"        "${VECTOR_PASSWORD}"        '["vector_writer"]'
  put_or_reset_user "grafana_reader"       "${GRAFANA_PASSWORD}"       '["grafana_reader"]'
  put_or_reset_user "rtx_analyst"          "${ANALYST_PASSWORD}"       '["rtx_analyst"]'
  put_or_reset_user "es_monitor"           "${MONITOR_PASSWORD}"       '["monitoring_user","cluster_health_monitor"]'
  # elastic_agent_writer also carries the two built-in stack-monitoring
  # roles so the standalone agent on CT 111 can collect Stack Monitoring
  # data: remote_monitoring_collector (ES _nodes/stats, cluster_stats,
  # index/shard stats) + monitoring_user (Kibana /api/stats + /api/status,
  # and read access to the Stack Monitoring UI data). See
  # cookbooks/elastic-agent/files/elastic-agent.stack-monitoring-input.yml.
  put_or_reset_user "elastic_agent_writer" "${ELASTIC_AGENT_PASSWORD}" '["elastic_agent_writer","remote_monitoring_collector","monitoring_user"]'
  put_or_reset_user "apm_server_writer"    "${APM_SERVER_PASSWORD}"    '["apm_server_writer"]'
  put_or_reset_user "elastalert_writer"    "${ELASTALERT_PASSWORD}"    '["elastalert_writer"]'

  # Built-in kibana_system — only password can be set.
  reset_kibana_system_password

  # Stack Monitoring master switch (UI display gate) + disable ES legacy
  # self-collection (agent is the collector).
  put_monitoring_collection_settings

  # Self-healing observability loop state store.
  put_self_heal_state_index

  echo "[bootstrap] complete"
}

main "$@"
