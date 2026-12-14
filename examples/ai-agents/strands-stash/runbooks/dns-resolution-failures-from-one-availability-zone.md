# Runbook: DNS resolution failures from one availability zone

Use this runbook when an incident has the root cause "DNS resolution failures from one availability zone".

## Steps

1. Run lookups from each availability zone.
2. Shift traffic away from the zone, then restart the resolver in it.
3. Open a case with the DNS owner.
