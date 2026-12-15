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
import csv
import datetime as dt
import json
import statistics
import sys
import time
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import bench

NS = "tool-runner"
SC_AUTO = "migrate-nitro-gp3-auto"  # Auto Mode driver, for nitro-sandbox
SC_ADDON = "migrate-nitro-gp3-addon"  # aws-ebs-csi-driver add-on, for the managed node groups
PVC_GIB = 20
P95_MIN_N = 20  # fewer I/Os than this give no p95
P99_MIN_N = 100  # fewer I/Os than this give no p99
FILE = "/data/fio.dat"
FILE_SIZE = "8g"
RAW = bench.ROOT / "raw" / "disk-test"
OUT = bench.ROOT / "out"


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
HEADER = [
    "runtime",
    "cell",
    "rep",
    "bs",
    "fsync",
    "io_size",
    "wall_s",
    "start_utc",
    "end_utc",
    "n_ios",
    "MiB_s",
    "IOPS",
    "lat_p50_ms",
    "lat_p95_ms",
    "lat_p99_ms",
    "fsync_n",
    "fsync_p50_ms",
    "fsync_p99_ms",
]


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


def save(path: Path, text: str) -> None:
    bench.write(path, text)


def first_warning(name: str) -> str:
    ev = json.loads(k(["get", "events", "-o", "json"]).stdout)["items"]
    warn = [e for e in ev if e.get("type") == "Warning" and e["involvedObject"]["name"] == name]
    warn.sort(key=lambda e: e.get("lastTimestamp") or e.get("eventTime") or "")
    return " | ".join(f"{e['reason']}: {e['message']}" for e in warn[-3:]) or "no warning event"


def pvc_check(runtime: str, image: str, out: Path) -> dict[str, Any]:
    """Create the PVC and the pod. Record Ready time, mounts and the volume."""
    name = pod_name(runtime)
    res: dict[str, Any] = {"runtime": runtime, "pod_starts": "no", "volume_mounts": "no"}
    bench.create(NS, pvc_manifest(runtime))
    ready_ms: float | None = None
    try:
        ready_ms = bench.start_one(NS, pod(runtime, image), timeout=600)
    except SystemExit as exc:
        res["error"] = f"{exc}; {first_warning(name)}"
    save(out / "describe-pod.txt", k(["describe", "pod", name]).stdout)
    save(out / "describe-pvc.txt", k(["describe", "pvc", name]).stdout)
    if ready_ms is None:
        return res
    res["ready_ms"] = round(ready_ms)
    st = json.loads(k(["get", "pod", name, "-o", "json"]).stdout)
    cond = {c["type"]: c["lastTransitionTime"] for c in st["status"]["conditions"]}
    sched = dt.datetime.fromisoformat(cond["PodScheduled"])
    ready = dt.datetime.fromisoformat(cond["Ready"])
    res["scheduled_to_ready_s"] = (ready - sched).total_seconds()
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
    bench.start_one(NS, pod(runtime, image), timeout=900)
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


def direct_check(runtime: str, out: Path) -> None:
    """One direct I/O run, kept out of the main table. Written to its own files."""
    name = pod_name(runtime)
    for cell, args in (
        ("direct-write-1m", ["--rw=write", "--bs=1m", "--io_size=2g", "--end_fsync=1"]),
        ("direct-read-1m", ["--rw=read", "--bs=1m", "--io_size=1g", "--offset=7g"]),
    ):
        base = [*args, "--direct=1"]
        text, wall, start, tail = fio(name, base)
        end, _, err = tail.partition("|")
        save(out / f"{cell}.json", text)
        save(
            out / f"{cell}.meta.json",
            json.dumps(
                {"start": start, "end": end, "args": base, "wall_s": round(wall, 2), "stderr": err}
            ),
        )
        bench.say(f"{cell} wall={wall:.1f}s")


def run(runtime: str, image: str, reps: int) -> None:
    out = RAW / runtime
    out.mkdir(parents=True, exist_ok=True)
    ensure_storage_class(runtime)
    res = pvc_check(runtime, image, out)
    if "volume_id" in res:
        ec2_volume(res["volume_id"], out)
    save(out / "pvc-check.json", json.dumps(res, indent=2) + "\n")
    bench.say(json.dumps(res, indent=2))
    if res["pod_starts"] == "yes" and res["volume_mounts"] == "yes":
        save(out / "window.json", json.dumps({"start": now()}))
        layout(runtime, out)
        for rep in range(1, reps + 1):
            matrix(runtime, image, rep, out)
        direct_check(runtime, out)
        win = json.loads((out / "window.json").read_text())
        save(out / "window.json", json.dumps({**win, "end": now()}))
    write_csv()


