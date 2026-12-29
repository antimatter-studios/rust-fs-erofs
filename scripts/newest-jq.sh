#!/usr/bin/env bash
# newest-jq.sh -- print the tag of the newest jq release, `jq-X.Y.Z`.
#
# github.com's redirect of `releases/latest` names it, and the releases API
# names it when github.com is down. Neither names a prerelease. Exits 1 when
# neither answers.
set -euo pipefail

fetch() {
    curl -fsSL --retry 5 --retry-delay 5 --retry-max-time 60 --connect-timeout 20 --max-time 60 "$@"
}

tag="$(fetch -o /dev/null -w '%{url_effective}' https://github.com/jqlang/jq/releases/latest || true)"
tag="${tag##*/}"
if [[ ! "$tag" =~ ^jq-[0-9][0-9A-Za-z.+-]*$ ]]; then
    auth=()
    [ -z "${GH_TOKEN:-}" ] || auth=(-H "Authorization: Bearer $GH_TOKEN")
    tag="$(fetch ${auth[@]+"${auth[@]}"} https://api.github.com/repos/jqlang/jq/releases/latest |
        sed -n 's/^ *"tag_name": *"\([^"]*\)".*/\1/p' || true)"
fi
[[ "$tag" =~ ^jq-[0-9][0-9A-Za-z.+-]*$ ]] || { echo "the newest jq release cannot be named" >&2; exit 1; }
echo "$tag"
