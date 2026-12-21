#!/bin/bash
# Issue per-service Elastic API keys for APM trace ingestion and store
# the base64-encoded forms in SSM /monitoring/apm/api-keys/<svc>.
#
# Phase 3 of the standalone APM Server plan
# (~/.claude/plans/scalable-noodling-pearl.md). The 4 home-fleet
# services use these keys as `Authorization: ApiKey <encoded>` headers
# on OTLP traffic to apm-server.home.local:8200.
#
# Per-service keys (vs a single shared secret_token) localize the
# rotation blast radius — if one service's auth-proxy is compromised, only
# its key needs invalidation; the other 3 keep running.
#
# Idempotency: this script is NOT idempotent. Re-running creates new
# API keys with new IDs (Elastic does not deduplicate by name), leaving
# the old ones live but orphaned. Manual cleanup via:
#   curl -sk -u elastic:<pw> -X DELETE \
#     https://es-0.home.local:9200/_security/api_key \
#     -H 'Content-Type: application/json' \
#     -d '{"ids":["<old-id>"]}'
# Use `aws ssm get-parameters-by-path --path /monitoring/apm/api-keys/`
# to list current SSM-recorded keys before re-running.

set -euo pipefail

AWS_REGION="${AWS_REGION:-ap-northeast-1}"
AWS_PROFILE="${AWS_PROFILE:-sh1admn}"
ES_URL="${ES_URL:-https://es-0.home.local:9200}"

# Services that will send OTLP — keep in sync with the 4 OTel-instrumented
# services in Phases 4 and 5 of the plan.
SERVICES=(
  weave-server
  edge-agent
  roon-mcp
  ai-memory-auth-proxy
)

# Role descriptor for APM ingestion: Elastic APM uses the
# `application: apm` privilege model, NOT raw index privileges. The
# magic privilege is `event:write` — without it apm-server's
# `/intake/v2/events` returns 401 even when the key authenticates
# successfully at the cluster level. Index-level privileges (auto_configure,
# create_doc on traces-apm-*) are not what apm-server checks for intake.
#
# Reference: Elastic docs "Use API keys to authorize APM agent
# communication" — the role_descriptor shape is exactly this single
# application block.
APM_EVENT_WRITE_ROLE_DESCRIPTOR=$(cat <<'JSON'
{
  "apm_writer": {
    "applications": [
      {
        "application": "apm",
        "privileges": ["event:write"],
        "resources": ["*"]
      }
    ]
  }
}
JSON
)

SSM_API_KEY_PREFIX=/monitoring/apm/api-keys
ELASTIC_PASSWORD_PARAM=/monitoring/elastic/elastic-password

usage() {
  cat <<USAGE
usage: bin/issue-apm-api-keys.sh

Issues one Elastic API key per OTel-instrumented service (${SERVICES[*]})
and stores its base64 "encoded" form as a SecureString in SSM
${SSM_API_KEY_PREFIX}/<service>. Each service sends it as
"Authorization: ApiKey <encoded>" on OTLP traffic to apm-server.home.local:8200.
One key per service means a leaked key is invalidated without touching the others.
The key's only privilege is event:write on the "apm" application: apm-server
checks that application privilege for intake, not index privileges.

Not idempotent: Elastic does not deduplicate keys by name, so every run issues
new keys and leaves the previous ones valid but no longer recorded. Before a
rerun, list the recorded keys:
  aws ssm get-parameters-by-path --path ${SSM_API_KEY_PREFIX}/
After it, invalidate each old key:
  curl -sk -u elastic:<pw> -X DELETE ${ES_URL}/_security/api_key -H 'Content-Type: application/json' -d '{"ids":["<old-id>"]}'

The elastic password is read from SSM ${ELASTIC_PASSWORD_PARAM}
(home-monitor Terraform random_password.es_role["elastic"]).
Environment: AWS_PROFILE=${AWS_PROFILE} AWS_REGION=${AWS_REGION} ES_URL=${ES_URL}
USAGE
}

if [[ $# -eq 1 && ( "$1" == -h || "$1" == --help ) ]]; then
  usage
  exit 0
fi

# Fetch the elastic superuser password from SSM (managed by home-monitor
# Terraform random_password.es_role["elastic"]).
fetch_ssm() {
    local param_path="$1"
    aws ssm get-parameter \
        --name "${param_path}" \
        --with-decryption \
        --query "Parameter.Value" \
        --output text \
        --profile "${AWS_PROFILE}" \
        --region "${AWS_REGION}"
}

put_ssm() {
    local param_path="$1"
    local value="$2"
    aws ssm put-parameter \
        --name "${param_path}" \
        --type SecureString \
        --value "${value}" \
        --overwrite \
        --profile "${AWS_PROFILE}" \
        --region "${AWS_REGION}" \
        --query 'Tier' --output text
}

echo "[issue-apm-api-keys] fetching elastic password from SSM"
ELASTIC_PW=$(fetch_ssm "${ELASTIC_PASSWORD_PARAM}")

# Issue + persist each key.
issue_new_key_and_store_it() {
    local svc="$1" body resp id encoded tier
    echo "[issue-apm-api-keys] issuing key for ${svc}"

    body=$(jq -nc \
        --arg name "apm-${svc}" \
        --argjson rd "${APM_EVENT_WRITE_ROLE_DESCRIPTOR}" \
        '{name: $name, role_descriptors: $rd}')

    resp=$(curl -fsSk -u "elastic:${ELASTIC_PW}" \
        -X POST "${ES_URL}/_security/api_key" \
        -H 'Content-Type: application/json' \
        -d "${body}")

    id=$(echo "${resp}" | jq -r '.id')
    encoded=$(echo "${resp}" | jq -r '.encoded')

    if [[ -z "${id}" || -z "${encoded}" || "${encoded}" == "null" ]]; then
        echo "[issue-apm-api-keys] FAILED for ${svc} — response:" >&2
        echo "${resp}" >&2
        exit 1
    fi

    echo "[issue-apm-api-keys]   id=${id}"
    tier=$(put_ssm "${SSM_API_KEY_PREFIX}/${svc}" "${encoded}")
    echo "[issue-apm-api-keys]   SSM put at ${SSM_API_KEY_PREFIX}/${svc} (tier=${tier})"
}

for svc in "${SERVICES[@]}"; do
    issue_new_key_and_store_it "${svc}"
done

echo "[issue-apm-api-keys] all 5 keys issued + persisted"
echo "[issue-apm-api-keys] verify:"
echo "  for svc in ${SERVICES[*]}; do"
echo "    aws ssm get-parameter --region ${AWS_REGION} --profile ${AWS_PROFILE} \\"
echo "      --name \"${SSM_API_KEY_PREFIX}/\${svc}\" --with-decryption \\"
echo "      --query 'Parameter.Value' --output text | head -c 32"
echo "    echo \" <- \${svc}\""
echo "  done"
