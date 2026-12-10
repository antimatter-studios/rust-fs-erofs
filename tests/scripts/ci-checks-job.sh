#!/usr/bin/env bash
# The one job of short checks runs every check, and its verdict accepts nothing less. With no argument it checks
# ci.yml, then breaks copies of it in one way at a time and requires each to be refused.
#
#   ci-checks-job.sh [WORKFLOW]
set -uo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.." || exit 1
wf="${1:-.github/workflows/ci.yml}"
fails=0
fail() { printf '  FAIL  %s\n' "$1"; fails=$((fails + 1)); }

job="$(awk '$0 == "  checks:" {f=1; next} f && /^  [a-z]/ {f=0} f' "$wf")"
for gone in cli semver benchmark; do
  grep -q "^  $gone:" "$wf" && fail "$gone is a job of its own again"
done
grep -q 'continue-on-error' <<<"$job" && fail "a failure is forgiven"
while read -r run; do
  [ "$(grep -cF -- "$run" <<<"$job")" -eq 1 ] || fail "not run exactly once: $run"
done <<'RUNS'
run: chore cli:install
run: chore test:cli
package-cli.sh "$version" linux-x86_64
run: chore check:semver
run: cargo test --locked --lib --no-default-features
cargo bench --locked --features bench-reuse,bench-liblz4 --bench erofs_lz4hc
run: bash scripts/ci-checks-verdict.sh
RUNS
for id in tier tarball semver stateless benchmark; do
  [ "$(grep -c "^        id: $id\$" <<<"$job")" -eq 1 ] || fail "no step has the id $id"
  grep -E '^ +(OUTCOMES|BENCHMARK):' <<<"$job" | grep -qF "steps.$id.outcome" || fail "the verdict does not read $id"
done
plan="needs.changes.outputs.code == 'true'"
[ "$(grep -cF "needs.changes.outputs.code == 'true'" <<<"$job")" -ge 3 ] || fail "the benchmark's plan is not the one the verdict is told"
grep -A1 'id: semver' <<<"$job" | grep -q '!cancelled()' || fail "semver does not run after a failure"
grep -A1 -- '- name: Every check ran and succeeded' <<<"$job" | grep -q 'if: ${{ !cancelled() }}' || fail "the verdict does not always run"
awk '$0 == "  ci-ok:" {f=1; next} f && /^  [a-z]/ {f=0} f' "$wf" |
  grep '^    needs: .*checks-gate, checks' >/dev/null || fail "ci-ok does not need the job"
[ "$fails" -eq 0 ] || exit 1
[ $# -eq 0 ] || exit 0

verdict() { # want wanted outcomes benchmark
  local got=green
  WANTED="$2" OUTCOMES="$3" BENCHMARK="$4" bash scripts/ci-checks-verdict.sh >/dev/null 2>&1 || got=red
  [ "$got" = "$1" ] || fail "wanted=$2 [$3] [$4]: $got, not $1"
}
all="cli=success tarball=success semver=success"
verdict green true  "$all" "stateless=success benchmark=success"
verdict green false "$all" "stateless=skipped benchmark=skipped"
for bad in failure cancelled skipped ""; do
  verdict red true "cli=$bad tarball=success semver=success" "stateless=success benchmark=success"
  verdict red true "cli=success tarball=success semver=$bad" "stateless=success benchmark=success"
  verdict red true "$all" "stateless=success benchmark=$bad"
done
verdict red false "$all" "stateless=skipped benchmark=failure"
verdict red true  "" "stateless=success benchmark=success"
verdict red true  "$all" ""
verdict red maybe "$all" "stateless=success benchmark=success"

broken="$(mktemp)"
trap 'rm -f "$broken"' EXIT
tried=0
while IFS='|' read -r what edit; do
  sed "$edit" "$wf" > "$broken"
  if cmp -s "$wf" "$broken"; then fail "this changed nothing: $what"; continue; fi
  bash "${BASH_SOURCE[0]}" "$broken" >/dev/null 2>&1 && fail "accepted: $what"
  tried=$((tried + 1))
done <<'BREAKS'
the semver check is gone|/run: chore check:semver/d
the tools are not tested|/run: chore test:cli/d
the benchmark is gone|/--bench erofs_lz4hc/d
the verdict does not read semver|s/ semver=\${{ steps.semver.outcome }}//
the verdict is gone|/ci-checks-verdict.sh$/d
a failure is forgiven|s/^        id: semver$/&\n        continue-on-error: true/
semver stops after a failure|/^        id: semver$/{n;d}
the verdict runs only on success|s/        if: \${{ !cancelled() }}$/        if: success()/
ci-ok does not need the job|s/checks-gate, checks, ci-ok-gate/ci-ok-gate/
the verdict is told another plan|s/^\( *WANTED: \).*/\1false/
BREAKS
[ "$fails" -eq 0 ] || exit 1
echo "ci-checks-job: every check runs, and $tried ways to break it are caught"
