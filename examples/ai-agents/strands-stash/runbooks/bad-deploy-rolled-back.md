# Runbook: bad deploy rolled back

Use this runbook when an incident has the root cause "bad deploy rolled back".

## Steps

1. Find the deploy that started the errors.
2. Roll back to the previous build and hold new deploys for the service.
3. Open a follow-up to add the failing case to the pre-production tests.
