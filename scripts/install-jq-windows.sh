#!/usr/bin/env bash
# install-jq-windows.sh KEPT_DIR -- the newest jq for the Windows CLI job, or
# a kept copy of a published one while the release storage is down.
#
# No version and no SHA-256 is written here (#458). What a jq must match comes
# from its publisher, never from the cache: the `digest` the releases API
# gives for the file, or else the release's own sha256sum.txt.
#
# GitHub serves every release asset from one host, and it has answered 504 for
# longer than any retry lasts (#453). So the workflow keeps KEPT_DIR in
# actions/cache. When the newest jq cannot be had, the copy in it is used if
# any published release has its SHA-256. The API that says so is another host
# than the release storage. A copy nobody vouches for is refused, and with
# neither a usable copy nor a download this fails.
#
# Writes `fresh=true` to GITHUB_OUTPUT when it downloaded a jq worth keeping.
#
# tests/scripts/test-jq-newest.sh and tests/scripts/test-jq-kept-copy.sh run
# this with the network stubbed.
set -euo pipefail

asset="jq-windows-amd64.exe"
storage=https://github.com/jqlang/jq/releases/download

kept="${1:?usage: install-jq-windows.sh KEPT_DIR}"
mkdir -p "$kept"
jq="$kept/jq.exe"
part="$kept/jq.exe.part"
work="$(mktemp -d "${RUNNER_TEMP:?}/install-jq.XXXXXX")"
trap 'rm -rf "$work" "$part"' EXIT

# Read from stdin: sha256sum escapes a file name that holds a backslash, and
# marks the sum it prints for one.
sum_of() { sha256sum < "$1" | cut -d' ' -f1; }

fetch() {
    curl -fsSL --retry 5 --retry-delay 5 --retry-max-time 60 --connect-timeout 20 --max-time 120 "$@"
}

# The token goes to the API and to no other host. Without one, the API's limit
# is shared by every job behind the runner's address.
api() {
    local auth=()
    [ -z "${GH_TOKEN:-}" ] || auth=(-H "Authorization: Bearer $GH_TOKEN")
    fetch ${auth[@]+"${auth[@]}"} "https://api.github.com/repos/jqlang/jq/releases$1"
}

# The SHA-256 of $asset in each release of an API answer. There is no jq yet
# to read it with. An asset's `name` comes before its `digest`, and a quote
# inside a JSON string is escaped, so release notes cannot pass for either.
digests() {
    grep -oE '"(name|digest)": *"[^"]*"' "$1" | awk -F '"' -v name="$asset" '
        $2 == "name" { current = $4 }
        $2 == "digest" && current == name { sub(/^sha256:/, "", $4); print $4 }'
}

# What release $1 publishes as the SHA-256 of $asset; empty if nothing says.
published() {
    local sum=""
    if api "/tags/$1" > "$work/release.json"; then sum="$(digests "$work/release.json" || true)"; fi
    if [ -z "$sum" ] && fetch -o "$work/sums.txt" "$storage/$1/sha256sum.txt"; then
        sum="$(tr -d '\r' < "$work/sums.txt" | awk -v name="$asset" '$2 == name { print $1 }')"
    fi
    printf '%s' "$sum"
}

have=""
[ ! -f "$jq" ] || have="$(sum_of "$jq")"
fresh=false why="" want=""
if ! tag="$(bash "$(dirname "${BASH_SOURCE[0]}")/newest-jq.sh")"; then
    why="the newest jq release cannot be named"
elif want="$(published "$tag")"; [ -z "$want" ]; then
    why="nothing gives the SHA-256 of $tag"
elif [ "$have" = "$want" ]; then
    echo "jq: the kept copy is the newest, $tag"
elif ! fetch -o "$part" "$storage/$tag/$asset"; then
    why="$tag could not be downloaded"
else
    got="$(sum_of "$part")"
    if [ "$got" != "$want" ]; then
        echo "::error::jq checksum mismatch: the download of $tag is $got, and its release published $want" >&2
        exit 1
    fi
    mv "$part" "$jq"
    fresh=true
    echo "jq: downloaded the newest, $tag"
fi

if [ -n "$why" ]; then
    if [ -z "$have" ]; then
        echo "::error::$why, and there is no kept copy" >&2
        exit 1
    fi
    if ! api '?per_page=100' > "$work/list.json" ||
        ! digests "$work/list.json" | grep -xF -- "$have" > /dev/null; then
        rm -f "$jq"
        echo "::error::$why, and the kept copy is refused: no published release vouches for its SHA-256, $have" >&2
        exit 1
    fi
    echo "::warning::$why; using the kept copy, which matches a published release"
fi

# Copied out of the kept directory, so nothing the job does to the jq it runs
# reaches the copy that is saved.
bin="$RUNNER_TEMP/erofs-cli-test-tools"
mkdir -p "$bin"
cp "$jq" "$bin/jq.exe"
chmod +x "$bin/jq.exe"
"$bin/jq.exe" --version
echo "$bin" >> "${GITHUB_PATH:?}"
echo "fresh=$fresh" >> "${GITHUB_OUTPUT:-/dev/null}"
