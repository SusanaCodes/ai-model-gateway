# Verification evidence

Date: 2026-12-12. Host: macOS on Apple Silicon (bash 3.2), Docker Desktop
29.0.1, Compose v2.40.3, AWS CLI 2.32.4, Python 3.14 for the clients and tests.
All output is sanitised: the AWS account number, IAM user name, access keys,
session tokens and gateway keys never appear; identifiers are replaced with
`<redacted>`.

Status key

| Status | Meaning |
|---|---|
| PASS | executed, outcome as required |
| FAIL | executed, outcome not as required |
| BLOCKED | executed; the gateway authenticated and forwarded the request, but the upstream provider refused it for a reason outside this repository (AWS account state) |
| NOT VERIFIED | not executed, or executed in a way that does not prove the claim |

Two distinctions run through this document. **Authentication versus
completion**: a request can be authenticated and authorised by the gateway and
still return no model output. **Mock versus real**: a completion from the mock
upstream proves gateway integration and client behaviour, never Bedrock
availability or model quality.

## 1. Acceptance criteria

The three ticket stages and their outcome. "Mode" says where the evidence was
produced.

| # | Criterion (stage 1: gateway) | Status | Mode |
|---|---|---|---|
| 1.1 | `.gitignore`, placeholder `.env.example`; secrets, keys, venvs, runtime artefacts ignored; rules verified before any secret existed | PASS | n/a |
| 1.2 | LiteLLM and PostgreSQL in Compose, pinned (now by digest), health checks, startup ordering | PASS | both |
| 1.3 | Gateway bound to `127.0.0.1:4000`; PostgreSQL port not published; persistent volume | PASS | both |
| 1.4 | Admin key separate from application credentials | PASS | both |
| 1.5 | One shared alias `platform-model` | PASS | both |
| 1.6 | Nova Lite in `eu-west-2` | NOT VERIFIED: account quotas in London are zero; upstream moved to the EU profile from `eu-west-1` with approval | bedrock |
| 1.7 | Short-lived AWS credentials with session token; no long-lived keys created | PASS | bedrock |
| 1.8 | AWS identity verified before any model request | PASS | bedrock |
| 1.9 | Repeatable direct Bedrock script | PASS (script); completion BLOCKED | bedrock |
| 1.10 | Direct Bedrock completion | BLOCKED | bedrock |
| 1.11 | Gateway completion via the alias | BLOCKED | bedrock |
| 1.12 | Sanitised evidence captured | PASS | both |
| 1.13 | No AWS infrastructure or IAM changes | PASS | bedrock |

| # | Criterion (stage 2: applications and keys) | Status | Mode |
|---|---|---|---|
| 2.1 | Two independent stdlib clients using the alias, explicit timeouts, exit codes, no secret logging | PASS | both |
| 2.2 | Clients receive only their own key | PASS | both |
| 2.3 | Repeatable provisioning via `POST /key/generate`; fresh keys per run | PASS | both |
| 2.4 | Keys restricted to the alias (verified) | PASS | both |
| 2.5 | Keys cannot perform administrative operations | PASS | both |
| 2.6 | Unauthenticated request rejected | PASS | both |
| 2.7 | Handover key revoked and then rejected | PASS | both |
| 2.8 | Summariser key remains valid on an authenticated non-Bedrock endpoint | PASS | both |
| 2.9 | Clients distinguish authentication success from completion success | PASS | both |
| 2.10 | Gitleaks workflow adapted from agenttrail; pins verified against upstream | PASS (file); remote run NOT VERIFIED | n/a |
| 2.11 | Local secret scanning | PASS | n/a |
| 2.12 | Mutable PostgreSQL tag replaced by exact version and digest | PASS | both |
| 2.13 | Credential refresh and recreation procedure documented | PASS | n/a |
| 2.14 | Real completions for both clients | BLOCKED | bedrock |

