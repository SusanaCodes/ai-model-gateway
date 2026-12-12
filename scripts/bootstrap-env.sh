#!/usr/bin/env bash
# Create .env from .env.example with freshly generated secrets.
# Secret values are never printed. Refuses to overwrite an existing .env.
set -euo pipefail

# Octal permission bits of a file, on GNU (Linux) and BSD (macOS) stat.
file_mode() { stat -c '%a' "$1" 2>/dev/null || stat -f '%Lp' "$1"; }

cd "$(dirname "$0")/.."

if [[ -e .env ]]; then
  echo "error: .env already exists; remove it deliberately if you want new secrets" >&2
  exit 1
fi

umask 077
master_key="sk-$(openssl rand -hex 32)"
salt_key="sk-$(openssl rand -hex 32)"
db_password="$(openssl rand -hex 24)"

# Values reach awk through its environment, not its argument list, so the new
# secrets are never visible in `ps`.
MK="$master_key" SK="$salt_key" DBP="$db_password" awk '
  /^LITELLM_MASTER_KEY=/ { print "LITELLM_MASTER_KEY=" ENVIRON["MK"]; next }
  /^LITELLM_SALT_KEY=/   { print "LITELLM_SALT_KEY=" ENVIRON["SK"]; next }
  /^POSTGRES_PASSWORD=/  { print "POSTGRES_PASSWORD=" ENVIRON["DBP"]; next }
  { print }' .env.example > .env

echo "created .env (mode $(file_mode .env)) with generated secrets; values not displayed"
