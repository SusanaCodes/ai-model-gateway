#!/usr/bin/env python3
"""Deterministic integration tests for the gateway, run against the mock upstream.

Asserts real HTTP status codes, response structure and client exit codes for
the application onboarding and credential lifecycle. Requires a running
gateway started with `scripts/gateway-up.sh mock` and a `.env` containing the
admin key. Needs no AWS credentials.

A connection failure is reported as an error, never as a passed rejection
check: every negative assertion requires an actual HTTP response with the
expected status and a reason in the body (`error.message` on LLM routes,
`detail` on management routes).

Run:  python3 tests/test_gateway_integration.py
"""
from __future__ import annotations

import json
import os
import pathlib
import re
import shutil
import stat
import subprocess
import sys
import time
import unittest
import urllib.error
import urllib.request

ROOT = pathlib.Path(__file__).resolve().parents[1]
GATEWAY = os.environ.get("GATEWAY_BASE_URL", "http://127.0.0.1:4000")
ALIAS = "platform-model"
EXPECTED_MODE = os.environ.get("GATEWAY_UPSTREAM_MODE", "mock")  # tests are written for mock
TIMEOUT = 30
KEY_RE = re.compile(r"sk-[A-Za-z0-9_-]{8,}")


class Response:
    def __init__(self, status: int, body: bytes):
        self.status = status
        self.body = body

    def json(self):
        return json.loads(self.body.decode("utf-8"))


def request(method: str, path: str, token: str | None = None, body: dict | None = None) -> Response:
    """Perform a request and always return an HTTP response; raise on transport failure."""
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Content-Type": "application/json"}
    if token:
        headers["Authorization"] = f"Bearer {token}"
    req = urllib.request.Request(f"{GATEWAY}{path}", data=data, headers=headers, method=method)
    try:
        with urllib.request.urlopen(req, timeout=TIMEOUT) as resp:
            return Response(resp.status, resp.read())
    except urllib.error.HTTPError as exc:
        with exc:
            return Response(exc.code, exc.read())


def admin_key() -> str:
    env_value = os.environ.get("LITELLM_MASTER_KEY")
    if env_value:
        return env_value
    for line in (ROOT / ".env").read_text().splitlines():
        if line.startswith("LITELLM_MASTER_KEY="):
            return line.split("=", 1)[1].strip()
    raise RuntimeError("admin key not found in LITELLM_MASTER_KEY or .env")


def run_script(*args: str) -> subprocess.CompletedProcess:
    return subprocess.run([str(ROOT / args[0]), *args[1:]], cwd=ROOT, capture_output=True, text=True, timeout=120)


def run_client(script: str, input_file: str, key_var: str, key: str) -> subprocess.CompletedProcess:
    """Run a client with a minimal environment: PATH and exactly one key variable."""
    env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin"), "LANG": "C.UTF-8", "GATEWAY_BASE_URL": GATEWAY, key_var: key}
    return subprocess.run([sys.executable, str(ROOT / script), str(ROOT / input_file), "--timeout", "60"],
                          cwd=ROOT, env=env, capture_output=True, text=True, timeout=120)


