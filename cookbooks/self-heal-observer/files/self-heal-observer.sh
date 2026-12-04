#!/usr/bin/env bash
#
# self-heal-observer (Layer 1) — read-only ES alert reader + state writer.
# Polls the alerts-as-data indices Kibana writes, dedups against the
# self-heal-state index, and records NEW/RESOLVED transitions there. With
# SELF_HEAL_PROM_URL set it also folds Prometheus's firing alerts into the same
# key space (S8), because those rules have no Alertmanager and therefore no
# delivery path of their own.
# Notification + remediation are downstream loops on pro-dev (self-heal-create
# syncs this state to GitHub issues; self-heal-resolve fixes them) — this
# observer does NOT notify. Emits Prometheus textfile metrics for its own
# liveness. NEVER mutates fleet state. See
# ~/self-heal-observability-loop-design.md (Layer 1) and
# docs/self-heal-github-issues-plan.md.
#
# Invoked by /etc/cron.d/self-heal-observer as:
#   timeout 120 flock -n /var/lock/self-heal-observer.lock \
#     /usr/local/bin/self-heal-observer.sh --once
#
# Predicate is kibana.alert.status=="active" with NO @timestamp window:
# @timestamp is not refreshed while an alert stays active (a 21-day-active
# alert keeps its original @timestamp), so a recency window would drop real
# continuously-active problems. Dedup/transitions come from self-heal-state.

set -uo pipefail

ENV_FILE="/etc/self-heal/observer.env"
# shellcheck source=/dev/null
[ -f "$ENV_FILE" ] && . "$ENV_FILE"

: "${SELF_HEAL_ES_HOSTS:=https://es-0.home.local:9200 https://es-1.home.local:9200 https://es-2.home.local:9200}"
: "${SELF_HEAL_ES_CA:=/etc/elastic-agent/certs/ca.crt}"
: "${SELF_HEAL_ELASTIC_PW_SSM:=/monitoring/elastic/elastic-password}"
: "${SELF_HEAL_AWS_PROFILE:=pve-bootstrap-ssm}"
: "${SELF_HEAL_AWS_REGION:=ap-northeast-1}"
: "${SELF_HEAL_KIBANA_URL:=http://kibana.home.local:5601}"
: "${SELF_HEAL_STATE_INDEX:=self-heal-state}"
: "${SELF_HEAL_ALERT_INDICES:=.alerts-observability.uptime.alerts-default,.alerts-stack.alerts-default}"
: "${SELF_HEAL_TEXTFILE:=/var/lib/node_exporter/textfile/self-heal-observer.prom}"
: "${SELF_HEAL_DISABLED_SENTINEL:=/var/lib/self-heal/DISABLED}"
: "${SELF_HEAL_PW_CACHE:=/run/self-heal/elastic-pw.cache}"
: "${SELF_HEAL_PW_CACHE_TTL:=1800}"
# S8 — the Prometheus alert family. DISABLED unless SELF_HEAL_PROM_URL is set;
# clearing that one variable is the entire revert (existing Prom: issues then
# resolve on the next cycle, which is the intended retreat, not a bug).
: "${SELF_HEAL_PROM_URL:=}"
# Comma-separated severity labels to ingest. Default is critical-only: the
# fleet has 55 rules of which 17 are critical, and turning all 55 into issues at
# once floods the very surface this exists to make readable.
: "${SELF_HEAL_PROM_SEVERITIES:=critical}"
# Optional extended-regex of TSV lines to drop (matched against the whole line,
# so "^Prom: NodeExporterDown" works). For known-noise rules that should not
# become issues while they are being fixed at the source.
: "${SELF_HEAL_PROM_EXCLUDE:=}"

log() { echo "[self-heal-observer] $(date -u +%Y-%m-%dT%H:%M:%SZ) $*"; }
now_iso() { date -u +%Y-%m-%dT%H:%M:%S.000Z; }

