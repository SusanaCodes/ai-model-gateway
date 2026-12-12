# Runbook summariser client

Summarises a synthetic operational runbook using the gateway's `platform-model`
alias.

```bash
export RUNBOOK_SUMMARISER_API_KEY="$(cat ../../.keys/runbook-summariser.key)"
python3 summarise.py sample_runbook.md --timeout 60
```

The client receives only its own application key and has no access to the
gateway admin key or any cloud credential. Exit codes are documented in
`summarise.py`; exit 3 means the gateway rejected the key, exit 4 means the key
authenticated but the upstream model did not return a completion.
