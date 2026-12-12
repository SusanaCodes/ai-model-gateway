#!/usr/bin/env bash
# Verify the restrictions on one application's key without calling Bedrock.
#
# Usage: scripts/keys/verify-app-key.sh <app-name>
#
# Checks, all using only the application's own key:
#   1. GET /v1/models lists exactly the shared alias (authenticated, no upstream)
#   2. a request for a model outside the key's list is rejected (no upstream)
#   3. management routes (/key/generate, /key/list, /key/info) are rejected
# Exit 0 if all pass, 1 otherwise. Never prints a key value.
set -euo pipefail
cd "$(dirname "$0")/../.."
# shellcheck source=scripts/keys/common.sh
source scripts/keys/common.sh

APP="${1:-}"
[[ -n "$APP" ]] || { echo "usage: $0 <app-name>" >&2; exit 2; }
check_app_name "$APP"
key_file="$(key_file_for "$APP")"
[[ -f "$key_file" ]] || { echo "error: no key file at ${key_file}" >&2; exit 2; }
hdr=""; tmp=""
trap 'rm -f "$tmp" "$hdr"' EXIT
hdr="$(auth_header_file "$(tr -d '\n' < "$key_file")")"
tmp="$(mktemp)"

status=0
pass() { echo "PASS  [$APP] $1"; }
fail() { echo "FAIL  [$APP] $1"; status=1; }
auth=(-H @"$hdr")
# A transport failure yields status 000, which no check accepts, so an
# unreachable gateway is reported as FAIL rather than aborting silently.
req() { curl -sS -o "$1" -w '%{http_code}' --max-time 30 "${@:2}" 2>/dev/null || true; }

# 1. models visible to the key
code="$(req "$tmp" "${auth[@]}" "${GATEWAY_BASE_URL}/v1/models")"
models="$(jq -r '.data[].id' "$tmp" 2>/dev/null | sort | tr '\n' ' ' | sed 's/ $//')"
if [[ "$code" == "200" && "$models" == "$MODEL_ALIAS" ]]; then
  pass "authenticated; /v1/models -> 200, visible models: ${models}"
else
  fail "/v1/models -> ${code}, visible models: '${models}' (expected exactly ${MODEL_ALIAS})"
fi

# 2. model outside the key's allow list
code="$(req "$tmp" "${auth[@]}" -H 'Content-Type: application/json' -X POST \
  "${GATEWAY_BASE_URL}/v1/chat/completions" \
  -d '{"model":"not-permitted-model","max_tokens":1,"messages":[{"role":"user","content":"x"}]}')"
msg="$(jq -r '.error.message // .detail // ""' "$tmp" 2>/dev/null | redact | cut -c1-140)"
if [[ "$code" =~ ^(401|403)$ ]]; then
  pass "request for non-permitted model rejected -> ${code} (${msg})"
else
  fail "request for non-permitted model -> ${code} (${msg})"
fi

# 3. management routes
for route in "POST /key/generate {}" "GET /key/list" "GET /key/info"; do
  method="${route%% *}"; rest="${route#* }"; path="${rest%% *}"; data="${rest#"$path"}"
  if [[ "$method" == "POST" ]]; then
    code="$(req "$tmp" "${auth[@]}" -H 'Content-Type: application/json' -X POST "${GATEWAY_BASE_URL}${path}" -d "${data# }")"
  else
    code="$(req "$tmp" "${auth[@]}" "${GATEWAY_BASE_URL}${path}")"
  fi
  if [[ "$code" =~ ^(401|403)$ ]]; then
    pass "${method} ${path} denied -> ${code}"
  else
    fail "${method} ${path} -> ${code} (expected 401 or 403)"
  fi
done

exit $status
