#!/usr/bin/env bash
# The Windows CLI job uses the newest jq, and trusts no sum from the cache
# (#458).
#
# External tools resolve to their newest release at run time. So nothing here
# names a jq version, and what a jq is checked against comes from the project
# that published it: the releases API, or the release's own sha256sum.txt. A
# kept copy may be of an older release, and is good only while a published
# release has its SHA-256. A sum kept beside it in the cache proves nothing,
# because whoever can replace the one can replace the other.
#
# test-jq-kept-copy.sh holds the outage, tampering and nothing-kept cases.
# `curl` is a stub: the API and the release storage are up or down apart, as
# they are on GitHub, where different hosts serve them.
#
#   bash tests/scripts/test-jq-newest.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INSTALLER="$REPO/scripts/install-jq-windows.sh"
fails=0
bad() { fails=$((fails + 1)); echo "FAIL  $*" >&2; }

# --- 1. No jq version and no jq checksum is written down. ------------------
pins="$(cd "$REPO" && {
    grep -rnE 'jq-[0-9]+\.[0-9]' .github scripts
    grep -rnE '\b[0-9a-f]{64}\b' .github scripts | grep -i 'jq'
} | sort -u)"
[ -z "$pins" ] || bad "a jq release is pinned: $pins"

# --- 2. The installer, with the network stubbed. ---------------------------
[ -f "$INSTALLER" ] || { bad "scripts/install-jq-windows.sh is missing"; exit 1; }

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT HUP INT TERM
asset=jq-windows-amd64.exe
newest=jq-99.0 older=jq-98.0
sum() { sha256sum < "$1" | cut -d' ' -f1; }

for tag in "$newest" "$older"; do
    mkdir -p "$SANDBOX/storage/$tag"
    printf '#!/bin/sh\necho %s\n' "$tag" > "$SANDBOX/storage/$tag/$asset"
    echo "$(sum "$SANDBOX/storage/$tag/$asset")  $asset" > "$SANDBOX/storage/$tag/sha256sum.txt"
done
new="$SANDBOX/storage/$newest/$asset" old="$SANDBOX/storage/$older/$asset"
printf '#!/bin/sh\necho %s\n' forged > "$SANDBOX/forged"

# The API's answers, laid out as it lays them out. The list starts with the
# older release: its order is by date, and an old series can be patched last.
python3 - "$SANDBOX" "$asset" "$newest" "$(sum "$new")" "$older" "$(sum "$old")" <<'PY'
import json, sys
box, asset, newest, new_sum, older, old_sum = sys.argv[1:]
def release(tag, digest):
    return {"tag_name": tag, "draft": False, "prerelease": False, "assets": [
        {"name": "jq-linux-amd64", "digest": "sha256:" + "0" * 64},
        {"name": asset, "digest": "sha256:" + digest},
        {"name": "sha256sum.txt", "digest": "sha256:" + "1" * 64}],
        "body": f'"name": "{asset}", "digest": "sha256:{"2" * 64}"'}
both = {newest: release(newest, new_sum), older: release(older, old_sum)}
json.dump([both[older], both[newest]], open(box + "/list.json", "w"), indent=2)
json.dump(both[newest], open(box + "/latest.json", "w"), indent=2)
for tag, doc in both.items():
    json.dump(doc, open(f"{box}/{tag}.json", "w"), indent=2)
PY

mkdir "$SANDBOX/stub"
cat > "$SANDBOX/stub/curl" <<'STUB'
#!/usr/bin/env bash
out="" format="" url=""
while [ $# -gt 0 ]; do
    case "$1" in
        -o | --output) out="$2"; shift ;;
        -w | --write-out) format="$2"; shift ;;
        -H | --header | --retry | --retry-delay | --retry-max-time | --connect-timeout | --max-time) shift ;;
        https://*) url="$1" ;;
    esac
    shift
