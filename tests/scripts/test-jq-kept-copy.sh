#!/usr/bin/env bash
# The Windows CLI job gets jq when GitHub's release storage is down (#453).
#
# Every release asset is served by one host. When it answers 504 for minutes,
# a job that can only download jq fails before it tests anything. So the job
# restores a kept copy, and scripts/install-jq-windows.sh uses it only while
# a published release outside the cache has its SHA-256 (#458). A sum kept
# beside it in the cache vouches for nothing; with every host down, nothing
# outside the cache can vouch for it and the copy is refused.
#
# THE COPY HAS TO BE ON MAIN. A cache saved by a pull request or a merge queue
# branch is readable from that branch alone, and a push to main that reuses
# the queue's result skips the Windows job, so a workflow that runs on main
# on a schedule keeps one too.
#
# `curl` is a stub here: the releases API and the release storage go up and
# down apart, and it counts its calls. The kept copy is a shell script, and
# the stub's releases API publishes its SHA-256 as the asset's digest.
#
#   bash tests/scripts/test-jq-kept-copy.sh
set -uo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
INSTALLER="$REPO/scripts/install-jq-windows.sh"
fails=0
bad() { fails=$((fails + 1)); echo "FAIL  $*" >&2; }

# --- 1. The workflows: restore, install, keep, in that order. --------------
python3 - "$REPO/.github/workflows" <<'PY' || bad "the Windows CLI job cannot survive a release-storage outage"
import glob, sys, yaml

problems, kept, on_main = [], {}, False
for path in sorted(glob.glob(sys.argv[1] + "/*.yml")):
    doc = yaml.safe_load(open(path))
    on = doc.get("on", doc.get(True)) or {}
    for name, job in (doc.get("jobs") or {}).items():
        where = f"{path.rsplit('/', 1)[1]} {name}"
        steps = job.get("steps") or []
        def at(test):
            return [i for i, s in enumerate(steps) if test(s)]
        def cache(kind):
            return at(lambda s: str(s.get("uses", "")).startswith(f"actions/cache/{kind}@")
                      and "jq" in str((s.get("with") or {}).get("key", "")))
        if at(lambda s: "jqlang/jq/releases" in str(s.get("run", ""))):
            problems.append(f"{where}: a step downloads jq itself, with no kept copy to fall back on")
        install = at(lambda s: "scripts/install-jq-windows.sh" in str(s.get("run", "")))
        if not install:
            continue
        restore, save = cache("restore"), cache("save")
        if not (len(install) == len(restore) == len(save) == 1
                and restore[0] < install[0] < save[0]):
            problems.append(f"{where}: jq is not restored, installed and then kept, once each and in that order")
            continue
        r, s = steps[restore[0]]["with"], steps[save[0]]["with"]
        if s["path"] != r["path"] or r["path"] not in steps[install[0]]["run"]:
            problems.append(f"{where}: the restored, installed and kept paths differ")
        if s["key"] != r["key"]:
            problems.append(f"{where}: the restored and kept keys differ")
        if "always()" in str(steps[save[0]].get("if", "")):
            problems.append(f"{where}: a jq that was not verified could be kept")
        kept[where] = (s["path"], s["key"])
        on_main = on_main or "schedule" in on
if "ci.yml cli-windows-x86_64" not in kept:
    problems.append("ci.yml cli-windows-x86_64: does not install jq through scripts/install-jq-windows.sh")
if not on_main:
    problems.append("no scheduled workflow keeps a jq on main, where every branch can read it")
if len(set(kept.values())) > 1:
    problems.append(f"the jobs do not share one kept copy: {kept}")
print("\n".join(problems), file=sys.stderr)
sys.exit(bool(problems))
PY

# --- 2. The installer, with the network stubbed. ---------------------------
if [ ! -f "$INSTALLER" ]; then
    bad "scripts/install-jq-windows.sh is missing: nothing can install a kept jq"
    exit 1
fi

SANDBOX="$(mktemp -d)"
trap 'rm -rf "$SANDBOX"' EXIT HUP INT TERM

asset=jq-windows-amd64.exe
tag=jq-99.0
printf '#!/bin/sh\necho jq-test\n' > "$SANDBOX/jq"
sum() { sha256sum < "$1" | cut -d' ' -f1; }
jq_sum="$(sum "$SANDBOX/jq")"
mkdir -p "$SANDBOX/storage/$tag"
cp "$SANDBOX/jq" "$SANDBOX/storage/$tag/$asset"
echo "$jq_sum  $asset" > "$SANDBOX/storage/$tag/sha256sum.txt"

