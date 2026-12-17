#!/usr/bin/env bash
# Every function a C header declares is defined in the BUILT library (#444).
#
#   bash scripts/check-c-abi-symbols.sh <lib.a> <header.h> [<header.h> ...]
#
# The C ABI is behind this crate's `ffi` feature, and core's beneath it. A
# build that forgets `--features ffi` still produces a libfs_erofs.a -- one
# with no C entry points at all -- and a header-only check cannot tell. So
# this reads the archive's defined global symbols with `nm` and requires each
# `name(` a header declares at the start of a declaration line. macOS's
# leading underscore is accepted.
#
# It refuses, rather than passes, a header in which it finds no declaration:
# a scan that matched nothing would otherwise call every library complete.
set -uo pipefail

[ "$#" -ge 2 ] || { echo "usage: $0 <lib.a> <header.h> [<header.h> ...]" >&2; exit 2; }
lib="$1"; shift
[ -f "$lib" ] || { echo "check-c-abi-symbols: no library at $lib" >&2; exit 1; }
command -v nm >/dev/null || { echo "check-c-abi-symbols: nm is not on PATH (binutils, or Xcode's command-line tools)" >&2; exit 1; }

defined="$(nm -g --defined-only "$lib" 2>/dev/null | awk 'NF >= 3 { s = $3; sub(/^_/, "", s); print s }' | sort -u)"

missing=0
total=0
for header in "$@"; do
    [ -f "$header" ] || { echo "check-c-abi-symbols: no header at $header" >&2; exit 1; }
    # A declaration: a line starting with a type, then `name(`. A typedef
    # (`typedef int (*Cb)(...)`) names a type, not a symbol, and is skipped.
    names="$(grep -vE '^\s*typedef\b' "$header" | grep -oE '^[A-Za-z_][A-Za-z0-9_ *]*[ *]([a-z_][a-z0-9_]*)\s*\(' \
        | sed -E 's/.*[ *]([a-z_][a-z0-9_]*)\s*\($/\1/' | sort -u)"
    if [ -z "$names" ]; then
        echo "check-c-abi-symbols: $header declares no function this scan can read" >&2
        exit 1
    fi
    while IFS= read -r name; do
        total=$((total + 1))
        if ! grep -qxF "$name" <<<"$defined"; then
            echo "check-c-abi-symbols: $name ($header) is not defined in $lib" >&2
            missing=$((missing + 1))
        fi
    done <<<"$names"
done

if [ "$missing" -gt 0 ]; then
    echo "check-c-abi-symbols: $missing of $total declared functions missing from $lib" >&2
    exit 1
fi
echo "check-c-abi-symbols: all $total declared functions are defined in $lib"
