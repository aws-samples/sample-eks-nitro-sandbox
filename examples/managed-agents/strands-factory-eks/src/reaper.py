# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Stop idle sandboxes and delete old ones.

Runs as a Deployment in the sandbox namespace and uses only the standard library, so
the image needs nothing added. Each pass reads the volume claims the sandbox class
made and compares their ``last-used`` annotation with the clock:

* idle for ``IDLE_SECONDS`` (default 1 hour): delete the pod, keep the claim.
* idle for ``TTL_SECONDS`` (default 5 days): delete the pod and the claim.

A claim with no annotation counts from its creation time. A pod newer than the annotation
counts from its own creation time, so a pod that is still starting is left alone. A pod with
no claim counts from its own creation time, and is deleted at the idle limit.
"""

from __future__ import annotations

import json
import logging
import os
import ssl
import sys
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone
from typing import Any

MANAGED_BY = "strands-factory-eks"
SELECTOR = f"app.kubernetes.io/managed-by={MANAGED_BY}"
LABEL_SESSION = f"{MANAGED_BY}/session"
ANNOTATION_LAST_USED = f"{MANAGED_BY}/last-used"

log = logging.getLogger("reaper")


def parse_time(value: str) -> float:
    return datetime.strptime(value, "%Y-%m-%dT%H:%M:%SZ").replace(tzinfo=timezone.utc).timestamp()


class Kube:
    """The three calls the reaper needs, against the in-cluster API."""

    def __init__(self, namespace: str) -> None:
        sa = "/var/run/secrets/kubernetes.io/serviceaccount"
        self.base = f"https://{os.environ['KUBERNETES_SERVICE_HOST']}:{os.environ['KUBERNETES_SERVICE_PORT']}/api/v1/namespaces/{namespace}"
        self.token_path = f"{sa}/token"  # re-read on every call: the token rotates
        self.ctx = ssl.create_default_context(cafile=f"{sa}/ca.crt")

    def _call(self, method: str, path: str) -> dict[str, Any]:
        with open(self.token_path) as f:
            token = f.read().strip()
        req = urllib.request.Request(self.base + path, method=method, headers={"Authorization": f"Bearer {token}"})
        with urllib.request.urlopen(req, context=self.ctx, timeout=20) as r:  # noqa: S310 - fixed https URL
            return json.load(r)

    def list(self, kind: str) -> list[dict[str, Any]]:
        return self._call("GET", f"/{kind}?labelSelector={SELECTOR}")["items"]

    def delete(self, kind: str, name: str) -> None:
        try:
            self._call("DELETE", f"/{kind}/{name}")
        except urllib.error.HTTPError as e:
            if e.code != 404:
                raise


def reap(kube: Any, now: float, idle: float, ttl: float, dry_run: bool = False) -> dict[str, list[str]]:
    """One pass. Returns the names it stopped and deleted."""
    claims = {c["metadata"]["labels"].get(LABEL_SESSION): c for c in kube.list("persistentvolumeclaims")}
    pods = {p["metadata"]["labels"].get(LABEL_SESSION): p for p in kube.list("pods")}
    done: dict[str, list[str]] = {"stopped": [], "deleted": []}

    for session in set(claims) | set(pods):
        claim, pod = claims.get(session), pods.get(session)
        meta = (claim or pod)["metadata"]
        try:
            last = parse_time(meta.get("annotations", {}).get(ANNOTATION_LAST_USED) or meta["creationTimestamp"])
        except ValueError:
            # One bad annotation must not stop the pass for every other session.
            log.warning("skip %s: last-used is not a UTC time like 2026-12-10T11:00:00Z", session)
            continue
        if pod is not None:
            # A pod that is newer than the annotation (a wake in progress) counts as use.
            last = max(last, parse_time(pod["metadata"]["creationTimestamp"]))
        last = min(last, now)  # a time in the future does not exempt a session
        age = now - last
        if claim is not None and age >= ttl:
            log.info("delete %s: idle %.0fs, past the %.0fs limit", session, age, ttl)
            if not dry_run:
                if pod is not None:
                    kube.delete("pods", pod["metadata"]["name"])
                kube.delete("persistentvolumeclaims", claim["metadata"]["name"])
            done["deleted"].append(session)
        elif pod is not None and age >= idle:
            log.info("stop %s: idle %.0fs, past the %.0fs limit", session, age, idle)
            if not dry_run:
                kube.delete("pods", pod["metadata"]["name"])
            done["stopped"].append(session)
    return done


def main() -> int:
    logging.basicConfig(level=logging.INFO, format="%(asctime)s %(message)s", stream=sys.stdout)
    idle = float(os.environ.get("IDLE_SECONDS", 3600))
    ttl = float(os.environ.get("TTL_SECONDS", 5 * 24 * 3600))
    interval = float(os.environ.get("INTERVAL_SECONDS", 60))
    dry = os.environ.get("DRY_RUN") == "1"
    kube = Kube(os.environ["NAMESPACE"])
    log.info("reaper up: stop after %.0fs idle, delete after %.0fs idle, every %.0fs", idle, ttl, interval)
    while True:
        try:
            reap(kube, time.time(), idle, ttl, dry)
        except Exception as e:  # noqa: BLE001 - keep running; the next pass retries
            log.error("pass failed: %s", e)
        time.sleep(interval)


if __name__ == "__main__":
    sys.exit(main())
