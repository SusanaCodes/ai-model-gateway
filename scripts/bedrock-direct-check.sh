#!/usr/bin/env bash
# Invoke Amazon Nova Lite directly through the Bedrock Converse API, bypassing
# the gateway. Confirms that the AWS identity, region, inference profile and
# model access work independently of LiteLLM. Uses a tiny prompt and max token
# limit to keep cost negligible.
#
# MODEL_ID may be a cross-region inference profile ID (prefix such as eu.) or a
# plain foundation model ID. For a profile, the destination regions are listed
# so data residency can be checked.
set -euo pipefail

PROFILE="${AWS_PROFILE_NAME:-agenttrail}"
REGION="${AWS_REGION_NAME:-eu-west-1}"
MODEL_ID="${BEDROCK_MODEL_ID:-eu.amazon.nova-lite-v1:0}"

echo "== identity =="
aws sts get-caller-identity --profile "$PROFILE" --output json | jq -r '"arn: \(.Arn)"'

if [[ "$MODEL_ID" =~ ^[a-z]{2,6}\. ]]; then
  echo "== inference profile (${REGION}) =="
  aws bedrock get-inference-profile --profile "$PROFILE" --region "$REGION" \
    --inference-profile-identifier "$MODEL_ID" --output json \
    | jq -r '"id: \(.inferenceProfileId)  type: \(.type)  status: \(.status)\ndestination regions: \([.models[].modelArn | capture("arn:aws:bedrock:(?<r>[a-z0-9-]+)::") | .r] | sort | join(", "))"'
else
  echo "== model availability (${REGION}) =="
  aws bedrock get-foundation-model --profile "$PROFILE" --region "$REGION" \
    --model-identifier "$MODEL_ID" --output json \
    | jq -r '.modelDetails | "id: \(.modelId)  name: \(.modelName)  inference: \(.inferenceTypesSupported | join(","))  status: \(.modelLifecycle.status)"'
fi

echo "== converse =="
aws bedrock-runtime converse --profile "$PROFILE" --region "$REGION" \
  --model-id "$MODEL_ID" \
  --messages '[{"role":"user","content":[{"text":"Reply with the single word: pong"}]}]' \
  --inference-config '{"maxTokens":16,"temperature":0}' \
  --output json \
  | jq -r '"stop: \(.stopReason)  tokens in/out: \(.usage.inputTokens)/\(.usage.outputTokens)  latency_ms: \(.metrics.latencyMs)\nreply: \(.output.message.content[0].text)"'
echo "PASS: direct Bedrock invocation succeeded"