# --- textfile (atomic) ------------------------------------------------------
# write_textfile <result: ok|error> <active_count>
write_textfile() {
  local result="$1" count="${2:-0}" ts tmp
  ts=$(date +%s)
  tmp="${SELF_HEAL_TEXTFILE}.tmp.$$"
  if {
    echo "# HELP self_heal_observer_last_run_timestamp_seconds Unix time the observer last completed a cycle."
    echo "# TYPE self_heal_observer_last_run_timestamp_seconds gauge"
    echo "self_heal_observer_last_run_timestamp_seconds ${ts}"
    echo "# HELP self_heal_observer_status Result of the last cycle (1 for the active result)."
    echo "# TYPE self_heal_observer_status gauge"
    if [ "$result" = "ok" ]; then
      echo 'self_heal_observer_status{result="ok"} 1'
      echo 'self_heal_observer_status{result="error"} 0'
    else
      echo 'self_heal_observer_status{result="ok"} 0'
      echo 'self_heal_observer_status{result="error"} 1'
    fi
    echo "# HELP self_heal_active_alerts Currently-active alerts observed in the alerts-as-data indices."
    echo "# TYPE self_heal_active_alerts gauge"
    echo "self_heal_active_alerts ${count}"
  } > "$tmp" 2>/dev/null; then
    mv -f "$tmp" "$SELF_HEAL_TEXTFILE" 2>/dev/null || rm -f "$tmp"
  else
    rm -f "$tmp"
  fi
}

die_error() {
  log "ERROR: $*"
  write_textfile error 0
  exit 1
}

# --- elastic password (SSM with file cache) ---------------------------------
get_pw() {
  local age
  if [ -f "$SELF_HEAL_PW_CACHE" ]; then
    age=$(( $(date +%s) - $(stat -c %Y "$SELF_HEAL_PW_CACHE" 2>/dev/null || echo 0) ))
    if [ "$age" -lt "$SELF_HEAL_PW_CACHE_TTL" ]; then
      cat "$SELF_HEAL_PW_CACHE"
      return 0
    fi
  fi
  local pw
  pw=$(aws ssm get-parameter --name "$SELF_HEAL_ELASTIC_PW_SSM" --with-decryption \
        --query 'Parameter.Value' --output text \
        --profile "$SELF_HEAL_AWS_PROFILE" --region "$SELF_HEAL_AWS_REGION" 2>/dev/null)
  [ -n "$pw" ] || return 1
  mkdir -p "$(dirname "$SELF_HEAL_PW_CACHE")" 2>/dev/null
  ( umask 077; printf '%s' "$pw" > "$SELF_HEAL_PW_CACHE" )
  printf '%s' "$pw"
}

# --- ES request with es-0 -> es-1 -> es-2 fallback --------------------------
# es_req <method> <path> [data]  -> stdout body; returns non-zero if all hosts fail
es_req() {
  local method="$1" path="$2" data="${3:-}" host body
  for host in $SELF_HEAL_ES_HOSTS; do
    if [ -n "$data" ]; then
      body=$(curl -s -m 15 --cacert "$SELF_HEAL_ES_CA" -u "elastic:${ES_PW}" \
                  -H 'Content-Type: application/json' -X "$method" "${host}${path}" -d "$data" 2>/dev/null)
    else
      body=$(curl -s -m 15 --cacert "$SELF_HEAL_ES_CA" -u "elastic:${ES_PW}" \
                  -H 'Content-Type: application/json' -X "$method" "${host}${path}" 2>/dev/null)
    fi
    if [ -n "$body" ] && ! echo "$body" | grep -q '"error"[[:space:]]*:'; then
      printf '%s' "$body"
      return 0
    fi
  done
  return 1
}

sha1_id() { printf '%s' "$1" | sha1sum | cut -d' ' -f1; }