class GatewayLifecycleTest(unittest.TestCase):
    """One full onboarding and revocation cycle. Runs twice (see run_cycle callers)."""

    seen_keys: set[str] = set()      # every application key issued across cycles
    seen_aliases: set[str] = set()

    @classmethod
    def setUpClass(cls):
        cls.admin = admin_key()
        for _ in range(30):
            try:
                if request("GET", "/health/readiness").status == 200:
                    break
            except urllib.error.URLError:
                time.sleep(2)
        else:
            raise RuntimeError(f"gateway at {GATEWAY} not ready")
        info = request("GET", "/v1/model/info", cls.admin).json()
        cls.upstream = next(d["litellm_params"]["model"] for d in info["data"] if d["model_name"] == ALIAS)
        if EXPECTED_MODE == "mock" and not cls.upstream.startswith("openai/mock-"):
            raise RuntimeError(f"gateway is not in mock mode: {cls.upstream}")

    def setUp(self):
        self.aliases_created: list[str] = []
        self.files_created: list[pathlib.Path] = []
        self.addCleanup(self._cleanup_keys)

    # ---- helpers -------------------------------------------------------
    def _cleanup_keys(self):
        """Revoke only the keys this test created, by alias, even after a failure."""
        if self.aliases_created:
            request("POST", "/key/delete", self.admin, {"key_aliases": self.aliases_created})
        for f in self.files_created:      # only files this test created
            f.unlink(missing_ok=True)

    def _provision(self, app: str) -> str:
        proc = run_script("scripts/keys/provision-app-key.sh", app)
        self.assertEqual(proc.returncode, 0, f"provision {app}: {KEY_RE.sub('sk-<redacted>', proc.stderr)}")
        m = re.search(r"alias=(\S+)", proc.stdout)
        self.assertIsNotNone(m, "provision output must name the alias")
        self.aliases_created.append(m.group(1))
        key_file = ROOT / ".keys" / f"{app}.key"
        self.files_created.append(key_file)
        self.assertEqual(stat.S_IMODE(key_file.stat().st_mode), 0o600, "key file must be mode 600")
        key = key_file.read_text().strip()
        self.assertTrue(key.startswith("sk-"))
        self.assertNotIn(key, proc.stdout + proc.stderr, "provision output must not contain the key")
        return key

    def _assert_rejected(self, resp: Response, expected: int, what: str):
        """A rejection is a real HTTP response with the expected status and a reason
        in the body: LiteLLM uses {"error": {"message": ...}} on LLM routes and the
        FastAPI shape {"detail": ...} on management routes."""
        self.assertEqual(resp.status, expected, f"{what}: status {resp.status}, body {resp.body[:200]!r}")
        body = resp.json()
        if "error" in body:
            self.assertIn("message", body["error"], f"{what}: error object without message")
        else:
            self.assertIn("detail", body, f"{what}: rejection must carry an error object or detail")
            self.assertTrue(body["detail"], f"{what}: empty detail")

    def _assert_completion(self, body: dict):
        self.assertEqual(body["object"], "chat.completion")
        self.assertEqual(body["choices"][0]["finish_reason"], "stop")
        content = body["choices"][0]["message"]["content"]
        self.assertIsInstance(content, str)
        self.assertIn("prompt_tokens", body["usage"])
        # The gateway reports the alias as `model`; the mock's labels survive in
        # the content, the system fingerprint and the completion id.
        self.assertEqual(body["model"], ALIAS)
        if EXPECTED_MODE == "mock":
            self.assertIn("[MOCK UPSTREAM]", content, "mock responses must be labelled")
            self.assertEqual(body.get("system_fingerprint"), "mock-upstream-deterministic")
            self.assertTrue(body["id"].startswith("chatcmpl-mock-"))

    # ---- the cycle -------------------------------------------------------
    def run_cycle(self):
        # control key: pre-existing, not created by the demo scripts; must survive the run
        control_alias = f"control-{int(time.time())}"
        ctrl = request("POST", "/key/generate", self.admin,
                       {"key_alias": control_alias, "models": [ALIAS], "key_type": "llm_api", "duration": "1h"}).json()
        self.aliases_created.append(control_alias)
        control_key = ctrl["key"]

        with self.subTest("unauthenticated completion rejected"):
            resp = request("POST", "/v1/chat/completions", None,
                           {"model": ALIAS, "messages": [{"role": "user", "content": "x"}]})
            self._assert_rejected(resp, 401, "no key")

        handover_key = self._provision("incident-handover")
        summariser_key = self._provision("runbook-summariser")
        self.assertNotEqual(handover_key, summariser_key)
        with self.subTest("keys and aliases are fresh, not reused from an earlier cycle"):
            for key in (handover_key, summariser_key):
                self.assertNotIn(key, self.seen_keys)
                self.seen_keys.add(key)
            for alias in self.aliases_created[-2:]:
                self.assertNotIn(alias, self.seen_aliases)
                self.seen_aliases.add(alias)

        for name, key in (("handover", handover_key), ("summariser", summariser_key)):
            with self.subTest(f"{name} sees only the alias"):
                resp = request("GET", "/v1/models", key)
                self.assertEqual(resp.status, 200)
                self.assertEqual(sorted(m["id"] for m in resp.json()["data"]), [ALIAS])
            with self.subTest(f"{name} unauthorised model rejected"):
                resp = request("POST", "/v1/chat/completions", key,
                               {"model": "not-permitted-model", "max_tokens": 1, "messages": [{"role": "user", "content": "x"}]})
                self._assert_rejected(resp, 403, "unauthorised model")
                self.assertIn("not available for this API key", resp.json()["error"]["message"])
            with self.subTest(f"{name} denied on management routes"):
                self._assert_rejected(request("POST", "/key/generate", key, {}), 403, "/key/generate")
                self._assert_rejected(request("GET", "/key/list", key), 403, "/key/list")
                self._assert_rejected(request("GET", "/key/info", key), 403, "/key/info")
                self._assert_rejected(request("POST", "/key/delete", key, {"keys": [control_key]}), 403, "/key/delete")

        with self.subTest("handover client completes"):
            proc = run_client("apps/incident-handover/handover.py", "apps/incident-handover/sample_incident.json",
                              "INCIDENT_HANDOVER_API_KEY", handover_key)
            self.assertEqual(proc.returncode, 0, KEY_RE.sub("sk-<redacted>", proc.stderr))
            out = json.loads(proc.stdout)
            self.assertEqual(out["incident_id"], "INC-2048")
            for field in ("summary", "current_status", "actions_taken", "open_risks", "next_steps"):
                self.assertIn(field, out["handover"])
            if EXPECTED_MODE == "mock":
                self.assertIn("not a language model", out["handover"]["generated_by"])
            self.assertNotIn(handover_key, proc.stdout + proc.stderr)

        with self.subTest("summariser client completes"):
            proc = run_client("apps/runbook-summariser/summarise.py", "apps/runbook-summariser/sample_runbook.md",
                              "RUNBOOK_SUMMARISER_API_KEY", summariser_key)
            self.assertEqual(proc.returncode, 0, KEY_RE.sub("sk-<redacted>", proc.stderr))
            for section in ("Purpose", "Preconditions", "Steps", "Rollback"):
                self.assertIn(section, proc.stdout)
            if EXPECTED_MODE == "mock":
                self.assertIn("[MOCK UPSTREAM]", proc.stdout)
            self.assertNotIn(summariser_key, proc.stdout + proc.stderr)

        with self.subTest("raw completion structure"):
            resp = request("POST", "/v1/chat/completions", summariser_key,
                           {"model": ALIAS, "max_tokens": 8, "messages": [{"role": "user", "content": "x"}]})
            self.assertEqual(resp.status, 200)
            self._assert_completion(resp.json())

        with self.subTest("handover key revoked"):
            proc = run_script("scripts/keys/revoke-app-key.sh", "incident-handover")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertIn("revoked 1 key(s)", proc.stdout)
            self.assertFalse((ROOT / ".keys" / "incident-handover.key").exists())

        with self.subTest("completion with revoked key rejected"):
            resp = request("POST", "/v1/chat/completions", handover_key,
                           {"model": ALIAS, "max_tokens": 8, "messages": [{"role": "user", "content": "x"}]})
            self._assert_rejected(resp, 401, "revoked key")

        with self.subTest("summariser still completes with its original key"):
            proc = run_client("apps/runbook-summariser/summarise.py", "apps/runbook-summariser/sample_runbook.md",
                              "RUNBOOK_SUMMARISER_API_KEY", summariser_key)
            self.assertEqual(proc.returncode, 0, KEY_RE.sub("sk-<redacted>", proc.stderr))

        with self.subTest("summariser key revoked; control key untouched"):
            proc = run_script("scripts/keys/revoke-app-key.sh", "runbook-summariser")
            self.assertEqual(proc.returncode, 0, proc.stderr)
            self.assertEqual(request("GET", "/v1/models", summariser_key).status, 401)
            self.assertEqual(request("GET", "/v1/models", control_key).status, 200, "control key must survive demo cleanup")
            for f in self.files_created:
                self.assertFalse(f.exists(), f"{f.name} should have been removed by revocation")

        with self.subTest("control key deleted by admin"):
            resp = request("POST", "/key/delete", self.admin, {"key_aliases": [control_alias]})
            self.assertEqual(resp.status, 200)
            self.assertEqual(request("GET", "/v1/models", control_key).status, 401)

    def test_1_first_cycle(self):
        self.run_cycle()

    def test_2_second_cycle_with_fresh_keys(self):
        self.run_cycle()

    def test_3_client_exit_codes_without_gateway_access(self):
        proc = run_client("apps/incident-handover/handover.py", "apps/incident-handover/sample_incident.json",
                          "INCIDENT_HANDOVER_API_KEY", "sk-deliberately-invalid-key")
        self.assertEqual(proc.returncode, 3, "invalid key must exit 3")
        self.assertNotIn("Bearer", proc.stderr)
        env = {"PATH": os.environ.get("PATH", "/usr/bin:/bin")}
        proc = subprocess.run([sys.executable, str(ROOT / "apps/runbook-summariser/summarise.py"),
                               str(ROOT / "apps/runbook-summariser/sample_runbook.md")], env=env, capture_output=True, text=True)
        self.assertEqual(proc.returncode, 2, "missing key variable must exit 2")

    def test_4_mock_mode_receives_no_aws_credentials(self):
        if EXPECTED_MODE != "mock":
            self.skipTest("only meaningful in mock mode")
        if shutil.which("docker") is None:
            self.skipTest("docker CLI not on PATH; container environment cannot be inspected")
        proc = subprocess.run(["docker", "exec", "ai-gateway-litellm", "sh", "-c", "env | cut -d= -f1 | sort"],
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(proc.returncode, 0, f"docker exec failed: {proc.stderr.strip()}")
        names = set(proc.stdout.split())
        for forbidden in ("AWS_ACCESS_KEY_ID", "AWS_SECRET_ACCESS_KEY", "AWS_SESSION_TOKEN"):
            self.assertNotIn(forbidden, names, f"{forbidden} must not be present in mock mode")
        self.assertIn("GATEWAY_UPSTREAM_MODE", names)

    def test_5_mock_upstream_not_published_to_host(self):
        if EXPECTED_MODE != "mock":
            self.skipTest("only meaningful in mock mode")
        if shutil.which("docker") is None:
            self.skipTest("docker CLI not on PATH; container cannot be inspected")
        proc = subprocess.run(["docker", "inspect", "ai-gateway-mock-upstream", "--format", "{{json .HostConfig.PortBindings}}"],
                              capture_output=True, text=True, timeout=60)
        self.assertEqual(proc.returncode, 0, f"docker inspect failed: {proc.stderr.strip()}")
        self.assertIn(proc.stdout.strip(), ("{}", "null"), "mock-upstream must have no host port bindings")
        # Whatever answers on the host port, if anything, must not be the mock.
        try:
            with urllib.request.urlopen("http://127.0.0.1:8080/health", timeout=3) as resp:
                self.assertIsNone(resp.headers.get("X-Mock-Upstream"), "mock upstream reachable from the host")
                self.assertNotIn(b'"mode": "mock"', resp.read())
        except urllib.error.HTTPError as exc:
            with exc:
                self.assertIsNone(exc.headers.get("X-Mock-Upstream"), "mock upstream reachable from the host")
        except urllib.error.URLError:
            pass  # nothing listening: the expected case


if __name__ == "__main__":
    print(f"gateway={GATEWAY} expected_mode={EXPECTED_MODE}")
    unittest.main(verbosity=2)
