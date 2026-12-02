#!/usr/bin/env bash
# Whether the checks job may pass. OUTCOMES must each be `success`. BENCHMARK must be `success` when WANTED is
# true, and `skipped` when it is false: nothing else counts, a missing outcome included.
set -euo pipefail
[ $# -eq 0 ] || { echo "usage: ci-checks-verdict.sh   (configured by its environment)" >&2; exit 2; }
case "${WANTED:-}" in
  true) want=success ;;
  false) want=skipped ;;
  *) echo "::error::ci-checks-verdict.sh: WANTED is '${WANTED:-}', not true or false"; exit 1 ;;
esac
bad=""
judge() { # want name=outcome...
  local want="$1" pair; shift
  [ $# -gt 0 ] || bad="$bad nothing-to-judge"
  for pair in "$@"; do [ "${pair#*=}" = "$want" ] || bad="$bad $pair"; done
}
# shellcheck disable=SC2086  # the words are the point
judge success ${OUTCOMES:-}
# shellcheck disable=SC2086
judge "$want" ${BENCHMARK:-}
[ -z "$bad" ] || { echo "::error::not as it should be:$bad"; exit 1; }
echo "every check is as it should be"
