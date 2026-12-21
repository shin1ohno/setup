#!/bin/bash

set -euo pipefail

AWS_REGION="${AWS_REGION:-ap-northeast-1}"
AWS_PROFILE="${AWS_PROFILE:-sh1admn}"
ES_URL="${ES_URL:-https://es-0.home.local:9200}"

SERVICES=(
  weave-server
  edge-agent
  roon-mcp
  ai-memory-auth-proxy
)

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
