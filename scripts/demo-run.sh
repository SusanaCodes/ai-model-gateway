#!/usr/bin/env bash
# End-to-end demonstration of application onboarding and credential lifecycle.
#
# Provisions a fresh key per application, verifies the restrictions on each,
# runs both clients, revokes the handover key, proves a completion with the
# revoked key is rejected while the summariser still receives completions with
# its original key, then revokes the summariser key. Prints one line per check
# with PASS, FAIL, BLOCKED or NOT VERIFIED. Never prints a key value, and never
# places a key in a process argument.
#
#   PASS          verified by execution
#   FAIL          executed and failed
#   BLOCKED       the gateway authenticated the request, but the upstream
#                 provider did not return a completion (external cause)
#   NOT VERIFIED  skipped
#
# Environment:
#   SKIP_UPSTREAM=1      skip the model-completion steps (upstream unavailable)
#   DEMO_FAIL_INJECT=1   abort deliberately after provisioning, to demonstrate
#                        that cleanup still revokes this run's keys
# Only keys created by this run are revoked at the end, including on abort.
# Exit 0 only if every non-BLOCKED check passed.
set -uo pipefail
cd "$(dirname "$0")/.."
# shellcheck source=scripts/keys/common.sh
source scripts/keys/common.sh
load_admin_key

HANDOVER=incident-handover
SUMMARISER=runbook-summariser
failures=0; blocked=0
pass() { echo "PASS     $1"; }
fail() { echo "FAIL     $1"; failures=$((failures+1)); }
block() { echo "BLOCKED  $1"; blocked=$((blocked+1)); }
nv() { echo "NOT VERIFIED  $1"; }
section() { echo; echo "== $1 =="; }
# curl prints 000 from -w on a transport failure; no check accepts that value.
http() { curl -s -o "$1" -w '%{http_code}' --max-time 60 "${@:2}" 2>/dev/null || true; }

admin_hdr="$(auth_header_file "$ADMIN_KEY")"; unset ADMIN_KEY
tmp="$(mktemp)"
created=()   # apps whose keys this run created and has not yet revoked
cleanup() {
  rm -f "$admin_hdr" "$tmp" "${hdr_h:-}" "${hdr_s:-}"
  for app in "${created[@]:-}"; do
    [[ -n "$app" && -f ".keys/${app}.key" ]] || continue
    if scripts/keys/revoke-app-key.sh "$app" >/dev/null 2>&1; then
      echo "CLEANUP  revoked remaining key for ${app}"
    else
      echo "CLEANUP  failed to revoke key for ${app}; revoke manually" >&2
    fi
  done
}
trap cleanup EXIT
# On a signal, clean up once and stop; do not fall through to later sections.
trap 'trap - EXIT; cleanup; exit 130' INT TERM
mark_revoked() { local keep=(); for a in "${created[@]}"; do [[ "$a" == "$1" ]] || keep+=("$a"); done; created=("${keep[@]:-}"); }

