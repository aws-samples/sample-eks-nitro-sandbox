# Runbook: expired TLS certificate on an internal endpoint

Use this runbook when an incident has the root cause "expired TLS certificate on an internal endpoint".

## Steps

1. Read the certificate expiry from the endpoint.
2. Reissue the certificate and reload the listeners.
3. Add the endpoint to the certificate expiry alarm.
