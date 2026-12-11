# Runbook: queue consumer fell behind

Use this runbook when an incident has the root cause "queue consumer fell behind".

## Steps

1. Compare the queue depth with the consumer rate.
2. Scale the consumers out, then drain the backlog.
3. Check for a poison message that blocks one partition.
