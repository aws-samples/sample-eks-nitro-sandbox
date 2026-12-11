#!/usr/bin/env python3.12
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Measure one runtime with community tools, and the pod density of one node.

    python3 load/bench.py run --runtime kata-qemu --image <load-tools image by digest>
    python3 load/bench.py summarize

Every sandbox pod requests and limits 2 vCPU and 4 GiB, like the app pod. The tests, in order:

    guest    nproc, MemTotal and the pod cgroup limits, seen inside the pod
    cpu      sysbench cpu, 1, 2 and 4 threads, 10 s each (events/s, higher is better)
    disk     fio, direct I/O on a 40 GiB file, 4 jobs of 15 s (IOPS and MiB/s, higher is better)
    net      iperf3 between two pods of the runtime, 10 s, both ways (Gbit/s, higher is better)
    start    a new sandbox pod with the image on the node, create to Ready (ms, lower is better)
    density  pods added one by one until one is not Ready, up to 40 (pods per node, higher better)

Each test runs --reps times. Raw output goes to results/raw/bench/<runtime>/, and summarize writes
one CSV per table to results/out/. kubectl runs with a list of arguments and no shell.
"""

import argparse
import csv
import json
import re
import subprocess
import sys
import threading
import time
from pathlib import Path
from typing import Any

RUNTIME_CLASS = {"kata-qemu": "kata-qemu", "gvisor": "gvisor", "nitro-sandbox": "isolated-sandbox"}
POOL = {"kata-qemu": "kata", "gvisor": "gvisor", "nitro-sandbox": "nitro"}
NITRO_ANNOTATIONS = {
    **{
        f"sandbox.amazonaws.com/{name}": "disabled"
        for name in (
            "ingress-bandwidth",
            "egress-bandwidth",
            "ingress-packets-per-second",
            "egress-packets-per-second",
            "dns-packets-per-second",
            "overlay-disk-bandwidth",
            "overlay-disk-iops",
            "log-bandwidth",
        )
    },
    "sandbox.amazonaws.com/conntrack-limit": "65536",
}
THREADS = [1, 2, 4]
FIO_JOBS = {
    "randread-4k": ["--rw=randread", "--bs=4k", "--iodepth=32"],
    "randwrite-4k": ["--rw=randwrite", "--bs=4k", "--iodepth=32"],
    "seqread-1m": ["--rw=read", "--bs=1m", "--iodepth=8"],
    "seqwrite-1m": ["--rw=write", "--bs=1m", "--iodepth=8"],
}
FIO_FILE = "/scratch/fio.dat"
FIO_SIZE = "40g"
MAX_PODS = 40
# A writable scratch directory for iperf3 (the root file system is read-only). TMPDIR points to it.
TMP_MOUNT = "/bench-tmp"
ROOT = Path(__file__).resolve().parent.parent / "results"
NAME_RE = re.compile(r"^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$")


Completed = subprocess.CompletedProcess[str]


def say(message: str) -> None:
    """Write one line to stdout and flush it, so a log reader sees it at once."""
    sys.stdout.write(message + "\n")
    sys.stdout.flush()


def aws(args: list[str], *, timeout: int = 120) -> Completed:
    """Run the AWS CLI with a list of arguments and no shell. It never raises on a failed call."""
    return subprocess.run(
        ["/usr/bin/env", "aws", *args], capture_output=True, text=True, check=False, timeout=timeout
    )


def kubectl(
    args: list[str],
    namespace: str,
    *,
    stdin: str | None = None,
    check: bool = True,
    timeout: int = 900,
) -> Completed:
    if not NAME_RE.fullmatch(namespace):
        sys.exit(f"'{namespace}' is not a valid namespace name")
    return subprocess.run(
        ["/usr/bin/env", "kubectl", "--namespace", namespace, *args],
        input=stdin,
        check=check,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def pod_manifest(
    name: str,
    runtime: str,
    image: str,
    role: str,
    scratch_gib: int = 0,
) -> dict[str, Any]:
    """A pod of the runtime on its node pool. It is idle, or the iperf3 server for that role."""
    command = ["iperf3", "-s"] if role == "bench-server" else ["sleep", "infinity"]
    mounts: list[dict[str, Any]] = [{"name": "tmp", "mountPath": TMP_MOUNT}]
    volumes: list[dict[str, Any]] = [{"name": "tmp", "emptyDir": {"sizeLimit": "256Mi"}}]
    storage = 1
    if scratch_gib:
        mounts.append({"name": "scratch", "mountPath": "/scratch"})
        volumes.append({"name": "scratch", "emptyDir": {"sizeLimit": f"{scratch_gib}Gi"}})
        storage += scratch_gib
    resources = {"cpu": "2", "memory": "4Gi", "ephemeral-storage": f"{storage}Gi"}
    spec: dict[str, Any] = {
        "automountServiceAccountToken": False,
        "enableServiceLinks": False,
        "terminationGracePeriodSeconds": 1,
        "nodeSelector": {"pool": POOL[runtime]},
        "securityContext": {
            "runAsNonRoot": True,
            "runAsUser": 10001,
            "runAsGroup": 10001,
            "fsGroup": 10001,
            "seccompProfile": {"type": "RuntimeDefault"},
        },
        "containers": [
            {
                "name": "main",
                "image": image,
                "imagePullPolicy": "IfNotPresent",
                "command": command,
                "securityContext": {
                    "allowPrivilegeEscalation": False,
                    "readOnlyRootFilesystem": True,
                    "runAsNonRoot": True,
                    "capabilities": {"drop": ["ALL"]},
                },
                "resources": {"requests": resources, "limits": resources},
                "env": [{"name": "TMPDIR", "value": TMP_MOUNT}],
                "volumeMounts": mounts,
            }
        ],
        "volumes": volumes,
    }
    metadata: dict[str, Any] = {
        "name": name,
        "labels": {"app.kubernetes.io/part-of": "tool-runner", "tool-runner/role": role},
    }
    spec["runtimeClassName"] = RUNTIME_CLASS[runtime]
    if runtime == "nitro-sandbox":
        metadata["annotations"] = NITRO_ANNOTATIONS
    return {"apiVersion": "v1", "kind": "Pod", "metadata": metadata, "spec": spec}


def network_policy() -> dict[str, Any]:
    """Allow only bench clients to reach the iperf3 server on port 5201."""
    port = [{"port": 5201, "protocol": "TCP"}]
    return {
        "apiVersion": "networking.k8s.io/v1",
        "kind": "List",
        "items": [
            {
                "apiVersion": "networking.k8s.io/v1",
                "kind": "NetworkPolicy",
                "metadata": {"name": "bench-server"},
                "spec": {
                    "podSelector": {"matchLabels": {"tool-runner/role": "bench-server"}},
                    "policyTypes": ["Ingress"],
                    "ingress": [
                        {
                            "from": [
                                {
                                    "podSelector": {
                                        "matchLabels": {"tool-runner/role": "bench-client"}
                                    }
                                }
                            ],
                            "ports": port,
                        }
                    ],
                },
            },
            {
                "apiVersion": "networking.k8s.io/v1",
                "kind": "NetworkPolicy",
                "metadata": {"name": "bench-client"},
                "spec": {
                    "podSelector": {"matchLabels": {"tool-runner/role": "bench-client"}},
                    "policyTypes": ["Egress"],
                    "egress": [
                        {
                            "to": [
                                {
                                    "podSelector": {
                                        "matchLabels": {"tool-runner/role": "bench-server"}
                                    }
                                }
                            ],
                            "ports": port,
                        }
                    ],
                },
            },
        ],
    }


def create(ns: str, manifest: dict[str, Any]) -> None:
    kubectl(["apply", "-f", "-"], ns, stdin=json.dumps(manifest))


def delete_role(ns: str, role: str) -> None:
    kubectl(["delete", "pod", "-l", f"tool-runner/role={role}", "--wait=true", "--timeout=10m"], ns)


def wait_ready(ns: str, name: str, timeout: int = 600) -> None:
    kubectl(
        ["wait", "--for=condition=Ready", f"pod/{name}", f"--timeout={timeout}s"],
        ns,
        timeout=timeout + 30,
    )


def exec_ready(ns: str, name: str, timeout: int = 300) -> None:
    """A new node can refuse exec for a short time (kubelet TLS), so try until it works."""
    deadline = time.monotonic() + timeout
    while kubectl(["exec", name, "--", "true"], ns, check=False).returncode != 0:
        if time.monotonic() > deadline:
            sys.exit(f"kubectl exec into {name} did not work in {timeout} s")
        time.sleep(5)


def exec_in(ns: str, name: str, cmd: list[str], timeout: int = 900) -> str:
    return kubectl(["exec", name, "--", *cmd], ns, timeout=timeout).stdout


def write(path: Path, text: str) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text, encoding="utf-8")


def guest(ns: str, name: str, out: Path) -> None:
    script = (
        'echo "nproc $(nproc)"; grep MemTotal /proc/meminfo; '
        'echo "cpu.max $(cat /sys/fs/cgroup/cpu.max 2>/dev/null)"; '
        'echo "memory.max $(cat /sys/fs/cgroup/memory.max 2>/dev/null)"; uname -r'
    )
    write(out / "guest.txt", exec_in(ns, name, ["sh", "-c", script]))


def cpu(ns: str, name: str, out: Path, reps: int) -> None:
    for threads in THREADS:
        for rep in range(1, reps + 1):
            text = exec_in(
                ns, name, ["sysbench", "cpu", f"--threads={threads}", "--time=10", "run"]
            )
            write(out / "cpu" / f"threads-{threads}" / f"rep-{rep:02d}.txt", text)
            say(f"cpu threads {threads} rep {rep}")


def disk(ns: str, name: str, out: Path, reps: int) -> None:
    base = [
        "fio",
        "--filename=" + FIO_FILE,
        "--size=" + FIO_SIZE,
        "--direct=1",
        "--ioengine=libaio",
    ]
    layout = exec_in(
        ns, name, [*base, "--name=layout", "--rw=write", "--bs=1m", "--iodepth=8"], 1800
    )
    write(out / "disk" / "layout.txt", layout)
    for rep in range(1, reps + 1):
        for job, opts in FIO_JOBS.items():
            cmd = [
                *base,
                f"--name={job}",
                *opts,
                "--time_based",
                "--runtime=15",
                "--output-format=json",
            ]
            write(out / "disk" / job / f"rep-{rep:02d}.json", exec_in(ns, name, cmd))
        say(f"disk rep {rep}")


def net(ns: str, name: str, server_ip: str, out: Path, reps: int) -> None:
    for rep in range(1, reps + 1):
        for direction, flag in (("upload", []), ("download", ["-R"])):
            cmd = ["iperf3", "-c", server_ip, "-t", "10", "-J", *flag]
            write(out / "net" / direction / f"rep-{rep:02d}.json", exec_in(ns, name, cmd))
        say(f"net rep {rep}")


def start_one(ns: str, manifest: dict[str, Any], timeout: int = 600) -> float:
    """Milliseconds from just before the create call until the watch sees Ready=True."""
    name = manifest["metadata"]["name"]
    watch = subprocess.Popen(
        [
            "/usr/bin/env",
            "kubectl",
            "--namespace",
            ns,
            "get",
            "pods",
            "--selector",
            f"tool-runner/role={manifest['metadata']['labels']['tool-runner/role']}",
            "--watch",
            "-o",
            'jsonpath={.metadata.name} {.status.conditions[?(@.type=="Ready")].status}{"\\n"}',
        ],
        stdout=subprocess.PIPE,
        text=True,
    )
    timer = threading.Timer(timeout, watch.kill)
    timer.start()
    try:
        time.sleep(1.0)  # let the watch connect before the pod exists
        t0 = time.monotonic()
        create(ns, manifest)
        if watch.stdout is None:
            sys.exit("kubectl watch has no output stream")
        for line in watch.stdout:
            if line.split() == [name, "True"]:
                return (time.monotonic() - t0) * 1000.0
        sys.exit(f"pod {name} did not become Ready in {timeout} s, or the watch ended")
    finally:
        timer.cancel()
        watch.kill()
        watch.wait()


def start(ns: str, runtime: str, image: str, out: Path, reps: int) -> None:
    rows = []
    for rep in range(1, reps + 1):
        ms = start_one(ns, pod_manifest(f"start-{rep:02d}", runtime, image, "bench-start"))
        rows.append({"rep": rep, "ms": round(ms, 1)})
        say(f"start rep {rep}: {ms:.0f} ms")
        delete_role(ns, "bench-start")
    write(out / "start.json", json.dumps(rows, indent=2) + "\n")


def pod_state(ns: str, name: str) -> dict[str, Any]:
    parsed: dict[str, Any] = json.loads(kubectl(["get", "pod", name, "-o", "json"], ns).stdout)
    return parsed


def why_not_ready(state: dict[str, Any]) -> str:
    status = state.get("status", {})
    for cond in status.get("conditions", []):
        if cond.get("type") == "PodScheduled" and cond.get("status") != "True":
            return f"{cond.get('reason', 'NotScheduled')}: {cond.get('message', '')}"
    for cs in status.get("containerStatuses", []):
        for key in ("waiting", "terminated"):
            if key in cs.get("state", {}):
                detail = cs["state"][key]
                return f"{detail.get('reason', key)}: {detail.get('message', '')}"
        last = cs.get("lastState", {}).get("terminated")
        if last:
            return f"{last.get('reason', 'Terminated')} (restarted): {last.get('message', '')}"
    return f"phase {status.get('phase', 'unknown')}"


def density(args: argparse.Namespace, out: Path) -> None:
    ns, runtime, image, reps, grace = (
        args.namespace,
        args.runtime,
        args.image,
        args.reps,
        args.grace,
    )
    for rep in range(1, reps + 1):
        ready = 0
        reason = f"reached the limit of {MAX_PODS} pods"
        node = ""
        for i in range(1, MAX_PODS + 1):
            name = f"dens-{i:02d}"
            create(ns, pod_manifest(name, runtime, image, "bench-density"))
            # The first pod may wait for a new Auto Mode node; later pods get the grace time.
            wait = 600 if i == 1 else grace
            done = kubectl(
                ["wait", "--for=condition=Ready", f"pod/{name}", f"--timeout={wait}s"],
                ns,
                check=False,
                timeout=wait + 30,
            )
            state = pod_state(ns, name)
            if done.returncode != 0:
                reason = why_not_ready(state)
                break
            ready += 1
            node = state["spec"].get("nodeName", node)
        nodes = kubectl(
            [
                "get",
                "pod",
                "-l",
                "tool-runner/role=bench-density",
                "-o",
                'jsonpath={range .items[*]}{.spec.nodeName}{"\\n"}{end}',
            ],
            ns,
        ).stdout.split()
        result = {
            "rep": rep,
            "ready": ready,
            "next_pod_reason": reason,
            "node": node,
            "nodes_used": sorted({n for n in nodes if n}),
        }
        write(out / "density" / f"rep-{rep:02d}.json", json.dumps(result, indent=2) + "\n")
        say(f"density rep {rep}: {ready} Ready; next pod: {reason}")
        delete_role(ns, "bench-density")


def run(args: argparse.Namespace) -> None:
    ns, runtime, image = args.namespace, args.runtime, args.image
    out = ROOT / "raw" / "bench" / runtime
    tests = set(args.tests)
    found = kubectl(["get", "runtimeclass", RUNTIME_CLASS[runtime], "-o", "name"], ns, check=False)
    if found.returncode != 0:
        sys.exit(f"RuntimeClass {RUNTIME_CLASS[runtime]} is not in the cluster")
    write(
        out / "config.json",
        json.dumps(
            {"reps": args.reps, "image": image, "tests": sorted(tests), "grace_s": args.grace},
            indent=2,
        )
        + "\n",
    )
    if tests & {"guest", "cpu", "disk", "net"}:
        create(ns, pod_manifest("bench-client", runtime, image, "bench-client", scratch_gib=44))
        wait_ready(ns, "bench-client")
        exec_ready(ns, "bench-client")
        node = pod_state(ns, "bench-client")["spec"]["nodeName"]
        nodeinfo = kubectl(["get", "node", node, "-o", "json"], ns).stdout
        write(out / "node.json", nodeinfo)
        try:
            if "guest" in tests:
                guest(ns, "bench-client", out)
            if "cpu" in tests:
                cpu(ns, "bench-client", out, args.reps)
            if "disk" in tests:
                disk(ns, "bench-client", out, args.reps)
            if "net" in tests:
                create(ns, network_policy())
                create(ns, pod_manifest("bench-server", runtime, image, "bench-server"))
                wait_ready(ns, "bench-server")
                ip = pod_state(ns, "bench-server")["status"]["podIP"]
                net(ns, "bench-client", ip, out, args.reps)
        finally:
            delete_role(ns, "bench-client")
            delete_role(ns, "bench-server")
    if "start" in tests:
        start(ns, runtime, image, out, args.reps)
    if "density" in tests:
        density(args, out)


def stats(values: list[float]) -> list[str | int]:
    values = sorted(values)
    if not values:
        return [0, "n/a", "n/a", "n/a", "n/a"]
    mid = (
        values[len(values) // 2] if len(values) % 2 else sum(values[len(values) // 2 - 1 :][:2]) / 2
    )
    return [
        len(values),
        f"{sum(values) / len(values):.1f}",
        f"{mid:.1f}",
        f"{values[0]:.1f}",
        f"{values[-1]:.1f}",
    ]


def save(name: str, header: list[str], rows: list[list[Any]]) -> None:
    path = ROOT / "out" / name
    path.parent.mkdir(parents=True, exist_ok=True)
    with path.open("w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle)
        writer.writerow(header)
        writer.writerows(rows)
    say(f"wrote {path}")


def summarize(_: argparse.Namespace) -> None:
    base = ROOT / "raw" / "bench"
    runtimes = [r for r in RUNTIME_CLASS if (base / r).is_dir()]
    cols = ["n", "mean", "median", "min", "max"]
    cpu_rows, disk_rows, net_rows, start_rows, dens_rows, dens_reps, node_rows = (
        [],
        [],
        [],
        [],
        [],
        [],
        [],
    )
    for rt in runtimes:
        d = base / rt
        node = d / "node.json"
        if node.exists():
            info = json.loads(node.read_text(encoding="utf-8"))
            labels, cap = info["metadata"]["labels"], info["status"]["capacity"]
            alloc = info["status"]["allocatable"]
            node_rows.append(
                [
                    rt,
                    labels.get("node.kubernetes.io/instance-type", ""),
                    cap["cpu"],
                    cap["memory"],
                    alloc["cpu"],
                    alloc["memory"],
                ]
            )
        for threads in THREADS:
            eps = []
            for f in sorted((d / "cpu" / f"threads-{threads}").glob("rep-*.txt")):
                m = re.search(r"events per second:\s+([\d.]+)", f.read_text(encoding="utf-8"))
                if m:
                    eps.append(float(m.group(1)))
            cpu_rows.append([rt, threads, *stats(eps)])
        for job in FIO_JOBS:
            iops, mibs = [], []
            for f in sorted((d / "disk" / job).glob("rep-*.json")):
                j = json.loads(f.read_text(encoding="utf-8"))["jobs"][0]
                side = j["write"] if "write" in job else j["read"]
                iops.append(float(side["iops"]))
                mibs.append(float(side["bw_bytes"]) / 1048576)
            disk_rows.append([rt, job, "IOPS", *stats(iops)])
            disk_rows.append([rt, job, "MiB/s", *stats(mibs)])
        for direction in ("upload", "download"):
            gbit = []
            for f in sorted((d / "net" / direction).glob("rep-*.json")):
                j = json.loads(f.read_text(encoding="utf-8"))
                gbit.append(float(j["end"]["sum_received"]["bits_per_second"]) / 1e9)
            net_rows.append([rt, direction, *stats(gbit)])
        if (d / "start.json").exists():
            ms = [
                float(r["ms"]) for r in json.loads((d / "start.json").read_text(encoding="utf-8"))
            ]
            start_rows.append([rt, *stats(ms)])
        counts = []
        for f in sorted((d / "density").glob("rep-*.json")):
            r = json.loads(f.read_text(encoding="utf-8"))
            counts.append(float(r["ready"]))
            dens_reps.append(
                [rt, r["rep"], r["ready"], ";".join(r["nodes_used"]), r["next_pod_reason"]]
            )
        dens_rows.append([rt, *stats(counts)])
    save(
        "bench-node.csv",
        [
            "runtime",
            "instance_type",
            "node_vcpu",
            "node_memory",
            "allocatable_cpu",
            "allocatable_memory",
        ],
        node_rows,
    )
    save(
        "bench-cpu.csv",
        ["runtime", "threads", *[f"{c}_events_per_s" if c != "n" else c for c in cols]],
        cpu_rows,
    )
    save("bench-disk.csv", ["runtime", "job", "unit", *cols], disk_rows)
    save(
        "bench-net.csv",
        ["runtime", "direction", *[f"{c}_gbit_s" if c != "n" else c for c in cols]],
        net_rows,
    )
    save("bench-start.csv", ["runtime", *[f"{c}_ms" if c != "n" else c for c in cols]], start_rows)
    save("density.csv", ["runtime", *[f"{c}_pods" if c != "n" else c for c in cols]], dens_rows)
    save(
        "density-reps.csv", ["runtime", "rep", "ready_pods", "nodes", "next_pod_reason"], dens_reps
    )


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="command", required=True)
    r = sub.add_parser("run")
    r.add_argument("--runtime", required=True, choices=sorted(RUNTIME_CLASS))
    r.add_argument("--image", required=True, help="the load-tools image, by digest")
    r.add_argument("--namespace", default="tool-runner")
    r.add_argument("--reps", type=int, default=10)
    r.add_argument("--grace", type=int, default=90, help="seconds a density pod gets to be Ready")
    r.add_argument(
        "--tests",
        nargs="+",
        default=["guest", "cpu", "disk", "net", "start", "density"],
        choices=["guest", "cpu", "disk", "net", "start", "density"],
    )
    r.set_defaults(func=run)
    s = sub.add_parser("summarize")
    s.set_defaults(func=summarize)
    args = ap.parse_args()
    if "@sha256:" not in getattr(args, "image", "@sha256:"):
        sys.exit("--image must name a digest (repo@sha256:...)")
    args.func(args)


if __name__ == "__main__":
    main()
