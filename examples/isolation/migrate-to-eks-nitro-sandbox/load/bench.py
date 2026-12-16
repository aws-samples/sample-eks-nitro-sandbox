#!/usr/bin/env python3.12
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Measure one runtime with community tools.

    python3 load/bench.py run --runtime kata-qemu --image <load-tools image by digest>
    python3 load/bench.py summarize

Every sandbox pod requests and limits 2 vCPU and 4 GiB, like the app pod. The tests, in order:

    guest    nproc, MemTotal and the pod cgroup limits, seen inside the pod
    cpu      sysbench cpu, 1, 2 and 4 threads, 10 s each (events/s, higher is better)
    disk     fio, direct I/O on a 40 GiB file, 4 jobs of 15 s (IOPS and MiB/s, higher is better)
    net      iperf3 between two pods of the runtime, 10 s, both ways (Gbit/s, higher is better)

Each test runs --reps times. Raw output goes to results/raw/bench/<runtime>/, and summarize writes
one CSV per table to results/out/. kubectl runs with a list of arguments and no shell.
"""

import argparse
import csv
import json
import re
import subprocess
import sys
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
# A writable scratch directory for iperf3 (the root file system is read-only). TMPDIR points to it.
TMP_MOUNT = "/bench-tmp"
# Terraform labels the namespace ManagedBy=MARK. The tests run only in a namespace that has it.
MARK = "migrate-to-eks-nitro-sandbox"
ROOT = Path(__file__).resolve().parent.parent / "results"
NAME_RE = re.compile(r"^[a-z0-9]([-a-z0-9]{0,61}[a-z0-9])?$")


Completed = subprocess.CompletedProcess[str]
CommandError = subprocess.CalledProcessError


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


def require_mark(ns: str) -> None:
    """Stop unless the namespace has the label ManagedBy=MARK. A failed lookup also stops."""
    got = kubectl(
        ["get", "namespace", ns, "-o", "jsonpath={.metadata.labels.ManagedBy}"], ns, check=False
    )
    if got.returncode != 0:
        sys.exit(f"could not read namespace '{ns}': {got.stderr.strip()}")
    if got.stdout != MARK:
        sys.exit(f"namespace '{ns}' does not have the label ManagedBy={MARK}; stopping")


def create(ns: str, manifest: dict[str, Any]) -> None:
    kubectl(["apply", "-f", "-"], ns, stdin=json.dumps(manifest))


def delete_pods(ns: str, names: list[str]) -> None:
    """Delete helper pods by exact name, so a pod the sample did not create is never touched."""
    for name in names:
        kubectl(["delete", "pod", name, "--ignore-not-found", "--wait=true", "--timeout=10m"], ns)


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


def pod_state(ns: str, name: str) -> dict[str, Any]:
    parsed: dict[str, Any] = json.loads(kubectl(["get", "pod", name, "-o", "json"], ns).stdout)
    return parsed


INSPECT_COMMANDS = [
    ("kernel release", ["uname", "-r"]),
    ("kernel build", ["uname", "-v"]),
    ("boot command line", ["cat", "/proc/cmdline"]),
    ("time since boot (s, idle s)", ["cat", "/proc/uptime"]),
    ("block devices", ["cat", "/proc/partitions"]),
    ("block device bus", ["ls", "-l", "/sys/block"]),
]


def inspect(args: argparse.Namespace) -> None:
    """Show what a Nitro sandbox pod sees inside, beside an ordinary pod on the loadgen pool."""
    ns, image = args.namespace, args.image
    require_mark(ns)
    names = ["inspect-ordinary", "inspect-nitro"]
    try:
        for name in names:
            manifest = pod_manifest(name, "nitro-sandbox", image, "inspect")
            if name == "inspect-ordinary":
                del manifest["spec"]["runtimeClassName"]
                del manifest["metadata"]["annotations"]
                manifest["spec"]["nodeSelector"] = {"pool": "loadgen"}
            create(ns, manifest)
        for name in names:
            wait_ready(ns, name)
            exec_ready(ns, name)
        for name in names:
            node = pod_state(ns, name)["spec"]["nodeName"]
            kernel = kubectl(
                ["get", "node", node, "-o", "jsonpath={.status.nodeInfo.kernelVersion}"], ns
            ).stdout
            say(f"== {name} (node kernel {kernel})")
            for title, cmd in INSPECT_COMMANDS:
                say(f"-- {title}: {' '.join(cmd)}")
                got = kubectl(["exec", name, "--", *cmd], ns, check=False)
                text = (got.stdout + got.stderr).rstrip("\n")
                say(text if got.returncode == 0 else f"{text}\n(exit code {got.returncode})")
    finally:
        delete_pods(ns, names)


def run(args: argparse.Namespace) -> None:
    ns, runtime, image = args.namespace, args.runtime, args.image
    require_mark(ns)
    out = ROOT / "raw" / "bench" / runtime
    tests = set(args.tests)
    found = kubectl(["get", "runtimeclass", RUNTIME_CLASS[runtime], "-o", "name"], ns, check=False)
    if found.returncode != 0:
        sys.exit(f"RuntimeClass {RUNTIME_CLASS[runtime]} is not in the cluster")
    write(
        out / "config.json",
        json.dumps(
            {"reps": args.reps, "image": image, "tests": sorted(tests)},
            indent=2,
        )
        + "\n",
    )
    if tests:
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
                create(ns, pod_manifest("bench-server", runtime, image, "bench-server"))
                wait_ready(ns, "bench-server")
                ip = pod_state(ns, "bench-server")["status"]["podIP"]
                net(ns, "bench-client", ip, out, args.reps)
        finally:
            delete_pods(ns, ["bench-client", "bench-server"])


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
    cpu_rows, disk_rows, net_rows, node_rows = [], [], [], []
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


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    sub = ap.add_subparsers(dest="command", required=True)
    r = sub.add_parser("run")
    r.add_argument("--runtime", required=True, choices=sorted(RUNTIME_CLASS))
    r.add_argument("--image", required=True, help="the load-tools image, by digest")
    r.add_argument("--namespace", default="tool-runner")
    r.add_argument("--reps", type=int, default=10)
    r.add_argument(
        "--tests",
        nargs="+",
        default=["guest", "cpu", "disk", "net"],
        choices=["guest", "cpu", "disk", "net"],
    )
    r.set_defaults(func=run)
    i = sub.add_parser("inspect")
    i.add_argument("--image", required=True, help="the load-tools image, by digest")
    i.add_argument("--namespace", default="tool-runner")
    i.set_defaults(func=inspect)
    s = sub.add_parser("summarize")
    s.set_defaults(func=summarize)
    args = ap.parse_args()
    if "@sha256:" not in getattr(args, "image", "@sha256:"):
        sys.exit("--image must name a digest (repo@sha256:...)")
    args.func(args)


if __name__ == "__main__":
    main()
