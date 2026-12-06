#!/usr/bin/env bash
# Truth table for scripts/ci-verdict.sh, and the workflow wiring that makes a
# pull request run every leg.
#
# jq is required, not optional: without it the verdict cannot be computed, so
# this test fails rather than passing on a runner that lacks it.
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
cd "$ROOT" || exit 1

pass=0; fail=0
ok() { pass=$((pass + 1)); }
bad() { fail=$((fail + 1)); printf '  FAIL  %s\n' "$1"; }

command -v jq >/dev/null || { echo "ci-verdict: jq is required (apt-get install jq)"; exit 1; }

# needs JSON: every job with one result, then the named jobs overridden.
JOBS="changes-gate changes below-gate below unit-gate unit fixtures-gate fixtures test-gate test test-arm64-gate test-arm64 guest-smoke-gate guest-smoke cli-windows-x86_64-gate cli-windows-x86_64 cli-windows-arm64-gate cli-windows-arm64 checks-gate checks"
needs() {
  local over="$1" res="$2" out="{" sep="" j r
  for j in $JOBS; do
    r=success
    case " $over " in *" $j "*) r="$res" ;; esac
    out="$out$sep\"$j\":{\"result\":\"$r\"}"; sep=","
  done
  echo "$out}"
}
HEAVY_JOBS="$(sed -n 's/^  HEAVY_JOBS: *"\(.*\)"$/\1/p' .github/workflows/ci.yml)"
[ -n "$HEAVY_JOBS" ] && ok || bad "ci.yml declares HEAVY_JOBS in its top-level env"
verdict() { # want code over res [heavy] [heavy now]
  local want="$1" code="$2" over="$3" res="$4" heavy="${5:-true}" now="${6:-true}" got
  needs "$over" "$res" | CODE="$code" HEAVY="$heavy" HEAVY_NOW="$now" HEAVY_JOBS="$HEAVY_JOBS" \
    bash scripts/ci-verdict.sh >/dev/null 2>&1
  got=$?
  if { [ "$want" = green ] && [ $got -eq 0 ]; } || { [ "$want" = red ] && [ $got -ne 0 ]; }; then ok
  else bad "code=$code heavy=$heavy now=$now [$over]=$res: wanted $want, exit $got"; fi
}

verdict green true "" success
for j in $JOBS; do
  verdict red true  "$j" skipped        # code changed: every leg runs
  verdict red true  "$j" failure
  verdict red true  "$j" cancelled
  verdict red false "$j" failure        # documentation only still fails a failure
done
verdict green false "fixtures test test-arm64 guest-smoke" skipped   # documentation only

# THE TOP OF A STACK RUNS EVERYTHING, A LOWER LAYER THE FAST CHECKS
# (owner-approved trial, 2026-11-20). With HEAVY=false the heavy jobs'
# skips are accepted -- all of them, or any of them -- and nothing else is.
verdict green true "$HEAVY_JOBS" skipped false false  # a lower layer: heavy jobs skipped by design
verdict red   true "$HEAVY_JOBS" skipped true true    # the top skipping them is a failure
for j in $JOBS; do
  verdict red true "$j" failure false false           # a job that ran and failed still fails
  verdict red true "$j" failure true false
  verdict red true "$j" cancelled false true          # cancelled, and still the top: a failure
  verdict red true "$j" cancelled true true
  case " $HEAVY_JOBS " in
    *" $j "*) verdict green true "$j" skipped false false
              verdict green true "$j" cancelled true false ;;   # cancelled by the new top: by design
    *) verdict red true "$j" skipped false false        # a fast job's skip is never by design
       verdict red true "$j" cancelled true false ;;     # nor its cancellation
  esac
done
# THE RUN A NEW TOP CANCELLED: it started as the top (HEAVY=true), its heavy
# jobs were cancelled, and asked again it is a lower layer (HEAVY_NOW=false).
# Its fast jobs succeeded, so the gate is green; had one been cancelled
# too, it stays red until ci-cancel-below.sh's re-run brings it back.
verdict green true "$HEAVY_JOBS" cancelled true false
verdict red   true "unit $HEAVY_JOBS" cancelled true false
for j in $HEAVY_JOBS; do
  case " $JOBS " in *" $j "*) ok ;; *) bad "HEAVY_JOBS names $j, which ci-ok does not need" ;; esac
done
needs "" success | CODE=true HEAVY=maybe HEAVY_JOBS="$HEAVY_JOBS" bash scripts/ci-verdict.sh >/dev/null 2>&1 \
  && bad "HEAVY other than true or false is refused" || ok
needs "" success | CODE=true HEAVY=true HEAVY_NOW=maybe HEAVY_JOBS="$HEAVY_JOBS" bash scripts/ci-verdict.sh >/dev/null 2>&1 \
  && bad "HEAVY_NOW other than true or false is refused" || ok
needs "fixtures" skipped | CODE=true HEAVY=false HEAVY_JOBS="" bash scripts/ci-verdict.sh >/dev/null 2>&1 \
  && bad "HEAVY=false with no HEAVY_JOBS is refused" || ok
verdict red   ""    "" success                                                  # no CODE, no verdict
needs "" success | CODE=true bash scripts/ci-verdict.sh >/dev/null 2>&1 && bad "no HEAVY, no verdict" || ok
verdict red   bogus "" success
echo '{}' | CODE=true bash scripts/ci-verdict.sh extra >/dev/null 2>&1 && bad "an argument is refused" || ok