section "0. gateway reachable and upstream mode"
code="$(http "$tmp" "${GATEWAY_BASE_URL}/health/readiness")"
if [[ "$code" == "200" ]]; then pass "gateway readiness -> 200 $(jq -c '{status, db}' "$tmp")"; else fail "gateway readiness -> ${code}"; echo "stopping: gateway not ready"; exit 1; fi
upstream="$(curl -s --max-time 10 -H @"$admin_hdr" "${GATEWAY_BASE_URL}/v1/model/info" | jq -r '.data[] | select(.model_name=="'"$MODEL_ALIAS"'") | .litellm_params.model')"
case "$upstream" in
  openai/mock-*) mode=mock; echo "MODE     mock upstream (${upstream}): completions are deterministic fixtures, NOT a language model";;
  bedrock/*)     mode=bedrock; echo "MODE     bedrock upstream (${upstream})";;
  *)             mode=unknown; fail "could not determine upstream mode ('${upstream}')";;
esac

section "1. unauthenticated completion request rejected"
code="$(http "$tmp" -X POST "${GATEWAY_BASE_URL}/v1/chat/completions" -H 'Content-Type: application/json' \
  -d "{\"model\":\"${MODEL_ALIAS}\",\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}")"
if [[ "$code" == "401" ]] && jq -e '.error.message' "$tmp" >/dev/null 2>&1; then
  pass "POST /v1/chat/completions without a key -> 401 with error body"
else
  fail "unauthenticated request -> ${code} (expected 401 with error body; 000 means no HTTP response)"
fi

section "2. provision fresh application keys"
for app in "$HANDOVER" "$SUMMARISER"; do
  if out="$(scripts/keys/provision-app-key.sh "$app" 2>&1 | redact)"; then created+=("$app"); pass "$out"; else fail "provision ${app}: ${out}"; fi
done
[[ -f ".keys/${HANDOVER}.key" && -f ".keys/${SUMMARISER}.key" ]] || { echo "stopping: key provisioning failed"; exit 1; }
if [[ "${DEMO_FAIL_INJECT:-0}" == "1" ]]; then
  fail "DEMO_FAIL_INJECT=1: aborting deliberately after provisioning; cleanup must revoke both keys"
  exit 1
fi

section "3. verify key restrictions (no upstream calls)"
for app in "$HANDOVER" "$SUMMARISER"; do
  vrc=0; scripts/keys/verify-app-key.sh "$app" > "$tmp" 2>&1 || vrc=$?
  while IFS= read -r line; do
    case "$line" in PASS*) pass "${line#PASS  }";; FAIL*) fail "${line#FAIL  }";; *) echo "         $line";; esac
  done < <(redact < "$tmp")
  [[ $vrc -eq 0 ]] || fail "verify-app-key.sh ${app} exited ${vrc}"
done

# Run a client in an isolated environment and classify its exit code.
run_client() {  # label, KEY_VAR, key_file, command...
  local label="$1" var="$2" file="$3"; shift 3
  local out rc
  out="$(run_client_isolated "$var" "$file" "$@" 2>&1 | redact)"; rc=$?   # client's status, via pipefail
  case $rc in
    0) pass "${label}: completion received (exit 0)"; [[ "${show_body:-1}" == "1" ]] && echo "$out" | sed 's/^/           /' | head -30;;
    3) fail "${label}: application key rejected (exit 3): $(echo "$out" | tail -n1 | cut -c1-220)";;
    4) block "${label}: authenticated, no completion from upstream (exit 4): $(echo "$out" | tail -n1 | cut -c1-220)";;
    *) fail "${label}: exit ${rc}: $(echo "$out" | tail -n1 | cut -c1-220)";;
  esac
  return $rc
}

section "4. run the applications with their own keys"
if [[ "${SKIP_UPSTREAM:-0}" == "1" ]]; then
  nv "${HANDOVER}: skipped (SKIP_UPSTREAM=1)"; nv "${SUMMARISER}: skipped (SKIP_UPSTREAM=1)"; blocked=$((blocked+2))
else
  run_client "$HANDOVER" INCIDENT_HANDOVER_API_KEY ".keys/${HANDOVER}.key" python3 apps/incident-handover/handover.py apps/incident-handover/sample_incident.json --timeout 60 || true
  run_client "$SUMMARISER" RUNBOOK_SUMMARISER_API_KEY ".keys/${SUMMARISER}.key" python3 apps/runbook-summariser/summarise.py apps/runbook-summariser/sample_runbook.md --timeout 60 || true
fi

section "5. revoke the handover key only, then attempt a completion with it"
hdr_h="$(auth_header_file "$(tr -d '\n' < ".keys/${HANDOVER}.key")")"
if out="$(scripts/keys/revoke-app-key.sh "$HANDOVER" 2>&1 | redact)"; then mark_revoked "$HANDOVER"; pass "$out"; else fail "revoke: $out"; fi
code="$(http "$tmp" -X POST "${GATEWAY_BASE_URL}/v1/chat/completions" -H @"$hdr_h" -H 'Content-Type: application/json' \
  -d "{\"model\":\"${MODEL_ALIAS}\",\"max_tokens\":8,\"messages\":[{\"role\":\"user\",\"content\":\"x\"}]}")"
if [[ "$code" == "401" ]] && jq -e '.error.message' "$tmp" >/dev/null 2>&1; then
  pass "completion with revoked ${HANDOVER} key -> 401 with error body"
else
  fail "completion with revoked key -> ${code} (expected 401 with error body)"
fi
rm -f "$hdr_h"

section "6. summariser still works with its original key"
hdr_s="$(auth_header_file "$(tr -d '\n' < ".keys/${SUMMARISER}.key")")"
code="$(http "$tmp" -H @"$hdr_s" "${GATEWAY_BASE_URL}/v1/models")"
[[ "$code" == "200" && "$(jq -r '.data[].id' "$tmp" | tr '\n' ' ')" == "${MODEL_ALIAS} " ]] \
  && pass "${SUMMARISER} key accepted on GET /v1/models -> 200 (${MODEL_ALIAS})" || fail "${SUMMARISER} key on /v1/models -> ${code}"
rm -f "$hdr_s"
if [[ "${SKIP_UPSTREAM:-0}" == "1" ]]; then
  nv "${SUMMARISER}: completion after revocation of the other key skipped (SKIP_UPSTREAM=1)"
else
  show_body=0 run_client "${SUMMARISER} (second completion)" RUNBOOK_SUMMARISER_API_KEY ".keys/${SUMMARISER}.key" python3 apps/runbook-summariser/summarise.py apps/runbook-summariser/sample_runbook.md --timeout 60 || true
fi

section "7. revoke the summariser key (only this run's keys are touched)"
if out="$(scripts/keys/revoke-app-key.sh "$SUMMARISER" 2>&1 | redact)"; then mark_revoked "$SUMMARISER"; pass "$out"; else fail "revoke: $out"; fi
remaining="$(find .keys -type f -name '*.key' 2>/dev/null | wc -l | tr -d ' ')"
[[ "$remaining" == "0" ]] && pass "no key files left in .keys/" || fail "${remaining} key file(s) left in .keys/"

echo
echo "SUMMARY  mode=${mode} failures=${failures} blocked=${blocked}"
[[ $failures -eq 0 ]]
