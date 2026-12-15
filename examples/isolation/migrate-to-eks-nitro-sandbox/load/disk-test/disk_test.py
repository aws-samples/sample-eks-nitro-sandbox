# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Check an EBS gp3 PVC on one runtime, then run the fio disk matrix on it.
See the README, section "Disk test on an EBS volume".

  python3 load/disk-test/disk_test.py run     --runtime nitro-sandbox --image <load-tools by digest>
  python3 load/disk-test/disk_test.py cw      # CloudWatch VolumeWriteBytes for every volume
  python3 load/disk-test/disk_test.py csv     # rebuild results/out/disk-test.csv from the raw JSON
  python3 load/disk-test/disk_test.py cleanup # delete pods, PVCs, marked StorageClasses

Run one runtime at a time. Each pod has 2 vCPU and 4 GiB. Each PVC is gp3, 20 GiB, 3000 IOPS,
125 MiB/s. fio uses buffered I/O (direct=0) in every cell of the matrix.
"""

import argparse
import datetime as dt
import json
import sys
import time
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import bench
from disk_report import RAW, cw, save, summary, write_csv

NS = "tool-runner"
SC_AUTO = "migrate-nitro-gp3-auto"  # Auto Mode driver, for nitro-sandbox
SC_ADDON = "migrate-nitro-gp3-addon"  # aws-ebs-csi-driver add-on, for the managed node groups
PVC_GIB = 20
FILE = "/data/fio.dat"
FILE_SIZE = "8g"


def storage_class(name: str, provisioner: str) -> dict[str, Any]:
    return {
        "apiVersion": "storage.k8s.io/v1",
        "kind": "StorageClass",
        "metadata": {"name": name, "labels": {"ManagedBy": bench.MARK}},
        "provisioner": provisioner,
        "volumeBindingMode": "WaitForFirstConsumer",
        "reclaimPolicy": "Delete",
        "parameters": {"type": "gp3", "iops": "3000", "throughput": "125", "encrypted": "true"},
    }


def ensure_storage_class(runtime: str) -> None:
    """Create the StorageClass only when it is absent. Reuse one that has the mark, else stop."""
    name = sc_name(runtime)
    got = k(["get", "storageclass", name, "-o", "jsonpath={.metadata.labels.ManagedBy}"])
    if got.returncode == 0:
        if got.stdout != bench.MARK:
            sys.exit(f"StorageClass {name} exists and is not the sample's; stopping")
        return
    if "NotFound" not in got.stderr:
        sys.exit(f"could not read StorageClass {name}: {got.stderr.strip()}")
    manifest = storage_class(name, PROVISIONER[name])
    made = bench.kubectl(["create", "-f", "-"], NS, stdin=json.dumps(manifest), check=False)
    if made.returncode != 0:
        sys.exit(f"could not create StorageClass {name}: {made.stderr.strip()}")


def sc_name(runtime: str) -> str:
    return SC_AUTO if runtime == "nitro-sandbox" else SC_ADDON


# (cell name, rw, block size, fsync mode, io_size). fsync "each" = after every write.
WRITES = [
    (f"write-{bs}-fsync-{mode}", "write", bs, mode, size)
    for bs, size in (("4k", "128m"), ("1m", "2g"), ("64m", "8g"))
    for mode in ("each", "end")
]
# (cell name, block size, read state, io_size)
READS = [
    (f"read-{bs}-{state}", bs, state, size)
    for bs, size in (("4k", "256m"), ("1m", "1g"), ("64m", "1g"))
    for state in ("cached", "cold")
]
PROVISIONER = {SC_AUTO: "ebs.csi.eks.amazonaws.com", SC_ADDON: "ebs.csi.aws.com"}
FSYNC_CHECK_SIZE = "256m"
FSYNC_PAD_S = 70  # idle time around the fsync check, so two 60 s CloudWatch buckets hold only it


def now() -> str:
    return dt.datetime.now(dt.UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def k(args: list[str], *, check: bool = False, timeout: int = 900) -> bench.Completed:
    return bench.kubectl(args, NS, check=check, timeout=timeout)


def pod_name(runtime: str) -> str:
    return f"disk-{runtime}"


def pvc_manifest(runtime: str) -> dict[str, Any]:
    return {
        "apiVersion": "v1",
        "kind": "PersistentVolumeClaim",
        "metadata": {"name": pod_name(runtime), "labels": {"tool-runner/role": "disk-test"}},
        "spec": {
            "accessModes": ["ReadWriteOnce"],
            "storageClassName": sc_name(runtime),
            "resources": {"requests": {"storage": f"{PVC_GIB}Gi"}},
        },
    }


def pod(runtime: str, image: str) -> dict[str, Any]:
    m = bench.pod_manifest(pod_name(runtime), runtime, image, "disk-test")
    m["spec"]["containers"][0]["volumeMounts"].append({"name": "data", "mountPath": "/data"})
    m["spec"]["volumes"].append(
        {"name": "data", "persistentVolumeClaim": {"claimName": pod_name(runtime)}}
    )
    return m


def first_warning(name: str) -> str:
    ev = json.loads(k(["get", "events", "-o", "json"]).stdout)["items"]
    warn = [e for e in ev if e.get("type") == "Warning" and e["involvedObject"]["name"] == name]
    warn.sort(key=lambda e: e.get("lastTimestamp") or e.get("eventTime") or "")
    return " | ".join(f"{e['reason']}: {e['message']}" for e in warn[-3:]) or "no warning event"


def pvc_check(runtime: str, image: str, out: Path) -> dict[str, Any]:
    """Create the PVC and the pod. Record the mounts and the volume."""
    name = pod_name(runtime)
    res: dict[str, Any] = {"runtime": runtime, "pod_starts": "no", "volume_mounts": "no"}
    bench.create(NS, pvc_manifest(runtime))
    ready = False
    try:
        bench.create(NS, pod(runtime, image))
        bench.wait_ready(NS, name, timeout=600)
        ready = True
    except (SystemExit, bench.CommandError) as exc:
        res["error"] = f"{exc}; {first_warning(name)}"
    save(out / "describe-pod.txt", k(["describe", "pod", name]).stdout)
    save(out / "describe-pvc.txt", k(["describe", "pvc", name]).stdout)
    if not ready:
        return res
    st = json.loads(k(["get", "pod", name, "-o", "json"]).stdout)
    res["node"] = st["spec"]["nodeName"]
    bench.exec_ready(NS, name)
    probe = (
        "uname -r; echo '--- mount'; grep ' /data ' /proc/mounts; echo '--- df'; df -k /data; "
        "echo '--- lsblk'; lsblk 2>&1; echo '--- ids'; id; "
        "echo '--- guest'; nproc; grep -E 'MemTotal' /proc/meminfo; "
        "cat /sys/fs/cgroup/cpu.max /sys/fs/cgroup/memory.max 2>&1; "
        "echo '--- write test'; echo ok > /data/probe.txt && cat /data/probe.txt"
    )
    r = k(["exec", name, "--", "sh", "-c", probe])
    save(out / "guest-mount.txt", r.stdout + r.stderr)
    res["volume_mounts"] = "yes" if "ok" in r.stdout.split("write test")[-1] else "no"
    res["pod_starts"] = "yes"
    mount = next((x for x in r.stdout.splitlines() if " /data " in x), "none")
    res["guest_mount"] = mount
    pv = k(["get", "pvc", name, "-o", "jsonpath={.spec.volumeName}"]).stdout
    handle = k(["get", "pv", pv, "-o", "jsonpath={.spec.csi.volumeHandle}"]).stdout
    res["volume_id"] = handle
    return res


def ec2_volume(volume_id: str, out: Path) -> None:
    r = bench.aws(["ec2", "describe-volumes", "--volume-ids", volume_id, "--output", "json"])
    save(out / "ec2-volume.json", r.stdout or r.stderr)


def record_volume(runtime: str, out: Path) -> None:
    """Save the live StorageClass, PVC, PV and EBS volume before the first fio command."""
    name = pod_name(runtime)
    sc = k(["get", "pvc", name, "-o", "jsonpath={.spec.storageClassName}"]).stdout
    pv = k(["get", "pvc", name, "-o", "jsonpath={.spec.volumeName}"]).stdout
    vol = k(["get", "pv", pv, "-o", "jsonpath={.spec.csi.volumeHandle}"]).stdout
    save(out / "live-storageclass.yaml", k(["get", "storageclass", sc, "-o", "yaml"]).stdout)
    save(out / "live-pvc.yaml", k(["get", "pvc", name, "-o", "yaml"]).stdout)
    save(out / "live-pv.yaml", k(["get", "pv", pv, "-o", "yaml"]).stdout)
    mods = bench.aws(
        ["ec2", "describe-volumes-modifications", "--volume-ids", vol, "--output", "json"]
    )
    save(out / "ec2-volume-modifications.json", mods.stdout or mods.stderr)
    query = "Volumes[].{VolumeId:VolumeId,VolumeType:VolumeType,Size:Size,"
    query += "Iops:Iops,Throughput:Throughput}"
    live = bench.aws(
        ["ec2", "describe-volumes", "--volume-ids", vol, "--query", query, "--output", "json"]
    )
    save(out / "live-volume.json", live.stdout or live.stderr)
    bench.say(f"StorageClass {sc}\n{live.stdout or live.stderr}")


def fio(name: str, args: list[str], pre: list[str] | None = None) -> tuple[str, float, str, str]:
    base = [
        "fio",
        "--name=t",
        f"--filename={FILE}",
        f"--size={FILE_SIZE}",
        "--ioengine=psync",
        "--direct=0",
        "--output-format=json",
    ]
    if pre:  # warm pass, output dropped
        k(["exec", name, "--", *base, *pre], timeout=3600)
    t0 = now()
    m0 = time.monotonic()
    r = k(["exec", name, "--", *base, *args], timeout=3600)
    return r.stdout, time.monotonic() - m0, t0, now() + "|" + r.stderr


def record(
    out: Path, cell: str, rep: int, args: list[str], res: tuple[str, float, str, str]
) -> None:
    text, wall, start, tail = res
    end, _, err = tail.partition("|")
    save(out / f"{cell}-rep-{rep:02d}.json", text)
    meta = {"start": start, "end": end, "wall_s": round(wall, 2), "args": args, "stderr": err}
    save(out / f"{cell}-rep-{rep:02d}.meta.json", json.dumps(meta))
    bench.say(f"{cell} rep {rep} wall={wall:.1f}s")


def fresh_pod(runtime: str, image: str) -> None:
    """Delete the pod and start it again on the same PVC. The guest page cache is gone, and the
    node unmounts the volume, so the next read of the file comes from EBS."""
    name = pod_name(runtime)
    k(["delete", "pod", name, "--wait=true", "--timeout=10m"])
    bench.create(NS, pod(runtime, image))
    bench.wait_ready(NS, name, timeout=900)
    bench.exec_ready(NS, name)


def layout(runtime: str, out: Path) -> None:
    args = ["--rw=write", "--bs=1m", "--end_fsync=1"]
    record(out, "layout", 0, args, fio(pod_name(runtime), args))


def matrix(runtime: str, image: str, rep: int, out: Path) -> None:
    name = pod_name(runtime)
    for cell, rw, bs, mode, size in WRITES:
        sync = ["--fsync=1"] if mode == "each" else []
        args = [f"--rw={rw}", f"--bs={bs}", f"--io_size={size}", *sync, "--end_fsync=1"]
        record(out, cell, rep, args, fio(name, args))
    fresh_pod(runtime, image)  # cold reads need a pod with an empty page cache
    drop = k(["exec", name, "--", "sh", "-c", "echo 3 > /proc/sys/vm/drop_caches"])
    save(out / "drop-caches.txt", f"rc={drop.returncode}\n{drop.stdout}{drop.stderr}")
    offsets = {"4k": "4g", "1m": "5g", "64m": "6g"}  # one fresh region per cold cell
    for cell, bs, state, size in READS:
        if state == "cold":
            args = ["--rw=read", f"--bs={bs}", f"--io_size={size}", "--invalidate=1"]
            args.append(f"--offset={offsets[bs]}")
            record(out, cell, rep, args, fio(name, args))
    for cell, bs, state, size in READS:
        if state == "cached":  # warm the first io_size bytes, then read them again
            opts = ["--rw=read", f"--bs={bs}", f"--io_size={size}", "--invalidate=0"]
            record(out, cell, rep, opts, fio(name, opts, opts))
    if rep == 1:  # fsync check, padded with idle time so CloudWatch minutes hold only this cell
        time.sleep(FSYNC_PAD_S)
        args = ["--rw=write", "--bs=4k", f"--io_size={FSYNC_CHECK_SIZE}", "--fsync=1"]
        args.append("--end_fsync=1")
        record(out, "fsync-check", rep, args, fio(name, args))
        time.sleep(FSYNC_PAD_S)


# (cell, fio options). The 4 KiB and 1 MiB reads use the offsets of the buffered cold reads.
# psync keeps one request in flight. libaio keeps several, so it can reach the volume limit.
DIRECT_READS = [
    ("direct-read-4k-qd1", ["--rw=read", "--bs=4k", "--io_size=256m", "--offset=4g"]),
    ("direct-read-1m-qd1", ["--rw=read", "--bs=1m", "--io_size=1g", "--offset=5g"]),
    (
        "direct-read-4k-qd32",
        [
            "--rw=randread",
            "--bs=4k",
            "--io_size=256m",
            "--offset=4g",
            "--ioengine=libaio",
            "--iodepth=32",
        ],
    ),
    (
        "direct-read-1m-qd8",
        ["--rw=read", "--bs=1m", "--io_size=1g", "--offset=5g", "--ioengine=libaio", "--iodepth=8"],
    ),
]
DIRECT_WRITE = ("direct-write-1m", ["--rw=write", "--bs=1m", "--io_size=2g", "--end_fsync=1"])


def direct_options(args: list[str]) -> list[str]:
    """The options of one direct I/O cell: the cell options and --direct=1 last."""
    return [*args, "--direct=1"]


def direct_check(runtime: str, out: Path, reps: int) -> None:
    """Direct I/O cells, kept out of the main table. Idle time on both sides keeps the
    CloudWatch minutes of the block apart from the other cells."""
    name = pod_name(runtime)
    time.sleep(FSYNC_PAD_S)
    start = now()
    cells = [(DIRECT_WRITE[0], DIRECT_WRITE[1], 1)] + [(c, a, reps) for c, a in DIRECT_READS]
    for cell, args, n in cells:
        for rep in range(1, n + 1):
            base = direct_options(args)
            text, wall, began, tail = fio(name, base)
            end, _, err = tail.partition("|")
            save(out / f"{cell}-r{rep:02d}.json", text)
            meta = {
                "start": began,
                "end": end,
                "args": base,
                "wall_s": round(wall, 2),
                "stderr": err,
            }
            save(out / f"{cell}-r{rep:02d}.meta.json", json.dumps(meta))
            bench.say(f"{cell} r{rep:02d} wall={wall:.1f}s")
    time.sleep(FSYNC_PAD_S)
    save(out / "window-direct.json", json.dumps({"start": start, "end": now()}))


def run(runtime: str, image: str, reps: int, direct_reps: int) -> None:
    out = RAW / runtime
    out.mkdir(parents=True, exist_ok=True)
    ensure_storage_class(runtime)
    res = pvc_check(runtime, image, out)
    if "volume_id" in res:
        ec2_volume(res["volume_id"], out)
        record_volume(runtime, out)
    save(out / "pvc-check.json", json.dumps(res, indent=2) + "\n")
    bench.say(json.dumps(res, indent=2))
    if res["pod_starts"] == "yes" and res["volume_mounts"] == "yes":
        save(out / "window.json", json.dumps({"start": now()}))
        layout(runtime, out)
        for rep in range(1, reps + 1):
            matrix(runtime, image, rep, out)
        direct_check(runtime, out, direct_reps)
        win = json.loads((out / "window.json").read_text())
        save(out / "window.json", json.dumps({**win, "end": now()}))
    write_csv()


def cleanup() -> None:
    """Delete the pods and claims by exact name, and each StorageClass that has the mark."""
    for runtime in sorted(bench.POOL):
        for kind in ("pod", "pvc"):
            done = k(["delete", kind, pod_name(runtime), "--ignore-not-found", "--wait=true"])
            if done.returncode != 0:
                sys.exit(f"could not delete {kind} {pod_name(runtime)}: {done.stderr.strip()}")
    for sc in (SC_AUTO, SC_ADDON):
        got = k(["get", "storageclass", sc, "-o", "jsonpath={.metadata.labels.ManagedBy}"])
        if got.returncode != 0:
            if "NotFound" in got.stderr:
                continue
            sys.exit(f"could not read StorageClass {sc}: {got.stderr.strip()}")
        if got.stdout != bench.MARK:
            bench.say(f"StorageClass {sc} is not the sample's; left in place")
            continue
        done = k(["delete", "storageclass", sc])
        if done.returncode != 0:
            sys.exit(f"could not delete StorageClass {sc}: {done.stderr.strip()}")


if __name__ == "__main__":
    ap = argparse.ArgumentParser()
    sp = ap.add_subparsers(dest="cmd", required=True)
    r = sp.add_parser("run")
    r.add_argument("--runtime", required=True, choices=sorted(bench.POOL))
    r.add_argument("--image", required=True)
    r.add_argument("--reps", type=int, default=1)
    r.add_argument("--direct-reps", type=int, default=3)
    for c in ("cw", "csv", "summary", "cleanup"):
        sp.add_parser(c)
    for sub in sp.choices.values():
        sub.add_argument("--namespace", default="tool-runner")
    a = ap.parse_args()
    NS = a.namespace
    if a.cmd in ("run", "cleanup"):
        bench.require_mark(NS)
    if a.cmd == "run":
        run(a.runtime, a.image, a.reps, a.direct_reps)
    elif a.cmd == "summary":
        summary()
    elif a.cmd == "cw":
        cw()
    elif a.cmd == "csv":
        write_csv()
    else:
        cleanup()
