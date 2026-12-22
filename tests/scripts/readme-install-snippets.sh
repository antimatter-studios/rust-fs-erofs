#!/usr/bin/env bash
# README's Installation snippets name this package and its release line.
#
# Cargo looks a dependency up by PACKAGE name, not library name, and "0.4"
# excludes every release from 0.5 on. The snippets once had both wrong
# (#466), and nothing that builds this crate reads them. So this compares
# them with Cargo.toml, which needs no network and no published release:
#
#   - each names the package as `[package] name` does;
#   - the crates.io one asks for the release line of `[package] version`:
#     major.minor below 1.0, major from 1.0 on;
#   - the path one asks for the rust-fs-core this crate asks for, or a
#     consumer gets two of them, whose types do not match.
#
# A PATCH RELEASE NEVER TRIPS IT: 0.9.1 is still "0.9". A release that opens
# a new line does, and is meant to: its pull request changes the one line in
# README, because that release is what makes the old line wrong.
#
#   bash tests/scripts/readme-install-snippets.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

fail() { echo "FAIL  $*" >&2; exit 1; }

# The string value of <key> in [<table>] of a manifest.
manifest_value() {
    awk -v table="[$2]" -v key="$3" '
        /^\[/ { inside = ($0 == table); next }
        inside && $1 == key && $2 == "=" { print; exit }
    ' "$1" | sed -E 's/^[^=]*= *(\{.*version *= *)?"([^"]*)".*/\2/'
}

# "0.9.1" -> "0.9", "1.2.3" -> "1".
release_line() {
    case "$1" in
        0.*) cut -d. -f1,2 <<<"$1" ;;
        *) cut -d. -f1 <<<"$1" ;;
    esac
}

# The dependency lines of the toml snippets under "## Installation", without
# comments or trailing space.
snippets() {
    awk '
        /^## / { section = ($0 == "## Installation") }
        section && /^```toml/ { code = 1; next }
        /^```/ { code = 0 }
        code && / = / { print }
    ' "$1" | sed -E 's/ *#.*//; s/ +$//'
}

# check <manifest> <readme>: prints what is wrong, nothing when all is right.
check() {
    local name version core expected found
    name="$(manifest_value "$1" package name)"
    version="$(manifest_value "$1" package version)"
    core="$(manifest_value "$1" dependencies rust-fs-core)"
    if [[ -z "$name" || -z "$version" || -z "$core" ]]; then
        echo "cannot read the package name, version and rust-fs-core from $1"
        return
    fi
    expected="$name = \"$(release_line "$version")\"
$name = { path = \"../rust-fs-erofs\" }
rust-fs-core = \"$core\""
    found="$(snippets "$2")"
    [[ "$found" == "$expected" ]] ||
        diff <(echo "$expected") <(echo "$found") | sed -n 's/^</Cargo.toml wants:/p; s/^>/README.md says:  /p'
}

# --- 1. The check accepts a right README and refuses each wrong one. ------
mkdir -p "$REPO/tmp"
SANDBOX="$(mktemp -d "$REPO/tmp/readme-install.XXXXXX")"
trap 'rm -rf "$SANDBOX"' EXIT HUP INT TERM

manifest() {
    printf '[package]\nname = "rust-fs-erofs"\nversion = "%s"\n\n[lib]\nname = "fs_erofs"\n\n[dependencies]\nrust-fs-core = { version = "0.7.1", features = ["layers"] }\n' "$1"
}
manifest 0.9.0 > "$SANDBOX/Cargo.toml"
cat > "$SANDBOX/README.md" <<'MD'
## Installation
```toml
[dependencies]
rust-fs-erofs = "0.9"
```
```toml
[dependencies]
rust-fs-erofs = { path = "../rust-fs-erofs" }
rust-fs-core = "0.7.1"   # a comment
```
## Library usage
```toml
unrelated = "1"
```
MD

accepts() {
    local wrong
    wrong="$(check "$SANDBOX/Cargo.toml" "$1")"
    [[ -z "$wrong" ]] || fail "the check refused $2:"$'\n'"$wrong"
}
refuses() {
    [[ -n "$(check "$SANDBOX/Cargo.toml" "$1")" ]] || fail "the check accepted $2"
}
refuses_edit() {
    sed "$1" "$SANDBOX/README.md" > "$SANDBOX/wrong.md"
    ! cmp -s "$SANDBOX/README.md" "$SANDBOX/wrong.md" || fail "the edit for $2 changed nothing"
    refuses "$SANDBOX/wrong.md" "$2"
}

accepts "$SANDBOX/README.md" "a right README"
refuses_edit 's/^rust-fs-erofs = "0.9"/rust-fs-erofs = "0.4"/' "an old release line"
refuses_edit 's/^rust-fs-erofs = {/fs-erofs = {/' "the library name for a path dependency"
refuses_edit 's/^rust-fs-erofs = "/fs-erofs = "/' "the library name for a crates.io dependency"
refuses_edit 's/"0.7.1"/"=0.4.3"/' "another rust-fs-core"
refuses_edit '/^rust-fs-erofs = "/d' "a missing crates.io snippet"
refuses_edit 's/^## Installation/## Install/' "a README with no Installation section"

manifest 0.9.1 > "$SANDBOX/Cargo.toml"
accepts "$SANDBOX/README.md" "a patch release on the same line"
manifest 0.10.0 > "$SANDBOX/Cargo.toml"
refuses "$SANDBOX/README.md" "the line before a new one"

# --- 2. This repository's README is right. --------------------------------
wrong="$(check "$REPO/Cargo.toml" "$REPO/README.md")"
[[ -z "$wrong" ]] ||
    fail "README.md's Installation snippets do not match Cargo.toml:"$'\n'"$wrong"

echo "PASS  README's Installation snippets name this package and its release line"
