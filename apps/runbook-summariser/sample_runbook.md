# Runbook: Rotate the orders-api database password

Service: orders-api (synthetic example)
Owner: platform team
Last reviewed: 2026-11-30

## When to use
Quarterly rotation, or immediately after a suspected credential exposure.

## Preconditions
- You hold the `platform-operator` role in the sandbox account.
- No deployment of orders-api is in progress (check the deploy channel).
- The maintenance window has been announced if rotating outside business hours is not possible.

## Steps
1. Generate a new 32-character password with `openssl rand -base64 32` and store it in the secrets manager under `orders-api/db-password`, as a new version.
2. In the database, run `ALTER ROLE orders_api WITH PASSWORD '<new>'` from the bastion host.
3. Trigger a rolling restart of orders-api so pods pick up the new secret version.
4. Watch the orders-api error ratio for ten minutes. It must stay below 1%.
5. Disable the previous secret version after 24 hours.

## Rollback
Restore the previous secret version in the secrets manager and run the `ALTER ROLE` statement with the old password, then restart orders-api.
