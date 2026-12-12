#!/usr/bin/env bash
# Start the gateway in an explicitly selected upstream mode.
#
# Usage: scripts/gateway-up.sh bedrock | mock
#
#   bedrock  real upstream: AWS Bedrock via litellm/config.yaml. Requires a
#            current session in .env.aws (scripts/refresh-aws-credentials.sh).
#   mock     offline demonstration: deterministic mock upstream via
#            docker-compose.mock.yml and litellm/config.mock.yaml. Requires no
#            AWS credentials and receives none.
#
# Switching modes recreates the gateway container; the database is untouched.
# There is no automatic fallback between modes.
set -euo pipefail
cd "$(dirname "$0")/.."

MODE="${1:-}"
case "$MODE" in
  bedrock)
    FILES=(-f docker-compose.yml)
    [[ -f .env.aws ]] || echo "warning: .env.aws is missing; Bedrock requests will fail until scripts/refresh-aws-credentials.sh has run" >&2
    ;;
  mock)
    FILES=(-f docker-compose.yml -f docker-compose.mock.yml)
    ;;
  *) echo "usage: $0 bedrock|mock" >&2; exit 2 ;;
esac

echo "========================================================================"
if [[ "$MODE" == "mock" ]]; then
  echo "UPSTREAM MODE: mock  (deterministic synthetic fixtures; NOT a language model)"
else
  echo "UPSTREAM MODE: bedrock  (AWS Bedrock, $(grep -E '^\s+model:' litellm/config.yaml | awk '{print $2}') via $(grep -E 'aws_region_name' litellm/config.yaml | awk '{print $2}'))"
fi
echo "========================================================================"

docker compose "${FILES[@]}" up -d --wait --wait-timeout 180 --remove-orphans
docker compose ps --format 'table {{.Service}}\t{{.Status}}\t{{.Ports}}'

# Report what the gateway actually loaded, so the mode is evidenced, not assumed.
key="$(sed -n 's/^LITELLM_MASTER_KEY=//p' .env)"
hdr="$(mktemp)"; trap 'rm -f "$hdr"' EXIT; chmod 600 "$hdr"
printf 'Authorization: Bearer %s\n' "$key" > "$hdr"
upstream="$(curl -s --max-time 10 -H @"$hdr" http://127.0.0.1:4000/v1/model/info | jq -r '.data[] | select(.model_name=="platform-model") | .litellm_params.model')"
echo "gateway reports platform-model -> ${upstream}"
case "$MODE:$upstream" in
  mock:openai/mock-*|bedrock:bedrock/*) echo "mode confirmed";;
  *) echo "error: loaded upstream does not match the requested mode" >&2; exit 1;;
esac
