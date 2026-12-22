#!/usr/bin/env bash
# Every job reports what it held: its cgroup's memory peak and the disk it
# read and wrote (#642, #700).
#
# One script, scripts/job-memory.sh: `start` leaves a sampler behind right
# after the checkout that provides it, and `report 4096`, the job's last step
# under `if: always()`, prints the memory lines and the disk line (read,
# written, workspace) -- so the reading survives a failed job, which is the
# run worth measuring.
#
# EVERY JOB THAT CHECKS THE REPOSITORY OUT, not only the ones that run tests.
# A job's cost is not predicted by its name: `fixtures` writes a 3 GiB image
# and runs no test, and a guest job is not the only one that can hold 4 GiB.
# A job that calls another workflow has no steps of its own, and a gate job
# that only picks a runner has no checkout either, so neither can run the
# scripts -- both are measured once where the work actually runs.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd -P)"
cd "$REPO"

python3 - <<'PY'
import glob, pathlib, re, sys, yaml
bad=[]
for path in sorted(glob.glob('.github/workflows/*.yml')):
    doc=yaml.safe_load(pathlib.Path(path).read_text())
    if not isinstance(doc, dict): continue
    for name, job in (doc.get('jobs') or {}).items():
        if 'uses' in job:
            continue
        steps=job.get('steps') or []
        # The script comes from THIS repository's checkout: a job that checks
        # out only another repository (`repository:`) has nothing to run.
        if not any(str(step.get('uses','')).startswith('actions/checkout')
                   and 'repository' not in (step.get('with') or {}) for step in steps):
            continue

        runs=[str(step.get('run','')) for step in steps]
        if not any('job-memory.sh start' in r for r in runs):
            bad.append(f'{path} job {name}: no "Sample the memory the job holds" step (scripts/job-memory.sh start)')
        if not any('job-memory.sh report' in r for r in runs):
            bad.append(f'{path} job {name}: no "Memory the job held" step (scripts/job-memory.sh report 4096)')
        # AND EVERY SCRIPT IT RUNS IS STILL THERE. A deleted script left in
        # a `run:` fails with exit 127 the moment that job starts, which is a
        # red discovered by the job it belongs to rather than here: measured
        # on this file, `scripts/report-peak-memory.sh` survived in
        # `are-dependency-updated` after the report moved to job-memory.sh.
        # Only this repository's own scripts: a sibling's arrive with its
        # checkout, so they are not this tree's to have. `./scripts/` is this
        # tree's too, and is read as `scripts/` (#418).
        for r in runs:
            for miss in re.findall(r'(?:(?<![\w./-])|(?<![\w./-])\./)(scripts/[\w.-]+\.sh)', r):
                if not pathlib.Path(miss).is_file() and miss not in bad:
                    bad.append(f'{path} job {name}: runs {miss}, which is not in the tree')
for line in bad:
    print(line)
sys.exit(bool(bad))
PY
