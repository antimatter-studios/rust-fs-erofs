#!/usr/bin/env bash
#
# ci-fork-gates.sh -- A PULL REQUEST FROM A FORK TAKES ITS RUNNERS FROM GITHUB.
#
# The antimatter-vps-gate runners refuse a fork pull request before its first
# step ("their gate is GitHub's runners"), and `runner-gate` is only in their
# image. A gate job that named them whatever the pull request came from failed
# every fork pull request before a line of its code was read.
#
# So in each workflow that runs on a pull request, every gate job:
#
#   - runs on ubuntu-24.04 for a fork, antimatter-vps-gate otherwise
#   - asks the runner gate only when it is not a fork
#   - answers the GitHub-hosted label of the class it asks for when the gate
#     was not asked
#
# The check is proven to refuse before it is trusted. One line when every check
# passes, for test:scripts' output budget; each failing check prints its own
# `not ok` line.
#
#   bash tests/scripts/ci-fork-gates.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fails=0
passed=0
ok()   { passed=$(( passed + 1 )); }
fail() { echo "not ok $*" >&2; fails=$(( fails + 1 )); }

command -v python3 >/dev/null \
    || { echo "not ok python3 is required (the ci-gate lint needs it too)" >&2; exit 1; }
python3 -c 'import yaml' 2>/dev/null \
    || { echo "not ok python3's yaml module is required (pip install pyyaml)" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/fork-gates-check.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# check WORKFLOW... -> prints `file: job: why` for each gate job a fork pull
# request could not pass; exits 1 if there is any, or if it found no gate job.
check() {
    python3 - "$@" <<'PY'
import re, sys, yaml

FORK = "github.event.pull_request.head.repo.fork"
RUNS_ON = "${{ %s && 'ubuntu-24.04' || 'antimatter-vps-gate' }}" % FORK
ASK = "${{ !%s }}" % FORK
# The runner gate's classes and the GitHub-hosted label each falls back to.
HOSTED = {
    "linux-x64": "ubuntu-24.04",
    "linux-x64-kvm": "ubuntu-24.04",
    "linux-arm64": "ubuntu-24.04-arm",
    "windows-x64": "windows-latest",
    "windows-arm64": "windows-11-arm",
}

found, gates = [], 0
for path in sys.argv[1:]:
    doc = yaml.safe_load(open(path)) or {}
    on = doc.get("on", doc.get(True)) or {}
    if "pull_request" not in ([on] if isinstance(on, str) else on):
        continue
    for name, job in (doc.get("jobs") or {}).items():
        if "antimatter-vps-gate" not in str(job.get("runs-on", "")):
            continue
        gates += 1
        picks = [s for s in job.get("steps") or [] if "runner-gate pick " in str(s.get("run", ""))]
        if len(picks) != 1:
            found.append(f"{path}: {name}: needs one step that asks the runner gate")
            continue
        pick = picks[0]
        cls = re.search(r"runner-gate pick (\S+)", pick["run"]).group(1)
        if job.get("runs-on") != RUNS_ON:
            found.append(f"{path}: {name}: a fork's gate job cannot run on {job.get('runs-on')}")
        if pick.get("if") != ASK:
            found.append(f"{path}: {name}: a fork's gate job has no runner-gate to ask")
        want = "${{ steps.%s.outputs.runner || '%s' }}" % (pick.get("id"), HOSTED.get(cls))
        if want not in (job.get("outputs") or {}).values():
            found.append(f"{path}: {name}: a fork's {cls} job must be given {HOSTED.get(cls)}")
for line in found:
    print(line)
sys.exit(1 if found or not gates else 0)
PY
}

# --- The real workflows. -----------------------------------------------------
if out="$(check "$REPO"/.github/workflows/*.yml)"; then
    ok
else
    fail "a fork pull request cannot pass these gate jobs:"$'\n'"$out"
fi

# --- The check refuses what it is there to refuse. ---------------------------
good_runs_on="\${{ github.event.pull_request.head.repo.fork && 'ubuntu-24.04' || 'antimatter-vps-gate' }}"
good_if="\${{ !github.event.pull_request.head.repo.fork }}"
good_out="\${{ steps.pick.outputs.runner || 'ubuntu-24.04' }}"
gate() { # runs-on, if, output
    cat >"$work/gate.yml" <<EOF
on:
  pull_request:
jobs:
  unit-gate:
    runs-on: $1
    outputs:
      runner: $3
    steps:
      - id: pick
        if: $2
        run: runner-gate pick linux-x64
EOF
    check "$work/gate.yml" >/dev/null
}
if gate "$good_runs_on" "$good_if" "$good_out"; then ok; else fail "a correct gate job was refused"; fi
if gate antimatter-vps-gate "$good_if" "$good_out"; then fail "a self-hosted gate job was accepted"; else ok; fi
if gate "$good_runs_on" "true" "$good_out"; then fail "a fork asking the gate was accepted"; else ok; fi
if gate "$good_runs_on" "$good_if" "\${{ steps.pick.outputs.runner }}"; then
    fail "a gate job with no fork runner was accepted"
else
    ok
fi

[ "$fails" -eq 0 ] && echo "ci-fork-gates: all $passed checks passed"
