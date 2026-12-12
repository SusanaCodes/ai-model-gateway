# Shared helpers for application key management. Sourced, not executed.
# Nothing here prints a key value.

GATEWAY_BASE_URL="${GATEWAY_BASE_URL:-http://127.0.0.1:4000}"
MODEL_ALIAS="${MODEL_ALIAS:-platform-model}"
KEYS_DIR=".keys"

# Load the gateway admin key from .env without exporting anything else.
load_admin_key() {
  if [[ ! -f .env ]]; then
    echo "error: .env not found; run scripts/bootstrap-env.sh" >&2
    exit 2
  fi
  ADMIN_KEY="$(sed -n 's/^LITELLM_MASTER_KEY=//p' .env)"
  if [[ -z "$ADMIN_KEY" ]]; then
    echo "error: LITELLM_MASTER_KEY not set in .env" >&2
    exit 2
  fi
}

# Replace anything that looks like a gateway key in text before it is printed.
redact() {
  sed -E 's/sk-[A-Za-z0-9_-]{8,}/sk-<redacted>/g'
}

# Validate an application name: lowercase letters, digits and hyphens only.
check_app_name() {
  if [[ ! "$1" =~ ^[a-z0-9][a-z0-9-]{1,40}$ ]]; then
    echo "error: application name must match ^[a-z0-9][a-z0-9-]{1,40}$" >&2
    exit 2
  fi
}

key_file_for() { echo "${KEYS_DIR}/$1.key"; }

# Write an Authorization header to a private temp file and print its path.
# Callers pass it to curl as -H @"$file" so the token never appears in process
# arguments. The caller must remove the file (trap on EXIT).
auth_header_file() {
  local f
  f="$(mktemp "${TMPDIR:-/tmp}/gw-hdr.XXXXXX")"
  chmod 600 "$f"
  printf 'Authorization: Bearer %s\n' "$1" > "$f"
  echo "$f"
}

# Minimal environment for running an application client: PATH, HOME, locale,
# the gateway URL and exactly one key variable. Implemented as a subshell that
# unsets every other exported variable and then execs the client, so the key is
# never placed in any process's argument list (as `env VAR=value cmd` would).
run_client_isolated() {  # <KEY_VAR> <key_file> <command...>
  local var="$1" file="$2"; shift 2
  (
    keep_path="$PATH"; keep_home="${HOME:-/}"; keep_lang="${LANG:-C.UTF-8}"; keep_url="$GATEWAY_BASE_URL"
    for v in $(compgen -e); do unset "$v" 2>/dev/null || true; done
    export PATH="$keep_path" HOME="$keep_home" LANG="$keep_lang" GATEWAY_BASE_URL="$keep_url"
    IFS= read -r key < "$file"
    export "${var}=${key}"
    exec "$@"
  )
}