# The API's answers, laid out as it lays them out.
python3 - "$SANDBOX" "$asset" "$tag" "$jq_sum" <<'PY'
import json, sys
box, asset, tag, digest = sys.argv[1:]
doc = {"tag_name": tag, "draft": False, "prerelease": False, "assets": [
    {"name": asset, "digest": "sha256:" + digest},
    {"name": "sha256sum.txt", "digest": "sha256:" + "1" * 64}]}
json.dump([doc], open(box + "/list.json", "w"), indent=2)
json.dump(doc, open(box + "/latest.json", "w"), indent=2)
json.dump(doc, open(f"{box}/{tag}.json", "w"), indent=2)
PY

mkdir "$SANDBOX/stub"
cat > "$SANDBOX/stub/curl" <<'STUB'
#!/usr/bin/env bash
echo call >> "$CURL_CALLS"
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
            download/*) file="$STORAGE_UP/${url#*/releases/download/}" ;;
        esac ;;
esac
[ -n "$file" ] && [ -r "$file" ] || { echo "stub curl: 404 for $url" >&2; exit 22; }
if [ -n "$out" ]; then cat "$file" > "$out"; else cat "$file"; fi
[ "$format" != '%{url_effective}' ] || printf '%s' "$final"
STUB
chmod +x "$SANDBOX/stub/curl"

# run CASE KEPT API STORAGE -- a fresh job; KEPT is a file, or empty; API is
# up or empty; STORAGE is the directory the release host serves, or empty.
run() {
    job="$SANDBOX/$1"
    mkdir -p "$job/kept" "$job/temp"
    [ -z "$2" ] || cp "$2" "$job/kept/jq.exe"
    : > "$job/path"; : > "$job/calls"
    PATH="$SANDBOX/stub:$PATH" BOX="$SANDBOX" NEWEST="$tag" API_UP="$3" STORAGE_UP="$4" \
        CURL_CALLS="$job/calls" RUNNER_TEMP="$job/temp" GITHUB_PATH="$job/path" \
        bash "$INSTALLER" "$job/kept" > "$job/out" 2>&1
    status=$?
}
# The job goes on with a jq on PATH that is the one its publisher vouches for.
installed() {
    [ "$status" -eq 0 ] || { bad "$1: exit $status: $(cat "$job/out")"; return; }
    dir="$(tail -n 1 "$job/path")"
    cmp -s "$SANDBOX/jq" "$dir/jq.exe" || bad "$1: the jq on PATH is not the published one"
}
refused() {
    [ "$status" -ne 0 ] || bad "$1: the installer passed"
    [ ! -s "$job/path" ] || bad "$1: a refused jq was put on PATH"
}

echo damaged > "$SANDBOX/damaged"
mkdir -p "$SANDBOX/replaced/$tag"
cp "$SANDBOX/damaged" "$SANDBOX/replaced/$tag/$asset"

run outage-kept "$SANDBOX/jq" up ""
installed "504 with a kept copy"

run outage-damaged "$SANDBOX/damaged" up ""
refused "504 with a tampered kept copy"
[ -s "$job/calls" ] || bad "a tampered kept copy: no download was tried"

run outage-empty "" up ""
refused "504 with no kept copy"

run up-empty "" up "$SANDBOX/storage"
installed "a download with no kept copy"
cmp -s "$SANDBOX/jq" "$job/kept/jq.exe" || bad "a verified download was not kept"

run up-damaged "$SANDBOX/damaged" up "$SANDBOX/storage"
installed "a download over a tampered kept copy"
cmp -s "$SANDBOX/jq" "$job/kept/jq.exe" || bad "a tampered kept copy was not replaced"

run wrong-download "" up "$SANDBOX/replaced"
refused "a download that fails its checksum"
[ ! -e "$job/kept/jq.exe" ] || bad "a download that failed its checksum was kept"

run all-down "$SANDBOX/jq" "" ""
refused "every host down with a kept copy"

[ "$fails" -eq 0 ] || exit 1
echo "PASS  the Windows CLI job installs a verified jq when the release host answers 504"
