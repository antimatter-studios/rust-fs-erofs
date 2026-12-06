#!/usr/bin/env bash
# Whether ci-ok may call a run green.
#
#   ci-verdict.sh   reads the jobs' toJSON(needs) on stdin, with CODE (and,
#                   on a reused push, REUSE_RUN and REUSE_KEEP) in the
#                   environment, and exits 1 naming every job that is not
#                   green
#
# Every event runs every leg: a pull request, the merge queue, a push to main
# or a tag, and a manual run alike. A pull request used to run a quick
# profile of unit, lint and semver (#205), which left the merge queue as the
# first run of the oracle, kernel and CLI legs for any change. A break there
# then surfaced in a queue group instead of on the pull request that caused
# it, and could remove other pull requests from the queue with it. Nor is a
# pull request's position in a stack a reason to run less: every ready pull
# request runs everything, so a stack costs one full run per layer and no
# layer waits to see the failure on the one below it. Speed is not worth that.
#
# A SKIPPED JOB IS ACCEPTED ONLY when the change is documentation alone
# (CODE=false), which skips the jobs that boot the VM or read its fixtures.
# A failed job is never accepted, and neither is a cancelled one: a newer push
# cancels a pull request's superseded run as a whole, so ci-ok never sees a
# cancelled job it could call by design.
#
# REUSE_RUN is set only on a push to main whose tree the merge queue already
# passed (scripts/ci-reuse-queue-result.sh): the URL of the run reused. Then
# every job may be skipped except the ones that decided it (REUSE_KEEP), and
# the verdict names the run. A failed or cancelled job still fails it.
set -euo pipefail

[ $# -eq 0 ] || { echo "usage: ci-verdict.sh < needs.json" >&2; exit 2; }
code="${CODE:-}"
case "$code" in
  true|false) ;;
  *) echo "::error::ci-verdict.sh: CODE is '$code', not true or false"; exit 1 ;;
esac
command -v jq >/dev/null || { echo "::error::ci-verdict.sh: jq is required"; exit 1; }
needs="$(cat)"
reuse_run="${REUSE_RUN:-}"
if [ -n "$reuse_run" ]; then
  case "$reuse_run" in
    https://github.com/*/actions/runs/[0-9]*) ;;
    *) echo "::error::ci-verdict.sh: REUSE_RUN is '$reuse_run', not a run's URL"; exit 1 ;;
  esac
  echo "$needs" | jq -r 'to_entries[] | "\(.key): \(.value.result)"'
  bad="$(echo "$needs" | jq -r --arg keep "${REUSE_KEEP:-changes-gate changes}" '
    ($keep | split(" ") | map(select(. != ""))) as $keep
    | [to_entries[]
       | select(.value.result != "success"
                and (.value.result != "skipped" or (.key | IN($keep[]))))
       | .key] | join(", ")')"
  if [ -n "$bad" ]; then
    echo "::error::not green: $bad (failed, cancelled, or skipped where it must run)"
    exit 1
  fi
  msg="the merge queue already passed this tree: reusing $reuse_run"
  echo "::notice::$msg"
  [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "$msg" >> "$GITHUB_STEP_SUMMARY"
  echo "all required jobs succeeded or were reused"
  exit 0
fi
echo "$needs" | jq -r 'to_entries[] | "\(.key): \(.value.result)"'
echo "code changed: $code"
bad="$(echo "$needs" | jq -r --arg code "$code" '
  [to_entries[]
   | select(.value.result != "success")
   | select((.value.result == "skipped" and $code == "false") | not)
   | .key] | join(", ")')"
if [ -n "$bad" ]; then
  echo "::error::not green: $bad (failed, cancelled or skipped)"
  exit 1
fi
echo "all required jobs succeeded"
