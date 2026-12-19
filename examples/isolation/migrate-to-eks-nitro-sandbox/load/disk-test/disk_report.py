# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Shared settings and the report commands of the disk test: csv and summary.
See disk_test.py and the README, section "Disk test on an EBS volume"."""

import csv
import json
import statistics
import sys
from pathlib import Path
from typing import Any

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import bench

P99_MIN_N = 100  # fewer I/Os than this give no p99
RAW = bench.ROOT / "raw" / "disk-test"
OUT = bench.ROOT / "out"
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
    "lat_p99_ms",
]


def save(path: Path, text: str) -> None:
    bench.write(path, text)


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
        "guest_mount",
        "volume_id",
        "error",
    ]
    live = ["volume_type", "size_gib", "iops", "throughput"]
    with (OUT / "disk-test-pvc-check.csv").open("w", newline="") as fh:
        wr = csv.writer(fh)
        wr.writerow([*cols, *live])
        for f in sorted(RAW.glob("*/pvc-check.json")):
            info = json.loads(f.read_text())
            vol = f.parent / "live-volume.json"
            got: dict[str, Any] = {}
            if vol.exists():
                try:
                    got = json.loads(vol.read_text())[0]
                except (ValueError, IndexError, KeyError):
                    got = {}
            vals = [got.get(x, "n/a") for x in ("VolumeType", "Size", "Iops", "Throughput")]
            wr.writerow([*[info.get(c, "n/a") for c in cols], *vals])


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
    OUT.mkdir(parents=True, exist_ok=True)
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
                + [""] * 4
            )
            continue
        side = "read" if job["read"]["io_bytes"] else "write"
        d = job[side]
        n = d["total_ios"]
        p50, p99 = (pct(job, side, q) for q in ("50.000000", "99.000000"))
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
                fmt(p99) if n >= P99_MIN_N else "n/a",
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
        "lat_p99_ms",
    ]
    out: list[list[Any]] = []
    for (runtime, cell), rows in sorted(by.items()):
        n = sum(int(r["n_ios"]) for r in rows if r["n_ios"].isdigit())
        med: list[Any] = []
        for c in cols:
            vals = [v for r in rows if (v := num(r[c])) is not None]
            ok = c != "lat_p99_ms" or n >= P99_MIN_N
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
