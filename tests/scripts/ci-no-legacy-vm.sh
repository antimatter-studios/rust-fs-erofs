#!/usr/bin/env bash
# Keep the retired guest engine and its box cache out of CI and the harness tasks.
set -euo pipefail
cd "$(dirname "${BASH_SOURCE[0]}")/../.."

status=0
git grep -nEi 'vagrant|box-cache-key' -- .github chores.yml scripts fs-linux-test-harness.toml || status=$?
case "$status" in
    0) echo 'ci-no-legacy-vm: legacy guest engine references found' >&2; exit 1 ;;
    1) echo 'ci-no-legacy-vm: no legacy guest engine references' ;;
    *) exit "$status" ;;
esac
