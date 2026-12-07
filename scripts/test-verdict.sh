#!/usr/bin/env bash
# test-verdict.sh TIER [TIER...]  the last line a green `chore test` prints
#
# One number and one path. Each named tier has a log in tmp/logs/<tier>.log
# (written by ../rust-fs-core/scripts/tier.sh); this reads the cargo result lines out of them
# and prints the total.
#
# WHAT THE NUMBER COUNTS is EXECUTIONS, and `chore test` runs each test once:
# its tiers and its release pass are disjoint (#403, #723), so the total is the
# distinct tests that invocation ran. It is a count of what RAN rather than of
# what exists, so a tier quietly stopping shows up as a drop here and in nothing
# else -- and a suite a pass ran twice as a rise, which tests/ci_profile.rs
# refuses outright.
#
# A missing log is a failure, not a zero: it means a tier did not run.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LOGS="$REPO/tmp/logs"

total=0
tiers=0
for tier in "$@"; do
    log="$LOGS/$tier.log"
    if [ ! -f "$log" ]; then
        echo "test-verdict.sh: $log is missing -- the $tier tier did not run." >&2
        exit 1
    fi
    n="$(awk '/^test result: ok\./ { sum += $4 } END { print sum + 0 }' "$log")"
    total=$(( total + n ))
    tiers=$(( tiers + 1 ))
done

printf '%s\n' "test: $tiers tiers green, $total test executions -- logs in tmp/logs/"
