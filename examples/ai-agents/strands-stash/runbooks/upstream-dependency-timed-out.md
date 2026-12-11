# Runbook: upstream dependency timed out

Use this runbook when an incident has the root cause "upstream dependency timed out".

## Steps

1. Check the dependency's own status page and dashboards.
2. Open the circuit breaker so callers fail fast, then raise the timeout only if the dependency is healthy.
3. Page the dependency's on-call team with the failing request ids.
