#!/usr/bin/env python3
"""Runbook summariser client.

Reads a synthetic operational runbook (Markdown or plain text) and asks the
platform model, through the local gateway, for a short operator summary. The
client knows only the gateway URL, the shared model alias and its own
application key.

Standard library only. Python 3.12 or later.

Exit codes
  0  summary produced
  2  usage or configuration error
  3  application key rejected by the gateway (401/403)
  4  application key accepted, but no completion: upstream or gateway error
     (429, 5xx, or the gateway's own provider credentials rejected upstream)
  5  network error or timeout
  6  completion returned but empty or malformed
"""
from __future__ import annotations

import argparse
import json
import os
import re
import sys
import urllib.error
import urllib.request

MODEL_ALIAS = "platform-model"
KEY_ENV = "RUNBOOK_SUMMARISER_API_KEY"
DEFAULT_GATEWAY = "http://127.0.0.1:4000"
MAX_INPUT_CHARS = 20_000

SYSTEM_PROMPT = (
    "You summarise operational runbooks for on-call engineers. Produce plain text "
    "with three short sections titled Purpose, Preconditions and Steps, followed "
    "by a one-line Rollback note. Keep every step as an imperative sentence. Do "
    "not add information that is not in the runbook."
)


def redact(text: str) -> str:
    return re.sub(r"sk-[A-Za-z0-9_-]{8,}", "sk-<redacted>", text)


def fail(code: int, message: str) -> int:
    print(f"error: {redact(message)}", file=sys.stderr)
    return code


def call_gateway(gateway: str, api_key: str, runbook: str, timeout: float, max_tokens: int) -> dict:
    payload = {
        "model": MODEL_ALIAS,
        "temperature": 0,
        "max_tokens": max_tokens,
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": "Runbook:\n\n" + runbook},
        ],
    }
    req = urllib.request.Request(
        f"{gateway.rstrip('/')}/v1/chat/completions",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Authorization": f"Bearer {api_key}", "Content-Type": "application/json"},
        method="POST",
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read().decode("utf-8"))


def key_accepted_by_gateway(gateway: str, api_key: str, timeout: float) -> bool:
    """Confirm the application key itself is valid, using an authenticated endpoint
    that never reaches the upstream provider. Lets a 401 from the completion
    endpoint be attributed correctly: a rejected application key, or the gateway's
    own provider credentials being rejected upstream."""
    req = urllib.request.Request(
        f"{gateway.rstrip('/')}/v1/models",
        headers={"Authorization": f"Bearer {api_key}"},
    )
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            return resp.status == 200
    except (urllib.error.URLError, TimeoutError, OSError):
        return False


def main() -> int:
    parser = argparse.ArgumentParser(description="Summarise an operational runbook via the gateway.")
    parser.add_argument("runbook_file", help="path to a synthetic runbook (Markdown or text)")
    parser.add_argument("--gateway", default=os.environ.get("GATEWAY_BASE_URL", DEFAULT_GATEWAY))
    parser.add_argument("--timeout", type=float, default=60.0, help="request timeout in seconds")
    parser.add_argument("--max-tokens", type=int, default=300)
    args = parser.parse_args()

    api_key = os.environ.get(KEY_ENV, "").strip()
    if not api_key:
        return fail(2, f"{KEY_ENV} is not set; the application needs its own gateway key")
    try:
        with open(args.runbook_file, encoding="utf-8") as fh:
            runbook = fh.read()
    except OSError as exc:
        return fail(2, f"cannot read runbook file: {exc}")
    if not runbook.strip():
        return fail(2, "runbook file is empty")
    if len(runbook) > MAX_INPUT_CHARS:
        return fail(2, f"runbook exceeds {MAX_INPUT_CHARS} characters; split it first")

    try:
        body = call_gateway(args.gateway, api_key, runbook, args.timeout, args.max_tokens)
    except urllib.error.HTTPError as exc:
        detail = exc.read().decode("utf-8", errors="replace")[:400]
        try:
            detail = json.loads(detail).get("error", {}).get("message", detail)
        except (json.JSONDecodeError, AttributeError):
            pass
        detail = " ".join(str(detail).split())
        if exc.code in (401, 403):
            if key_accepted_by_gateway(args.gateway, api_key, args.timeout):
                return fail(4, f"authenticated at gateway, but upstream rejected the gateway's provider credentials (HTTP {exc.code}): {detail}")
            return fail(3, f"authentication rejected by gateway (HTTP {exc.code}): {detail}")
        return fail(4, f"authenticated, but no completion (HTTP {exc.code}): {detail}")
    except (urllib.error.URLError, TimeoutError, OSError) as exc:
        return fail(5, f"network error or timeout talking to {args.gateway}: {exc}")

    try:
        content = body["choices"][0]["message"]["content"].strip()
    except (KeyError, IndexError, TypeError, AttributeError) as exc:
        return fail(6, f"malformed completion: {exc}")
    if not content:
        return fail(6, "empty completion")

    usage = body.get("usage", {})
    print(content)
    print(
        f"model={body.get('model')} prompt_tokens={usage.get('prompt_tokens')} "
        f"completion_tokens={usage.get('completion_tokens')}",
        file=sys.stderr,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