| # | Criterion (stage 3: offline mode and tests) | Status | Mode |
|---|---|---|---|
| 3.1 | Deterministic stdlib mock, minimum LiteLLM contract, separate override, alias unchanged, no client change, no AWS, port unpublished, no silent fallback, mode explicit, responses unmistakable | PASS | mock |
| 3.2 | Both services receive successful responses with independent keys | PASS | mock |
| 3.3 | Unauthenticated completion rejected | PASS | both |
| 3.4 | Unauthorised model rejected | PASS | both |
| 3.5 | Application keys cannot access administrative endpoints | PASS | both |
| 3.6 | Handover key revoked | PASS | both |
| 3.7 | Completion with the revoked key rejected | PASS | both |
| 3.8 | Summariser continues receiving successful responses with its original key | PASS (mock); NOT VERIFIED (bedrock: completion skipped) | mock |
| 3.9 | Only demonstration-generated keys cleaned up | PASS (control key test, mock); PASS (abort cleanup, both) | both |
| 3.10 | Second complete run with fresh keys | PASS (mock, full); PASS (bedrock, lifecycle only) | both |
| 3.11 | CI workflow for the deterministic tests, least privilege, pinned, timeouts, cleanup | PASS (file, YAML, local equivalent); remote run see section 12 | n/a |
| 3.14 | Mock demonstration reproducible from a clean checkout without AWS credentials or local state | PASS | mock |
| 3.12 | Mock mode requires and receives no AWS credentials | PASS | mock |
| 3.13 | No credentials in process arguments, logs or evidence | PASS | both |

## 2. Results by upstream mode

| Check | Bedrock mode | Mock mode |
|---|---|---|
| Health, loopback binding, PostgreSQL unpublished | PASS | PASS |
| Unauthenticated completion rejected (401, error body) | PASS | PASS |
| Fresh independent keys per run, alias-restricted, `llm_api` | PASS, two cycles | PASS, two cycles |
| Keys see only the alias; unauthorised model 403 | PASS | PASS |
| Keys denied on `/key/generate`, `/key/list`, `/key/info` | PASS | PASS |
| Keys denied on `/key/delete` of another key | NOT VERIFIED | PASS (tests) |
| Handover client completion (exit 0, structured) | BLOCKED (11:04 run, expired token); skipped in later runs | PASS |
| Summariser client completion (exit 0) | BLOCKED (11:04 run); skipped in later runs | PASS |
| Handover key revoked; completion with it rejected (401) | PASS | PASS |
| Summariser completes again with its original key | NOT VERIFIED (skipped) | PASS |
| Summariser key still accepted on `/v1/models` after the revocation | PASS | PASS |
| Pre-existing control key survives demo cleanup | NOT VERIFIED | PASS (tests) |
| Aborted run revokes its own keys | PASS | PASS |
| Integration test suite (5 tests) | not applicable | PASS |
| Real model output | BLOCKED | not applicable |
| No key in process arguments (sampled during a run) | not sampled | PASS, 0 of the 50 ms samples |

## 3. Bedrock account state (the blocker)

Account-level facts, all read-only queries on 2026-12-12:

- Identity: IAM user in the sandbox account, confirmed by the owner. Credentials
  are `ASIA`-prefixed session credentials with a session token; observed
  session lifetime 15 minutes. No `~/.aws/credentials` file exists.
- Model access for Nova Lite: `AUTHORIZED` and `AVAILABLE` in both `eu-west-2`
  and `eu-west-1`.
- Applied quotas in `eu-west-2`: all 53 "on-demand requests per minute" quotas
  are 0, including Nova Lite and Nova Micro; AWS defaults are 2,000 requests
  and 4,000,000 tokens per minute. None adjustable via the Service Quotas API;
  no quota change requests on record.
- Applied quotas in `eu-west-1` for the EU profile: 400 requests and 400,000
  tokens per minute; daily tokens at the AWS default (read 10:50 UTC).
- Re-read 17:44 UTC (follow-up ticket): the cross-region quotas for Nova Lite
  in `eu-west-1` now report 0 requests per minute, 0 tokens per minute and
  0 "max tokens per day" (the daily quota is not adjustable). This is
  consistent with the throttle message below and with a new-account
  verification hold. No quota change was requested.
