#!/usr/bin/env bash
# Revoke one application's key by its stored value (targeted revocation).
#
# Usage: scripts/keys/revoke-app-key.sh <app-name>
#
# Deletes exactly the key held in .keys/<app>.key via POST /key/delete, then
# removes the file. Other applications' keys are untouched.
set -euo pipefail
cd "$(dirname "$0")/../.."
# shellcheck source=scripts/keys/common.sh
source scripts/keys/common.sh

APP="${1:-}"
[[ -n "$APP" ]] || { echo "usage: $0 <app-name>" >&2; exit 2; }
check_app_name "$APP"
load_admin_key

key_file="$(key_file_for "$APP")"
[[ -f "$key_file" ]] || { echo "error: no key file at ${key_file}" >&2; exit 2; }
hdr="$(auth_header_file "$ADMIN_KEY")"
trap 'rm -f "$hdr"' EXIT

# The key to delete is sent in the request body, read from the file by jq;
# it never appears in process arguments.
resp="$(jq -Rc '{keys: [.]}' < "$key_file" | curl -sS -w '\n%{http_code}' --max-time 30 \
  -X POST "${GATEWAY_BASE_URL}/key/delete" \
  -H @"$hdr" -H 'Content-Type: application/json' \
  --data-binary @-)"
code="$(tail -n1 <<<"$resp")"; json="$(sed '$d' <<<"$resp")"
msg="$(jq -r '.error.message // .detail // ""' <<<"$json" 2>/dev/null | redact)"
if [[ "$code" == "404" ]] || [[ "$code" == "400" && "$msg" =~ (not found|does not exist|No key) ]]; then
  # The gateway no longer knows this key (deleted by alias, database reset).
  # The local copy is stale and useless; remove it so provisioning can proceed.
  rm -f "$key_file"
  echo "key for ${APP} not found on the gateway (HTTP ${code}); removed stale ${key_file}"
  exit 0
fi
if [[ "$code" != "200" ]]; then
  echo "error: /key/delete returned HTTP ${code}: $(jq -r '.error.message // .detail // .' <<<"$json" 2>/dev/null | redact | cut -c1-300)" >&2
  exit 1
fi
deleted="$(jq -r '.deleted_keys | length' <<<"$json")"
rm -f "$key_file"
echo "revoked ${deleted} key(s) for ${APP}; removed ${key_file}"
