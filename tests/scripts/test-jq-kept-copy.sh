#!/usr/bin/env bash
# The Windows CLI job uses rust-fs-core's shared install-jq action, and no
# job downloads jq by itself (#487, rust-fs-core#687).
#
# The shared action resolves the newest jq release at run time, checks it
# against that release's sha256sum.txt, and keeps a verified copy in
# actions/cache for an outage. Its own test,
# tests/scripts/test-install-jq.sh in rust-fs-core, holds that behaviour; this
# guard holds the consumer side:
#
#   - ci.yml's cli-windows-x86_64 job uses the shared install-jq@latest action;
#   - no workflow job downloads jq by itself;
#   - the local jq helper scripts and jq-main.yml are gone;
#   - a scheduled workflow calls core's keep-jq.yml, because a push to main can
#     reuse a merge queue run and skip the Windows CLI job, so no copy of jq
#     would be kept on main for every branch to read.
#
# The check is proven on samples before it is trusted.
#
#   bash tests/scripts/test-jq-kept-copy.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fails=0
fail() { fails=$((fails + 1)); echo "FAIL  $*" >&2; }

python3 -c 'import yaml' \
    || { echo "FAIL  python3 with its yaml module is required (scripts/tools.sh)" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/jq-kept.XXXXXX")" || { echo "FAIL  no sandbox" >&2; exit 1; }
trap 'rm -rf "$work"' EXIT

# check ROOT -> prints every consumer-side jq problem, exits 1 if any.
check() {
    python3 - "$1" <<'PY'
import pathlib, re, sys, yaml

root = pathlib.Path(sys.argv[1])
ACTION = "antimatter-studios/rust-fs-core/.github/actions/install-jq@latest"
KEEP = "antimatter-studios/rust-fs-core/.github/workflows/keep-jq.yml@latest"
JOBS = ("cli-windows-x86_64",)
LOCAL = ("scripts/install-jq-windows.sh", "scripts/newest-jq.sh",
         ".github/workflows/jq-main.yml")
DOWNLOAD = re.compile(
    r"(?i)(?:jqlang/jq|"
    r"(?:curl|wget|invoke-webrequest|start-bitstransfer|choco(?:latey)?\s+install)[^\n]*\bjq\b)")

def strings(node):
    if isinstance(node, str):
        yield node
    elif isinstance(node, dict):
        for value in node.values():
            yield from strings(value)
    elif isinstance(node, list):
        for value in node:
            yield from strings(value)

def downloads_jq(step):
    return bool(DOWNLOAD.search("\n".join(strings(step))))

bad = []
for rel in LOCAL:
    if (root / rel).exists():
        bad.append(f"{rel} remains: the local jq helper is replaced by the shared action")

docs = {}
for path in sorted((root / ".github/workflows").glob("*.yml")):
    docs[path.name] = yaml.safe_load(path.read_text()) or {}

ci = docs.get("ci.yml")
if not ci:
    bad.append("ci.yml is missing")
else:
    jobs = ci.get("jobs") or {}
    for name in JOBS:
        job = jobs.get(name)
        if not job:
            bad.append(f"{name} is missing")
            continue
        uses = [str(s.get("uses", "")) for s in job.get("steps") or []
                if isinstance(s, dict)]
        if ACTION not in uses:
            bad.append(f"ci.yml {name} does not use {ACTION}")

for fname, doc in docs.items():
    for name, job in (doc.get("jobs") or {}).items():
        for i, step in enumerate((job or {}).get("steps") or [], 1):
            if isinstance(step, dict) and downloads_jq(step):
                bad.append(f"{fname} {name} step {i} downloads jq by itself")

kept = False
for fname, doc in docs.items():
    on = doc.get("on", doc.get(True)) or {}
    kinds = [on] if isinstance(on, str) else list(on.keys()) if isinstance(on, dict) else []
    if "schedule" not in kinds:
        continue
    for name, job in (doc.get("jobs") or {}).items():
        if isinstance(job, dict) and str(job.get("uses", "")) == KEEP:
            kept = True
if not kept:
    bad.append(f"no scheduled workflow calls {KEEP}: main can skip the Windows CLI job and keep no copy of jq")

print("\n".join(bad))
sys.exit(1 if bad else 0)
PY
}

# sample: a clean tree the check accepts, and each way of breaking it.
sample() {
    rm -rf "$work/s"
    mkdir -p "$work/s/.github/workflows" "$work/s/scripts"
    cat > "$work/s/.github/workflows/ci.yml" <<'YAML'
on: push
jobs:
  cli-windows-x86_64:
    steps:
      - uses: antimatter-studios/rust-fs-core/.github/actions/install-jq@latest
      - run: jq --version
YAML
    cat > "$work/s/.github/workflows/keep-jq.yml" <<'YAML'
on:
  schedule:
    - cron: '41 2 * * 1,4'
  workflow_dispatch:
jobs:
  keep:
    uses: antimatter-studios/rust-fs-core/.github/workflows/keep-jq.yml@latest
YAML
}
accepted() {
    local out status=0
    out="$(check "$work/s" 2>&1)" || status=$?
    [ "$status" -eq 0 ] || fail "control: $1 was refused: $out"
}
refused() {
    local out status=0
    out="$(check "$work/s" 2>&1)" || status=$?
    [ "$status" -eq 1 ] || fail "control: $1 was not refused (exit $status): $out"
    grep -qF -- "$2" <<< "$out" || fail "control: $1 was refused without '$2': $out"
}

sample
accepted "the shared action and a scheduled keep-jq caller"

sample
sed -i 's#install-jq@latest#jq-windows#' "$work/s/.github/workflows/ci.yml"
refused "a local jq action" "cli-windows-x86_64 does not use"

sample
cat > "$work/s/.github/workflows/other.yml" <<'YAML'
on: push
jobs:
  other:
    steps:
      - run: curl -fLO https://github.com/jqlang/jq/releases/latest/download/jq-windows-amd64.exe
YAML
refused "a direct jq download" "other.yml other step 1 downloads jq by itself"

sample
rm "$work/s/.github/workflows/keep-jq.yml"
refused "no scheduled keep-jq caller" "no scheduled workflow calls"

sample
sed -i 's#workflows/keep-jq.yml@latest#workflows/jq-main.yml#' "$work/s/.github/workflows/keep-jq.yml"
refused "a local jq-main caller" "no scheduled workflow calls"

sample
touch "$work/s/scripts/newest-jq.sh"
refused "a remaining local helper" "scripts/newest-jq.sh remains"

# --- The real tree. ----------------------------------------------------------
if out="$(check "$REPO" 2>&1)"; then
    :
else
    while IFS= read -r line; do
        [ -n "$line" ] && fail "$line"
    done <<< "$out"
fi

[ "$fails" -eq 0 ] || exit 1
echo "PASS  the Windows CLI job uses the shared install-jq action and keep-jq keeps a copy on main"
