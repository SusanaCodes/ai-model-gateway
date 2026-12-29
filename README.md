# AI Model Gateway

A small, verifiable reference implementation of centralised model access for
internal applications: one OpenAI-compatible endpoint, one shared model alias,
per-application credentials that can be revoked independently, and the cloud
provider credentials held only by the gateway.

Everything runs locally in Docker Compose. A deterministic offline mode
reproduces the full demonstration and test suite without any AWS credentials.

**Verified on 29 December 2026.** [Both GitHub Actions workflows passed](docs/verification.md#12-github-actions)
on `d0530bc`. The integration tests used the mock upstream. A live Amazon
Bedrock completion remains unverified.

- [The problem](#the-problem)
- [Architecture and trust boundaries](#architecture-and-trust-boundaries)
- [Quick start (no AWS credentials)](#quick-start-no-aws-credentials)
- [Upstream modes](#upstream-modes)
- [Application onboarding and revocation](#application-onboarding-and-revocation)
- [Bedrock mode](#bedrock-mode)
- [Security decisions and trade-offs](#security-decisions-and-trade-offs)
- [Verification evidence](#verification-evidence)
- [Limitations and production considerations](#limitations-and-production-considerations)
- [Repository layout](#repository-layout)

## The problem

Teams that call model APIs directly end up with provider credentials in many
places, no single point of authorisation or revocation, and application code
coupled to a specific provider and model ID. A gateway puts one trust boundary
between applications and providers: applications authenticate to the platform
with their own credential and ask for a capability by name; the platform
decides what that name resolves to and holds the provider credentials.

This repository demonstrates that pattern end to end with two synthetic
applications, an incident handover generator and a runbook summariser, and
proves the access controls with executable tests rather than description.

## Architecture and trust boundaries

```
  application client ──HTTP, app key──▶ LiteLLM Proxy (127.0.0.1:4000) ──▶ upstream
  knows: gateway URL,                   holds: admin key, provider           Bedrock (SigV4, short-lived
  alias "platform-model",               credentials, key store               session credentials)  or
  its own key                               │                                deterministic mock (offline)
                                            └──▶ PostgreSQL (Compose network only)
                                                 hashed keys, spend
```

| Boundary | What crosses it | What never crosses it |
|---|---|---|
| Application to gateway | alias, prompt, the application's own key | admin key, provider credentials, provider model IDs |
| Gateway to upstream | signed request to the configured model | application identity, application keys |
| Host to Compose network | port 4000 on loopback only | PostgreSQL (no published port), mock upstream (no published port) |

Three credential classes have independent lifecycles:

| Credential | Held by | Lifecycle |
|---|---|---|
| Gateway admin key (`LITELLM_MASTER_KEY`) | platform team, `.env` | generated once per environment; read only by the platform-side scripts and tests (key management, mode start, gateway check), never by the applications |
| Application keys | each application, `.keys/<app>.key` | issued per application, restricted to the alias, typed `llm_api`, time-limited, revoked individually |
| Provider credentials (AWS session) | gateway container only, `.env.aws` | short-lived `aws login` session, refreshed by script; rotation never touches application keys |

**Shared alias and upstream abstraction.** Applications reference
`platform-model` and nothing else. The alias resolves in gateway configuration
to a provider and model (`litellm/config.yaml`). Changing region, model or even
provider is a configuration change invisible to clients; this is what allowed
the upstream to move from London to the EU inference profile, and to a mock,
without touching either application.

Components: LiteLLM Proxy `v1.113.3` and PostgreSQL `17.12`, both pinned by
image digest; AWS Bedrock with Amazon Nova Lite as the real upstream; a
standard-library Python mock as the offline upstream. Clients and tests are
standard-library Python with no third-party dependencies.

## Quick start (no AWS credentials)

Requires Docker with Compose v2.24+, Python 3.12+, `jq`, `curl`, `openssl`,
and Gitleaks for `scripts/secret-scan.sh`. Tested on macOS (Apple Silicon,
bash 3.2) and reproduced on a clean checkout; the CI workflow runs the same
steps on Ubuntu.

Only one gateway stack can run per host: the services use fixed container
names (`ai-gateway-*`) and the gateway binds `127.0.0.1:4000`. To run a second
copy, for example a clean checkout, stop the first with `docker compose down`
(the database volume is kept) and give the second its own
`COMPOSE_PROJECT_NAME` so it gets its own volume.

```bash
./scripts/bootstrap-env.sh          # random admin key, salt key, DB password into .env (mode 600)
./scripts/gateway-up.sh mock        # start gateway + mock upstream; prints and confirms the mode
./scripts/demo-run.sh               # full onboarding and revocation demonstration
GATEWAY_UPSTREAM_MODE=mock python3 tests/test_gateway_integration.py
```

Expected: every demonstration line `PASS`, `SUMMARY  mode=mock failures=0
blocked=0`, and `OK` from the test suite. Mock completions are labelled
`[MOCK UPSTREAM]` throughout and are not model output.

## Upstream modes

| | Bedrock mode | Mock mode |
|---|---|---|
| Start | `./scripts/gateway-up.sh bedrock` | `./scripts/gateway-up.sh mock` |
| Compose files | `docker-compose.yml` | `docker-compose.yml` + `docker-compose.mock.yml` |
| Gateway config | `litellm/config.yaml` | `litellm/config.mock.yaml` |
| `platform-model` resolves to | `bedrock/eu.amazon.nova-lite-v1:0`, called from `eu-west-1` | `openai/mock-deterministic-v1` at `mock-upstream:8080` |
| AWS credentials | required in `.env.aws` | not required; the env file is removed from the container (`env_file: !reset`) |
| Responses | real model output | fixed synthetic fixtures |
| Proves | real provider integration | gateway integration, access control, key lifecycle, client behaviour |

The mode is selected only by the Compose files on the command line; the base
file alone is always Bedrock. There is no fallback in either direction: if
Bedrock is unavailable, Bedrock-mode requests fail and are reported as FAIL or
BLOCKED. `scripts/gateway-up.sh` prints the requested mode, then reads the
loaded upstream back from the gateway and exits non-zero if it does not match.
The mock prints a banner on start; `gateway-check.sh` and `demo-run.sh` print
a `MODE` line read from the running gateway, and the test suite refuses to run
in mock mode unless the gateway reports a mock upstream.

Mock responses cannot pass for model output: content starts with
`[MOCK UPSTREAM] Deterministic synthetic response. Not generated by a language
model.`, every fixture string is prefixed `[MOCK]`, the handover JSON carries
`generated_by: mock-upstream deterministic fixture (not a language model)`,
completion IDs start with `chatcmpl-mock-` and `system_fingerprint` is
`mock-upstream-deterministic`. The gateway reports the alias as `model` in both
modes, so that field alone does not identify the upstream.

## Application onboarding and revocation

| Step | Script | What it does |
|---|---|---|
| Issue | `scripts/keys/provision-app-key.sh <app>` | `POST /key/generate` with `models: [platform-model]`, `key_type: llm_api`, a unique alias and a 2 h lifetime. Writes `.keys/<app>.key` (mode 600). Refuses to overwrite. Never prints the key. |
| Verify | `scripts/keys/verify-app-key.sh <app>` | With only the application's key: `/v1/models` lists exactly the alias; a non-permitted model is rejected; `/key/generate`, `/key/list`, `/key/info` are denied. No upstream call. |
| Revoke | `scripts/keys/revoke-app-key.sh <app>` | `POST /key/delete` for exactly that key, then removes the file. |
| Demonstrate | `scripts/demo-run.sh` | Fresh keys for both applications, all checks above, both clients, revoke the handover key, prove a completion with it is rejected while the summariser still completes with its original key, revoke the summariser key. Only this run's keys are touched, including on abort (`DEMO_FAIL_INJECT=1` demonstrates this). `SKIP_UPSTREAM=1` skips completions when the provider is unavailable. |

The clients (`apps/incident-handover/handover.py`,
`apps/runbook-summariser/summarise.py`) receive one environment variable
holding their own key, use explicit timeouts, redact anything key-shaped from
error output, and map outcomes to exit codes: 0 completion, 2 configuration,
3 key rejected by the gateway, 4 key accepted but no completion (upstream
failure), 5 network, 6 malformed response. A 401 from the completion endpoint
is ambiguous, because the gateway also returns 401 when Bedrock rejects the
gateway's own credentials; the clients resolve it by re-checking their key
against `/v1/models`, which never reaches the provider. An upstream failure is
never reported as a completion.

`tests/test_gateway_integration.py` runs the lifecycle twice with fresh keys
and asserts HTTP status codes, body shapes and exit codes. A rejection counts
only when a real HTTP response with the expected status and a reason arrives;
a connection error is a test error. It also proves that a pre-existing key
survives demo cleanup, that application keys cannot delete other keys, that the
mock-mode gateway holds no AWS variables, and that the mock port is not
reachable from the host.

## Bedrock mode

Requires an AWS CLI profile that signs in with `aws login` (short-lived
credentials with a session token; no IAM access keys are created or used).
The scripts default to the profile name `agenttrail`; override with
`AWS_PROFILE_NAME`.

```bash
aws login --profile agenttrail                # browser sign-in
./scripts/refresh-aws-credentials.sh          # verifies identity, writes .env.aws (mode 600)
./scripts/gateway-up.sh bedrock
./scripts/bedrock-direct-check.sh             # identity, inference profile destinations, one 16-token completion
./scripts/gateway-check.sh                    # health, auth, alias, one 16-token completion, exposure
./scripts/demo-run.sh
```

When the session expires, Bedrock returns an authentication error through the
gateway and the clients exit 4. Re-run the refresh script and
`./scripts/gateway-up.sh bedrock`; the admin key, database and application
keys are unaffected.

**Region and data residency.** London (`eu-west-2`) was the first choice and
Nova Lite is served on demand there, but this account's applied Bedrock quotas
in London are zero for every model and are not adjustable through the Service
Quotas API. The gateway therefore uses the EU cross-region inference profile
from Ireland (`eu-west-1`). Its destination regions, read from the profile
itself, are Ireland, Paris, Frankfurt and Stockholm: processing stays in the
EU but is not UK-only. Switching back to London once quotas are raised is a
two-line change to `litellm/config.yaml` with no client impact. No automatic
regional failover is configured.

**Account state.** As last checked on 2026-12-12 at 17:51 UTC the sandbox
account is in AWS's new-account verification hold. Bedrock returns "Your account is currently
being verified" or daily-token throttling for every completion attempt, in
both regions. The gateway signs and delivers requests correctly; the upstream
declines them. Real model completions are therefore BLOCKED, not verified.

## Security decisions and trade-offs

| Decision | Rationale | Trade-off |
|---|---|---|
| Gateway on `127.0.0.1:4000` only; PostgreSQL and mock unpublished | Nothing reachable from the LAN | No TLS; local use only |
| Images pinned by digest | Reproducible, tamper-evident pulls on any architecture | Manual bumps for patches |
| Application keys `llm_api` and alias-restricted | Management routes return 403 by construction, not by role convention | Keys cannot inspect their own spend |
| Models defined in config, not the database | Alias mapping is reviewable in version control | Changes need a container recreate |
| Short-lived AWS sessions only | No long-lived keys to leak or rotate | Sessions expire within hours; manual refresh |
| Bearer tokens via header files, clients in an emptied environment | No token in any process argument list or inherited environment | Slightly more shell |
| Prompt and completion content excluded from gateway logs | Synthetic data here, but the default should be safe | Harder debugging |
| Admin sign-in throttled per source (`trusted_proxy_ranges: []`) | Clients connect directly, so the peer address is authoritative | Must change if a reverse proxy is added |
| Secret scanning locally and in CI, no allow-list | Findings in gitignored files prove the control; findings in tracked files fail | Occasional manual triage |

The [CI workflows](.github/workflows/) grant each job read access to repository
contents and pin actions to specific commits. The security job verifies the
Gitleaks binary against a pinned checksum. The integration job generates
temporary credentials and runs its cleanup step even if a test fails.

## Verification evidence

`docs/verification.md` records actual command output, sanitised of account
identifiers and credentials, with each claim marked PASS, FAIL, BLOCKED or
NOT VERIFIED and attributed to the upstream mode in which it was run. In
summary:

- Verified in both modes: network exposure, authentication enforcement, alias
  visibility, per-application key issuance, alias restriction, management
  route denial, targeted revocation with immediate effect, cleanup.
- Verified in mock mode only: successful completions for both applications,
  the summariser continuing after the handover key is revoked, two complete
  cycles with fresh keys, the full integration suite.
- Blocked (AWS account state): any real Bedrock completion, directly or via
  the gateway.
- GitHub Actions verified the secret scans and mock integration tests on
  the first push to `main`. See [the run details](docs/verification.md#12-github-actions).

## Limitations and production considerations

- **Mock mode is not evidence of provider integration or output quality.** It
  validates the gateway and clients against a fixed contract.
- **No tenant isolation claim.** Keys are restricted to an alias and denied
  management routes, but all applications share one gateway, one upstream
  identity and one database. Teams, budgets and rate limits are later work.
- **Local only.** No TLS, single replica, one stack per host (fixed container
  names and port), secrets in local files rather than a managed store, Admin
  UI reachable on loopback with the admin key.
- **Credential refresh is manual** and the gateway container must be
  recreated to pick up new AWS credentials.
- **Observability is minimal**: JSON logs with content suppressed; no tracing
  or dashboards.
- **Compliance is out of scope.** Data residency is documented as observed,
  not certified.

## Repository layout

| Path | Purpose |
|---|---|
| `docker-compose.yml`, `docker-compose.mock.yml` | Services; the override adds the mock and strips AWS credentials |
| `litellm/config.yaml`, `litellm/config.mock.yaml` | Alias to upstream mapping for each mode |
| `mock-upstream/server.py` | Deterministic OpenAI-compatible mock |
| `apps/incident-handover/`, `apps/runbook-summariser/` | Application clients with synthetic inputs |
| `scripts/bootstrap-env.sh`, `scripts/gateway-up.sh` | Local secrets; explicit mode start |
| `scripts/keys/` | Provision, verify, revoke application keys |
| `scripts/demo-run.sh`, `scripts/gateway-check.sh` | Demonstration and gateway checks |
| `scripts/refresh-aws-credentials.sh`, `scripts/bedrock-direct-check.sh` | Bedrock mode only |
| `scripts/secret-scan.sh`, `.github/workflows/` | Secret scanning and CI |
| `tests/test_gateway_integration.py` | Integration suite |
| `docs/verification.md` | Evidence |
| `.env.example`, `.env.aws.example` | Placeholder templates; real files are gitignored |