- EU inference profile `eu.amazon.nova-lite-v1:0`: `SYSTEM_DEFINED`, `ACTIVE`,
  destinations `eu-central-1, eu-north-1, eu-west-1, eu-west-3` (read from the
  profile). London is neither a source nor a destination.

Every completion attempt, direct or via the gateway, in either region:

```
10:45Z  eu-west-2  direct   ThrottlingException: Too many tokens per day, please wait before trying again.
10:51Z  eu-west-1  direct   AccessDeniedException: Your account is currently being verified. Verification
                            normally takes less than 2 hours. [...] aws-verification@amazon.com
10:52Z  eu-west-1  direct   ThrottlingException: Too many tokens per day ...
10:52Z  eu-west-1  gateway  429 litellm.RateLimitError: BedrockException - Too many tokens per day ...
11:35Z  eu-west-1  direct   ThrottlingException: Too many tokens per day ...   (final review, fresh session)
11:35Z  eu-west-1  gateway  429 BedrockException - Too many tokens per day ...   (final review)
17:44Z  eu-west-1  direct   ThrottlingException: Too many tokens per day ...   (follow-up ticket, fresh session)
17:51Z  eu-west-1  direct   ThrottlingException: Too many tokens per day ...   (follow-up ticket, second re-check)
17:51Z  eu-west-1  gateway  429 litellm.RateLimitError: BedrockException - Too many tokens per day ...
                            "No fallback was attempted."
```

The follow-up re-check on 2026-12-12 at 17:44 UTC used a fresh 15-minute
session for the same sandbox identity; the inference profile was still
`ACTIVE` with the same four EU destinations, and the single direct
invocation (16 max tokens) was rejected before any tokens were generated.
Because the account hold persisted, the live Bedrock demonstration, the
live client runs and the Bedrock clean-checkout reproduction remain
BLOCKED and were not attempted; no mock result is reported as live.

The gateway log shows the signed request reaching
`bedrock-runtime.eu-west-1.amazonaws.com/model/eu.amazon.nova-lite-v1:0/converse`;
Bedrock, not the gateway, produced the error, and LiteLLM attempted no
fallback. No completion was returned by any attempt, so no inference tokens
were billed.

## 4. Security foundations and repository hygiene

```
IGNORED   .env  .env.aws  .env.local  .venv/x  secrets/k  keys/x.key  .keys/x.key  postgres-data/PG_VERSION  app.log
TRACKED   .env.example  .env.aws.example
$ ./scripts/bootstrap-env.sh
created .env (mode 600) with generated secrets; values not displayed
```

`git status --short --untracked-files=all` lists only the 30 intended files.
`.env` and `.env.aws` exist on disk with mode 600 and are not listed.
Attribution and tooling: no commit template, no Git hooks, no `core.hooksPath`,
tool attribution disabled; the only attribution-pattern matches in the tree are
the mock's "Not generated by a language model" labels and the factual
references "OpenAI-compatible" and `openssl`.

Secret scan (final review):

```
$ ./scripts/secret-scan.sh
gitleaks 8.30.1
== scan 1: files Git would commit (30 files) ==   INF no leaks found   PASS
== scan 2: full working tree, including gitignored files ==
INFO  findings in gitignored files only (expected): 3 in .env, 3 in .env.aws
```

CI pins checked against upstream: `gitleaks_8.30.1_linux_x64.tar.gz` SHA-256
`551f6fc8…` matches the published checksums; `actions/checkout` tag v7.0.1
resolves to commit `3d3c42e5…`, the pinned value.

## 5. Images and services

```
postgres:17.12-alpine            index sha256:69bacad2…  (same digest as the 17-alpine tag that day)
ghcr.io/berriai/litellm:v1.113.3 index sha256:64fa7b03…  runs as UID 65532
python:3.13.18-alpine            index sha256:b47659d2…  (mock upstream; runs as 65534, read-only FS)
```

