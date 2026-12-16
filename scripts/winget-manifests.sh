#!/usr/bin/env bash
# Write or verify winget/v<X.Y.Z>/ for a published release, using the
# preceding manifest directory and the release's own asset digests.
#
#   scripts/winget-manifests.sh 0.7.0
#
# Refuses when the release or either zip is missing, so no placeholder hash
# is ever written. tests/winget_manifests.rs checks the result.
set -euo pipefail
version="${1:?usage: scripts/winget-manifests.sh X.Y.Z}"
version="${version#v}"
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
  { echo "expected a version in X.Y.Z form" >&2; exit 1; }
repo=antimatter-studios/rust-fs-erofs
id=AntimatterStudios.rust-fs-erofs
cd "$(dirname "$0")/.."

out="winget/v$version"
src="$(printf '%s\n' "$out" winget/v*/ | sed 's#/$##' | sort -Vu |
  awk -v target="$out" '$0 == target {print previous; next} {previous = $0}')"
[[ -d "$src" ]] || { echo "no manifest directory precedes $out" >&2; exit 1; }
old="${src#winget/v}"

json="$(gh release view "v$version" -R "$repo" --json publishedAt,assets)" ||
  { echo "release v$version is not published yet" >&2; exit 1; }
metadata="$(python3 -c '
import json
import re
import sys

version = sys.argv[1]
release = json.load(sys.stdin)
date = (release.get("publishedAt") or "")[:10]
if not re.fullmatch(r"[0-9]{4}-[0-9]{2}-[0-9]{2}", date):
    sys.exit(f"release v{version} has no publication date")

hashes = []
for arch in ("x86_64", "arm64"):
    name = f"rust-fs-erofs-{version}-windows-{arch}.zip"
    digests = [asset.get("digest") for asset in release["assets"] if asset["name"] == name]
    if len(digests) != 1 or not re.fullmatch(r"sha256:[0-9a-fA-F]{64}", digests[0] or ""):
        sys.exit(f"release v{version} has no unique SHA-256 digest for {name}")
    hashes.append(digests[0][len("sha256:"):].upper())
print(date, *hashes)
' "$version" <<<"$json")"
read -r date x64 arm <<<"$metadata"

stage="$(mktemp -d winget/.manifests.XXXXXX)"
trap 'rm -rf "$stage"' EXIT
generated="$stage/v$version"
mkdir "$generated"
for f in "$src"/*.yaml; do
  sed -e "s/${old//./\\.}/$version/g" -e "s/^ReleaseDate: .*/ReleaseDate: $date/" "$f" > "$generated/${f##*/}"
done
inst="$generated/$id.installer.yaml"
awk -v x="$x64" -v a="$arm" '
  /Architecture: x64/ {h=x} /Architecture: arm64/ {h=a}
  /InstallerSha256:/ {sub(/InstallerSha256: .*/, "InstallerSha256: " h)} {print}' "$inst" > "$inst.tmp"
mv "$inst.tmp" "$inst"

if [[ -e "$out" ]]; then
  diff -ru "$out" "$generated"
  echo "verified $out from $src"
else
  mv "$generated" winget/
  echo "wrote $out from $src"
fi
