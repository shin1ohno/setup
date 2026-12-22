#!/bin/bash
# Generate codex config.toml from servers.yml
# Usage: generate_config.sh <servers.yml> <output.toml>
#
# $MCP_HOST_LABEL (optional) is the host label matched against a server's
# agent_cli_excluded_hosts.
#
# If ~/.codex/config-preamble.toml exists (or $CODEX_CONFIG_PREAMBLE points at a
# file), its contents are prepended to the output — see PREAMBLE_FILE below.

set -euo pipefail

if [ "${1:-}" = "--permission-policy" ] || [ "${1:-}" = "--project-trust" ]; then
  YAML_FILE=""
  OUTPUT_FILE=""
else
  YAML_FILE="$1"
  OUTPUT_FILE="$2"
fi
HOME_DIR="${HOME}"
MANAGED_PROJECTS_DIR="${HOME_DIR}/ManagedProjects"

toml_project_key() {
  local LC_ALL=C input="$1" char code escaped="" i
  for ((i = 0; i < ${#input}; i++)); do
    char="${input:i:1}"
    printf -v code '%d' "'${char}"
    if [ "$char" = '"' ] || [ "$char" = '\' ]; then
      escaped+="\\${char}"
    elif (( code < 32 || code == 127 )); then
      printf -v char '\\u%04x' "$code"
      escaped+="$char"
    else
      escaped+="$char"
    fi
  done
  printf '%s' "$escaped"
}

emit_project_trust() {
  local dir
  printf '[projects."%s"]\n' "$(toml_project_key "$HOME_DIR")"
  echo 'trust_level = "trusted"'
  echo ""
  if [ -d "$MANAGED_PROJECTS_DIR" ]; then
    for dir in "$MANAGED_PROJECTS_DIR"/*/; do
      if [ -d "$dir" ]; then
        dir="${dir%/}"
        printf '[projects."%s"]\n' "$(toml_project_key "$dir")"
        echo 'trust_level = "trusted"'
        echo ""
      fi
    done
  fi
}

if [ "${1:-}" = "--project-trust" ]; then
  emit_project_trust
  exit 0
fi

# Default AWS region for SSM
AWS_REGION="${AWS_REGION:-ap-northeast-1}"

# Optional preamble prepended to the generated config (see the emit block below).
# Resolution order: $CODEX_CONFIG_PREAMBLE (override for direct invocation) ->
# ~/.codex/config-preamble.toml (the path a consumer writes to).
#
# The default path is what makes this reachable from a cookbook apply: mitamae
# wraps an `execute ... user <u>` in `sudo -H -u <u>`, and sudo's env_reset drops
# exported variables — so CODEX_CONFIG_PREAMBLE never arrives at this script when
# the cookbook runs it (measured 2026-07-30: the same execute reports UNSET with
# `user` set and the real value without it; mitamae 1.14.0 has no `environment`
# attribute either). `sudo -H` sets HOME to the target user's home, so ${HOME}
# here is that user's home — the same value the [projects.*] tables below use.
PREAMBLE_FILE="${CODEX_CONFIG_PREAMBLE:-${HOME_DIR}/.codex/config-preamble.toml}"

# Only root keys override defaults; permission settings in a named profile do not.
preamble_has_key() {
  [ -f "${PREAMBLE_FILE}" ] && awk -v key="$1" '
    /^[[:space:]]*\[/ { exit }
    $0 ~ "^[[:space:]]*" key "[[:space:]]*=" { found = 1 }
    END { exit !found }
  ' "${PREAMBLE_FILE}"
}

emit_permission_defaults() {
  if ! preamble_has_key approval_policy; then
    echo 'approval_policy = "never"'
  fi
  if ! preamble_has_key sandbox_mode; then
    echo 'sandbox_mode = "danger-full-access"'
  fi
}

# Share the generated root policy with worker homes without copying providers,
# credentials, MCP servers or project trust. The normal output is unchanged.
if [ "${1:-}" = "--permission-policy" ]; then
  emit_permission_defaults
  if [ -f "${PREAMBLE_FILE}" ]; then
    # Match the same root assignments as preamble_has_key. Keep the TOML
    # spelling and comments intact; no Python/yq dependency at recipe compile.
    awk '
      /^[[:space:]]*\[/ { exit }
      /^[[:space:]]*(approval_policy|sandbox_mode)[[:space:]]*=/ { print }
    ' "${PREAMBLE_FILE}"
  fi
  exit 0
fi

# Detect yq version and set appropriate command for YAML to JSON conversion
# Python yq (kislyuk/yq): yq '.' file.yaml
# Go yq (mikefarah/yq): yq -o json file.yaml
yaml_to_json() {
  local file="$1"
  if yq --help 2>&1 | grep -q "jq wrapper"; then
    # Python yq (kislyuk/yq)
    yq '.' "$file"
  else
    # Go yq (mikefarah/yq)
    yq -o json "$file"
  fi
}

# Helper function to fetch SSM parameter
fetch_ssm() {
  local param_path="$1"
  # Bare + fail-loud: on an SSM error, aws prints to stderr and returns non-zero,
  # which (under set -euo pipefail) aborts the script at the call site instead of
  # writing a poisoned 'SSM_FETCH_FAILED:...' literal into config.toml. Mirrors
  # the mcp cookbook's M5 fix.
  aws ssm get-parameter --name "${param_path}" --with-decryption --query "Parameter.Value" --output text --region "${AWS_REGION}"
}

# Start building config.toml
{
  # Default to full access for CLI and Remote sessions; local preambles may override.
  emit_permission_defaults
  echo ""

  # Optional preamble injected before the generated [projects.*] tables. A
  # consumer (e.g. a work-Mac overlay) writes a file holding top-level keys
  # (model_provider, model, approval_policy, ...) and provider tables
  # ([model_providers.*]) to PREAMBLE_FILE. TOML requires top-level keys to
  # precede any [table], so the defaults and preamble MUST come before tables.
  if [ -f "${PREAMBLE_FILE}" ]; then
    cat "${PREAMBLE_FILE}"
    echo ""
  fi

  # ~120 skills under ~/.agents/skills exceed the default budget; Codex then silently cuts every description to ~400 chars.
  if [ ! -f "${PREAMBLE_FILE}" ] || ! grep -qE '^\[skills\]' "${PREAMBLE_FILE}"; then
    echo "[skills]"
    echo "max_context_tokens = 8000"
    echo ""
  fi

  # Add trusted projects from the same source used by worker profiles.
  emit_project_trust

  # Convert YAML to JSON and process MCP servers
  json_config=$(yaml_to_json "$YAML_FILE")
  server_names=$(echo "$json_config" | jq -r '.mcp_servers | keys[]')

  for name in $server_names; do
    server=$(echo "$json_config" | jq -r ".mcp_servers[\"$name\"]")

    # Skip servers the preamble already defines — the preamble wins, so a
    # consumer can override a server's transport (e.g. wrap an SSE endpoint in
    # an stdio bridge for a client that lacks native SSE) without editing the
    # shared servers.yml. Emitting both would produce a duplicate [mcp_servers.X]
    # table and a TOML parse error.
    if [ -f "${PREAMBLE_FILE}" ] && grep -qE "^\[mcp_servers\.${name}\]" "${PREAMBLE_FILE}"; then
      continue
    fi

    # Check platform restriction - skip platform-specific servers for codex
    # (codex runs cross-platform, so we include all non-platform-specific servers)
    platforms=$(echo "$server" | jq -r '.platforms // empty')
    if [ -n "$platforms" ]; then
      # Skip platform-specific servers for now
      continue
    fi

    if echo "$server" | jq -e --arg host "${MCP_HOST_LABEL:-}" '(.agent_cli_excluded_hosts // []) | index($host)' > /dev/null; then
      continue
    fi

    server_type=$(echo "$server" | jq -r '.type // "stdio"')

    echo "[mcp_servers.${name}]"

    if [ "$server_type" = "http" ]; then
      # HTTP server
      url=$(echo "$server" | jq -r '.url')

      # Check if url is an SSM reference
      if echo "$server" | jq -e '.url.ssm' > /dev/null 2>&1; then
        ssm_path=$(echo "$server" | jq -r '.url.ssm')
        url=$(fetch_ssm "$ssm_path")
      fi

      transport=$(echo "$server" | jq -r '.transport // "sse"')

      echo "type = \"http\""
      echo "url = \"${url}\""
      echo "transport = \"${transport}\""
    else
      # STDIO server
      command=$(echo "$server" | jq -r '.command' | sed "s|\${HOME}|${HOME_DIR}|g")
      echo "command = \"${command}\""

      # Build args array
      args=$(echo "$server" | jq -r '.args // []')
      if [ "$(echo "$args" | jq 'length')" -gt 0 ]; then
        args_formatted=$(echo "$args" | jq -r 'map(gsub("\\${HOME}"; env.HOME)) | @json' | sed 's/","/", "/g')
        echo "args = ${args_formatted}"
      fi

      # Build env section
      if echo "$server" | jq -e '.env' > /dev/null 2>&1; then
        echo ""
        echo "[mcp_servers.${name}.env]"
        env_keys=$(echo "$server" | jq -r '.env | keys[]')
        for key in $env_keys; do
          value=$(echo "$server" | jq -r ".env[\"$key\"]")

          # Check if value is an SSM reference
          if echo "$server" | jq -e ".env[\"$key\"].ssm" > /dev/null 2>&1; then
            ssm_path=$(echo "$server" | jq -r ".env[\"$key\"].ssm")
            value=$(fetch_ssm "$ssm_path")
          else
            # Expand ${HOME}
            value=$(echo "$value" | sed "s|\${HOME}|${HOME_DIR}|g")
          fi

          echo "${key} = \"${value}\""
        done
      fi
    fi
    echo ""
  done
} > "$OUTPUT_FILE"