Both modes report healthy for all services; the LiteLLM health check uses the
image's bundled Python because it ships no `curl` or `wget`. Compose rendering
in mock mode: gateway `env_file` absent, config mount `config.mock.yaml`,
`GATEWAY_UPSTREAM_MODE=mock`; mock service `ports: []`.

## 6. Mode selection evidence

```
$ ./scripts/gateway-up.sh mock
UPSTREAM MODE: mock  (deterministic synthetic fixtures; NOT a language model)
gateway reports platform-model -> openai/mock-deterministic-v1
mode confirmed
$ docker logs ai-gateway-mock-upstream | head -3
MOCK UPSTREAM MODE: deterministic synthetic fixtures on port 8080.
Responses are NOT generated by a language model and prove gateway
integration only, not Bedrock availability or model output quality.

$ ./scripts/gateway-up.sh bedrock
UPSTREAM MODE: bedrock  (AWS Bedrock, bedrock/eu.amazon.nova-lite-v1:0 via eu-west-1)
gateway reports platform-model -> bedrock/eu.amazon.nova-lite-v1:0
mode confirmed                       (mock container removed as an orphan)
```

Gateway container environment names: Bedrock mode `AWS_ACCESS_KEY_ID
AWS_REGION_NAME AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN`; mock mode none of
the three credential variables, `GATEWAY_UPSTREAM_MODE` present.

## 7. Mock mode: demonstration and tests (final review, 11:34 UTC)

```
$ ./scripts/demo-run.sh
PASS     gateway readiness -> 200 {"status":"healthy","db":"connected"}
MODE     mock upstream (openai/mock-deterministic-v1): completions are deterministic fixtures, NOT a language model
PASS     POST /v1/chat/completions without a key -> 401 with error body
PASS     issued key alias=incident-handover-20261212T113431Z-382190  models=platform-model  type=llm_api  expires=... file=.keys/incident-handover.key (mode 600)
PASS     issued key alias=runbook-summariser-20261212T113431Z-acac09 models=platform-model  type=llm_api  expires=... file=.keys/runbook-summariser.key (mode 600)
PASS     [incident-handover] authenticated; /v1/models -> 200, visible models: platform-model
PASS     [incident-handover] request for non-permitted model rejected -> 403 (The requested model 'not-permitted-model' is not available for this API key ...)
PASS     [incident-handover] POST /key/generate denied -> 403
PASS     [incident-handover] GET /key/list denied -> 403
PASS     [incident-handover] GET /key/info denied -> 403
PASS     [runbook-summariser] (same five checks)
PASS     incident-handover: completion received (exit 0)
           {"incident_id": "INC-2048", "handover": {"summary": "[MOCK] Synthetic handover for INC-2048. ...",
            ..., "generated_by": "mock-upstream deterministic fixture (not a language model)"}}
PASS     runbook-summariser: completion received (exit 0)
           [MOCK UPSTREAM] Deterministic synthetic response. Not generated by a language model.
           Purpose / Preconditions / Steps / Rollback, each line prefixed [MOCK]
PASS     revoked 1 key(s) for incident-handover; removed .keys/incident-handover.key
PASS     completion with revoked incident-handover key -> 401 with error body
PASS     runbook-summariser key accepted on GET /v1/models -> 200 (platform-model)
PASS     runbook-summariser (second completion): completion received (exit 0)
PASS     revoked 1 key(s) for runbook-summariser; removed .keys/runbook-summariser.key
PASS     no key files left in .keys/
SUMMARY  mode=mock failures=0 blocked=0          exit 0
process-argument samples containing a key (50 ms interval): 0
```

Second cycle: identical results; aliases `…T113432Z-9ea8e1` and
`…T113432Z-4308e4`; aliases shared with the first cycle: 0.

Aborted run (`DEMO_FAIL_INJECT=1`): both keys provisioned, deliberate FAIL,
`CLEANUP revoked remaining key for incident-handover`, `CLEANUP revoked
remaining key for runbook-summariser`, exit 1, key files remaining 0.

