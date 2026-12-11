"""Synthetic incident data for the sample, and the answers it is graded against.

The data is generated from a fixed seed, so every run of every pod sees the same
incidents and the same correct answers.
"""
import json
import random
from datetime import datetime, timedelta, timezone

SERVICES = ["checkout", "payments", "search", "catalog", "inventory", "identity",
            "shipping", "recommendations", "notifications", "reporting", "pricing", "ledger"]
SEVERITIES = ["P1", "P2", "P3", "P4"]
STATES = ["open", "mitigated", "resolved", "closed"]
CAUSES = [
    "connection pool exhausted after a config change",
    "cache stampede after a cold restart",
    "bad deploy rolled back",
    "expired TLS certificate on an internal endpoint",
    "disk full on a stateful node",
    "upstream dependency timed out",
    "queue consumer fell behind",
    "feature flag enabled for all traffic by mistake",
    "DNS resolution failures from one availability zone",
    "memory leak in a long running worker",
]
COUNT = 400
SEED = 20261208
START = datetime(2026, 9, 1, tzinfo=timezone.utc)


def incidents(count=COUNT, seed=SEED, first=1):
    rng = random.Random(seed)
    rows = []
    for number in range(first, first + count):
        opened = START + timedelta(minutes=rng.randint(0, 98 * 24 * 60))
        service = rng.choice(SERVICES)
        # Skew severity so one service clearly has the most P1 incidents.
        weights = [4, 6, 10, 10] if service != "ledger" else [9, 6, 8, 8]
        severity = rng.choices(SEVERITIES, weights)[0]
        cause = rng.choice(CAUSES)
        rows.append({
            "id": f"INC-{number:04d}",
            "service": service,
            "severity": severity,
            "state": rng.choice(STATES),
            "opened_at": opened.strftime("%Y-%m-%dT%H:%M:%SZ"),
            "owner": f"team-{rng.choice('abcdefgh')}",
            "region": rng.choice(["us-west-2", "us-east-1", "eu-west-1"]),
            "title": f"{service} {rng.choice(['latency', 'errors', 'timeouts', 'saturation'])} "
                     f"above threshold in {rng.choice(['one cell', 'two cells', 'all cells'])}",
            "root_cause": cause,
            "timeline": [
                {"at": (opened + timedelta(minutes=step * 7)).strftime("%H:%M"),
                 "note": rng.choice(["paged on call", "dashboards checked", "rollback considered",
                                     "customer impact confirmed", "mitigation applied",
                                     "metrics back to normal"])}
                for step in range(rng.randint(3, 6))
            ],
        })
    return rows


def answer():
    """The correct answer to the large-result question."""
    rows = incidents()
    counts = {}
    for row in rows:
        if row["severity"] == "P1":
            counts[row["service"]] = counts.get(row["service"], 0) + 1
    top = sorted(counts.items(), key=lambda item: (-item[1], item[0]))
    assert top[0][1] > top[1][1], "the generator must give one clear winner"
    service = top[0][0]
    latest = max((r for r in rows if r["severity"] == "P1" and r["service"] == service),
                 key=lambda r: r["opened_at"])
    return {"service": service, "p1_count": top[0][1], "incident": latest["id"],
            "root_cause": latest["root_cause"]}


if __name__ == "__main__":
    print(json.dumps(answer(), indent=2))
    print(len(json.dumps(incidents(), separators=(",", ":"))), "bytes compact")
