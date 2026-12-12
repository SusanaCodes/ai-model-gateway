#!/usr/bin/env bash
# Verify the local gateway: service health, network exposure, and one small
# chat completion through the shared alias `platform-model`.
# Prints no secret values.
set -euo pipefail

cd "$(dirname "$0")/.."

BASE="http://127.0.0.1:4000"
MODEL_ALIAS="${MODEL_ALIAS:-platform-model}"

if [[ ! -f .env ]]; then
  echo "error: .env not found; run scripts/bootstrap-env.sh" >&2
  exit 1
fi
# Load only the admin key; the value is never echoed.
LITELLM_MASTER_KEY="$(sed -n 's/^LITELLM_MASTER_KEY=//p' .env)"
if [[ -z "$LITELLM_MASTER_KEY" ]]; then
  echo "error: LITELLM_MASTER_KEY not set in .env" >&2
  exit 1
fi

hdr="$(mktemp)"; chmod 600 "$hdr"; trap 'rm -f "$hdr"' EXIT
printf 'Authorization: Bearer %s\n' "$LITELLM_MASTER_KEY" > "$hdr"
unset LITELLM_MASTER_KEY

status=0
pass() { echo "PASS  $1"; }
fail() { echo "FAIL  $1"; status=1; }

echo "== container state =="
docker compose ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}'

echo "== health endpoints (unauthenticated, no upstream calls) =="
code="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/health/liveliness")"
[[ "$code" == "200" ]] && pass "/health/liveliness -> $code" || fail "/health/liveliness -> $code"
body="$(curl -s "$BASE/health/readiness")"
code="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/health/readiness")"
[[ "$code" == "200" ]] && pass "/health/readiness -> $code $(echo "$body" | jq -c '{status, db}')" || fail "/health/readiness -> $code"

echo "== authentication enforced =="
code="$(curl -s -o /dev/null -w '%{http_code}' "$BASE/v1/models")"
[[ "$code" == "401" ]] && pass "unauthenticated /v1/models rejected -> $code" || fail "unauthenticated /v1/models -> $code (expected 401)"

echo "== upstream mode (as loaded by the gateway) =="
upstream="$(curl -s -H @"$hdr" "$BASE/v1/model/info" | jq -r '.data[] | select(.model_name=="'"$MODEL_ALIAS"'") | .litellm_params.model')"
case "$upstream" in
  openai/mock-*) echo "MODE  mock upstream (${upstream}); completions are deterministic fixtures, not a language model";;
  bedrock/*)     echo "MODE  bedrock upstream (${upstream})";;
  *)             echo "MODE  unknown upstream '${upstream}'";;
esac

echo "== model alias visible =="
models="$(curl -s -H @"$hdr" "$BASE/v1/models" | jq -r '.data[].id')"
if echo "$models" | grep -qx "$MODEL_ALIAS"; then pass "alias '$MODEL_ALIAS' listed; aliases: $(echo "$models" | tr '\n' ' ')"; else fail "alias '$MODEL_ALIAS' not listed; got: $(echo "$models" | tr '\n' ' ')"; fi

echo "== chat completion via gateway =="
resp="$(curl -s -w '\n%{http_code}' "$BASE/v1/chat/completions" \
  -H @"$hdr" \
  -H "Content-Type: application/json" \
  -d "{\"model\":\"$MODEL_ALIAS\",\"max_tokens\":16,\"temperature\":0,\"messages\":[{\"role\":\"user\",\"content\":\"Reply with the single word: pong\"}]}")"
code="$(echo "$resp" | tail -n1)"
json="$(echo "$resp" | sed '$d')"
if [[ "$code" == "200" ]]; then
  pass "chat completion -> 200 $(echo "$json" | jq -c '{model, reply: .choices[0].message.content, finish: .choices[0].finish_reason, usage: {prompt_tokens: .usage.prompt_tokens, completion_tokens: .usage.completion_tokens}}')"
else
  fail "chat completion -> $code $(echo "$json" | jq -c '.error.message // .' 2>/dev/null | cut -c1-300)"
fi

echo "== network exposure =="
lt="$(docker compose port litellm 4000)"
[[ "$lt" == "127.0.0.1:4000" ]] && pass "gateway published on $lt" || fail "gateway published on '$lt' (expected 127.0.0.1:4000)"
pg_ports="$(docker inspect ai-gateway-postgres --format '{{json .HostConfig.PortBindings}}')"
[[ "$pg_ports" == "{}" || "$pg_ports" == "null" ]] && pass "postgres has no published ports" || fail "postgres port bindings: $pg_ports"
# Host listeners: `ss` on Linux shows every socket to any user; `lsof` on macOS
# shows the Docker user-space proxy. Root-owned docker-proxy sockets are not
# visible to unprivileged lsof on Linux, hence the preference for ss.
listeners() {
  if command -v ss >/dev/null 2>&1; then
    ss -ltnH "sport = :$1" 2>/dev/null | awk '{print $4}'
  else
    (lsof -nP -iTCP:"$1" -sTCP:LISTEN 2>/dev/null || true) | awk 'NR>1{print $9}'
  fi | sort -u | tr '\n' ' '
}
listen4000="$(listeners 4000)"
if [[ -z "$listen4000" ]]; then
  echo "NOT VERIFIED  host listener for :4000 not visible to this user; the compose port binding above is the authoritative check"
elif ! echo "$listen4000" | grep -qE '(^|\s)(\*|0\.0\.0\.0|\[::\]):4000'; then
  pass "host listener for :4000 is loopback only ($listen4000)"
else
  fail "host listener for :4000 bound to all interfaces: $listen4000"
fi
listen5432="$(listeners 5432)"
[[ -z "$listen5432" ]] && pass "no host listener on :5432" || fail "host listener on :5432: $listen5432"

echo
[[ $status -eq 0 ]] && echo "RESULT: all checks passed" || echo "RESULT: one or more checks failed"
exit $status
