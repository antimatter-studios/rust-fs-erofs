#!/usr/bin/env bash
set -euo pipefail

repo="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
export PATH="$work:$PATH" CALLS="$work/calls"

cat >"$work/dpkg-query" <<'STUB'
#!/usr/bin/env bash
set -eu
[[ "$*" == '-W -f=${db:Status-Status} build-essential' ]]
printf '%s\n' dpkg-query >>"$CALLS"
printf '%s' "$PACKAGE_STATUS"
exit "${QUERY_RESULT:-0}"
STUB
cat >"$work/sudo" <<'STUB'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$*" >>"$CALLS"
if [[ "$*" == 'apt-get update' ]]; then
    exit "${UPDATE_RESULT:-0}"
fi
exit "${INSTALL_RESULT:-0}"
STUB
chmod +x "$work"/{dpkg-query,sudo}

run() {
    : >"$CALLS"
    env RUNNER_OS=Linux RUNNER_ENVIRONMENT=self-hosted PACKAGE_STATUS=installed \
        "$@" bash "$repo/scripts/ci-ensure-build-essential.sh"
}

run RUNNER_ENVIRONMENT=github-hosted
[[ ! -s "$CALLS" ]]
run RUNNER_OS=macOS
[[ ! -s "$CALLS" ]]
run
[[ "$(cat "$CALLS")" == dpkg-query ]]
run PACKAGE_STATUS= QUERY_RESULT=1
[[ "$(cat "$CALLS")" == $'dpkg-query\napt-get update\napt-get install -y build-essential' ]]
run PACKAGE_STATUS=unpacked
[[ "$(cat "$CALLS")" == $'dpkg-query\napt-get update\napt-get install -y build-essential' ]]

status=0
run PACKAGE_STATUS=unpacked UPDATE_RESULT=42 || status=$?
[[ "$status" == 42 && "$(cat "$CALLS")" == $'dpkg-query\napt-get update' ]]
status=0
run PACKAGE_STATUS=unpacked INSTALL_RESULT=43 || status=$?
[[ "$status" == 43 ]]

echo "ci-ensure-build-essential: all 7 checks passed"
