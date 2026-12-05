#!/usr/bin/env bash
#
# fixtures-key.sh  print the key of the test-disks/ fixtures this checkout builds
#
# Two checkouts with the same key build the same fixtures, so a build made from one
# can be used by the other. The key is what decides what they hold: the recipes, the
# script that builds the guest's tools, the guest's config, the harness version and
# the architecture. What is in none of them, such as a newer compression library in
# Debian, is picked up once a week: the ISO week is in the key too, in UTC. `v1` is for
# building them all again sooner.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$REPO"
harness="$(sed -n 's/^ *LINUX_HARNESS_REF: *//p' chores.yml)"
[ -n "$harness" ] || { echo "fixtures-key.sh: no LINUX_HARNESS_REF in chores.yml" >&2; exit 1; }
# A moving tag keys on the commit it names, never on the word: the key must
# change when the tag moves. --harness-sha prints only that commit.
if [ "$harness" = latest ]; then
    if [ -z "${LINUX_HARNESS_SHA:-}" ]; then
        url="$(sed -n 's/^ *LINUX_HARNESS_URL: *//p' chores.yml)"
        LINUX_HARNESS_SHA="$(git ls-remote "$url" refs/tags/latest | cut -f1)"
    fi
    [[ "$LINUX_HARNESS_SHA" =~ ^[0-9a-f]{40}$ ]] ||
        { echo "fixtures-key.sh: cannot resolve the harness's latest tag" >&2; exit 1; }
    harness="$LINUX_HARNESS_SHA"
fi
if [ "${1:-}" = --harness-sha ]; then printf '%s\n' "$harness"; exit 0; fi
sums="$(sha256sum test-disks/build-fixtures.sh test-disks/guest-build-images.sh \
    test-disks/sparse-copy.sh scripts/fixtures-pack.sh scripts/vm-setup.sh fs-linux-test-harness.toml)"
hash="$(printf '%s\nharness %s\n' "$sums" "$harness" | sha256sum | cut -d' ' -f1)"
week="$(date -u ${FIXTURES_DAY:+-d "$FIXTURES_DAY"} +%G-W%V)"
printf 'fixtures-v1-%s-%s-%s\n' "$(uname -m)" "$week" "$hash"
