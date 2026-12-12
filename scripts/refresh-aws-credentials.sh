#!/usr/bin/env bash
# Export short-lived AWS session credentials for the gateway container.
#
# Reads the named AWS CLI profile (default: agenttrail), verifies the caller
# identity, then writes AWS_ACCESS_KEY_ID / AWS_SECRET_ACCESS_KEY /
# AWS_SESSION_TOKEN to .env.aws (mode 600, gitignored). No credential value is
# printed. Re-run whenever the session expires, then recreate the gateway in
# the explicit Bedrock mode (never `docker compose up` alone, which would
# silently drop a running mock override):
#   ./scripts/gateway-up.sh bedrock
set -euo pipefail

# Octal permission bits of a file, on GNU (Linux) and BSD (macOS) stat.
file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

cd "$(dirname "$0")/.."

PROFILE="${AWS_PROFILE_NAME:-agenttrail}"
OUT=".env.aws"

if ! identity="$(aws sts get-caller-identity --profile "$PROFILE" --output json 2>&1)"; then
  echo "error: AWS session for profile '$PROFILE' is not valid." >&2
  echo "  ${identity}" >&2
  echo "Authenticate with: aws login --profile $PROFILE" >&2
  exit 1
fi
echo "identity: $(jq -r '.Arn' <<<"$identity")"

# Export the session credentials in env format. The CLI emits `export K=V`
# lines; env_file wants plain K=V. Only the three credential variables are kept.
umask 077
tmp="$(mktemp "${OUT}.XXXXXX")"
trap 'rm -f "$tmp"' EXIT
aws configure export-credentials --profile "$PROFILE" --format env \
  | sed -nE 's/^export (AWS_ACCESS_KEY_ID|AWS_SECRET_ACCESS_KEY|AWS_SESSION_TOKEN)=/\1=/p' \
  > "$tmp"

for var in AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN; do
  if ! grep -q "^${var}=" "$tmp"; then
    rm -f "$tmp"
    echo "error: ${var} missing from exported credentials; the profile must yield session credentials" >&2
    exit 1
  fi
done
mv "$tmp" "$OUT"
trap - EXIT

expiry="$(aws configure export-credentials --profile "$PROFILE" --format process | jq -r '.Expiration // "unknown"')"
echo "wrote ${OUT} (mode $(file_mode "$OUT")); session expires at ${expiry}"
echo "next: ./scripts/gateway-up.sh bedrock"