def pct(job: dict[str, Any], side: str, p: str) -> float | None:
    try:
        return float(job[side]["clat_ns"]["percentile"][p]) / 1e6
    except KeyError:
        return None


def fmt(v: float | None, digits: int = 3) -> float | str:
    return "n/a" if v is None else round(v, digits)


def write_pvc_csv() -> None:
    cols = [
        "runtime",
        "pod_starts",
        "volume_mounts",
        "ready_ms",
        "scheduled_to_ready_s",
        "guest_mount",
        "volume_id",
        "error",
    ]
    with (OUT / "disk-test-pvc-check.csv").open("w", newline="") as fh:
        wr = csv.writer(fh)
        wr.writerow(cols)
        for f in sorted(RAW.glob("*/pvc-check.json")):
            info = json.loads(f.read_text())
            wr.writerow([info.get(c, "n/a") for c in cols])


def write_direct_csv() -> None:
    rows: list[list[Any]] = []
    for f in sorted(RAW.glob("*/direct-*.json")):
        if f.name.endswith(".meta.json"):
            continue
        try:
            job = json.loads(f.read_text())["jobs"][0]
            side = "read" if job["read"]["io_bytes"] else "write"
            d = job[side]
            rows.append(
                [
                    f.parent.name,
                    f.stem,
                    d["total_ios"],
                    round(d["bw"] / 1024, 1),
                    round(d["iops"], 1),
                    fmt(pct(job, side, "50.000000")),
                ]
            )
        except (ValueError, KeyError, IndexError):
            msg = f.with_suffix(".meta.json").read_text()[:200]
            rows.append([f.parent.name, f.stem, "error", "n/a", "n/a", msg])
    with (OUT / "disk-test-direct.csv").open("w", newline="") as fh:
        wr = csv.writer(fh)
        wr.writerow(["runtime", "cell", "n_ios", "MiB_s", "IOPS", "lat_p50_ms_or_error"])
        wr.writerows(rows)


def write_csv() -> None:
    write_pvc_csv()
    write_direct_csv()
    rows: list[list[Any]] = []
    for f in sorted(RAW.glob("*/*-rep-*.json")):
        if f.name.endswith(".meta.json"):
            continue
        runtime, stem = f.parent.name, f.name.removesuffix(".json")
        cell, _, rep = stem.partition("-rep-")
        meta = json.loads(f.with_suffix(".meta.json").read_text())
        args = meta["args"]
        bs = next((a.split("=")[1] for a in args if a.startswith("--bs=")), "1m")
        size = next((a.split("=")[1] for a in args if a.startswith("--io_size=")), "8g")
        fsync = "each" if "--fsync=1" in args else "end" if "--end_fsync=1" in args else "n/a"
        try:
            job = json.loads(f.read_text())["jobs"][0]
        except (ValueError, KeyError, IndexError):
            rows.append(
                [
                    runtime,
                    cell,
                    rep,
                    bs,
                    fsync,
                    size,
                    meta["wall_s"],
                    meta["start"],
                    meta["end"],
                    "error",
                ]
                + [""] * 8
            )
            continue
        side = "read" if job["read"]["io_bytes"] else "write"
        d = job[side]
        n = d["total_ios"]
        sync = job.get("sync", {})
        sn = sync.get("total_ios", 0)
        p50, p95, p99 = (pct(job, side, q) for q in ("50.000000", "95.000000", "99.000000"))
        s50 = sync.get("lat_ns", {}).get("percentile", {}).get("50.000000")
        s99 = sync.get("lat_ns", {}).get("percentile", {}).get("99.000000")
        rows.append(
            [
                runtime,
                cell,
                rep,
                bs,
                fsync,
                size,
                meta["wall_s"],
                meta["start"],
                meta["end"],
                n,
                round(d["bw"] / 1024, 1),
                round(d["iops"], 1),
                fmt(p50),
                fmt(p95) if n >= P95_MIN_N else "n/a",
                fmt(p99) if n >= P99_MIN_N else "n/a",
                sn,
                fmt(s50 / 1e6 if s50 else None),
                fmt(s99 / 1e6 if s99 and sn >= P99_MIN_N else None),
            ]
        )
    with (OUT / "disk-test.csv").open("w", newline="") as fh:
        wr = csv.writer(fh)
        wr.writerow(HEADER)
        wr.writerows(rows)


def num(v: str) -> float | None:
    try:
        return float(v)
    except ValueError:
        return None