# --- S8: Prometheus firing alerts -------------------------------------------
# Emits TSV "dedup_key<TAB>activeAt<TAB>summary<TAB>severity" on stdout and
# returns 0 when Prometheus ANSWERED — including when it answered with nothing
# firing, which is a legitimate empty set. Returns non-zero only when the poll
# could not be trusted, because the caller uses that distinction to decide
# whether absence means "resolved" or "unknown".
prom_active_tsv() {
  local body http
  body=$(curl -s -m 10 -w $'\n%{http_code}' "${SELF_HEAL_PROM_URL%/}/api/v1/alerts" 2>/dev/null) || return 1
  http=$(printf '%s' "$body" | tail -n1)
  [ "$http" = "200" ] || return 1
  body=$(printf '%s' "$body" | sed '$d')
  # Prometheus answers HTTP 200 with {"status":"error"} on a query-layer
  # failure, so the status code alone is not the success signal.
  [ "$(printf '%s' "$body" | jq -r '.status // "error"' 2>/dev/null)" = "success" ] || return 1
  printf '%s' "$body" | jq -r --arg sev "$SELF_HEAL_PROM_SEVERITIES" '
    ($sev | split(",") | map(ascii_downcase | ltrimstr(" ") | rtrimstr(" "))) as $want
    | .data.alerts[]?
    | select(.state == "firing")
    | select(((.labels.severity // "warning") | ascii_downcase) as $s | $want | index($s))
    | [ ("Prom: " + (.labels.alertname // "?") + " :: "
         + ((.labels.instance // .labels.component // .labels.job // "global") | split(":")[0])),
        (.activeAt // ""),
        ((.annotations.summary // .labels.alertname // "") | gsub("[\t\n]"; " ")),
        ((.labels.severity // "warning") | ascii_downcase) ]
    | @tsv' 2>/dev/null
}

# --- stale-guard: is an active alert doc orphaned? --------------------------
# An alerts-as-data doc can stay status=active forever after its Kibana rule
# (a) recovered but the recovery transition was missed (flap edge case), or
# (b) was deleted/renamed (e.g. setup-process-alerts.sh prune). The rule then
# no longer touches the doc, so a plain status=active read surfaces a phantom
# problem. Cross-check the live rule: stale iff the rule is 404 (deleted) or its
# execution_status is "ok" (healthy, not firing). Any other status — or any
# uncertainty (network/5xx/unparseable) — is treated as NOT stale (fail-safe:
# surface rather than hide a real problem).
# rule_is_stale <rule_uuid>  -> 0 = stale (exclude), 1 = live/uncertain (keep)
rule_is_stale() {
  local uuid="$1" body code status
  [ -n "$uuid" ] || return 1
  body=$(curl -s -m 10 -w $'\n%{http_code}' -u "elastic:${ES_PW}" \
              "${SELF_HEAL_KIBANA_URL}/api/alerting/rule/${uuid}" 2>/dev/null)
  code=$(printf '%s' "$body" | tail -n1)
  [ "$code" = "404" ] && return 0
  [ "$code" = "200" ] || return 1
  status=$(printf '%s' "$body" | sed '$d' | jq -r '.execution_status.status // "unknown"' 2>/dev/null)
  [ "$status" = "ok" ] && return 0
  return 1
}

# --- main -------------------------------------------------------------------
main() {
  if [ -f "$SELF_HEAL_DISABLED_SENTINEL" ]; then
    log "DISABLED sentinel present (${SELF_HEAL_DISABLED_SENTINEL}) — skipping (no textfile update; SelfHealObserverStale is the intended signal)."
    exit 0
  fi

  ES_PW=$(get_pw) || die_error "could not obtain elastic password from SSM (${SELF_HEAL_ELASTIC_PW_SSM})"

  # Currently-active alerts across the two alerts-as-data indices.
  local active_query active_json active_tsv active_keys_all active_keys state_json state_keys
  active_query='{"size":500,"query":{"term":{"kibana.alert.status":"active"}},"_source":["kibana.alert.rule.name","kibana.alert.instance.id","kibana.alert.start","kibana.alert.reason","kibana.alert.rule.uuid"]}'
  active_json=$(es_req GET "/${SELF_HEAL_ALERT_INDICES}/_search" "$active_query") \
    || die_error "ES unreachable on all hosts (${SELF_HEAL_ES_HOSTS})"

  # TSV: dedup_key<TAB>start<TAB>reason(one-line)<TAB>rule.uuid.
  # dedup_key = rule.name :: instance.id
  active_tsv=$(echo "$active_json" | jq -r '
    .hits.hits[]?._source
    | [ ((."kibana.alert.rule.name" // "?") + " :: " + (."kibana.alert.instance.id" // "-")),
        (."kibana.alert.start" // ""),
        ((."kibana.alert.reason" // "") | gsub("[\t\n]";" ")),
        (."kibana.alert.rule.uuid" // "") ]
    | @tsv' 2>/dev/null)

  active_keys_all=$(printf '%s\n' "$active_tsv" | awk -F'\t' 'NF>0{print $1}' | sort -u)

  # Stale-guard: drop active docs whose Kibana rule is ok or deleted (orphans
  # from a missed recovery transition or a pruned/renamed rule). Keep genuine,
  # still-firing rules. Each active set is small (a handful), so the per-key
  # Kibana lookup is cheap.
  local stale_excluded=0
  active_keys=""
  while IFS= read -r dk; do
    [ -n "$dk" ] || continue
    local uuid
    uuid=$(printf '%s\n' "$active_tsv" | awk -F'\t' -v k="$dk" '$1==k{print $4; exit}')
    if rule_is_stale "$uuid"; then
      log "stale-guard: excluding orphaned active alert (rule ok/absent): ${dk}"
      stale_excluded=$((stale_excluded + 1))
      continue
    fi
    active_keys="${active_keys}${dk}"$'\n'
  done <<< "$active_keys_all"
  active_keys=$(printf '%s' "$active_keys" | grep -v '^$' | sort -u)

  # S8 — fold the Prometheus firing set into the same active key space. This
  # runs AFTER the stale-guard on purpose: that guard asks Kibana whether a rule
  # still exists, which is meaningless for a Prometheus rule.
  #
  # Why here at all: most Prometheus rules reach nobody otherwise. Folding them
  # into the state index this observer already owns gives them the issue path
  # and its notification. Since ADR 0017 an Alertmanager on this host also
  # mails a short allowlist of critical alerts through SNS, with its own
  # heartbeat watchdog, because this path stops when ES turns read-only.
  local prom_reached=1 prom_count=0 prom_tsv=""
  if [ -n "$SELF_HEAL_PROM_URL" ]; then
    if prom_tsv=$(prom_active_tsv); then
      if [ -n "$SELF_HEAL_PROM_EXCLUDE" ]; then
        prom_tsv=$(printf '%s\n' "$prom_tsv" | grep -Ev "$SELF_HEAL_PROM_EXCLUDE" || true)
      fi
      prom_count=$(printf '%s\n' "$prom_tsv" | grep -c . || true)
      active_tsv=$(printf '%s\n%s' "$active_tsv" "$prom_tsv")
      active_keys=$(printf '%s\n%s' "$active_keys" \
        "$(printf '%s\n' "$prom_tsv" | awk -F'\t' 'NF>0{print $1}')" \
        | grep -v '^$' | sort -u)
      log "prometheus: ${prom_count} firing alert(s) in severity set [${SELF_HEAL_PROM_SEVERITIES}]"
    else
      prom_reached=0
      log "WARN: prometheus poll failed (${SELF_HEAL_PROM_URL}) — Prom: keys excluded from resolution this cycle"
    fi
  fi

  local active_count
  active_count=$(printf '%s\n' "$active_keys" | grep -c . || true)

  # Currently-open issues this observer is already tracking.
  state_json=$(es_req GET "/${SELF_HEAL_STATE_INDEX}/_search" \
    '{"size":1000,"query":{"term":{"status":"open"}},"_source":["dedup_key"]}') \
    || die_error "self-heal-state index unreachable (${SELF_HEAL_STATE_INDEX})"
  state_keys=$(echo "$state_json" | jq -r '.hits.hits[]?._source.dedup_key // empty' 2>/dev/null | sort -u)

  local state_open_count
  state_open_count=$(printf '%s\n' "$state_keys" | grep -c . || true)

  # Diff (comm needs sorted -u inputs, which both are).
  local new_keys resolved_keys
  new_keys=$(comm -23 <(printf '%s\n' "$active_keys" | grep -v '^$') <(printf '%s\n' "$state_keys" | grep -v '^$'))
  resolved_keys=$(comm -13 <(printf '%s\n' "$active_keys" | grep -v '^$') <(printf '%s\n' "$state_keys" | grep -v '^$'))

  # A failed Prometheus poll must never read as "nothing is firing". This diff
  # marks every state key absent from active_keys as resolved immediately — no
  # N-cycle threshold — so a single unreachable poll would close every Prom:
  # issue at once, which is precisely the mass-close the ES path refuses to do.
  # Excluding them leaves them open until Prometheus answers again.
  if [ "$prom_reached" = "0" ]; then
    resolved_keys=$(printf '%s\n' "$resolved_keys" | grep -v '^Prom: ' || true)
  fi

  local ts; ts=$(now_iso)
  # A state write that fails (for example ES read-only at the flood-stage
  # watermark, 2026-12-03) must make the cycle an error: before this, every
  # write failed while the cycle still reported ok, so SelfHealObserverErroring
  # stayed silent through the outage it exists to report.
  local write_failures=0

  # Upsert NEW open issues into self-heal-state. Notification is downstream
  # (self-heal-create on pro-dev reads this state and opens GitHub issues).
  while IFS= read -r dk; do
    [ -n "$dk" ] || continue
    local line reason start id idx source doc
    line=$(printf '%s\n' "$active_tsv" | awk -F'\t' -v k="$dk" '$1==k{print; exit}')
    start=$(printf '%s' "$line" | cut -f2)
    reason=$(printf '%s' "$line" | cut -f3)
    id=$(sha1_id "$dk")
    # source: which detector family, by a cheap rule-name heuristic. This value
    # reaches the GitHub issue body and the <!-- self-heal-source --> marker, and
    # self-heal-resolve branches its Step 2 investigation on it — so a rule family
    # with its own triage recipe needs its own value here. "Net: " is the prefix
    # setup-network-alerts.sh gives every RTX/WLX rule.
    case "$dk" in
      "Process down:"*) source="es-query" ;;
      "Net: "*)         source="network" ;;
      "Prom: "*)        source="prometheus" ;;
      *) source="uptime" ;;
    esac
    # Prometheus lines carry their own severity in field 4. The Kibana lines put
    # the rule uuid there, so this is read only for Prom: keys.
    local sev="warning"
    case "$dk" in
      "Prom: "*) sev=$(printf '%s' "$line" | cut -f4); sev="${sev:-warning}" ;;
    esac
    idx="$source"
    doc=$(jq -n --arg id "$id" --arg dk "$dk" --arg det "$ts" --arg fs "${start:-$ts}" \
                --arg ls "$ts" --arg src "$idx" --arg obs "$reason" --arg sev "$sev" '{
      id:$id, schema_version:1, detected_at:$det, source:$src, severity:$sev,
      signal:"kibana_alert_active", observed_value:$obs, probe_vantage:"ct111",
      first_seen:$fs, last_seen:$ls, occurrences:1, dedup_key:$dk,
      status:"open", auto_remediation_allowed:false }')
    es_req PUT "/${SELF_HEAL_STATE_INDEX}/_doc/${id}" "$doc" >/dev/null \
      || { log "WARN: failed to upsert self-heal-state doc for: $dk"; write_failures=$((write_failures + 1)); }
  done <<< "$new_keys"

  # RESOLVED: mark resolved in self-heal-state (self-heal-create closes the
  # corresponding GitHub issue on its next cycle).
  while IFS= read -r dk; do
    [ -n "$dk" ] || continue
    local id
    id=$(sha1_id "$dk")
    es_req POST "/${SELF_HEAL_STATE_INDEX}/_update/${id}" \
      "$(jq -n --arg ls "$ts" '{doc:{status:"resolved", resolved_at:$ls, last_seen:$ls}}')" >/dev/null \
      || { log "WARN: failed to mark resolved: $dk"; write_failures=$((write_failures + 1)); }
  done <<< "$resolved_keys"

  # CONTINUING: bump last_seen (no notify — dedup).
  while IFS= read -r dk; do
    [ -n "$dk" ] || continue
    local id
    id=$(sha1_id "$dk")
    es_req POST "/${SELF_HEAL_STATE_INDEX}/_update/${id}" \
      "$(jq -n --arg ls "$ts" '{doc:{last_seen:$ls}}')" >/dev/null 2>&1 \
      || write_failures=$((write_failures + 1))
  done <<< "$(comm -12 <(printf '%s\n' "$active_keys" | grep -v '^$') <(printf '%s\n' "$state_keys" | grep -v '^$'))"

  log "cycle ok: active=${active_count} prom=${prom_count} prom_reached=${prom_reached} stale_excluded=${stale_excluded} open_before=${state_open_count} new=$(printf '%s\n' "$new_keys" | grep -c . || true) resolved=$(printf '%s\n' "$resolved_keys" | grep -c . || true)"
  # An unreachable Prometheus is a partial cycle: the ES half completed, but one
  # detector family produced no state. Reporting ok would make that invisible,
  # which is the same defect the create loop had when its STOP exited 0.
  if [ "$write_failures" -gt 0 ]; then
    log "ERROR: ${write_failures} self-heal-state write(s) failed this cycle"
    write_textfile error "$active_count"
  elif [ "$prom_reached" = "0" ]; then
    write_textfile error "$active_count"
  else
    write_textfile ok "$active_count"
  fi
}

case "${1:-}" in
  --once) main ;;
  *) echo "usage: $0 --once" >&2; exit 2 ;;
esac