# A PUSH TO MAIN REUSING THE MERGE QUEUE'S GREEN RUN OF THE SAME TREE
# (scripts/ci-reuse-queue-result.sh): every job but changes may be skipped, and
# nothing may fail or be cancelled.
R=https://github.com/o/r/actions/runs/42
reuse() { # want over res [reuse run]
  local want="$1" over="$2" res="$3" run="${4-$R}" got
  needs "$over" "$res" | CODE=true HEAVY=true HEAVY_JOBS="$HEAVY_JOBS" REUSE_RUN="$run" \
    bash scripts/ci-verdict.sh >/dev/null 2>&1
  got=$?
  if { [ "$want" = green ] && [ $got -eq 0 ]; } || { [ "$want" = red ] && [ $got -ne 0 ]; }; then ok
  else bad "reuse=$run [$over]=$res: wanted $want, exit $got"; fi
}
SKIPPED_ON_REUSE="$(for j in $JOBS; do case "$j" in changes-gate|changes) ;; *) printf '%s ' "$j" ;; esac; done)"
reuse green "$SKIPPED_ON_REUSE" skipped
reuse green "" success
reuse red   "changes" skipped
reuse red   "changes-gate" skipped
for j in $JOBS; do
  reuse red "$j" failure
  reuse red "$j" cancelled
done
reuse red "$SKIPPED_ON_REUSE" skipped "not-a-url"
reuse red "$SKIPPED_ON_REUSE" skipped ""          # no reuse: the skips are failures again
out="$(needs "$SKIPPED_ON_REUSE" skipped | CODE=true HEAVY=true HEAVY_JOBS="$HEAVY_JOBS" REUSE_RUN="$R" \
  bash scripts/ci-verdict.sh 2>&1)"
case "$out" in *"reusing $R"*) ok ;; *) bad "the verdict names the run it reuses" ;; esac

# The workflow: ci-ok judges with the script, the unit job runs this test,
# and no job is gated on the event itself: which legs a pull request runs is
# decided by scripts/ci-heavy.sh alone, and the merge queue runs them all.
wf=.github/workflows/ci.yml
grep -q 'bash scripts/ci-verdict.sh' "$wf" && ok || bad "ci-ok judges with ci-verdict.sh"
grep -q 'bash tests/scripts/ci-verdict.sh' "$wf" && ok || bad "the unit job runs this test"
grep -q '^  workflow_dispatch:' "$wf" && ok || bad "ci.yml has a workflow_dispatch trigger"
grep -q '^  pull_request:' "$wf" && ok || bad "ci.yml runs on pull_request"
# One exception, the draft switch (owner, 2026-12-04): a draft pull request
# takes no runner, and ready_for_review starts the full pipeline. It skips the
# whole run, never one leg, so it is allowed only as this exact job-level
# condition -- on the root job and on the always() jobs that would otherwise
# start without it -- and is true on every event but a draft pull request.
# Every other event or profile condition, on a job or a step, still counts.
READY_PR="github.event_name != 'pull_request' || !github.event.pull_request.draft"
event_gates() { # file -> lines gated on a profile or the event, the draft switch aside
  grep -E "^\s+if:.*(profile|github\.event_name)" "$1" \
    | grep -vxF -e "    if: $READY_PR" -e "    if: ($READY_PR) && always()" \
    | wc -l
}
n="$(event_gates "$wf")"
[ "$n" -eq 0 ] && ok || bad "no job or step is gated on a profile or the event, the draft switch aside (found $n)"
grep -qxF "    if: $READY_PR" "$wf" && ok || bad "ci.yml's root job carries the draft switch"
# The exception is that guard and nothing near it.
gate_case() { # want condition
  local f; f="$(mktemp)"
  printf 'jobs:\n  a:\n%s\n' "$2" > "$f"
  local got; got="$(event_gates "$f")"; rm -f "$f"
  if { [ "$1" = allowed ] && [ "$got" -eq 0 ]; } || { [ "$1" = counted ] && [ "$got" -ne 0 ]; }; then ok
  else bad "event gate [$2]: wanted $1, found $got"; fi
}
gate_case allowed "    if: $READY_PR"
gate_case allowed "    if: ($READY_PR) && always()"
gate_case counted "        if: $READY_PR"                                   # on a step
gate_case counted "    if: github.event_name == 'pull_request'"
gate_case counted "    if: github.event_name != 'pull_request'"
gate_case counted "    if: github.event_name == 'merge_group' && always()"
gate_case counted "    if: ($READY_PR) && needs.changes.outputs.heavy == 'true'"
gate_case counted "    if: $READY_PR && always()"                          # unparenthesised: || binds looser
gate_case counted "    if: (github.event_name != 'pull_request') && always()"
gate_case counted "    if: inputs.profile == 'quick'"
[ ! -e scripts/ci-profile.sh ] && ok || bad "scripts/ci-profile.sh is gone, so nothing can choose a quick profile"

[ "$fail" -eq 0 ] || { printf 'ci-verdict: %d passed, %d failed\n' "$pass" "$fail"; exit 1; }
echo "ci-verdict.sh: all $pass checks passed"