done
down() { echo "curl: (22) The requested URL returned error: 504" >&2; exit 22; }
file="" final="$url"
case "$url" in
    https://api.github.com/repos/jqlang/jq/releases*)
        [ -n "$API_UP" ] || down
        case "${url#*/jq/releases}" in
            /latest) file="$BOX/latest.json" ;;
            /tags/*) file="$BOX/${url##*/}.json" ;;
            "" | \?*) file="$BOX/list.json" ;;
        esac ;;
    https://github.com/jqlang/jq/releases/*)
        [ -n "$STORAGE_UP" ] || down
        case "${url#*/jq/releases/}" in
            latest) file=/dev/null final="${url%/latest}/tag/$NEWEST" ;;
            latest/download/*) file="$STORAGE_UP/$NEWEST/${url##*/}" ;;
            download/*) file="$STORAGE_UP/${url#*/releases/download/}" ;;
        esac ;;
esac
[ -n "$file" ] && [ -r "$file" ] || { echo "stub curl: 404 for $url" >&2; exit 22; }
if [ -n "$out" ]; then cat "$file" > "$out"; else cat "$file"; fi
[ "$format" != '%{url_effective}' ] || printf '%s' "$final"
STUB
printf '#!/bin/sh\necho "stub gh: this test answers curl only" >&2\nexit 1\n' > "$SANDBOX/stub/gh"
chmod +x "$SANDBOX/stub/curl" "$SANDBOX/stub/gh"

# run CASE KEPT API STORAGE -- a fresh job. KEPT is a file, or empty; API is
# up or empty; STORAGE is the directory the release host serves, or empty.
run() {
    job="$SANDBOX/job-$1"
    mkdir -p "$job/kept" "$job/temp"
    if [ -n "$2" ]; then
        cp "$2" "$job/kept/jq.exe"
        # What a forger who can write the cache would leave beside it.
        sum "$2" | tee "$job/kept/sha256" "$job/kept/jq.exe.sha256" > /dev/null
    fi
    : > "$job/path"; : > "$job/output"
    PATH="$SANDBOX/stub:$PATH" BOX="$SANDBOX" NEWEST="$newest" API_UP="$3" STORAGE_UP="$4" \
        RUNNER_TEMP="$job/temp" GITHUB_PATH="$job/path" GITHUB_OUTPUT="$job/output" \
        bash "$INSTALLER" "$job/kept" > "$job/out" 2>&1
    status=$?
}
# installed CASE FILE TAG -- FILE is the jq on PATH, and the log names TAG.
installed() {
    [ "$status" -eq 0 ] || { bad "$1: exit $status: $(cat "$job/out")"; return; }
    cmp -s "$2" "$(tail -n 1 "$job/path")/jq.exe" || bad "$1: the jq on PATH is not $3"
    grep -qF "$3" "$job/out" || bad "$1: the log does not name $3"
}
refused() {
    [ "$status" -ne 0 ] || bad "$1: the installer passed"
    [ ! -s "$job/path" ] || bad "$1: a refused jq was put on PATH"
}
storage="$SANDBOX/storage"

run fresh "" up "$storage"
installed "nothing kept" "$new" "$newest"
cmp -s "$new" "$job/kept/jq.exe" || bad "nothing kept: the newest jq was not kept"

run older-kept "$old" up "$storage"
installed "an older copy kept, and a newer release" "$new" "$newest"
cmp -s "$new" "$job/kept/jq.exe" || bad "an older kept copy was not replaced by the newest"

run older-outage "$old" up ""
installed "an older copy kept, and the release storage down" "$old" "$older"

run api-down "" "" "$storage"
installed "the API down, and the release storage up" "$new" "$newest"

run forged-outage "$SANDBOX/forged" up ""
refused "a kept copy that only the sum beside it vouches for"

run all-down "$old" "" ""
refused "a kept copy that no host can vouch for"

cp -R "$storage" "$SANDBOX/replaced"
cp "$SANDBOX/forged" "$SANDBOX/replaced/$newest/$asset"
run forged-download "" up "$SANDBOX/replaced"
refused "a download that is not what its release published"
[ ! -e "$job/kept/jq.exe" ] || bad "a download that failed its checksum was kept"

[ "$fails" -eq 0 ] || exit 1
echo "PASS  the Windows CLI job uses the newest jq, checked against its publisher"
