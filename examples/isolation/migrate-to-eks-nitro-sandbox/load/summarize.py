#!/usr/bin/env python3.12
# Copyright Amazon.com, Inc. or its affiliates. All Rights Reserved.
# SPDX-License-Identifier: MIT-0
"""Turn the raw hey samples into one CSV per table, in results/out.

    latency.csv      one row per phase, neighbour level and script
    comparison.csv   one row per neighbour level and script: the three phases side by side,
                     and Nitro sandbox against each community runtime

Latency is in milliseconds. Lower is better in both tables. Every row shows n, the number of
samples behind it. A p99 is written only where n is 100 or more, and is n/a otherwise.
Only successful responses (HTTP 200) count as samples; failed ones are in the "failed" column.
"""

import argparse
import csv
import json
import statistics
import sys
from pathlib import Path
from typing import Any

PHASES = ["kata-qemu", "gvisor", "nitro-sandbox"]
P99_MIN_N = 100


def percentile(values: list[float], q: float) -> float | None:
    """Linear interpolation between closest ranks, q in 0..100. values must be sorted."""
    if not values:
        return None
    k = (len(values) - 1) * q / 100
    low = int(k)
    high = min(low + 1, len(values) - 1)
    return values[low] + (values[high] - values[low]) * (k - low)


def read_cell(directory: Path) -> tuple[list[float], int, int]:
    """All samples (ms) and the failed count of one cell, over its reps."""
    samples: list[float] = []
    failed = reps = 0
    for path in sorted(directory.glob("rep-*.csv")):
        reps += 1
        with path.open(encoding="utf-8") as handle:
            for row in csv.DictReader(handle):
                if row["status-code"] == "200":
                    samples.append(float(row["response-time"]) * 1000)
                else:
                    failed += 1
    return sorted(samples), failed, reps


def fmt(value: float | None) -> str:
    return "n/a" if value is None else f"{value:.1f}"


def ratio(top: float | None, bottom: float | None) -> str:
    return "n/a" if not (top and bottom) else f"{top / bottom:.2f}"


def main() -> None:
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    root = Path(__file__).resolve().parent.parent / "results"
    ap.add_argument("--raw", default=str(root / "raw"))
    ap.add_argument("--out", default=str(root / "out"))
    args = ap.parse_args()
    raw, out = Path(args.raw), Path(args.out)

    configs: dict[str, Any] = {}
    for phase in PHASES:
        path = raw / phase / "config.json"
        if not path.exists():
            sys.exit(f"no samples for phase {phase}: {path} is missing")
        configs[phase] = json.loads(path.read_text(encoding="utf-8"))
    if any(configs[phase] != configs[PHASES[0]] for phase in PHASES):
        sys.exit(
            "the phases ran with different options, so they cannot be compared:\n"
            + json.dumps(configs, indent=2)
        )

    rows: dict[tuple[str, str, str], tuple[list[float], int, int]] = {}
    for phase in PHASES:
        for level_dir in sorted(p for p in (raw / phase).iterdir() if p.is_dir()):
            for script_dir in sorted(p for p in level_dir.iterdir() if p.is_dir()):
                rows[(phase, level_dir.name, script_dir.name)] = read_cell(script_dir)

    out.mkdir(parents=True, exist_ok=True)
    with (out / "latency.csv").open("w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle)
        writer.writerow(
            [
                "phase",
                "neighbour",
                "script",
                "reps",
                "n",
                "failed",
                "mean_ms",
                "p50_ms",
                "p95_ms",
                "p99_ms",
            ]
        )
        for (phase, level, script), (samples, failed, reps) in sorted(rows.items()):
            p99 = percentile(samples, 99) if len(samples) >= P99_MIN_N else None
            writer.writerow(
                [
                    phase,
                    level,
                    script,
                    reps,
                    len(samples),
                    failed,
                    fmt(statistics.fmean(samples) if samples else None),
                    fmt(percentile(samples, 50)),
                    fmt(percentile(samples, 95)),
                    fmt(p99),
                ]
            )

    header = ["neighbour", "script"]
    for phase in PHASES:
        header += [f"n_{phase}", f"p50_{phase}_ms", f"p95_{phase}_ms"]
    header += [
        "p50_nitro_over_kata",
        "p95_nitro_over_kata",
        "p50_nitro_over_gvisor",
        "p95_nitro_over_gvisor",
    ]
    with (out / "comparison.csv").open("w", newline="", encoding="utf-8") as handle:
        writer = csv.writer(handle)
        writer.writerow(header)
        for level, script in sorted({(level, script) for (_, level, script) in rows}):
            cells = {phase: rows.get((phase, level, script), ([], 0, 0))[0] for phase in PHASES}
            p50 = {phase: percentile(cells[phase], 50) for phase in PHASES}
            p95 = {phase: percentile(cells[phase], 95) for phase in PHASES}
            line: list[str | int] = [level, script]
            for phase in PHASES:
                line += [len(cells[phase]), fmt(p50[phase]), fmt(p95[phase])]
            line += [
                ratio(p50["nitro-sandbox"], p50["kata-qemu"]),
                ratio(p95["nitro-sandbox"], p95["kata-qemu"]),
                ratio(p50["nitro-sandbox"], p50["gvisor"]),
                ratio(p95["nitro-sandbox"], p95["gvisor"]),
            ]
            writer.writerow(line)
    sys.stdout.write(f"wrote {out / 'latency.csv'} and {out / 'comparison.csv'}\n")


if __name__ == "__main__":
    main()
