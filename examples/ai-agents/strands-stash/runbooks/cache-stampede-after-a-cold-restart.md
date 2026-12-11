# Runbook: cache stampede after a cold restart

Use this runbook when an incident has the root cause "cache stampede after a cold restart".

## Steps

1. Confirm the cache hit rate dropped to zero.
2. Enable request coalescing, then warm the hottest keys before taking traffic.
3. Restart nodes in small batches, never all at once.
