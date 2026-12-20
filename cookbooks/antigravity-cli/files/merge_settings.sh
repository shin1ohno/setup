#!/bin/bash
# Non-destructively merge ~/ManagedProjects/* into ~/.gemini/antigravity-cli/settings.json
# trustedWorkspaces without clobbering existing keys or existing entries.
# Usage: merge_settings.sh <existing.json> <managed-projects-dir> <output.json>
#
# If <existing.json> exists and is not valid JSON (or not an object, or has a
# non-array trustedWorkspaces), aborts non-zero without writing <output.json>.
# Never adds $HOME itself.

set -euo pipefail
umask 077

EXISTING_FILE="$1"
MANAGED_PROJECTS_DIR="$2"
OUTPUT_FILE="$3"

existing='{}'
if [ -f "$EXISTING_FILE" ]; then
  if ! jq -e 'type == "object" and ((.trustedWorkspaces == null) or ((.trustedWorkspaces | type) == "array" and (.trustedWorkspaces | all(type == "string"))))' "$EXISTING_FILE" > /dev/null 2>&1; then
    echo "ERROR: $EXISTING_FILE is not valid settings JSON; refusing to overwrite" >&2
    exit 1
  fi
  existing=$(cat "$EXISTING_FILE")
fi

dirs=()
if [ -d "$MANAGED_PROJECTS_DIR" ]; then
  for dir in "$MANAGED_PROJECTS_DIR"/*/; do
    if [ -d "$dir" ]; then
      dirs+=("${dir%/}")
    fi
  done
fi

if [ "${#dirs[@]}" -eq 0 ]; then
  managed='[]'
else
  managed=$(printf '%s\0' "${dirs[@]}" | jq -Rs 'split("\u0000")[:-1]')
fi

jq -n --argjson existing "$existing" --argjson managed "$managed" '
  ((($existing.trustedWorkspaces // []) + $managed)
   | reduce .[] as $item ([]; if index($item) then . else . + [$item] end)) as $merged_workspaces
  | $existing + {trustedWorkspaces: $merged_workspaces}
' > "$OUTPUT_FILE"
