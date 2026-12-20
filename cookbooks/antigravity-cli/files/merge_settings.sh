#!/bin/bash
# Non-destructively merge ~/ManagedProjects/* into ~/.gemini/antigravity-cli/settings.json
# trustedWorkspaces without clobbering existing keys or existing entries.
# Usage: merge_settings.sh <existing.json> <managed-projects-dir> <output.json>
#
# - Empty <existing.json> is treated as {}.
# - Unprocessable JSON (syntax error, non-object, non-array trustedWorkspaces)
#   warns on stderr and exits 0 without writing <output.json>.
# - Uses --slurpfile so large settings.json files do not hit ARG_MAX.
# - Reads once, stages in $(dirname <output.json>), re-compares <existing.json>
#   before atomic mv, and skips symlinked entries under ManagedProjects.

set -euo pipefail
umask 077

EXISTING_FILE="$1"
MANAGED_PROJECTS_DIR="$2"
OUTPUT_FILE="$3"

OUT_DIR=$(dirname "$OUTPUT_FILE")
mkdir -p "$OUT_DIR"

raw_snap=$(mktemp "$OUT_DIR/.settings-raw.XXXXXX")
json_snap=$(mktemp "$OUT_DIR/.settings-json.XXXXXX")
tmp_out=$(mktemp "$OUT_DIR/.settings-out.XXXXXX")
cleanup() {
  [ -e "$raw_snap" ] && unlink "$raw_snap" || true
  [ -e "$json_snap" ] && unlink "$json_snap" || true
  [ -e "$tmp_out" ] && unlink "$tmp_out" || true
}
trap cleanup EXIT

had_existing=0
if [ -f "$EXISTING_FILE" ]; then
  had_existing=1
  cat "$EXISTING_FILE" > "$raw_snap"
  if ! grep -q '[^[:space:]]' "$raw_snap"; then
    printf '{}\n' > "$json_snap"
  elif jq -e 'type == "object" and ((.trustedWorkspaces == null) or ((.trustedWorkspaces | type) == "array" and (.trustedWorkspaces | all(type == "string"))))' "$raw_snap" > /dev/null 2>&1; then
    cp "$raw_snap" "$json_snap"
  else
    echo "WARN: $EXISTING_FILE is not valid settings JSON; skipping" >&2
    exit 0
  fi
else
  printf '{}\n' > "$json_snap"
fi

dirs=()
if [ -d "$MANAGED_PROJECTS_DIR" ]; then
  for dir in "$MANAGED_PROJECTS_DIR"/*/; do
    d="${dir%/}"
    if [ ! -L "$d" ] && [ -d "$d" ]; then
      dirs+=("$d")
    fi
  done
fi

if [ "${#dirs[@]}" -eq 0 ]; then
  managed='[]'
else
  managed=$(printf '%s\0' "${dirs[@]}" | jq -Rs 'split("\u0000")[:-1]')
fi

jq -n --slurpfile existing "$json_snap" --argjson managed "$managed" '
  ($existing[0] // {}) as $existing
  | ((($existing.trustedWorkspaces // []) + $managed)
     | reduce .[] as $item ([]; if index($item) then . else . + [$item] end)) as $merged_workspaces
  | $existing + {trustedWorkspaces: $merged_workspaces}
' > "$tmp_out"

if [ "$had_existing" -eq 1 ]; then
  if [ ! -f "$EXISTING_FILE" ] || ! cmp -s "$EXISTING_FILE" "$raw_snap"; then
    echo "WARN: $EXISTING_FILE changed concurrently; skipping" >&2
    exit 0
  fi
elif [ -e "$EXISTING_FILE" ]; then
  echo "WARN: $EXISTING_FILE appeared concurrently; skipping" >&2
  exit 0
fi

if [ -f "$OUTPUT_FILE" ] && cmp -s "$tmp_out" "$OUTPUT_FILE"; then
  exit 0
fi

chmod 600 "$tmp_out"
mv -f "$tmp_out" "$OUTPUT_FILE"
