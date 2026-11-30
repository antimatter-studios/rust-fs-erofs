#!/usr/bin/env python3
"""Build oracle images, collect read samples, and render the CI report."""

import argparse
import csv
import hashlib
import json
import math
import os
import platform
import random
import statistics
import subprocess
import tempfile
from datetime import datetime, timezone
from pathlib import Path

CASES = {
    "plain": "-b4096",
    "plain-512": "-b512",
    "lz4": "-b4096 -zlz4",
    "lz4hc": "-b4096 -zlz4hc",
    "lzma": "-b4096 -zlzma",
    "deflate": "-b4096 -zdeflate",
    "zstd": "-b4096 -zzstd",
    "lz4-1k": "-b1024 -zlz4",
    "big-pcluster": "-b4096 -zlz4 -C65536",
    "inline-pcluster": "-b4096 -zlz4 -Eztailpacking",
    "fragments": "-b4096 -zlz4 -Efragments",
    "chunked": "-b4096 --chunksize=65536",
}
SAMPLES = 20


def measure(work):
    source = work / "source"
    source.mkdir()
    rng = random.Random(304)
    digest = hashlib.sha256()
    for index in range(4):
        # One MiB of repeating patterns and one MiB of mixed-entropy blocks.
        # The short repeating tail can be inline or packed in a fragment.
        # Let LZ4 find a match before the 1 KiB pcluster fills with literals.
        pattern = rng.randbytes(512) * 2
        data = pattern * 1024
        data += b"".join(rng.randbytes(2048) + pattern * 2 for _ in range(256))
        data += pattern[:1003]
        digest.update(data)
        (source / f"payload-{index}").write_bytes(data)

    images = {name: work / f"{name}.img" for name in CASES}
    for name, image in images.items():
        subprocess.run(
            ["mkfs.erofs", "-T0", "--workers=1", *CASES[name].split(), image, source],
            check=True,
        )
        subprocess.run(["fsck.erofs", image], check=True)
    output = subprocess.check_output(
        ["cargo", "bench", "--locked", "--bench", "erofs_read", "--", source, *images.values()],
        text=True,
    )
    samples = {name: [] for name in CASES}
    for name, value in csv.reader(output.splitlines()):
        samples[name].append(float(value))
    for name, values in samples.items():
        if len(values) != SAMPLES or any(not math.isfinite(value) or value <= 0 for value in values):
            raise ValueError(f"{name} requires {SAMPLES} finite positive benchmark samples")
    return digest.hexdigest(), {
        name: {
            "flags": flags,
            "image_bytes": images[name].stat().st_size,
            "mib_per_second": samples[name],
        }
        for name, flags in CASES.items()
    }


def cpu_model():
    for line in Path("/proc/cpuinfo").read_text().splitlines():
        key, _, value = line.partition(":")
        if key.strip() == "model name":
            return value.strip()
    raise RuntimeError("could not identify the Linux benchmark CPU")


def report(run, previous):
    lines = [
        "# EROFS read benchmarks",
        "",
        f"[Commit `{run['sha'][:12]}`]({run['url']}) measured on {run['cpu']}.",
        "",
        f"Each setting reports the mean of {SAMPLES} sequential reads of the same four "
        "synthetic files (about 8 MiB total) with a two-sided 95% Student's t interval. "
        "Image data is warm in the operating system page cache. Each pass opens a "
        "fresh driver and resolves the files before timing. Timing includes decoding, "
        "driver cache activity within the pass, and copying bytes to the caller.",
        "",
        "Changes compare mean throughput against the most recent earlier run with "
        "the same CPU model, runner class, toolchain, benchmark protocol, "
        "payload and image flags.",
        "",
        "| Setting | mkfs.erofs options | Image MiB | Mean MiB/s | 95% CI (MiB/s) | Change |",
        "|---|---|---:|---:|---:|---:|",
    ]
    for name, row in run["cases"].items():
        values = row["mib_per_second"]
        mean = statistics.mean(values)
        # t(0.975, 19) for 20 samples.
        margin = 2.093 * statistics.stdev(values) / math.sqrt(SAMPLES)
        change = "—"
        for prior in reversed(previous):
            prior_row = prior["cases"].get(name)
            if prior["comparison"] == run["comparison"] and prior_row and prior_row["flags"] == row["flags"]:
                baseline = statistics.mean(prior_row["mib_per_second"])
                change = f"[{(mean / baseline - 1):+.1%}]({prior['url']})"
                break
        size = row["image_bytes"] / 1024**2
        lines.append(
            f"| {name} | `{row['flags']}` | {size:.2f} | {mean:.2f} | "
            f"{mean - margin:.2f} to {mean + margin:.2f} | {change} |"
        )
    lines.extend(["", "[Features](features.html)", ""])
    return "\n".join(lines)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--report", type=Path, required=True)
    parser.add_argument("--history", type=Path, required=True)
    args = parser.parse_args()
    history = json.loads(args.history.read_text()) if args.history.exists() else []
    with tempfile.TemporaryDirectory(prefix="erofs-read-") as scratch:
        payload, cases = measure(Path(scratch))
    cpu = cpu_model()
    run = {
        "id": int(os.environ["GITHUB_RUN_ID"]),
        "number": int(os.environ["GITHUB_RUN_NUMBER"]),
        "sha": os.environ["GITHUB_SHA"],
        "url": f"{os.environ['GITHUB_SERVER_URL']}/{os.environ['GITHUB_REPOSITORY']}"
        f"/actions/runs/{os.environ['GITHUB_RUN_ID']}",
        "measured_at": datetime.now(timezone.utc).isoformat(),
        "cpu": cpu,
        "comparison": {
            "cpu": cpu,
            "arch": platform.machine(),
            "runner": os.environ["RUNNER_ENVIRONMENT"],
            "rustc": subprocess.check_output(["rustc", "--version"], text=True).strip(),
            "mkfs": os.environ["BENCH_EROFS_UTILS_REV"],
            "payload": payload,
            "protocol": 1,
        },
        "cases": cases,
    }
    history = [prior for prior in history if prior["id"] != run["id"]]
    history.sort(key=lambda prior: prior["number"])
    previous = [prior for prior in history if prior["number"] < run["number"]]
    args.report.write_text(report(run, previous), encoding="utf-8")
    history.append(run)
    history.sort(key=lambda prior: prior["number"])
    args.history.write_text(json.dumps(history, indent=2) + "\n", encoding="utf-8")


if __name__ == "__main__":
    main()
