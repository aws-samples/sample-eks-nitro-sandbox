# Runbook: feature flag enabled for all traffic by mistake

Use this runbook when an incident has the root cause "feature flag enabled for all traffic by mistake".

## Steps

1. List the flags changed in the last hour.
2. Turn the flag off, then confirm the error rate recovers.
3. Require a staged rollout for the flag.
