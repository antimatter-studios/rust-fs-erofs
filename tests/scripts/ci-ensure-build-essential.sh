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
helper = "scripts/ci-ensure-build-essential.sh"
affected = {
    "android.yml": ("android",),
    "ci.yml": ("unit", "fixtures", "test", "test-arm64", "suite-in-vm", "checks"),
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
        if len(toolchain) != 1 or toolchain[0].get("run", "").strip() != f"bash {helper}":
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

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export PATH="$work:$PATH" CALLS="$work/calls"

cat >"$work/dpkg-query" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ "$*" == '-W -f=${db:Status-Status} build-essential' ]]
printf '%s\n' dpkg-query >>"$CALLS"
printf '%s' "$PACKAGE_STATUS"
exit "${QUERY_RESULT:-0}"
STUB
cat >"$work/sudo" <<'STUB'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >>"$CALLS"
if [[ "$*" == 'apt-get update' ]]; then
    exit "${UPDATE_RESULT:-0}"
fi
exit "${INSTALL_RESULT:-0}"
STUB
chmod +x "$work"/{dpkg-query,sudo}

run() {
    : >"$CALLS"
    env RUNNER_OS=Linux RUNNER_ENVIRONMENT=self-hosted PACKAGE_STATUS=installed \
        "$@" bash "$repo/scripts/ci-ensure-build-essential.sh"
}

run RUNNER_ENVIRONMENT=github-hosted
[[ "$(cat "$CALLS")" == dpkg-query ]]
run RUNNER_ENVIRONMENT=github-hosted PACKAGE_STATUS= QUERY_RESULT=1
[[ "$(cat "$CALLS")" == $'dpkg-query\napt-get update\napt-get install -y build-essential' ]]
run
[[ "$(cat "$CALLS")" == dpkg-query ]]
run PACKAGE_STATUS= QUERY_RESULT=1
[[ "$(cat "$CALLS")" == $'dpkg-query\napt-get update\napt-get install -y build-essential' ]]
run PACKAGE_STATUS=unpacked
[[ "$(cat "$CALLS")" == $'dpkg-query\napt-get update\napt-get install -y build-essential' ]]

status=0
run PACKAGE_STATUS=unpacked UPDATE_RESULT=42 || status=$?
[[ "$status" == 42 && "$(cat "$CALLS")" == $'dpkg-query\napt-get update' ]]
status=0
run PACKAGE_STATUS=unpacked INSTALL_RESULT=43 || status=$?
[[ "$status" == 43 ]]

echo "ci-ensure-build-essential: 12 workflow steps, benchmark path and 7 helper cases passed"
