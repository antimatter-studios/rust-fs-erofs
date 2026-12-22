#!/usr/bin/env bash
# install-jq-windows.sh KEPT_DIR -- jq for the Windows CLI job, from a kept
# copy or a download, and only ever the pinned bytes.
#
# GitHub serves every release asset from one host, and it has answered 504 for
# longer than any retry lasts (#453). So the workflow keeps KEPT_DIR in
# actions/cache. The copy in it is checked against the SHA-256 below on every
# use, exactly as a download is: one that fails is refused and replaced, and
# with neither a usable copy nor a download this fails.
#
# tests/scripts/test-jq-kept-copy.sh runs this with the network stubbed.
set -euo pipefail

url='https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-windows-amd64.exe'
expected='7451fbbf37feffb9bf262bd97c54f0da558c63f0748e64152dd87b0a07b6d6ab'

kept="${1:?usage: install-jq-windows.sh KEPT_DIR}"
mkdir -p "$kept"
jq="$kept/jq.exe"
part="$kept/jq.exe.part"

# Read from stdin: sha256sum escapes a file name that holds a backslash, and
# marks the sum it prints for one.
verified() { [ "$(sha256sum < "$1" | cut -d' ' -f1)" = "$expected" ]; }

if [ -f "$jq" ] && verified "$jq"; then
    echo "jq: the kept copy matches its SHA-256"
else
    if [ -f "$jq" ]; then
        echo "::warning::the kept jq does not match its SHA-256; refused"
        rm -f "$jq"
    fi
    if ! curl -fsSL --retry 5 --retry-delay 5 --connect-timeout 20 --max-time 120 -o "$part" "$url"; then
        rm -f "$part"
        echo "::error::jq could not be downloaded, and there is no usable kept copy" >&2
        exit 1
    fi
    if ! verified "$part"; then
        rm -f "$part"
        echo "::error::jq checksum mismatch" >&2
        exit 1
    fi
    mv "$part" "$jq"
fi

# Copied out of the kept directory, so nothing the job does to the jq it runs
# reaches the copy that is saved.
bin="${RUNNER_TEMP:?}/erofs-cli-test-tools"
mkdir -p "$bin"
cp "$jq" "$bin/jq.exe"
chmod +x "$bin/jq.exe"
"$bin/jq.exe" --version
echo "$bin" >> "${GITHUB_PATH:?}"
