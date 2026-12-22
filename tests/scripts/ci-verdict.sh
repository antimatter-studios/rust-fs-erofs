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
JOBS="changes-gate changes unit-gate unit fixtures-gate fixtures test-gate test test-arm64-gate test-arm64 guest-smoke-gate guest-smoke cli-windows-x86_64-gate cli-windows-x86_64 cli-windows-arm64-gate cli-windows-arm64 checks-gate checks"
needs() {
  local over="$1" res="$2" out="{" sep="" j r
  for j in $JOBS; do
    r=success
    case " $over " in *" $j "*) r="$res" ;; esac
    out="$out$sep\"$j\":{\"result\":\"$r\"}"; sep=","
  done
  echo "$out}"
}
verdict() { # want code over res
  local want="$1" code="$2" over="$3" res="$4" got
  needs "$over" "$res" | CODE="$code" bash scripts/ci-verdict.sh >/dev/null 2>&1
  got=$?
  if { [ "$want" = green ] && [ $got -eq 0 ]; } || { [ "$want" = red ] && [ $got -ne 0 ]; }; then ok
  else bad "code=$code [$over]=$res: wanted $want, exit $got"; fi
}

verdict green true "" success
for j in $JOBS; do
  verdict red true  "$j" skipped        # code changed: every leg runs
  verdict red true  "$j" failure
  verdict red true  "$j" cancelled
  verdict red false "$j" failure        # documentation only still fails a failure
done
verdict green false "fixtures test test-arm64 guest-smoke" skipped   # documentation only

verdict red   ""    "" success                                                  # no CODE, no verdict
verdict red   bogus "" success
echo '{}' | CODE=true bash scripts/ci-verdict.sh extra >/dev/null 2>&1 && bad "an argument is refused" || ok

# A PUSH TO MAIN REUSING THE MERGE QUEUE'S GREEN RUN OF THE SAME TREE
# (scripts/ci-reuse-queue-result.sh): every job but changes may be skipped, and
# nothing may fail or be cancelled.
R=https://github.com/o/r/actions/runs/42
reuse() { # want over res [reuse run]
  local want="$1" over="$2" res="$3" run="${4-$R}" got
  needs "$over" "$res" | CODE=true REUSE_RUN="$run" \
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
out="$(needs "$SKIPPED_ON_REUSE" skipped | CODE=true REUSE_RUN="$R" \
  bash scripts/ci-verdict.sh 2>&1)"
case "$out" in *"reusing $R"*) ok ;; *) bad "the verdict names the run it reuses" ;; esac

# The workflow: ci-ok judges with the script, the unit job runs this test,
# and no job is gated on the event itself: every event runs every leg, and
# only a change to documentation alone skips the jobs that boot the VM.
wf=.github/workflows/ci.yml
grep -q 'bash scripts/ci-verdict.sh' "$wf" && ok || bad "ci-ok judges with ci-verdict.sh"
grep -q 'bash tests/scripts/ci-verdict.sh' "$wf" && ok || bad "the unit job runs this test"
grep -q '^  workflow_dispatch:' "$wf" && ok || bad "ci.yml has a workflow_dispatch trigger"
grep -q '^  pull_request:' "$wf" && ok || bad "ci.yml runs on pull_request"
# A job or step says nothing about the event itself. Whether a run does the
# work at all is one job's decision, run-pipeline (#457): a draft pull request
# is held back unless it carries the label `run-pipeline:true`, and ci-ok
# fails on one that is. Every other job reads that answer, and
# tests/scripts/run-pipeline-gate.py runs the decision and ci-ok's own step
# for every kind of event.
RUN="needs.run-pipeline.outputs.run == 'true'"
OLD_SWITCH="github.event_name != 'pull_request' || !github.event.pull_request.draft"
event_gates() { # file -> how many `if:` lines read a profile or the event
  grep -cE '^[[:space:]]+if:.*(profile|github\.event_name)' "$1"
}
n="$(event_gates "$wf")"
[ "$n" -eq 0 ] && ok || bad "no job or step is gated on a profile or the event (found $n)"
grep -qxF "    if: $RUN" "$wf" && ok || bad "ci.yml's root job reads the run-pipeline decision"
python3 tests/scripts/run-pipeline-gate.py && ok || bad "drafts run only with run-pipeline:true, and ci-ok fails without it"
gate_case() { # want condition
  local f; f="$(mktemp)"
  printf 'jobs:\n  a:\n%s\n' "$2" > "$f"
  local got; got="$(event_gates "$f")"; rm -f "$f"
  if { [ "$1" = allowed ] && [ "$got" -eq 0 ]; } || { [ "$1" = counted ] && [ "$got" -ne 0 ]; }; then ok
  else bad "event gate [$2]: wanted $1, found $got"; fi
}
gate_case allowed "    if: $RUN"
gate_case allowed "    if: ($RUN) && always()"
gate_case counted "    if: $OLD_SWITCH"
gate_case counted "    if: ($OLD_SWITCH) && always()"
gate_case counted "        if: $OLD_SWITCH"                                 # on a step
gate_case counted "    if: github.event_name == 'pull_request'"
gate_case counted "    if: github.event_name != 'pull_request'"
gate_case counted "    if: github.event_name == 'merge_group' && always()"
gate_case counted "    if: ($RUN) && (github.event_name != 'pull_request')"
gate_case counted "    if: inputs.profile == 'quick'"
[ ! -e scripts/ci-profile.sh ] && ok || bad "scripts/ci-profile.sh is gone, so nothing can choose a quick profile"

[ "$fail" -eq 0 ] || { printf 'ci-verdict: %d passed, %d failed\n' "$pass" "$fail"; exit 1; }
echo "ci-verdict.sh: all $pass checks passed"