```
$ GATEWAY_UPSTREAM_MODE=mock python3 -W error::ResourceWarning tests/test_gateway_integration.py
test_1_first_cycle ... ok
test_2_second_cycle_with_fresh_keys ... ok
test_3_client_exit_codes_without_gateway_access ... ok
test_4_mock_mode_receives_no_aws_credentials ... ok
test_5_mock_upstream_not_published_to_host ... ok
Ran 5 tests   OK
```

Each cycle asserts: 401 with error body for no key; 200 and exactly
`["platform-model"]` on `/v1/models` per key; keys and aliases not seen in an
earlier cycle; 403 with a reason for an unauthorised model and for
`/key/generate`, `/key/list`, `/key/info` and `/key/delete` of another key;
client exit 0 with the required handover fields and the mock `generated_by`
label; completion body `object=chat.completion`, `finish_reason=stop`,
`model=platform-model`, `system_fingerprint=mock-upstream-deterministic`, id
prefix `chatcmpl-mock-`; 401 with error body for the revoked key; the
summariser still exiting 0 with its original key; the control key returning 200
after demo cleanup and 401 after the admin deletes it; `.keys/` empty.

`scripts/gateway-check.sh` in mock mode: all lines PASS, `MODE mock upstream`,
completion 200 with `[MOCK UPSTREAM]` content.

## 8. Bedrock mode: gateway-side evidence (final review, 11:35 UTC)

`scripts/gateway-check.sh`: health, authentication, alias and exposure lines
PASS; `MODE bedrock upstream (bedrock/eu.amazon.nova-lite-v1:0)`; completion
FAIL 429 `BedrockException - Too many tokens per day` (see section 3).

`SKIP_UPSTREAM=1 ./scripts/demo-run.sh`, two cycles: every lifecycle line
PASS as in section 7, the three completion steps `NOT VERIFIED (skipped)`,
`SUMMARY mode=bedrock failures=0 blocked=2`, exit 0. Aborted run: both keys
revoked by cleanup, key files remaining 0.

Earlier Bedrock-mode run with a lapsed session (11:04 UTC): both clients
exited 4 after confirming their keys against `/v1/models`; gateway log
`BedrockException ... The security token included in the request is expired`.
This is the authenticated-but-no-completion path working as designed.

## 9. Client error paths (no gateway, or an invalid key)

```
no key variable          -> exit 2  error: INCIDENT_HANDOVER_API_KEY is not set; ...
missing input file       -> exit 2  error: cannot read incident file: ...
unreachable gateway      -> exit 5  error: network error or timeout talking to http://127.0.0.1:9: ...
invalid application key  -> exit 3  error: authentication rejected by gateway (HTTP 401): Authentication Error, Invalid API key provided.
```

## 10. Final review: defects found and corrected

Own review of every source file, followed by an independent second review
with no knowledge of earlier conclusions. Neither found an authentication or
authorisation bypass, a false-positive rejection check, or any path by which
the mock could serve a Bedrock-mode request or vice versa. Defects corrected,
all re-verified by the runs in sections 7 and 8 (final re-run 11:45 UTC):

