#!/usr/bin/env bash
#
# fixtures-pack.sh pack     put the built fixtures in fixtures.tar.gz, and their sums
#                           in fixtures.sha256
# fixtures-pack.sh unpack   put them back in test-disks/; exit 1 unless every one is
#                           there and is what it was
#
# Only what `chore fixtures` builds: the images git ignores. The committed ones stay.
set -euo pipefail

cd "$(dirname "${BASH_SOURCE[0]}")/.."
case "${1:-}" in
    pack)
        test-disks/build-fixtures.sh --check
        names="$(cd test-disks && git ls-files --others --ignored --exclude-standard -- 'erofs-*.img')"
        [ -n "$names" ] || { echo "fixtures-pack.sh: no built fixture" >&2; exit 1; }
        # shellcheck disable=SC2086  # one name per word, none with spaces
        tar --sparse -czf fixtures.tar.gz -C test-disks $names
        # shellcheck disable=SC2086
        (cd test-disks && sha256sum $names) > fixtures.sha256
        ;;
    unpack)
        tar --sparse -xzf fixtures.tar.gz -C test-disks
        [ -s fixtures.sha256 ]
        (cd test-disks && sha256sum --check --strict --quiet ../fixtures.sha256)
        test-disks/build-fixtures.sh --check
        # Each image the list names was in the sums, not left here by something else.
        for image in $(cd test-disks && git ls-files --others --ignored --exclude-standard -- 'erofs-*.img'); do
            grep -qE "  $image\$" fixtures.sha256 || { echo "fixtures-pack.sh: $image has no sum" >&2; exit 1; }
        done
        ;;
    *) echo "usage: fixtures-pack.sh pack|unpack" >&2; exit 2 ;;
esac
