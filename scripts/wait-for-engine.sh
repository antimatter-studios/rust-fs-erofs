#!/usr/bin/env bash
#
# wait-for-engine.sh -- wait a bounded time for the container engine, and FAIL
# when none answers, naming the runner and the engine's state.
#
# A job that builds the oracle image (scripts/oracle/build.sh) needs the
# engine. One started on a homelab runner with no docker socket, failed inside
# that build and took a pull request out of its merge group, and its log did
# not say what state the engine was in (#461).
#
# This is never a skip: no engine, no job. A success prints how long the engine
# took, which is what shows whether engines start late at all.
#
#   ENGINE_WAIT_SECS       how long to wait in all (120: chosen, not measured)
#   ENGINE_WAIT_POLL_SECS  the pause between two questions (2)
#   ENGINE_WAIT_CALL_SECS  how long one question may take (10)
set -uo pipefail

limit="${ENGINE_WAIT_SECS:-120}"
poll="${ENGINE_WAIT_POLL_SECS:-2}"
call="${ENGINE_WAIT_CALL_SECS:-10}"
runner="${RUNNER_NAME:-$(hostname)}"

fail() { echo "::error::wait-for-engine: runner $runner: $*" >&2; exit 1; }

for n in "$limit" "$poll" "$call"; do
    [[ "$n" =~ ^[0-9]+$ ]] || fail "'$n' is not a whole number of seconds"
done
# To timeout(1), 0 means no limit at all.
[ "$call" -gt 0 ] || fail "ENGINE_WAIT_CALL_SECS must be at least 1"
command -v timeout >/dev/null || fail "timeout(1) is not installed (coreutils)"
# Waiting does not install a client.
command -v docker >/dev/null || fail "no docker client is installed"

SECONDS=0
asked=0
while :; do
    asked=$(( asked + 1 ))
    # The server's version, not the client's: only the engine can answer it.
    answer="$(timeout -k 2 "$call" docker version --format '{{.Server.Version}}' 2>&1)"
    status=$?
    if [ "$status" -eq 0 ]; then
        echo "wait-for-engine: runner $runner: engine $answer answered after ${SECONDS}s (question $asked)"
        exit 0
    fi
    [ "$SECONDS" -lt "$limit" ] || break
    sleep "$poll"
done

case "$status" in
    124|137) answer="no answer within ${call}s${answer:+: $answer}" ;;
esac
endpoint="${DOCKER_HOST:-$(timeout -k 2 "$call" docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null)}"
case "$endpoint" in
    unix://*)
        sock="${endpoint#unix://}"
        if [ -S "$sock" ]; then state="socket $sock exists, but the engine does not answer"
        elif [ -e "$sock" ]; then state="$sock is not a socket"
        else state="socket $sock does not exist"
        fi ;;
    *) state="endpoint ${endpoint:-unknown} does not answer" ;;
esac
# One line: an annotation ends at the first newline.
fail "the container engine did not answer in ${SECONDS}s ($asked questions); $state; last answer (exit $status): ${answer//$'\n'/ }"