| Defect | Correction |
|---|---|
| Client isolation passed the key through the `env` command's argument list, visible to `ps` for an instant | Subshell clears the environment, exports the key, execs the client; sampled at 50 ms: 0 hits |
| Bootstrap passed the new admin key, salt key and database password as `sed` arguments | Values reach `awk` through its environment |
| `stat -f '%Lp'` is BSD-only; would misreport on Linux | GNU-first helper with BSD fallback |
| Transport failure inside `verify-app-key.sh` aborted without a FAIL line and the demonstration did not count it | Request helper reports `000`; demonstration checks the script's exit status |
| `curl ... \|\| echo 000` doubled the fallback status to `000000` | Rely on curl's own `000` |
| Ctrl-C ran cleanup and then continued with later sections against revoked keys, running cleanup twice | Signal trap cleans up once and exits 130 (SIGTERM verified on a live run: interrupted in section 3, both keys revoked once, no later section ran; SIGINT verified by minimal reproduction, since background jobs ignore it) |
| Two docker-dependent tests skipped, and so passed, whenever `docker exec` or `docker inspect` failed | Skip only when the docker CLI is absent; otherwise fail with the error |
| Bare `assert` guarding mock mode in the tests would vanish under `python3 -O` | Explicit `RuntimeError` |
| Test cleanup unlinked every `.keys/*.key`, destroying the only local copy of any unrelated live key | Unlinks only files the test created |
| A stale key file (gateway reset, alias deletion) blocked provisioning and could not be revoked | Revocation treats a 404 as already revoked and removes the stale file; verified live |
| Credential refresh left `.env.aws.XXXXXX` behind if the export failed, and told the operator to run `docker compose up -d litellm`, which would silently leave mock mode | Temp file trapped; instruction is `scripts/gateway-up.sh bedrock` |
| Mock could leave an unread body on a keep-alive connection, and a non-numeric `Content-Length` reset the connection | Body read or connection closed before any error response |
| `gateway-check.sh` would report a false FAIL on Linux where unprivileged `lsof` cannot see root's `docker-proxy` | Uses `ss` when present; reports NOT VERIFIED rather than FAIL when no listener is visible |
| Test suite did not assert fresh keys and aliases across cycles | Asserted |
| Evidence marked some Bedrock-mode rows PASS that had only run in mock mode | Section 2 states what ran in each mode; lifecycle-only rows then executed in Bedrock mode |
| README overstated where the admin key is read and which scripts print a mode line | Wording corrected |

Not run: shellcheck (not installed locally; a containerised run was not
permitted by the sandbox). Scripts were checked with `bash -n` and by reading.

Final re-run after all corrections (mock mode, 11:45 UTC): 5 tests OK with
warnings as errors; two demonstration cycles with 22 PASS lines each and 0
shared aliases; aborted run cleaned up both keys; stale key file recovered
with `HTTP 404 ... removed stale .keys/incident-handover.key`; gateway check
all PASS.

## 11. Clean-checkout reproduction (commit `689f16a`, 11:58 UTC)

Purpose: prove the committed repository reproduces the offline demonstration
with nothing but the README, on a host with no prior state for it.

Isolation: the original stack was stopped (`docker compose down`, volume kept)
so that no container was listening on port 4000 and no `ai-gateway-*`
container existed. The commit was cloned into an empty directory; the clone
contained no `.env`, `.env.aws` or `.keys/`. `COMPOSE_PROJECT_NAME` was set to
`ai-gateway-clean`, giving the clone its own network and database volume. All
three containers carried the compose project label `ai-gateway-clean` and the
clone's working directory.

Following the README quick start only:

```
./scripts/bootstrap-env.sh      created .env (mode 600) with generated secrets; values not displayed
./scripts/gateway-up.sh mock    UPSTREAM MODE: mock ... gateway reports platform-model -> openai/mock-deterministic-v1 ... mode confirmed
./scripts/demo-run.sh           cycle 1: 22 PASS, SUMMARY mode=mock failures=0 blocked=0, exit 0
./scripts/demo-run.sh           cycle 2: 22 PASS, SUMMARY mode=mock failures=0 blocked=0, exit 0
                                aliases shared between the two cycles: 0
GATEWAY_UPSTREAM_MODE=mock python3 -W error::ResourceWarning tests/test_gateway_integration.py
                                Ran 5 tests  OK
./scripts/secret-scan.sh        PASS no secrets in the tracked set (30 files); findings only in the clone's gitignored .env
```

The gateway container held one `AWS_*` variable, `AWS_REGION_NAME` from the
base Compose file, and none of the three credential variables. After the run
the clone's containers, network, volume and files were removed; the original
volume `ai-model-gateway_postgres-data` was untouched and the original stack
was restarted.

Findings from the reproduction, corrected in the documentation commit that
follows: Gitleaks was missing from the README prerequisites, and the
one-stack-per-host constraint (fixed container names, port 4000) was not
documented.

## 12. GitHub Actions

Not executed remotely: the repository has not been published (section 13).
Both workflows remain NOT VERIFIED as remote runs. There are no run URLs to
record. The local equivalents of both workflows pass (section 13).

