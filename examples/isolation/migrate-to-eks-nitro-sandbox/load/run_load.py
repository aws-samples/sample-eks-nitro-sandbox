#!/usr/bin/env python3.12
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Run the load test for one phase and store the raw samples.

For each noisy-neighbour level (none, low, high), each repetition and each script, it runs
hey inside the load generator pod against POST /run and saves hey's per-request CSV:

    results/raw/<phase>/<level>/<script>/rep-<NN>.csv

Run it once per source runtime (--phase kata-qemu, then --phase gvisor), migrate, then run it
a third time with --phase nitro-sandbox. Use the same other options every time. The options
are saved in results/raw/<phase>/config.json, and load/summarize.py refuses to compare
phases that ran with different ones.

The neighbour is a Deployment that stays at 0 replicas, and this script scales it to 1 only
while it measures. It scales it back to 0 when it ends, also after an error.
"""

import argparse
import csv
import io
import json
import re
import subprocess
import sys
import time
from pathlib import Path
from typing import Any

SCRIPTS = ["git-clone", "pip-install", "small-build", "file-write", "http-call"]
LEVELS = ["none", "low", "high"]
RUNTIME_CLASS = {"kata-qemu": "kata-qemu", "gvisor": "gvisor", "nitro-sandbox": "isolated-sandbox"}
URL = "http://tool-runner:8080/run"
# The token is a file in the load generator pod, so it is on no command line.
HEY_SHELL = (
    "exec hey -m POST -t 90 -T application/json "
    '-H "Authorization: Bearer $(cat /run/secrets/api/token)" -o csv "$@"'
)


NAMESPACE_RE = re.compile(r"^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$")


def kubectl(
    args: list[str], namespace: str, *, check: bool = True, timeout: int = 600
) -> subprocess.CompletedProcess[str]:
    """Run kubectl with a list of arguments and no shell. The namespace is checked first."""
    if not NAMESPACE_RE.fullmatch(namespace):
        sys.exit(f"'{namespace}' is not a valid namespace name")
    return subprocess.run(
        ["kubectl", "--namespace", namespace, *args],
        check=check,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def scale_neighbour(namespace: str, level: str, wait: int) -> None:
    """Make exactly the Deployment for this level run (none: no neighbour)."""
    for name in ("neighbour-low", "neighbour-high"):
        want = 1 if name == f"neighbour-{level}" else 0
        kubectl(["scale", f"deployment/{name}", f"--replicas={want}"], namespace)
    if level != "none":
        kubectl(["rollout", "status", f"deployment/neighbour-{level}", "--timeout=15m"], namespace)
        time.sleep(wait)  # let the neighbour reach its steady load


def hey(namespace: str, script: str, requests: int, concurrency: int) -> str:
    """One hey run inside the load generator. Returns hey's CSV text.

    The shell command is a fixed string. The values that change travel as arguments of the
    shell ("$@"), so none of them is parsed as shell syntax.
    """
    if script not in SCRIPTS:
        sys.exit(f"unknown script '{script}'")
    body = json.dumps({"script": script})
    args = [
        "exec", "deploy/loadgen", "--", "sh", "-c", HEY_SHELL, "sh",
        "-n", str(int(requests)), "-c", str(int(concurrency)), "-d", body, URL,
    ]  # fmt: skip
    return kubectl(args, namespace, timeout=1800).stdout


def count_rows(text: str) -> int:
    return sum(1 for _ in csv.DictReader(io.StringIO(text)))


def check_phase(namespace: str, phase: str) -> dict[str, Any]:
    """Refuse to run if the app is not on the runtime this phase names."""
    out = kubectl(
        ["get", "deployment/tool-runner", "-o", "jsonpath={.spec.template.spec.runtimeClassName}"],
        namespace,
    ).stdout.strip()
    if out != RUNTIME_CLASS[phase]:
        sys.exit(
            f"tool-runner uses runtimeClassName '{out}', but --phase {phase} needs "
            f"'{RUNTIME_CLASS[phase]}'"
        )
    kubectl(["rollout", "status", "deployment/tool-runner", "--timeout=10m"], namespace)
    pods = kubectl(
        ["get", "pods", "-l", "app.kubernetes.io/name=tool-runner", "-o", "json"], namespace
    ).stdout
    parsed: dict[str, Any] = json.loads(pods)
    return parsed


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--phase", required=True, choices=sorted(RUNTIME_CLASS))
    ap.add_argument("--namespace", default="tool-runner")
    ap.add_argument(
        "--out", default=str(Path(__file__).resolve().parent.parent / "results" / "raw")
    )
    ap.add_argument("--reps", type=int, default=10, help="repetitions per cell")
    ap.add_argument("--requests", type=int, default=20, help="requests per repetition")
    ap.add_argument("--concurrency", type=int, default=2, help="parallel requests, at most 4")
    ap.add_argument(
        "--warmup", type=int, default=5, help="discarded requests per cell before the reps"
    )
    ap.add_argument(
        "--settle", type=int, default=30, help="seconds to wait after the neighbour starts"
    )
    ap.add_argument("--levels", nargs="+", default=LEVELS, choices=LEVELS)
    ap.add_argument("--scripts", nargs="+", default=SCRIPTS, choices=SCRIPTS)
    args = ap.parse_args()
    if not 1 <= args.concurrency <= 4:
        sys.exit("--concurrency must be 1 to 4: the app runs at most 4 scripts at once")

    root = Path(args.out) / args.phase
    pods = check_phase(args.namespace, args.phase)
    root.mkdir(parents=True, exist_ok=True)
    (root / "config.json").write_text(
        json.dumps(
            {
                "reps": args.reps,
                "requests": args.requests,
                "concurrency": args.concurrency,
                "warmup": args.warmup,
                "levels": args.levels,
                "scripts": args.scripts,
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
    (root / "pod.json").write_text(json.dumps(pods, indent=2) + "\n", encoding="utf-8")

    try:
        for level in args.levels:
            scale_neighbour(args.namespace, level, args.settle)
            for script in args.scripts:
                hey(args.namespace, script, args.warmup, args.concurrency)
            for rep in range(1, args.reps + 1):
                for script in args.scripts:
                    text = hey(args.namespace, script, args.requests, args.concurrency)
                    target = root / level / script / f"rep-{rep:02d}.csv"
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_text(text, encoding="utf-8")
                    print(
                        f"{args.phase} {level} {script} rep {rep}: "
                        f"{count_rows(text)}/{args.requests} responses",
                        flush=True,
                    )
    finally:
        scale_neighbour(args.namespace, "none", 0)


if __name__ == "__main__":
    main()
