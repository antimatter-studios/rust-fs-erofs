#!/usr/bin/env bash
# rust-fs-core's scripts/check-c-abi-symbols.sh, run in place, passes an archive
# defining every declared function, and fails one missing a function, an empty
# header and a missing archive (#444, #479). A gate that cannot fail is no gate.
#
#   bash tests/scripts/check-c-abi-symbols.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
CHECK="$REPO/../rust-fs-core/scripts/check-c-abi-symbols.sh"
# QUIET, like every test in this directory: a passing check prints nothing.
fails=0 passes=0
ok()   { passes=$(( passes + 1 )); }
fail() { echo "not ok $*" >&2; fails=$(( fails + 1 )); }

[ -f "$CHECK" ] || { echo "check-c-abi-symbols: no $CHECK (chore siblings checks rust-fs-core out)" >&2; exit 1; }
command -v cc >/dev/null || { echo "check-c-abi-symbols: needs cc (a C compiler) to build its stand-in archive" >&2; exit 1; }
command -v ar >/dev/null || { echo "check-c-abi-symbols: needs ar to build its stand-in archive" >&2; exit 1; }

mkdir -p "$REPO/tmp"
work="$(mktemp -d "$REPO/tmp/c-abi-symbols.XXXXXX")" || { echo "check-c-abi-symbols: no sandbox" >&2; exit 1; }
trap 'rm -rf "$work"' EXIT

cat >"$work/h.h" <<'H'
#include <stdint.h>
typedef struct FsCoreDevice FsCoreDevice;
typedef int (*FsCoreReadCb)(void *ctx, uint64_t offset);
/* fs_erofs_comment(void) is prose, not a declaration. */
void *fs_erofs_mount(const char *path);
int fs_erofs_readlink(void *fs, const char *path, char *buf, uint64_t len);
void fs_core_device_close(FsCoreDevice *dev);
H
printf 'void *fs_erofs_mount(const char *p){(void)p;return 0;}\nint fs_erofs_readlink(void *f, const char *p, char *b, unsigned long n){(void)f;(void)p;(void)b;(void)n;return 0;}\nvoid fs_core_device_close(void *d){(void)d;}\n' >"$work/all.c"
printf 'void *fs_erofs_mount(const char *p){(void)p;return 0;}\nvoid fs_core_device_close(void *d){(void)d;}\n' >"$work/short.c"
for v in all short; do
    cc -c "$work/$v.c" -o "$work/$v.o" && ar rcs "$work/lib$v.a" "$work/$v.o" \
        || { echo "check-c-abi-symbols: could not build the stand-in archive lib$v.a" >&2; exit 1; }
done
printf '/* nothing declared */\n' >"$work/empty.h"

out="$(bash "$CHECK" "$work/liball.a" "$work/h.h" 2>&1)"
if [ $? -eq 0 ] && grep -q 'all 3 declared' <<<"$out"; then ok; else fail "a complete archive, all 3 declarations read: $out"; fi

out="$(bash "$CHECK" "$work/libshort.a" "$work/h.h" 2>&1)"
if [ $? -ne 0 ] && grep -q 'fs_erofs_readlink' <<<"$out"; then ok; else fail "a missing function fails and is named: $out"; fi

out="$(bash "$CHECK" "$work/liball.a" "$work/empty.h" 2>&1)"
if [ $? -ne 0 ]; then ok; else fail "a header with no readable declaration passed: $out"; fi

out="$(bash "$CHECK" "$work/nope.a" "$work/h.h" 2>&1)"
if [ $? -ne 0 ]; then ok; else fail "a missing archive passed: $out"; fi

[ "$fails" -eq 0 ] || { echo "check-c-abi-symbols: $fails of $(( passes + fails )) checks failed" >&2; exit 1; }