## 13. Follow-up ticket: live Bedrock and remote CI verification (17:51 to 17:53 UTC)

Scope: verification and publication only. No functional change was made to
the repository in this ticket; the only commits are evidence and
documentation. Commit under test: `d920653`.

### 13.1 Outcome by task

| # | Task | Status | Evidence class |
|---|---|---|---|
| F1 | AWS authentication valid for the configured sandbox profile; short-lived credentials only | PASS | live AWS (read-only) |
| F2 | Bedrock verification hold and invocation restrictions resolved | FAIL: not resolved; external blocker | live AWS |
| F3 | Successful direct Bedrock invocation | BLOCKED | live AWS |
| F4 | Gateway started in explicit Bedrock mode, mode confirmed from the running gateway | PASS | live gateway |
| F5 | Successful gateway invocation through `platform-model` | BLOCKED (429 from Bedrock, no fallback) | live gateway |
| F6 | Handover client and runbook summariser return real model responses | BLOCKED, not attempted | none |
| F7 | Two full live demonstration cycles with fresh keys | BLOCKED, not attempted | none |
| F8 | Live: unauthenticated rejection, model restriction, privilege separation, targeted revocation | NOT RUN in this ticket (lifecycle-only Bedrock-mode runs exist in section 8) | none new |
| F9 | Live: summariser continues to complete after the handover key is revoked | BLOCKED, not attempted | none |
| F10 | Bedrock clean-checkout reproduction | NOT RUN (conditional on F3 to F7) | none |
| F11 | Gitleaks over full history and tracked files | PASS | local |
| F12 | Environment files, AWS credentials, admin and application keys excluded from Git | PASS | local |
| F13 | GitHub CLI authenticated as `SusanaCodes` | BLOCKED: stored token invalid; re-authentication needs the owner | local |
| F14 | Existence of `SusanaCodes/ai-model-gateway` checked before creating anything | PASS: does not exist | remote, read-only |
| F15 | Public repository created, `main` pushed, public access confirmed | BLOCKED by F13 | none |
| F16 | Both GitHub Actions workflows succeed remotely | NOT RUN (blocked by F15) | none |
| F17 | Deterministic integration tests run without AWS credentials | PASS locally; remote NOT RUN | local, mock |
| F18 | Deterministic mock demonstration, two cycles, and test suite (regression) | PASS | local, mock |

No live Bedrock completion exists anywhere in this document. Every successful
completion recorded here came from the mock upstream and is labelled as such.

### 13.2 AWS readiness (live, read-only except one 16-token invocation attempt)

```
profile                agenttrail (the only configured profile); no ~/.aws/credentials file
identity               arn:aws:iam::<redacted>:user/<redacted>      (aws sts get-caller-identity)
credential type        access key prefix ASIA, session token present, expiry 18:05Z (15-minute session)
inference profile      eu.amazon.nova-lite-v1:0  SYSTEM_DEFINED  ACTIVE
destination regions    eu-central-1, eu-north-1, eu-west-1, eu-west-3
applied quotas, eu-west-1, Amazon Nova Lite:
  Cross-region model inference requests per minute      0   (not adjustable)
  Cross-region model inference tokens per minute        0   (adjustable)
  Model invocation max tokens per day                   0   (not adjustable)
$ ./scripts/bedrock-direct-check.sh
== converse ==
An error occurred (ThrottlingException) when calling the Converse operation (reached max retries: 2):
Too many tokens per day, please wait before trying again.
```

No interactive sign-in was needed. No account, IAM user, access key, quota
request or other AWS resource was created or changed.

### 13.3 Gateway in Bedrock mode (live gateway, upstream refused)

