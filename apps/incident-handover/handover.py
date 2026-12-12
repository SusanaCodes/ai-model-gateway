#!/usr/bin/env python3
"""Incident handover client.

Reads synthetic incident information and asks the platform model, through the
local gateway, for a structured handover document. The client knows only the
gateway URL, the shared model alias and its own application key. It never sees
cloud credentials or the gateway admin key.

Standard library only. Python 3.12 or later.

Exit codes
  0  handover produced
  2  usage or configuration error
  3  application key rejected by the gateway (401/403)
  4  application key accepted, but no completion: upstream or gateway error
     (429, 5xx, or the gateway's own provider credentials rejected upstream)
  5  network error or timeout
  6  completion returned but could not be parsed into the expected structure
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
KEY_ENV = "INCIDENT_HANDOVER_API_KEY"
DEFAULT_GATEWAY = "http://127.0.0.1:4000"
REQUIRED_FIELDS = ("summary", "current_status", "actions_taken", "open_risks", "next_steps")

SYSTEM_PROMPT = (
    "You are an on-call engineer writing a shift handover. Respond with a single "
    "JSON object and nothing else, using exactly these keys: summary (string), "
    "current_status (string), actions_taken (array of strings), open_risks (array "
    "of strings), next_steps (array of strings). Be concise and factual; do not "
    "invent details that are not in the incident record."
)


def redact(text: str) -> str:
    """Remove anything that looks like a gateway key before it is printed."""
    return re.sub(r"sk-[A-Za-z0-9_-]{8,}", "sk-<redacted>", text)


def fail(code: int, message: str) -> int:
    print(f"error: {redact(message)}", file=sys.stderr)
    return code


def load_incident(path: str) -> dict:
    with open(path, encoding="utf-8") as fh:
        data = json.load(fh)
    if not isinstance(data, dict) or "incident_id" not in data:
        raise ValueError("incident file must be a JSON object with an incident_id")
    return data


def call_gateway(gateway: str, api_key: str, incident: dict, timeout: float, max_tokens: int) -> dict:
    payload = {
        "model": MODEL_ALIAS,
        "temperature": 0,
        "max_tokens": max_tokens,
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {"role": "user", "content": "Incident record:\n" + json.dumps(incident, indent=2)},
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


def extract_json(text: str) -> dict:
    text = text.strip()
    if text.startswith("```"):
        text = re.sub(r"^```(?:json)?\s*|\s*```$", "", text, flags=re.S)
    start, end = text.find("{"), text.rfind("}")
    if start < 0 or end < 0:
        raise ValueError("no JSON object in completion")
    return json.loads(text[start : end + 1])


def main() -> int:
    parser = argparse.ArgumentParser(description="Generate a structured incident handover via the gateway.")
    parser.add_argument("incident_file", help="path to a synthetic incident JSON file")
    parser.add_argument("--gateway", default=os.environ.get("GATEWAY_BASE_URL", DEFAULT_GATEWAY))
    parser.add_argument("--timeout", type=float, default=60.0, help="request timeout in seconds")
    parser.add_argument("--max-tokens", type=int, default=400)
    args = parser.parse_args()

    api_key = os.environ.get(KEY_ENV, "").strip()
    if not api_key:
        return fail(2, f"{KEY_ENV} is not set; the application needs its own gateway key")
    try:
        incident = load_incident(args.incident_file)
    except (OSError, ValueError, json.JSONDecodeError) as exc:
        return fail(2, f"cannot read incident file: {exc}")

    try:
        body = call_gateway(args.gateway, api_key, incident, args.timeout, args.max_tokens)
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
        content = body["choices"][0]["message"]["content"]
        handover = extract_json(content)
        missing = [f for f in REQUIRED_FIELDS if f not in handover]
        if missing:
            raise ValueError(f"missing fields: {', '.join(missing)}")
    except (KeyError, IndexError, TypeError, ValueError, json.JSONDecodeError) as exc:
        return fail(6, f"completion could not be parsed as a handover: {exc}")

    usage = body.get("usage", {})
    print(json.dumps({"incident_id": incident["incident_id"], "handover": handover}, indent=2))
    print(
        f"model={body.get('model')} prompt_tokens={usage.get('prompt_tokens')} "
        f"completion_tokens={usage.get('completion_tokens')}",
        file=sys.stderr,
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
