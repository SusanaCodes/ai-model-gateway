#!/usr/bin/env bash
# Issue a fresh application key restricted to the shared model alias.
#
# Usage: scripts/keys/provision-app-key.sh <app-name> [duration]
#
# The key is created with the gateway admin key via POST /key/generate and is:
#   - restricted to MODEL_ALIAS (default platform-model)
#   - key_type llm_api, so management routes are denied by construction
#   - time-limited (default 2h)
#   - tagged with a unique alias <app>-<UTC timestamp> for targeted revocation
# The key value is written to .keys/<app>.key (mode 600, gitignored) and is
# never printed. The application receives only this file's contents.
set -euo pipefail
cd "$(dirname "$0")/../.."
# shellcheck source=scripts/keys/common.sh
source scripts/keys/common.sh

APP="${1:-}"; DURATION="${2:-2h}"
[[ -n "$APP" ]] || { echo "usage: $0 <app-name> [duration]" >&2; exit 2; }
check_app_name "$APP"
load_admin_key

key_file="$(key_file_for "$APP")"
if [[ -e "$key_file" ]]; then
  echo "error: ${key_file} already exists; revoke it first (scripts/keys/revoke-app-key.sh ${APP})" >&2
  exit 2
fi

alias="${APP}-$(date -u +%Y%m%dT%H%M%SZ)-$(openssl rand -hex 3)"
body="$(jq -nc --arg alias "$alias" --arg model "$MODEL_ALIAS" --arg app "$APP" --arg dur "$DURATION" \
  '{key_alias: $alias, models: [$model], key_type: "llm_api", duration: $dur,
    metadata: {app: $app, issued_by: "scripts/keys/provision-app-key.sh"}}')"

umask 077
mkdir -p "$KEYS_DIR"
resp_file="$(mktemp "${KEYS_DIR}/.resp.XXXXXX")"
hdr="$(auth_header_file "$ADMIN_KEY")"
trap 'rm -f "$resp_file" "$hdr"' EXIT

code="$(curl -sS -o "$resp_file" -w '%{http_code}' --max-time 30 \
  -X POST "${GATEWAY_BASE_URL}/key/generate" \
  -H @"$hdr" -H 'Content-Type: application/json' \
  -d "$body")"
if [[ "$code" != "200" ]]; then
  echo "error: /key/generate returned HTTP ${code}: $(jq -r '.error.message // .detail // .' "$resp_file" 2>/dev/null | redact | cut -c1-300)" >&2
  exit 1
fi

jq -r '.key' "$resp_file" > "$key_file"
if ! grep -qE '^sk-' "$key_file"; then
  rm -f "$key_file"
  echo "error: response did not contain a key" >&2
  exit 1
fi

jq -r --arg f "$key_file" '"issued key alias=\(.key_alias)  models=\(.models | join(","))  type=\(.key_type // "default")  expires=\(.expires // "never")  file=\($f) (mode 600)"' "$resp_file"