```
$ ./scripts/refresh-aws-credentials.sh     wrote .env.aws (mode 600); session expires at 18:05Z
$ ./scripts/gateway-up.sh bedrock          gateway reports platform-model -> bedrock/eu.amazon.nova-lite-v1:0 ... mode confirmed
$ ./scripts/gateway-check.sh
PASS  /health/liveliness -> 200
PASS  /health/readiness -> 200 {"status":"healthy","db":"connected"}
PASS  unauthenticated /v1/models rejected -> 401
MODE  bedrock upstream (bedrock/eu.amazon.nova-lite-v1:0)
PASS  alias 'platform-model' listed; aliases: platform-model
FAIL  chat completion -> 429 "litellm.RateLimitError: BedrockException - {"message":"Too many tokens per day,
      please wait before trying again."} ... No fallback was attempted."
PASS  gateway published on 127.0.0.1:4000
PASS  postgres has no published ports
PASS  host listener for :4000 is loopback only
PASS  no host listener on :5432
RESULT: one or more checks failed
```

The mock container was not running during this check (removed as an orphan by
the Bedrock-mode start). Because both the direct and the gateway invocation
were refused, the live client runs, the two live demonstration cycles and the
Bedrock clean-checkout reproduction were not attempted. The stack was then
returned to mock mode, its state before this ticket.

### 13.4 Deterministic mock regression (local, 17:52 UTC)

```
$ ./scripts/gateway-up.sh mock     gateway reports platform-model -> openai/mock-deterministic-v1 ... mode confirmed
$ ./scripts/demo-run.sh            cycle 1: 22 PASS, SUMMARY mode=mock failures=0 blocked=0, exit 0
$ ./scripts/demo-run.sh            cycle 2: 22 PASS, SUMMARY mode=mock failures=0 blocked=0, exit 0
                                   aliases shared between the two cycles: 0; key files left in .keys/: 0
$ GATEWAY_UPSTREAM_MODE=mock python3 -W error::ResourceWarning tests/test_gateway_integration.py
                                   Ran 5 tests  OK   (includes test_4_mock_mode_receives_no_aws_credentials)
```

These are the same commands the `gateway-integration` workflow runs. They
are local results, not remote CI results.

### 13.5 Security verification (local)

```
$ gitleaks git . --log-opts="--all -m" --max-archive-depth 2 --redact --ignore-gitleaks-allow --no-banner
3 commits scanned.   no leaks found        (same command as the security-hygiene workflow)
$ ./scripts/secret-scan.sh
== scan 1: files Git would commit (30 files) ==   no leaks found   PASS
== scan 2: full working tree ==   findings in gitignored files only (expected): 3 in .env, 3 in .env.aws
git check-ignore      .env, .env.aws, .keys/<app>.key           all ignored
git log --all         paths ever committed matching env, key or credential patterns:
                      .env.example, .env.aws.example, scripts/refresh-aws-credentials.sh (placeholders and a script)
git grep              no gateway-key-shaped, AWS-access-key-shaped or 12-digit account strings in tracked files
git status            clean before the evidence commit
```

### 13.6 GitHub publication (blocked)

```
$ gh auth status
X Failed to log in to github.com account SusanaCodes (default)
- The token in default is invalid.
$ git ls-remote git@github.com:SusanaCodes/ai-model-gateway.git      (existing SSH key, authenticates as SusanaCodes)
ERROR: Repository not found.
$ curl https://api.github.com/repos/SusanaCodes/ai-model-gateway      (anonymous)
HTTP 404
```

The repository does not exist, publicly or privately. Creating it needs an
authenticated API session, and renewing the GitHub CLI token is an
interactive sign-in by the owner, who had no access to the second factor
during this ticket. No workaround was attempted. Nothing was created or
pushed; no remote is configured. The local `main` is ready to publish as is.

### 13.7 Manual actions that unblock the remainder

1. AWS: wait for, or ask AWS Support about, the new-account verification
   hold. The signal that it has cleared is a non-zero "Model invocation max
   tokens per day" quota for Amazon Nova Lite in `eu-west-1`, and
   `./scripts/bedrock-direct-check.sh` ending in `PASS`.
2. GitHub: `gh auth login -h github.com`, then confirm `gh auth status`
   shows `SusanaCodes`.
3. Then: `gh repo create SusanaCodes/ai-model-gateway --public --source . --remote origin --push`,
   and record the two workflow run URLs in section 12.
