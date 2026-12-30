#!/usr/bin/env bash
#
# ci-tier-logs-uploaded.sh -- EVERY JOB THAT RUNS A TIER KEEPS ITS LOG THROUGH
# RUST-FS-CORE'S UPLOAD ACTION.
#
# Every tier writes its whole run to tmp/logs/<tier>.log. On a runner that
# log is gone unless an upload keeps it, and the upload has to go through
# antimatter-studios/rust-fs-core/.github/actions/upload-artifact, which waits
# for the artifact service before uploading (#680). A direct
# actions/upload-artifact is refused: it fails at once on a refused connection
# and loses the log of a job whose tests passed.
#
# The check is proven to refuse before it is trusted: a job that runs a tier
# with no upload, a direct upload, one conditional on success, one uploading
# the wrong path, one ignoring missing logs and one allowed to fail are each
# refused; a correct job is accepted.
#
#   bash tests/scripts/ci-tier-logs-uploaded.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fails=0
passed=0
ok()   { passed=$(( passed + 1 )); }
fail() { echo "FAIL  $*" >&2; fails=$(( fails + 1 )); }

python3 -c 'import yaml' 2>/dev/null \
    || { echo "FAIL  python3's yaml module is required (pip install pyyaml)" >&2; exit 1; }

work="$(mktemp -d "${TMPDIR:-/tmp}/tier-logs-check.XXXXXX")"
trap 'rm -rf "$work"' EXIT

# check FILE... -> prints one violation per line; exits 1 if any.
check() {
    python3 - "$@" <<'PY'
import re, sys, yaml

CORE = "antimatter-studios/rust-fs-core/.github/actions/upload-artifact@"
DIRECT = "actions/upload-artifact@"

def runs_a_tier(steps):
    for s in steps:
        if str(s.get("uses", "")).startswith("./.github/actions/list-test-outcomes"):
            return True
        run = str(s.get("run", ""))
        if re.search(r"(^|[\s;&|])chore\s+guest-smoke(\s|$)", run, re.M):
            return True
        if "tier.sh" in run and "test:" in run:
            return True
        if re.search(r"(^|[\s;&|])chore\s+test(:[a-z]+)?(\s|$)", run, re.M):
            return True
    return False

bad = []
for path in sys.argv[1:]:
    doc = yaml.safe_load(open(path)) or {}
    for name, job in (doc.get("jobs") or {}).items():
        steps = (job or {}).get("steps") or []
        for s in steps:
            if str(s.get("uses", "")).startswith(DIRECT):
                bad.append(f"{path}: jobs.{name}: direct {s.get('uses')}")
        if not runs_a_tier(steps):
            continue
        kept = False
        for s in steps:
            if not str(s.get("uses", "")).startswith(CORE):
                continue
            cond = str(s.get("if", "")).replace("${{", "").replace("}}", "").strip()
            w = s.get("with") or {}
            path_value = str(w.get("path", ""))
            paths = [p.rstrip("/") for p in path_value.split()]
            if ("always()" not in cond or "success()" in cond or "failure()" in cond
                    or "continue-on-error" in s
                    or str(w.get("if-no-files-found", "")) != "error"
                    or not any(p in ("tmp/logs", "tmp/logs/*.log") for p in paths)):
                continue
            kept = True
        if not kept:
            bad.append(f"{path}: jobs.{name}: runs a tier and keeps no logs through {CORE}")

for line in bad:
    print(line)
sys.exit(1 if bad else 0)
PY
}

# --- The real workflows. ------------------------------------------------------
if out="$(check "$REPO"/.github/workflows/*.yml)"; then
    ok "every workflow uploads through rust-fs-core's action"
else
    fail "direct uploads or tier jobs that keep no logs: $(echo "$out" | tr '\n' ' ')"
fi

tier_jobs="$(python3 - "$REPO/.github/workflows/ci.yml" "$REPO/.github/workflows/android.yml" <<'PY'
import re, sys, yaml
count = 0
for path in sys.argv[1:]:
    jobs = (yaml.safe_load(open(path)) or {}).get("jobs") or {}
    for job in jobs.values():
        steps = (job or {}).get("steps") or []
        if any(str(s.get("uses", "")).startswith("./.github/actions/list-test-outcomes")
               or re.search(r"(^|[\s;&|])chore\s+(test(:[a-z]+)?|guest-smoke)(\s|$)", str(s.get("run", "")), re.M)
               or ("tier.sh" in str(s.get("run", "")) and "test:" in str(s.get("run", "")))
               for s in steps):
            count += 1
print(count)
PY
)"
if [ "${tier_jobs:-0}" -ge 7 ]; then
    ok "ci.yml and android.yml have $tier_jobs jobs that run a tier"
else
    fail "at least seven jobs run a tier (found ${tier_jobs:-0}) -- the scan finds nothing to check"
fi

# --- The check refuses what it exists to refuse. -----------------------------
write() {
    cat > "$work/$1.yml" <<YAML
on: pull_request
jobs:
  test:
    runs-on: ubuntu-24.04
    steps:
      - run: chore test
$2
YAML
}
write none ''
write direct '      - uses: actions/upload-artifact@v4
        if: always()
        with:
          path: tmp/logs/*.log
          if-no-files-found: error'
write on-success '      - uses: antimatter-studios/rust-fs-core/.github/actions/upload-artifact@latest
        with:
          path: tmp/logs/*.log
          if-no-files-found: error'
write wrong-path '      - uses: antimatter-studios/rust-fs-core/.github/actions/upload-artifact@latest
        if: always()
        with:
          path: fixtures.tar.gz
          if-no-files-found: error'
write ignore-missing '      - uses: antimatter-studios/rust-fs-core/.github/actions/upload-artifact@latest
        if: always()
        with:
          path: tmp/logs/*.log
          if-no-files-found: ignore'
write may-fail '      - uses: antimatter-studios/rust-fs-core/.github/actions/upload-artifact@latest
        if: always()
        continue-on-error: true
        with:
          path: tmp/logs/*.log
          if-no-files-found: error'
write good '      - uses: antimatter-studios/rust-fs-core/.github/actions/upload-artifact@latest
        if: always()
        with:
          path: tmp/logs/*.log
          if-no-files-found: error'

for shape in none direct on-success wrong-path ignore-missing may-fail; do
    if check "$work/$shape.yml" >/dev/null; then
        fail "a job whose upload is '$shape' is refused"
    else
        ok "a job whose upload is '$shape' is refused"
    fi
done
if check "$work/good.yml" >/dev/null; then
    ok "a job uploading tmp/logs/*.log through rust-fs-core's action with if: always() is accepted"
else
    fail "a job uploading tmp/logs/*.log through rust-fs-core's action with if: always() is accepted"
fi

if [ "$fails" -gt 0 ]; then
    echo "FAIL  $fails tier-log upload violation(s)" >&2
    exit 1
fi
echo "ci-tier-logs-uploaded: all $passed checks passed"
