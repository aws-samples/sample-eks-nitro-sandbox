# Runbook: connection pool exhausted after a config change

Use this runbook when an incident has the root cause "connection pool exhausted after a config change".

## Steps

1. Check the pool size in the last config change.
2. Roll the config back, then restart the clients one cell at a time.
3. Compare active connections with the pool limit on the database dashboard.
