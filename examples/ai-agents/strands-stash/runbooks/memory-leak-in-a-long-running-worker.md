# Runbook: memory leak in a long running worker

Use this runbook when an incident has the root cause "memory leak in a long running worker".

## Steps

1. Graph worker memory over the last day.
2. Restart the workers in rolling batches.
3. Capture a heap profile before the restart.
