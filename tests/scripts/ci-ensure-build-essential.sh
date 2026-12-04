#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# Check the workflow wiring as well as the helper. Accept a workflow directory
# so the guard can also be run against the original inline install steps.
python3 - "${1:-$repo/.github/workflows}" <<'PY'
from pathlib import Path
import sys
import yaml

workflows = Path(sys.argv[1])
helper = "scripts/ci-ensure-packages.sh"
affected = {
    "android.yml": ("android",),
    "ci.yml": ("unit", "fixtures", "test", "test-arm64", "checks"),
    "guest-suite.yml": ("fixtures", "suite-in-vm"),
    "fixtures-main.yml": ("fixtures",),
    "fuzz.yml": ("fuzz",),
    "real-erofs-performance.yml": ("benchmark",),
    "release.yml": ("test", "publish"),
}
errors = []
for filename, expected_jobs in affected.items():
    workflow = yaml.load((workflows / filename).read_text(), Loader=yaml.BaseLoader)
    for job in expected_jobs:
        steps = workflow.get("jobs", {}).get(job, {}).get("steps", [])
        toolchain = [step for step in steps
                     if step.get("name") == "C toolchain for the gated runner"]
        condition = "steps.whole.outputs.good != 'true'" if job == "fixtures" else None
        if len(toolchain) != 1 or toolchain[0].get("run", "").strip() != f"bash {helper} build-essential":
            errors.append(f"{filename}:{job}: C toolchain step must call {helper}")
        elif toolchain[0].get("if") != condition:
            errors.append(f"{filename}:{job}: unexpected condition on the C toolchain step")
    if filename == "real-erofs-performance.yml":
        paths = workflow.get("on", {}).get("pull_request", {}).get("paths", [])
        if helper not in paths:
            errors.append(f"{filename}: pull_request paths must include {helper}")

if errors:
    sys.exit("\n".join(errors))
PY

echo "ci-ensure-build-essential: 12 workflow steps and benchmark path passed"
