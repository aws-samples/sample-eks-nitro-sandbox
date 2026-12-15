# Runbook: disk full on a stateful node

Use this runbook when an incident has the root cause "disk full on a stateful node".

## Steps

1. Find the largest directories on the node.
2. Rotate or move the logs, then expand the volume.
3. Alarm at 80 percent disk use.