def summary() -> None:
    """One row per runtime and cell: pooled n, and the median of the per-rep figures."""
    by: dict[tuple[str, str], list[dict[str, str]]] = {}
    with (OUT / "disk-test.csv").open() as fh:
        for row in csv.DictReader(fh):
            by.setdefault((row["runtime"], row["cell"]), []).append(row)
    cols = [
        "MiB_s",
        "IOPS",
        "lat_p50_ms",
        "lat_p95_ms",
        "lat_p99_ms",
        "fsync_p50_ms",
        "fsync_p99_ms",
    ]
    out: list[list[Any]] = []
    for (runtime, cell), rows in sorted(by.items()):
        n = sum(int(r["n_ios"]) for r in rows if r["n_ios"].isdigit())
        med: list[Any] = []
        for c in cols:
            vals = [v for r in rows if (v := num(r[c])) is not None]
            ok = c not in ("lat_p99_ms", "fsync_p99_ms") or n >= P99_MIN_N
            med.append(round(statistics.median(vals), 3) if vals and ok else "n/a")
        mibs = [v for r in rows if (v := num(r["MiB_s"])) is not None]
        out.append(
            [
                runtime,
                cell,
                len(rows),
                n,
                *med,
                round(min(mibs), 1) if mibs else "n/a",
                round(max(mibs), 1) if mibs else "n/a",
            ]
        )
    with (OUT / "disk-test-summary.csv").open("w", newline="") as fh:
        wr = csv.writer(fh)
        wr.writerow(["runtime", "cell", "reps", "n_ios_pooled", *cols, "MiB_s_min", "MiB_s_max"])
        wr.writerows(out)


def cw() -> None:
    """Read EBS bytes and ops of each volume for the test window and the fsync check."""
    rows = []
    for d in sorted(RAW.glob("*/pvc-check.json")):
        runtime = d.parent.name
        info = json.loads(d.read_text())
        vol, win = info.get("volume_id"), d.parent / "window.json"
        if not vol or not win.exists():
            continue
        w = json.loads(win.read_text())
        chk = json.loads((d.parent / "fsync-check-rep-01.meta.json").read_text())
        fio_json = json.loads((d.parent / "fsync-check-rep-01.json").read_text())["jobs"][0][
            "write"
        ]
        for label, start, end in (
            ("test-window", w["start"], w["end"]),
            ("fsync-check", chk["start"], chk["end"]),
        ):
            s = dt.datetime.fromisoformat(start) - dt.timedelta(
                seconds=60 if label == "fsync-check" else 0
            )
            e = dt.datetime.fromisoformat(end) + dt.timedelta(seconds=60)
            total: dict[str, float] = {}
            for metric in ("VolumeWriteBytes", "VolumeReadBytes", "VolumeWriteOps"):
                r = bench.aws(
                    [
                        "cloudwatch",
                        "get-metric-statistics",
                        "--namespace",
                        "AWS/EBS",
                        "--metric-name",
                        metric,
                        "--dimensions",
                        f"Name=VolumeId,Value={vol}",
                        "--start-time",
                        s.isoformat(),
                        "--end-time",
                        e.isoformat(),
                        "--period",
                        "60",
                        "--statistics",
                        "Sum",
                        "--output",
                        "json",
                    ]
                )
                save(d.parent / f"cw-{label}-{metric}.json", r.stdout or r.stderr)
                pts = json.loads(r.stdout)["Datapoints"] if r.stdout else []
                total[metric] = sum(p["Sum"] for p in pts)
                total[metric + "_n"] = len(pts)
            fio_mib = fio_json["io_bytes"] / 1048576
            rows.append(
                [
                    runtime,
                    vol,
                    label,
                    round(total["VolumeWriteBytes"] / 1048576, 1),
                    round(total["VolumeReadBytes"] / 1048576, 1),
                    int(total["VolumeWriteOps"]),
                    int(total["VolumeWriteBytes_n"]),
                    round(fio_mib, 1) if label == "fsync-check" else "n/a",
                ]
            )
    with (OUT / "disk-test-cloudwatch.csv").open("w", newline="") as fh:
        wr = csv.writer(fh)
        wr.writerow(
            [
                "runtime",
                "volume_id",
                "window",
                "cw_write_MiB",
                "cw_read_MiB",
                "cw_write_ops",
                "cw_minutes_with_data",
                "fio_written_MiB",
            ]
        )
        wr.writerows(rows)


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
    for c in ("cw", "csv", "summary", "cleanup"):
        sp.add_parser(c)
    for sub in sp.choices.values():
        sub.add_argument("--namespace", default="tool-runner")
    a = ap.parse_args()
    NS = a.namespace
    if a.cmd in ("run", "cleanup"):
        bench.require_mark(NS)
    if a.cmd == "run":
        run(a.runtime, a.image, a.reps)
    elif a.cmd == "summary":
        summary()
    elif a.cmd == "cw":
        cw()
    elif a.cmd == "csv":
        write_csv()
    else:
        cleanup()
