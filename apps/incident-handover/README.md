# Incident handover client

Generates a structured shift handover from a synthetic incident record using the
gateway's `platform-model` alias.

```bash
export INCIDENT_HANDOVER_API_KEY="$(cat ../../.keys/incident-handover.key)"
python3 handover.py sample_incident.json --timeout 60
```

The client receives only its own application key. It has no access to the
gateway admin key or any cloud credential, and it redacts anything that looks
like a key from error output. Exit codes are documented in `handover.py`; in
particular, exit 3 means the gateway rejected the key, while exit 4 means the
key authenticated but the upstream model did not return a completion.
