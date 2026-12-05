#!/usr/bin/env python3
"""Measure Linux Cargo test programs and report the ten largest peaks."""

import os
from pathlib import Path
import sys


LOG = Path("tmp/logs/test-rss.log")


def run(argv):
    # wait4 returns resource use for this child, even if the test failed.
    # posix_spawn avoids running Python in the child before exec.
    LOG.parent.mkdir(parents=True, exist_ok=True)
    with LOG.open("a", encoding="utf-8") as log:
        pid = os.posix_spawn(argv[0], argv, os.environ)
        _, status, usage = os.wait4(pid, 0)
        log.write(f"{usage.ru_maxrss}\t{argv[0]}\n")
    code = os.waitstatus_to_exitcode(status)
    return 128 - code if code < 0 else code


def summary():
    lines = ["### Peak RSS of Cargo test programs (top 10)", ""]
    if LOG.exists():
        peaks = {}
        for record in LOG.read_text(encoding="utf-8").splitlines():
            kib, program = record.split("\t", 1)
            peaks[program] = max(peaks.get(program, 0), int(kib))
        lines += ["| Test program | Peak RSS (KiB) |", "| --- | ---: |"]
        for program, kib in sorted(peaks.items(), key=lambda row: (-row[1], row[0]))[:10]:
            lines.append(f"| `{program}` | {kib:,} |")
    else:
        lines.append("No Cargo test program finished and recorded a measurement.")
    report = "\n".join(lines) + "\n"
    print(report, end="")
    if "GITHUB_STEP_SUMMARY" in os.environ:
        with open(os.environ["GITHUB_STEP_SUMMARY"], "a", encoding="utf-8") as output:
            output.write(report)


if __name__ == "__main__":
    if sys.argv[1:] == ["summary"]:
        summary()
    elif len(sys.argv) > 2 and sys.argv[1] == "run":
        sys.exit(run(sys.argv[2:]))
    else:
        sys.exit("usage: test-rss.py run PROGRAM [ARGS...] | summary")
